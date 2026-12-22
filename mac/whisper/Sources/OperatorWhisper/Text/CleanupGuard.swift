import Foundation

/// The guard for model cleanup: the cleaned text is used only when it differs from the
/// transcript by small, expected edits. Otherwise Operator keeps the transcript.
///
/// Free: punctuation, capitalization and spacing; removing filler words (the cleanup rules'
/// lists plus a few more), stutters ("the the") and a repeated phrase; joining or splitting
/// words with the same letters ("APR" -> "a PR", "to do" -> "to-do", "T three" -> "T3"); spelling
/// a word as a reference term (dictionary or screen context) that looks like it; replacing a word
/// Whisper was unsure about by one of its own alternatives ("cute" -> "queue", Text/Alternatives).
///
/// Counted as edits, at most 20% of the spoken words (at least 1): a substitution of a similar
/// word ("recording" -> "recordings"), a grammar swap between function words ("a" -> "an"),
/// one inserted function word, and deleting up to two words in one place.
///
/// Rejected outright: a change of person ("my" -> "your", "can you" -> "let's"), a dissimilar
/// word ("Got it" -> "Understood", "break" -> "breakfast"), inserted content words or phrases
/// (answers such as "I will ensure ..."), and deleting more than two words in one place.
/// Tuned on the maintainer's dictations.
enum CleanupGuard {
    struct Verdict: Equatable {
        let accepted: Bool
        /// "ok", "empty", "person", "rewrite", "insertion", "deletion" or "edits": a category, never
        /// dictated text (it is reported in /status counts and logs).
        let reason: String
        let edits: Int
        /// Whisper's alternatives the cleaned text uses (heard, chosen as offered).
        var applied: [Applied] = []
    }

    struct Applied: Equatable {
        let heard: String
        let chosen: String
    }

    static let maxEditRatio = 0.2

    /// Fillers beyond the cleanup rules' lists (which remove "um" and "uh" before the model runs).
    static let extraFillers: [String: Set<String>] = [
        "en": ["er", "ah", "hmm", "mm", "mhm"],
        "nl": ["ehh", "hmm", "mm"],
    ]
    /// Filler phrases removable as a whole.
    static let fillerPhrases: [String: [[String]]] = ["en": [["you", "know"], ["i", "mean"]], "nl": [["weet", "je"]]]
    /// Words of one grammatical person each: the counts per group must not change.
    static let person: [String: [Set<String>]] = [
        "en": [["i", "me", "my", "mine", "myself", "i'm", "i've", "i'll", "i'd"],
               ["you", "your", "yours", "yourself", "you're", "you've", "you'll", "you'd"],
               ["we", "us", "our", "ours", "ourselves", "we're", "we've", "we'll", "we'd", "let's"]],
        "nl": [["ik", "mij", "me", "mijn", "mezelf"],
               ["jij", "je", "jou", "jouw", "u", "uw", "jezelf", "jullie"],
               ["wij", "we", "ons", "onze"]],
    ]
    static let functionWords: Set<String> = [
        "a", "an", "the", "to", "of", "and", "is", "are", "was", "were", "has", "have", "it", "in", "on", "for",
        "that", "this", "these", "those", "be",
        // A spoken question often drops its helper verb ("the rewrite happens there?" ->
        // "does the rewrite happen there?").
        "do", "does", "did",
        "de", "het", "een", "en", "te", "van", "dat", "die", "er",
    ]
    /// Spellings that count as the same word.
    static let aliases: [String: String] = ["ok": "okay"]

    // MARK: Words

    private static func isWordScalar(_ c: Unicode.Scalar) -> Bool {
        c.properties.isAlphabetic || c.properties.numericType != nil || c.properties.generalCategory == .nonspacingMark
            || c == "_" || c == "'" || c == "\u{2019}"
    }

    /// Words: runs of letters, digits and apostrophes, joined across an inner "." or "-"
    /// ("devbox.local", "to-do").
    static func words(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        var out: [String] = []
        var i = 0
        while i < s.count {
            guard isWordScalar(s[i]) else { i += 1; continue }
            var j = i
            while j < s.count {
                if isWordScalar(s[j]) { j += 1; continue }
                if (s[j] == "." || s[j] == "-"), j + 1 < s.count, isWordScalar(s[j + 1]) { j += 1; continue }
                break
            }
            // Apostrophes at the edges are quotes ('x'), not part of the word.
            var a = i, b = j
            while a < b, s[a] == "'" || s[a] == "\u{2019}" { a += 1 }
            while b > a, s[b - 1] == "'" || s[b - 1] == "\u{2019}" { b -= 1 }
            if a < b { out.append(String(String.UnicodeScalarView(s[a..<b]))) }
            i = j
        }
        return out
    }

