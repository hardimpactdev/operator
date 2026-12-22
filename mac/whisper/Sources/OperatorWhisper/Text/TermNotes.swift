import Foundation

/// Dictionary notes and sounds-like variants. A Dictionary entry may say when it
/// is meant ("Conn": "Our agent development environment. "Merge it in main for Conn."") and how the
/// recognizer mishears it ("con", "kahn"). A heard variant is never replaced by default: it becomes
/// a Dictionary proposal, and Qwen decides from the sentence with the entry's note as evidence
/// ("it's not always a 100% replace"). Only notes of entries in play reach the prompt, one line per
/// sentence, so the Reference line and its cache stay as they were.
///
/// Request field `dictionaryDetails`: `{"Conn": {"note": "…", "soundsLike": ["con", "kahn"]}}`,
/// keyed by the Dictionary word (any case). Entries for words not in the Dictionary are ignored.
enum TermNotes {
    struct Entry: Equatable {
        /// The Dictionary word, spelled as in the Dictionary.
        let term: String
        let note: String
        /// Lowercased, whitespace-collapsed variants of one to three words.
        let variants: [String]
    }

    /// A note's length in characters (about 25 Qwen tokens) and the variants kept per word.
    static let maxNote = 120
    static let maxVariants = 8
    /// Notes per sentence: a few spans at most, so the cost stays a few dozen prompt tokens.
    static let maxNotes = 2

    static func clean(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    static func parse(_ value: Any?, dictionary: [String]) -> [Entry] {
        guard let details = value as? [String: Any], !details.isEmpty else { return [] }
        var byKey: [String: [String: Any]] = [:]
        for (word, detail) in details { if let d = detail as? [String: Any] { byKey[clean(word).lowercased()] = d } }
        var out: [Entry] = []
        for term in dictionary {
            guard let detail = byKey[clean(term).lowercased()] else { continue }
            let note = String(clean(detail["note"] as? String ?? "").prefix(maxNote))
            var seen = Set<String>([clean(term).lowercased()])
            var variants: [String] = []
            for raw in detail["soundsLike"] as? [Any] ?? [] {
                guard let s = raw as? String else { continue }
                let v = clean(s).lowercased()
                guard !v.isEmpty, v.count <= 60, v.split(separator: " ").count <= 3, v.contains(where: \.isLetter),
                      seen.insert(v).inserted else { continue }
                variants.append(v)
                if variants.count == maxVariants { break }
            }
            if !note.isEmpty || !variants.isEmpty { out.append(Entry(term: term, note: note, variants: variants)) }
        }
        return out
    }

    /// A variant heard in `text`: whole words only, any case, a kept possessive ("con's").
    struct Match {
        let start: Int
        let end: Int
        let range: Range<String.Index>
        let heard: String
        let suffix: String
        let term: String
    }

    static func matches(_ text: String, _ entries: [Entry]) -> [Match] {
        guard entries.contains(where: { !$0.variants.isEmpty }) else { return [] }
        let words = TermFix.words(text)
        var out: [Match] = []
        for entry in entries {
            for variant in entry.variants {
                let parts = variant.split(separator: " ").map(String.init)
                guard words.count >= parts.count else { continue }
                for i in 0...(words.count - parts.count) {
                    let span = Array(words[i..<(i + parts.count)])
                    // Only spaces between the words, as the term matchers require.
                    if parts.count > 1, !zip(span, span.dropFirst()).allSatisfy({ text[$0.range.upperBound..<$1.range.lowerBound].allSatisfy { $0 == " " } }) {
                        continue
                    }
                    var texts = span.map { $0.text.lowercased() }
                    var suffix = ""
                    if let last = texts.last, last.hasSuffix("'s") || last.hasSuffix("’s"), last.dropLast(2).count > 0, texts.last != parts.last {
                        let original = span[span.count - 1].text
                        suffix = String(original.suffix(2))
                        texts[texts.count - 1] = String(last.dropLast(2))
                    }
                    guard texts == parts else { continue }
                    let upper = text.index(span[span.count - 1].range.upperBound, offsetBy: -suffix.count)
                    let range = span[0].range.lowerBound..<upper
                    let heard = String(text[range])
                    // Already written as the term: nothing to check.
                    guard heard != entry.term else { continue }
                    out.append(Match(start: i, end: i + parts.count, range: range, heard: heard, suffix: suffix, term: entry.term))
                }
            }
        }
        return out.sorted { ($0.start, -$0.end) < ($1.start, -$1.end) }
    }

    /// The prompt line for the terms in play: `Note: Conn means: our agent development environment…`,
    /// one line per term with a note, at most `maxNotes`; nothing without notes.
    static func line(_ terms: [String]) -> String {
        terms.prefix(maxNotes).map { "Note: " + $0 + "\n" }.joined()
    }

    /// The rewrite's Note line: the rewrite prompt has no rule for notes, so the line says how to use
    /// it. Measured 2026-11-03 (docs/dictionary-notes.md): the bare note left "the con artist" as
    /// "the Conn artist"; "only when the text is about this" kept "open kahn and start a thread".
    static func rewriteLine(_ terms: [String]) -> String {
        terms.prefix(maxNotes).map { "Note: " + $0 + " Write that term when the text fits this; keep the heard word only when it clearly means something else.\n" }.joined()
    }

    /// `cleaned` with the heard words back where the rewrite wrote a term the decision kept out:
    /// only when `input` has no such term, keeping a sentence-start capital.
    static func keep(_ cleaned: String, input: String, kept: [(heard: String, term: String)]) -> String {
        var out = cleaned
        for (heard, term) in kept where EditMap.matches(term, in: input, anyCase: true).isEmpty {
            for range in EditMap.matches(term, in: out, anyCase: true).reversed() {
                let before = out[..<range.lowerBound].last { !$0.isWhitespace }
                let start = before == nil || ".!?".contains(before!)
                out.replaceSubrange(range, with: start ? heard.prefix(1).uppercased() + heard.dropFirst() : heard)
            }
        }
        return out
    }

    /// The note text for `term` ("Conn means: …"), or nil when it has none.
    static func meaning(_ term: String, _ entries: [Entry]) -> String? {
        guard let e = entries.first(where: { $0.term == term }), !e.note.isEmpty else { return nil }
        return e.term + " means: " + e.note
    }
}
