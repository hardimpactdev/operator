import Foundation

/// The Dictionary shortlist: per sentence, a deterministic sound match
/// picks the few Dictionary terms (never screen-context words) that a span of
/// one to three words may stand for ("Gwen" ≈ Qwen, "D3" ≈ T3, "Gipu" ≈ GitHub). Only those go to the cleanup model, with the
/// span ("Terms: "Gwen" may be Qwen"); the model decides whether each is meant. No candidates: no
/// Dictionary in the prompt. So the Dictionary can hold many words, and sound-alike words of other
/// apps never compete (React sends only the words for every app and the app's own).
///
/// The match: TermFix's consonant skeleton (voiced and voiceless merged, vowels dropped, digits
/// kept) must start alike and differ by at most one sound (none for keys under three sounds or
/// spans of several words, which also need five letters and at most one word more than the term), the
/// spelling must be similar (vowel changes count half, ≥ 0.55; terms with digits need only the same sounds) and of comparable length (2/3 to 3/2), and digits must agree. The same
/// letters in another case or spacing ("orbit", "fork smith") are candidates too. Doubled-letter
/// differences use the sound matcher and its common-word filter. Spans of only
/// common words are skipped, except a capitalized word inside a sentence (a name as the recognizer
/// wrote it: "Quinn"). At most `limit` candidates, closest first, never overlapping.
enum TermShortlist {
    struct Candidate: Equatable {
        let heard: String
        let term: String
        let distance: Int
        let similarity: Double
        /// The same letters as the term (another case or spacing: "orbit", "fork smith").
        var same = false
        /// The term fix matched this span with this term too (Text/TermDecision.swift).
        var termFix = false
    }

    struct Entry {
        let text: String
        let letters: [Character]
        let key: [Character]
        let digits: [Character]
        let words: Int
    }

    /// Terms bucketed by their first sound.
    struct Index {
        let entries: [Entry]
        let byFirst: [Character: [Int]]
        let exact: [String: Int]
    }

    /// Letters with adjacent duplicates removed, used only to reject common-word sound matches.
    private static func single(_ letters: [Character]) -> [Character] {
        var result: [Character] = []
        for letter in letters where letter != result.last { result.append(letter) }
        return result
    }

    static let limit = 5

    static func index(_ terms: [String]) -> Index {
        var entries: [Entry] = []
        var byFirst: [Character: [Int]] = [:]
        var exact: [String: Int] = [:]
        for raw in terms {
            let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let letters = TermFix.letters(text)
            let words = text.split(separator: " ").count
            guard letters.count >= 2, words <= 3, exact[String(letters)] == nil else { continue }
            let key = TermFix.skeleton(letters)
            guard let first = key.first else { continue }
            exact[String(letters)] = entries.count
            byFirst[first, default: []].append(entries.count)
            entries.append(Entry(text: text, letters: letters, key: key, digits: letters.filter(\.isNumber), words: words))
        }
        return Index(entries: entries, byFirst: byFirst, exact: exact)
    }

    /// A span of `text` (word indices `start..<end`) and the terms it may stand for, closest first.
    struct SpanMatch {
        let start: Int
        let end: Int
        let range: Range<String.Index>
        /// The heard words without a kept possessive ("orbit" of "orbit's").
        let heard: String
        /// A possessive the replacement keeps ("'s").
        let suffix: String
        let candidates: [Candidate]
    }

