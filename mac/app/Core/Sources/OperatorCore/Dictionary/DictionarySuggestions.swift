import Foundation

/// A proposal for a specific spelling, never a replacement in a transcript.
public struct DictionarySuggestion: Identifiable, Hashable, Sendable {
    public let term: String
    public let heard: String
    public let count: Int
    public let apps: [String]
    /// New phrases stay local to the app where both corrections were made.
    public let newPhraseIn: AppRef?

    public var id: String {
        TranscriptArchive.key(([term.lowercased(), heard] + apps.sorted()).joined(separator: "\u{0}"))
    }

    struct Evidence {
        let run: String
        let app: AppRef?
        let original: String
        let corrected: String
    }

    private struct Pair: Hashable {
        let term: String
        let heard: String
        let appID: String?
    }

    /// Keep word boundaries consistent with the speech worker. Punctuation and case
    /// alone are never evidence. Require one contiguous, unambiguous substitution.
    private static func tokens(_ text: String) -> [Substring] {
        text.matches(of: /[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*/).map(\.output)
    }

    private static func edit(_ from: [String], _ to: [String]) -> (old: Range<Int>, new: Range<Int>) {
        let prefix = zip(from, to).prefix(while: ==).count
        let suffix = zip(from.dropFirst(prefix).reversed(), to.dropFirst(prefix).reversed()).prefix(while: ==).count
        return (prefix..<(from.count - suffix), prefix..<(to.count - suffix))
    }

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

    /// The matcher only accepts spaces between words. Never join separate
    /// sentences, or check for a phrase somewhere else in the transcript.
    private static func contiguous(_ words: ArraySlice<Substring>) -> Bool {
        zip(words, words.dropFirst()).allSatisfy { left, right in
            left.base[left.endIndex..<right.startIndex].allSatisfy { $0 == " " }
        }
    }

    static func proposals(_ rows: [Evidence], in state: DictionaryState) -> [Self] {
        guard state.enabled, rows.count >= 2 else { return [] }
        let terms = DictionaryWords.terms(state.words)
        let names = Dictionary(uniqueKeysWithValues: terms.map { ($0.lowercased(), $0) })
        let variants = Set(state.details.values.flatMap(\.soundsLike))
        var evidence: [Pair: Set<String>] = [:]
        var apps: [String: AppRef] = [:]
        for row in rows {
            let raw = tokens(row.original)
            let target = tokens(row.corrected)
            let from = raw.map { $0.lowercased() }
            let to = target.map { $0.lowercased() }
            let change = edit(from, to)
            let old = from[change.old]
            let new = to[change.new]
            let prefix = change.old.lowerBound
            let suffix = from.count - change.old.upperBound
            guard (1...3).contains(old.count), (1...3).contains(new.count),
                  Set(old).isDisjoint(with: new), old.contains(where: { $0.contains(where: \.isLetter) }) else { continue }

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
            guard let base = match?.term ?? (joined ? names[to[prefix]] : nil) else { continue }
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
        let alternatives = Dictionary(grouping: evidence.keys, by: \.heard)
        return recurring.compactMap { pair, ids in
            let key = pair.term.lowercased()
            let detail = state.details[key] ?? DictionaryDetail()
            guard pair.heard.count <= 60, pair.heard.count > 1, pair.term.utf16.count <= 80,
                  alternatives[pair.heard]?.allSatisfy({ $0.term == pair.term }) == true,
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
        }.sorted { ($0.term, $0.heard, $0.apps.first ?? "") < ($1.term, $1.heard, $1.apps.first ?? "") }
    }
}
