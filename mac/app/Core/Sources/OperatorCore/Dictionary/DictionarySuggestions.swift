import Foundation

/// A proposal for a specific spelling, never a replacement in a transcript.
public struct DictionarySuggestion: Identifiable, Hashable, Sendable {
    public let term: String
    public let heard: String
    public let count: Int
    public let apps: [String]
    /// New phrases stay local to the app where both corrections were made.
    public let newPhraseIn: AppRef?
    /// The Dictionary does not have `term` yet.
    public var isNewWord = false
    /// The one app all evidence for a new word came from; nil adds it for every app.
    public var newWordIn: AppRef?

    /// The app a new word or phrase is added for.
    public var addedIn: AppRef? { newPhraseIn ?? newWordIn }
    public var acceptTitle: String {
        isNewWord ? "Add word" : newPhraseIn == nil ? "Add spelling" : "Add phrase"
    }

    public var id: String {
        TranscriptArchive.key(([term.lowercased(), heard] + apps.sorted()).joined(separator: "\u{0}"))
    }

    struct Evidence {
        let run: String
        let app: AppRef?
        let original: String
        let corrected: String
        /// Set for an edit seen in another app; nil for a correction saved in Review.
        var observed: Observed?

        struct Observed {
            let pasted: String
            /// The whole delivered text, to tell a sentence's first word.
            let delivered: String
        }
    }

    /// Words one row changes, as ranges of its original and corrected tokens.
    private struct Change {
        let raw: [Substring]
        let target: [Substring]
        let old: Range<Int>
        let new: Range<Int>
        /// The words the user saw differ from the corrected ones only in case.
        let caseOnly: Bool
        /// The first word opens a sentence, where a capital says nothing about the word.
        let opening: Bool

        /// One change of words, or each separate change of case.
        static func all(_ row: Evidence) -> [Change] {
            let raw = tokens(row.original), target = tokens(row.corrected)
            // The user of another app edited the pasted words. Read the same place in what was heard,
            // which can already equal the edited word when cleanup was what changed it.
            let seen = row.observed.map { tokens($0.pasted) } ?? raw
            let change = SpokenWords.change(seen, target)
            let opens = opening(row, seen: seen, target: target)
            func make(_ old: Range<Int>, _ new: Range<Int>, caseOnly: Bool) -> Change {
                Change(raw: raw, target: target, old: old, new: new, caseOnly: caseOnly,
                       opening: target.indices.contains(new.lowerBound) && opens(new.lowerBound))
            }
            let caseOnly = !change.old.isEmpty && seen[change.old].map { $0.lowercased() } == target[change.new].map { $0.lowercased() }
            guard caseOnly, raw.count == seen.count else {
                let end = raw.count - (seen.count - change.old.upperBound)
                return [make(change.old.lowerBound..<max(change.old.lowerBound, end), change.new, caseOnly: caseOnly)]
            }
            // "use openai" → "Use OpenAI" also starts a sentence. Keep the name.
            let changed = change.new.filter { seen[$0] != target[$0] && !opens($0) }
            var runs: [Range<Int>] = []
            for index in changed {
                if let last = runs.last, last.upperBound == index { runs[runs.count - 1] = last.lowerBound..<(index + 1) }
                else { runs.append(index..<(index + 1)) }
            }
            return runs.map { make($0, $0, caseOnly: true) }
        }

        /// Looks a pasted word up in the delivered text. A word it cannot place may open a sentence.
        private static func opening(_ row: Evidence, seen: [Substring], target: [Substring]) -> (Int) -> Bool {
            guard let observed = row.observed else { return { SpokenWords.opensSentence(target[$0]) } }
            let text = tokens(observed.delivered)
            let places = SpokenWords.occurrences(of: seen.map(String.init), in: text.map(String.init))
            return { index in
                places.isEmpty || places.contains { !text.indices.contains($0 + index) || SpokenWords.opensSentence(text[$0 + index]) }
            }
        }
    }

    /// One recording's words, and what they were corrected to.
    private struct Claim: Hashable {
        let run: String
        let heard: String
    }

    /// Recordings that agree on one new word.
    private struct NewWord {
        var apps: [String: AppRef?] = [:]
        /// Each spelling's uses, with those inside a sentence, where a capital is deliberate, first.
        var spellings: [String: (inside: Int, all: Int)] = [:]