    /// Every span of `text` with its candidate terms (all of them, closest first). A span written
    /// exactly as a term (same case) is never a candidate. `relaxed` (Dictionary decisions,
    /// Text/TermDecision.swift, where Qwen confirms each): a word that is not very common counts as
    /// a name at a sentence start too, and also lowercase (Cohere writes "milo" for Mealou), a word with a term's letters in another
    /// case may also stand for another term that sounds alike ("gwen" ≈ Gwen or Qwen), and a
    /// possessive is matched without its "'s" ("orbit's" ≈ Orbit).
    static func spans(_ text: String, index: Index, isCommon: (String) -> Bool, isVeryCommon: ((String) -> Bool)? = nil,
                      relaxed: Bool = false) -> [SpanMatch] {
        guard !index.entries.isEmpty else { return [] }
        let all = TermFix.words(text)
        var found: [SpanMatch] = []
        for i in all.indices {
            for k in 1...3 where i + k <= all.count {
                let span = Array(all[i..<(i + k)])
                let range = span[0].range.lowerBound..<span[k - 1].range.upperBound
                var heard = String(text[range])
                // Only spaces between the words of a span.
                if k > 1, heard.contains(where: { !$0.isLetter && !$0.isNumber && $0 != " " && $0 != "'" && $0 != "’" && $0 != "-" }) { continue }
                var suffix = ""
                var texts = span.map(\.text)
                if relaxed, let last = texts.last, last.count > 3, last.hasSuffix("'s") || last.hasSuffix("’s") {
                    suffix = String(last.suffix(2))
                    texts[k - 1] = String(last.dropLast(2))
                    heard = String(heard.dropLast(2))
                }
                let letters = TermFix.letters(heard)
                guard letters.count >= 2 else { continue }
                var options: [Candidate] = []
                var written: Int?
                // Only case and spacing count as the same letters.
                if let e = index.exact[String(letters)] {
                    let entry = index.entries[e]
                    // Joined words need six letters ("is a" is not "Isa"; "wire guard" is WireGuard).
                    if k > 1, letters.count < 6 { continue }
                    // The same letters: a candidate unless it is already written as the term. A span
                    // written exactly as a Dictionary term is never proposed ("Operator"
                    // became a screen word that sounded alike).
                    guard heard != entry.text else { continue }
                    if k <= entry.words + 2 { options.append(Candidate(heard: heard, term: entry.text, distance: 0, similarity: 1, same: true)) }
                    written = e
                    if !relaxed {
                        if !options.isEmpty { found.append(SpanMatch(start: i, end: i + k, range: range, heard: heard, suffix: suffix, candidates: options)) }
                        continue
                    }
                }
                // Sound: never a span of common words only, except a capitalized word inside a
                // sentence (relaxed: any word, anywhere) that is not very common. A word written as a term
                // looks for the other terms only.
                let inside = relaxed || (text[..<span[0].range.lowerBound].last(where: { !$0.isWhitespace && !"\"'“‘(".contains($0) })
                    .map { !".!?:\n".contains($0) } ?? false)
                let name = k == 1 && inside && (relaxed || texts[0].first?.isUppercase == true) && !(isVeryCommon.map { $0(texts[0]) } ?? isCommon(texts[0]))
                if written == nil, texts.allSatisfy(isCommon) && !name {
                    continue
                }
                let key = TermFix.skeleton(letters)
                if let first = key.first, let bucket = index.byFirst[first] {
                    let digits = letters.filter(\.isNumber)
                    var sound: [Candidate] = []
                    for e in bucket where e != written {
                        let entry = index.entries[e]
                        guard k <= entry.words + 1, entry.digits == digits else { continue }
                        // A doubled letter never turns an ordinary word into a Dictionary name,
                        // even when the relaxed name filter admits less frequent common words.
                        if texts.allSatisfy(isCommon), single(letters) == single(entry.letters) { continue }
                        // A plural or possessive of the term is the term ("PRs", "Qwen's").
                        if letters.count == entry.letters.count + 1, letters.last == "s", letters.dropLast().elementsEqual(entry.letters) { continue }
                        let ratio = Double(letters.count) / Double(entry.letters.count)
                        guard ratio >= 2.0 / 3.0 - 1e-9, ratio <= 1.5 else { continue }
                        let d = TermFix.distance(key, entry.key)
                        // Several words: the same sounds exactly ("fork smith"), as the term fix requires.
                        guard d <= (k == 1 && max(key.count, entry.key.count) >= 3 ? 1 : 0) else { continue }
                        if k > 1 && letters.count < 5 { continue }
                        let s = TermFix.similarity(letters, entry.letters)
                        // Short terms with digits differ in one sound-alike letter at most ("D3", "T3").
                        guard s >= 0.55 || (!digits.isEmpty && d == 0) else { continue }
                        sound.append(Candidate(heard: heard, term: entry.text, distance: d, similarity: s))
                    }
                    sound.sort { ($0.distance, -$0.similarity) < ($1.distance, -$1.similarity) }
                    options += relaxed ? sound : Array(sound.prefix(1))
                }
                if !options.isEmpty { found.append(SpanMatch(start: i, end: i + k, range: range, heard: heard, suffix: suffix, candidates: options)) }
            }
        }
        return found
    }

    /// Non-overlapping spans, closest first (a longer span first on ties), at most `limit`.
    /// `distinct`: one span per heard text and term (the shortlist line); off, every occurrence.
    static func select(_ found: [SpanMatch], limit: Int, distinct: Bool = true) -> [SpanMatch] {
        let sorted = found.sorted {
            ($0.candidates[0].distance, -$0.candidates[0].similarity, -($0.end - $0.start))
                < ($1.candidates[0].distance, -$1.candidates[0].similarity, -($1.end - $1.start))
        }
        var taken = Set<Int>()
        var out: [SpanMatch] = []
        for f in sorted where out.count < limit {
            let words = Set(f.start..<f.end)
            guard taken.isDisjoint(with: words),
                  !distinct || !out.contains(where: { $0.heard == f.heard && $0.candidates[0].term == f.candidates[0].term }) else { continue }
            taken.formUnion(words)
            out.append(f)
        }
        return out
    }

    /// The candidates for `text`, closest first. `isCommon`: a common English or Dutch word.
    static func candidates(_ text: String, index: Index, isCommon: (String) -> Bool, isVeryCommon: ((String) -> Bool)? = nil,
                           limit: Int = TermShortlist.limit) -> [Candidate] {
        select(spans(text, index: index, isCommon: isCommon, isVeryCommon: isVeryCommon), limit: limit).map { $0.candidates[0] }
    }

    /// The prompt line: `Terms: "Gwen" may be Qwen, "D3" may be T3`, or nothing without candidates.
    static func line(_ candidates: [Candidate]) -> String {
        guard !candidates.isEmpty else { return "" }
        return "Terms: " + candidates.map { "\"\($0.heard)\" may be \($0.term)" }.joined(separator: ", ") + "\n"
    }
}
