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

    /// The words one row changes, as ranges of its original and corrected tokens.
    private struct Change {
        let raw: [Substring]
        let target: [Substring]
        let old: Range<Int>
        let new: Range<Int>
        /// The delivered words differ from the edited ones only in case.
        var caseOnly = false

        init(_ row: Evidence) {
            raw = tokens(row.original)
            target = tokens(row.corrected)
            guard let observed = row.observed else {
                (old, new) = edit(raw.map { $0.lowercased() }, target.map { $0.lowercased() })
                return
            }
            // The user edited the pasted words. Read the same place in what was heard, which can
            // already equal the edited word when cleanup was what changed it.
            let pasted = tokens(observed.pasted)
            let change = SpokenWords.change(pasted, target)
            new = change.new
            old = change.old.lowerBound..<max(change.old.lowerBound, raw.count - (pasted.count - change.old.upperBound))
            caseOnly = pasted[change.old].map { $0.lowercased() } == target[change.new].map { $0.lowercased() }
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

    /// Editing another part of an old review must not confirm an inherited spelling.
    static func editedSpelling(_ draft: TranscriptReviewDraft) -> Bool {
        guard let original = draft.original else { return false }
        let target = tokens(draft.text).map { $0.lowercased() }
        let change = edit(tokens(original).map { $0.lowercased() }, target)
        guard !change.old.isEmpty, !change.new.isEmpty else { return false }
        guard let previous = draft.saved else { return true }
        let revised = edit(tokens(previous.target).map { $0.lowercased() }, target)
        return revised.new == change.new
    }

    /// Only common words before and after: the user changed the text, not a misheard name.
    private static func revised(_ heard: ArraySlice<String>, _ term: ArraySlice<String>, _ common: CommonWords) -> Bool {
        heard.allSatisfy(common.contains) && term.allSatisfy(common.contains)
    }

    /// Close enough to be misheard, and not one common word for another.
    private static func misheard(_ heard: ArraySlice<String>, _ term: ArraySlice<String>, _ common: CommonWords) -> Bool {
        SpokenWords.related(heard.joined(separator: " "), term.joined(separator: " ")) && !revised(heard, term, common)
    }

    /// Whether an edit gives a word the Dictionary could learn, instead of a revision of the text.
    private static func isNewWord(_ change: Change, _ row: Evidence, names: [String: String], common: CommonWords) -> Bool {
        let from = change.raw.map { $0.lowercased() }, to = change.target.map { $0.lowercased() }
        let old = from[change.old], new = to[change.new]
        // A phrase around an existing word is that word's business.
        guard contiguous(change.raw[change.old]), contiguous(change.target[change.new]),
              new.allSatisfy({ names[$0] == nil }), new.contains(where: { $0.contains(where: \.isLetter) }) else { return false }
        if change.caseOnly {
            let pasted = row.observed.map { tokens($0.pasted) } ?? []
            return zip(pasted[change.new], change.target[change.new]).allSatisfy { was, now in
                was == now || namelike(now, common)
            } && !opensSentence(change, row) && SpokenWords.related(old.joined(separator: " "), new.joined(separator: " "))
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

    /// Looks a pasted word up in the delivered text. A word it cannot place may open a sentence.
    private static func opensSentence(_ change: Change, _ row: Evidence) -> Bool {
        let index = change.new.lowerBound
        guard let observed = row.observed else { return SpokenWords.opensSentence(change.target[index]) }
        let text = tokens(observed.delivered), span = tokens(observed.pasted).map(String.init)
        let places = SpokenWords.occurrences(of: span, in: text.map(String.init))
        return places.isEmpty || places.contains { SpokenWords.opensSentence(text[$0 + index]) }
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
        for row in rows {
            let change = Change(row)
            let raw = change.raw
            let target = change.target
            let from = raw.map { $0.lowercased() }
            let to = target.map { $0.lowercased() }
            let old = from[change.old]
            let new = to[change.new]
            let prefix = change.old.lowerBound
            let suffix = from.count - change.old.upperBound
            guard (1...3).contains(old.count), (1...3).contains(new.count),
                  Set(old).isDisjoint(with: new) || (row.observed != nil && old == new),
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
                guard let common, isNewWord(change, row, names: names, common: common) else { continue }
                words[Pair(term: corrected, heard: claim.heard, appID: nil), default: NewWord()]
                    .add(target[change.new].joined(separator: " "), inside: !opensSentence(change, row), row: row)
                continue
            }
            // One common word for another is a revision ("send" → "sent"), unless the word is a
            // Dictionary name: chosen in Review, or typed in the other app exactly as it is stored.
            let name = base != base.lowercased()
            if row.observed != nil {
                let typed = name && target[change.new].allSatisfy { base.contains($0) }
                guard let common, SpokenWords.related(claim.heard, corrected),
                      typed || !revised(old, new, common) else { continue }
            } else if !name, let common, revised(old, new, common) { continue }
            let scope = DictionaryWords.appsOf(state.apps, base)
            guard scope.isEmpty || row.app.map({ scope.contains($0.id) }) == true else { continue }
            if let match {
                guard names[match.heard] == nil, !variants.contains(match.heard) else { continue }
                evidence[match, default: []].insert(row.run)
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
            guard names[term.lowercased()] == nil else { continue }
            apps[app.id] = app
            evidence[Pair(term: term, heard: heard, appID: app.id), default: []].insert(row.run)
        }

        let recurring = evidence.filter { $0.value.count >= 2 }
        let narrowed = Set(recurring.filter { $0.key.appID != nil }.flatMap(\.value))
        let alternatives = Dictionary(grouping: Array(evidence.keys) + words.keys, by: \.heard)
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
            let count = ids.subtracting(narrowed).count
            guard count >= 2 else { return nil }
            return Self(term: pair.term, heard: pair.heard, count: count,
                        apps: DictionaryWords.appsOf(state.apps, pair.term), newPhraseIn: nil)
        }
        return (known + added).sorted { ($0.term, $0.heard, $0.apps.first ?? "") < ($1.term, $1.heard, $1.apps.first ?? "") }
    }
}