        mutating func add(_ term: String, inside: Bool, row: Evidence) {
            let app = row.app.flatMap { $0.id.isEmpty ? nil : $0 }
            if let known = apps[row.run], known?.id != app?.id { apps[row.run] = .some(nil) } else { apps[row.run] = .some(app) }
            var uses = spellings[term] ?? (0, 0)
            if inside { uses.inside += 1 }
            uses.all += 1
            spellings[term] = uses
        }

        var term: String {
            spellings.max { ($0.value.inside, $0.value.all, $1.key) < ($1.value.inside, $1.value.all, $0.key) }?.key ?? ""
        }
        /// The app all recordings share.
        var app: AppRef? {
            guard let first = apps.values.first ?? nil, apps.values.allSatisfy({ $0?.id == first.id }) else { return nil }
            return first
        }
    }

    private struct Pair: Hashable {
        let term: String
        let heard: String
        let appID: String?
    }

    private static func tokens(_ text: String) -> [Substring] { SpokenWords.tokens(text) }
    private static func edit(_ from: [String], _ to: [String]) -> (old: Range<Int>, new: Range<Int>) { SpokenWords.edit(from, to) }
    private static func contiguous(_ words: ArraySlice<Substring>) -> Bool { SpokenWords.contiguous(words) }

    /// Whether a review confirms every spelling it would be evidence for. Editing another part of an
    /// old review must not confirm an inherited spelling, unless the saved review already did
    /// (`confirmed`).
    static func editedSpelling(_ draft: TranscriptReviewDraft, confirmed: Bool = false) -> Bool {
        guard let original = draft.original else { return false }
        let changes = Change.all(Evidence(run: "", app: nil, original: original, corrected: draft.text))
            .filter { !$0.old.isEmpty && !$0.new.isEmpty }
        guard !changes.isEmpty else { return false }
        guard let previous = draft.saved, !confirmed else { return true }
        let last = tokens(previous.target).map(String.init), target = tokens(draft.text).map(String.init)
        return changes.allSatisfy { change in
            // Changing only the case of an already corrected word does not confirm the word.
            let was = change.caseOnly ? last : last.map { $0.lowercased() }
            let now = change.caseOnly ? target : target.map { $0.lowercased() }
            if was.count == now.count { return change.new.allSatisfy { was[$0] != now[$0] } }
            let edited = edit(was, now)
            return change.new.allSatisfy { edited.new.contains($0) && !was[edited.old].contains(now[$0]) }
        }
    }

    /// Only common words before and after: the user changed the text, not a misheard name.
    private static func revised(_ heard: ArraySlice<String>, _ term: ArraySlice<String>, _ common: CommonWords) -> Bool {
        heard.allSatisfy(common.contains) && term.allSatisfy(common.contains)
    }

    /// Close enough to be misheard, and not one common word for another.
    private static func misheard(_ heard: ArraySlice<String>, _ term: ArraySlice<String>, _ common: CommonWords) -> Bool {
        SpokenWords.related(heard.joined(separator: " "), term.joined(separator: " ")) && !revised(heard, term, common)
    }

    /// Whether an edit can teach how an existing word is heard. `heard` and `term` include unchanged
    /// words around the edit; those make a short word ("feed" → "Vite") certain, never a long one.
    private static func isVariant(_ change: Change, heard: String, term: String) -> Bool {
        let old = change.raw[change.old].joined(separator: " "), new = change.target[change.new].joined(separator: " ")
        return SpokenWords.related(old, new) || (max(old.count, new.count) <= 4 && SpokenWords.related(heard, term))
    }

    /// Whether the changed words themselves are a Dictionary name typed just as it is stored: "Claude",
    /// but not "from" in "Import from GitHub". A first capital that opens a sentence says nothing.
    private static func typedName(_ change: Change, _ base: String) -> Bool {
        let name = tokens(base)
        return change.new.allSatisfy { index in
            let word = change.target[index]
            let telling = change.opening && index == change.new.lowerBound ? word.dropFirst() : word
            return name.contains(word) && telling.contains(where: \.isUppercase)
        }
    }