    static func key(_ word: String) -> String {
        let k = word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return aliases[k] ?? k
    }

    /// Spoken numbers that a digit may replace ("T three" -> "T3"). Not Dutch "een" (also "a").
    static let numbers: [String: String] = {
        var map: [String: String] = [:]
        let en = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
                  "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty"]
        let nl = ["nul", "", "twee", "drie", "vier", "vijf", "zes", "zeven", "acht", "negen", "tien", "elf", "twaalf"]
        for (n, word) in en.enumerated() { map[word] = String(n) }
        for (n, word) in nl.enumerated() where !word.isEmpty { map[word] = String(n) }
        for (tens, word) in [(30, "thirty"), (40, "forty"), (50, "fifty"), (60, "sixty"), (70, "seventy"), (80, "eighty"), (90, "ninety")] {
            map[word] = String(tens)
        }
        return map
    }()

    /// Letters and digits only, lowercased, spoken numbers as digits: "a PR" and "APR" are both
    /// "apr", "T three" and "T3" both "t3".
    static func letters(_ words: [String]) -> [Unicode.Scalar] {
        words.flatMap { word -> [Unicode.Scalar] in
            let k = key(word)
            return (numbers[k] ?? k).unicodeScalars.filter { $0.properties.isAlphabetic || $0.properties.numericType != nil }
        }
    }

    static func distance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a == b { return 0 }
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        var current = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }

    static func similarity(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Double {
        if a.isEmpty && b.isEmpty { return 1 }
        return 1 - Double(distance(a, b)) / Double(max(a.count, b.count))
    }

    /// Word-level alignment: the differing blocks as (original range, cleaned range).
    static func blocks(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)] {
        let n = a.count, m = b.count
        var d = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                }
            }
        }
        // Backtrack, preferring matches, then substitutions.
        var ops: [(Int?, Int?)] = []  // (original index, cleaned index); both set and equal words = match
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0, j > 0, a[i - 1] == b[j - 1], d[i][j] == d[i - 1][j - 1] {
                ops.append((i - 1, j - 1)); i -= 1; j -= 1
            } else if i > 0, j > 0, d[i][j] == d[i - 1][j - 1] + 1 {
                ops.append((i - 1, j - 1)); i -= 1; j -= 1
            } else if i > 0, d[i][j] == d[i - 1][j] + 1 {
                ops.append((i - 1, nil)); i -= 1
            } else {
                ops.append((nil, j - 1)); j -= 1
            }
        }
        ops.reverse()
        var result: [(Range<Int>, Range<Int>)] = []
        var ai = 0, bj = 0
        var open: (Int, Int, Int, Int)?
        for (x, y) in ops {
            if let x, let y, a[x] == b[y] {
                if let o = open { result.append((o.0..<o.1, o.2..<o.3)); open = nil }
                ai = x + 1; bj = y + 1
                continue
            }
            if open == nil { open = (ai, ai, bj, bj) }
            if let x { open!.1 = x + 1; ai = x + 1 }
            if let y { open!.3 = y + 1; bj = y + 1 }
        }
        if let o = open { result.append((o.0..<o.1, o.2..<o.3)) }
        return result
    }

    // MARK: Check

    /// `fillers`: the cleanup rules' filler words for the language. `alternatives`: Whisper's, offered
    /// to the model; choosing one is free, like a reference term.
    static func check(original: String, cleaned: String, language: String, terms: [String], fillers: [String],
                      alternatives: [Alternative] = []) -> Verdict {
        let lang = language == "nl" ? "nl" : "en"
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains(where: { $0.isLetter || $0.isNumber }) else {
            return Verdict(accepted: false, reason: "empty", edits: 0)
        }
        let o = words(original).map(key), c = words(cleaned).map(key)
        let hard = Set(fillers.map { $0.lowercased() }).union(extraFillers[lang] ?? [])
        let phrases = fillerPhrases[lang] ?? []
        // Terms as a whole ("devbox dot local" -> "devbox.local") and the words of multi-word terms
        // ("cloud code" -> "Claude Code" aligns as "cloud" -> "claude").
        var termLetters: Set<[Unicode.Scalar]> = []
        for term in terms {
            let parts = words(term)
            let l = letters(parts)
            if !l.isEmpty { termLetters.insert(l) }
            if parts.count > 1 { for part in parts { termLetters.insert(letters([part])) } }
        }
        // Whisper's alternatives by letters: heard -> (option letters, option).
        let offered: [(heard: [Unicode.Scalar], options: [([Unicode.Scalar], String)], text: String)] = alternatives.map {
            (letters(words($0.heard)), $0.options.map { (letters(words($0)), $0) }, $0.heard)
        }
        var applied: [Applied] = []
        let content = o.filter { !hard.contains($0) }.count
        var edits = 0
        for (ro, rc) in blocks(o, c) {
            let added = Array(c[rc])
            // Free deletions: fillers, filler phrases, stutters.
            var kept: [String] = []
            var k = ro.lowerBound
            while k < ro.upperBound {
                if let phrase = phrases.first(where: { k + $0.count <= ro.upperBound && Array(o[k..<k + $0.count]) == $0 }) {
                    k += phrase.count
                    continue
                }
                // Multi-word stutters ("I would, I would", "I would favor using I would favor using").
                if let n = (2...4).first(where: { k + $0 <= ro.upperBound && k + 2 * $0 <= o.count
                    && Array(o[k..<(k + $0)]) == Array(o[(k + $0)..<(k + 2 * $0)]) }) {
                    k += n
                    continue
                }
                let w = o[k]
                if hard.contains(w) || (k + 1 < o.count && o[k + 1] == w) || (k > 0 && o[k - 1] == w) {
                    k += 1
                    continue
                }
                kept.append(w)
                k += 1
            }
            // A repeated phrase (a self-correction): the deleted words are the ones that follow.
            if added.isEmpty, !kept.isEmpty, ro.upperBound + kept.count <= o.count,
               Array(o[ro.upperBound..<ro.upperBound + kept.count]) == kept { kept = [] }
            // A short false start ("that we that would" -> "that would"): the first deleted word
            // repeats immediately after the deleted span, so deleting up to 2 words is a stutter fix,
            // not a change of grammatical person.
            let falseStart = added.isEmpty && !kept.isEmpty && kept.count <= 2
                && ro.upperBound < o.count && o[ro.upperBound] == kept[0]
            if kept.isEmpty && added.isEmpty { continue }
            let lo = letters(kept), lc = letters(added)
            if lo == lc { continue }
            if termLetters.contains(lc) {
                let s = similarity(lo, lc)
                if s >= 0.5 || (lo.first == lc.first && s >= 0.3) { continue }
            }
            if !falseStart {
                for group in person[lang] ?? [] where kept.filter(group.contains).count != added.filter(group.contains).count {
                    return Verdict(accepted: false, reason: "person", edits: edits)
                }
            }
            // One of Whisper's alternatives for these words (a change of person is still rejected).
            if let alt = offered.first(where: { $0.heard == lo }), let option = alt.options.first(where: { $0.0 == lc }) {
                applied.append(Applied(heard: alt.text, chosen: option.1))
                continue
            }
            if kept.isEmpty {
                guard added.count == 1, functionWords.contains(added[0]) else {
                    return Verdict(accepted: false, reason: "insertion", edits: edits)
                }
                edits += 1
                continue
            }
            if added.isEmpty {
                guard kept.count <= 2 else { return Verdict(accepted: false, reason: "deletion", edits: edits) }
                edits += kept.count
                continue
            }
            if kept.count == added.count {
                for (a, b) in zip(kept, added) where a != b {
                    let la = Array(a.unicodeScalars), lb = Array(b.unicodeScalars)
                    let similar = similarity(la, lb) >= 0.7 && abs(la.count - lb.count) <= 2
                    guard similar || (functionWords.contains(a) && functionWords.contains(b)) else {
                        return Verdict(accepted: false, reason: "rewrite", edits: edits)
                    }
                    edits += 1
                }
                continue
            }
            guard similarity(lo, lc) >= 0.7 && abs(lo.count - lc.count) <= 2 else {
                return Verdict(accepted: false, reason: "rewrite", edits: edits)
            }
            edits += max(kept.count, added.count)
        }
        let allowed = max(1, Int((maxEditRatio * Double(content)).rounded()))
        if edits > allowed { return Verdict(accepted: false, reason: "edits", edits: edits) }
        return Verdict(accepted: true, reason: "ok", edits: edits, applied: applied)
    }
}