    /// Whether an edit gives a word the Dictionary could learn, instead of a revision of the text.
    private static func isNewWord(_ change: Change, names: [String: String], common: CommonWords) -> Bool {
        let from = change.raw.map { $0.lowercased() }, to = change.target.map { $0.lowercased() }
        let old = from[change.old], new = to[change.new]
        // A phrase around an existing word is that word's business.
        guard contiguous(change.raw[change.old]), contiguous(change.target[change.new]),
              new.allSatisfy({ names[$0] == nil }), new.contains(where: { $0.contains(where: \.isLetter) }) else { return false }
        if change.caseOnly {
            return !change.opening && change.target[change.new].allSatisfy { namelike($0, common) }
                && SpokenWords.related(old.joined(separator: " "), new.joined(separator: " "))
        }
        guard misheard(old, new, common) else { return false }
        if old.count == new.count {
            for (heard, term) in zip(old, new) where heard != term {
                guard misheard([heard], [term], common) else { return false }
            }
        }
        // "refactors" → "refactor" revises a word the common list lacks. A name keeps its capital.
        return !(old.count == 1 && new.count == 1 && change.target[change.new.lowerBound].allSatisfy { !$0.isUppercase }
                 && CommonWords.inflected(old.first!, new.first!))
    }

    /// "Qwen" or "iOS". Capitals alone ("IMPORTANT") can be emphasis, so only an uncommon word counts.
    private static func namelike(_ word: Substring, _ common: CommonWords) -> Bool {
        guard word.contains(where: \.isUppercase) else { return false }
        return word.contains(where: \.isLowercase) || !common.contains(word.lowercased())
    }

    /// Manual rows come first: an explicit review outranks an observed edit of the same words.
    static func proposals(_ rows: [Evidence], in state: DictionaryState, common: CommonWords? = .bundled) -> [Self] {
        guard state.enabled, rows.count >= 2 else { return [] }
        let terms = DictionaryWords.terms(state.words)
        let names = Dictionary(uniqueKeysWithValues: terms.map { ($0.lowercased(), $0) })
        let variants = Set(state.details.values.flatMap(\.soundsLike))
        var evidence: [Pair: Set<String>] = [:]
        var apps: [String: AppRef] = [:]
        var claims: [Claim: String] = [:]
        var words: [Pair: NewWord] = [:]
        /// Reviews too far from what was heard to teach a spelling. They still contradict another one.
        var rejected: Set<Pair> = []
        /// The narrower phrases found in the same edits as a word's variant.
        var phrases: [Pair: Set<Pair>] = [:]
        for row in rows { for change in Change.all(row) {
            let raw = change.raw
            let target = change.target
            let from = raw.map { $0.lowercased() }
            let to = target.map { $0.lowercased() }
            let old = from[change.old]
            let new = to[change.new]
            let prefix = change.old.lowerBound
            let suffix = from.count - change.old.upperBound
            guard (1...3).contains(old.count), (1...3).contains(new.count),
                  Set(old).isDisjoint(with: new) || old == new,
                  old.contains(where: { $0.contains(where: \.isLetter) }) else { continue }
            let claim = Claim(run: row.run, heard: old.joined(separator: " "))
            let corrected = new.joined(separator: " ")
            guard claims[claim, default: corrected] == corrected else { continue }
            claims[claim] = corrected

            // Prefer a complete existing term, including unchanged words around the edit.
            let room = 3 - old.count
            var match: Pair?
            for width in (0...room).reversed() {
                for before in 0...width where before <= prefix && width - before <= suffix {
                    let start = prefix - before
                    let tail = suffix - (width - before)
                    let key = to[start..<(to.count - tail)].joined(separator: " ")
                    guard let term = names[key], contiguous(raw[start..<(from.count - tail)]),
                          contiguous(target[start..<(to.count - tail)]) else { continue }
                    let heard = from[start..<(from.count - tail)].joined(separator: " ")
                    match = Pair(term: term, heard: heard, appID: nil)
                    break
                }
                if match != nil { break }
            }
            // A recognizer can also merge a name with the next word, as in
            // "vdev server". Only consider that case if the joined word ends
            // with the second word the reviewer typed.
            let joined = old.count == 1 && new.count == 2 && from[prefix].hasSuffix(to[prefix + 1])
            guard let base = match?.term ?? (joined ? names[to[prefix]] : nil) else {
                guard let common, isNewWord(change, names: names, common: common) else { continue }
                words[Pair(term: corrected, heard: claim.heard, appID: nil), default: NewWord()]
                    .add(target[change.new].joined(separator: " "), inside: !change.opening, row: row)
                continue
            }
            // One common word for another is a revision ("send" → "sent"), unless the user typed a
            // Dictionary name. Without the word list, only a review is certain enough.
            if let common { guard typedName(change, base) || !revised(old, new, common) else { continue } }
            else if row.observed != nil { continue }
            let scope = DictionaryWords.appsOf(state.apps, base)
            guard scope.isEmpty || row.app.map({ scope.contains($0.id) }) == true else { continue }
            if let match {
                guard names[match.heard] == nil, !variants.contains(match.heard) else { continue }
                if isVariant(change, heard: match.heard, term: match.term) { evidence[match, default: []].insert(row.run) }
                else if row.observed == nil { rejected.insert(match) }
            }

            // If the same following words recur, prefer the narrower phrase to
            // suggesting a single letter or a common word in isolation.
            guard let app = row.app, !app.id.isEmpty, old.count == 1, new.count == 1 || joined,
                  base.lowercased() == new.first, new.count + suffix >= 3 else { continue }
            let context = (prefix + 1)...(prefix + 2)
            let heardRange = prefix...(prefix + 3 - new.count)
            guard contiguous(raw[heardRange]), contiguous(target[prefix...context.upperBound]),
                  target[context].allSatisfy({ $0.count >= 3 && $0.allSatisfy(\.isLetter) }) else { continue }
            let term = base + " " + target[context].joined(separator: " ")
            let heard = from[heardRange].joined(separator: " ")
            guard names[term.lowercased()] == nil, isVariant(change, heard: heard, term: term) else { continue }
            apps[app.id] = app
            let phrase = Pair(term: term, heard: heard, appID: app.id)
            evidence[phrase, default: []].insert(row.run)
            if let match { phrases[match, default: []].insert(phrase) }
        } }

        let recurring = evidence.filter { $0.value.count >= 2 }
        let alternatives = Dictionary(grouping: Array(evidence.keys) + words.keys + rejected, by: \.heard)
            .mapValues { Set($0.map { $0.term.lowercased() }) }
        let added = words.compactMap { pair, word -> Self? in
            let term = word.term
            guard word.apps.count >= 2, pair.heard.count <= 60, pair.heard.count > 1, term.count > 1, term.utf16.count <= 80,
                  terms.count < DictionaryWords.storedLimit, alternatives[pair.heard] == [pair.term],
                  names[pair.heard] == nil, !variants.contains(pair.heard), !variants.contains(pair.term) else { return nil }
            return Self(term: term, heard: pair.heard, count: word.apps.count, apps: word.app.map { [$0.id] } ?? [],
                        newPhraseIn: nil, isNewWord: true, newWordIn: word.app)
        }
        let known = recurring.compactMap { pair, ids -> Self? in
            let key = pair.term.lowercased()
            let detail = state.details[key] ?? DictionaryDetail()
            guard pair.heard.count <= 60, pair.heard.count > 1, pair.term.utf16.count <= 80,
                  alternatives[pair.heard]?.count == 1,
                  names[pair.heard] == nil, !variants.contains(pair.heard),
                  detail.soundsLike.count < DictionaryDetail.variantLimit else { return nil }
            if let appID = pair.appID {
                guard terms.count < DictionaryWords.storedLimit else { return nil }
                return Self(term: pair.term, heard: pair.heard, count: ids.count, apps: [appID], newPhraseIn: apps[appID])
            }
            // A recurring phrase replaces its own word's variant, not other corrections in the recording.
            let count = phrases[pair, default: []].reduce(ids) { $0.subtracting(recurring[$1] ?? []) }.count
            guard count >= 2 else { return nil }
            return Self(term: pair.term, heard: pair.heard, count: count,
                        apps: DictionaryWords.appsOf(state.apps, pair.term), newPhraseIn: nil)
        }
        return (known + added).sorted { ($0.term, $0.heard, $0.apps.first ?? "") < ($1.term, $1.heard, $1.apps.first ?? "") }
    }
}
