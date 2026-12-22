import Foundation

/// Port of the former Python worker's cleanup.py (Operator's filler cleanup) and the one upstream SpeakoFlow
/// function it wraps, `_remove_filler_words` (Resources/vendor/dictation_cleanup). Rules come
/// from Resources/cleanup_rules.json.
struct CleanupRules {
    var enabled = true
    var fillers: [String: [String]] = [:]
    var normalizeEllipses = true
    var repairFillerPunctuation = true

    init() {}

    init(json: [String: Any]) {
        enabled = json["enabled"] as? Bool ?? true
        fillers = json["fillers"] as? [String: [String]] ?? [:]
        let punctuation = json["punctuation"] as? [String: Any] ?? [:]
        normalizeEllipses = punctuation["normalize_ellipses"] as? Bool ?? true
        repairFillerPunctuation = punctuation["repair_filler_punctuation"] as? Bool ?? true
    }

    init(contentsOf url: URL) throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        self.init(json: json)
    }
}

enum Cleanup {
    // MARK: Upstream `_remove_filler_words`

    /// `re.compile(r"\b" + re.escape(word) + r"\b[,.]?", re.IGNORECASE).sub("", text)` for
    /// each filler in list order.
    static func removeFillers(_ text: Scalars, _ fillers: [String]) -> Scalars {
        var filtered = text
        for filler in fillers {
            filtered = removeFiller(filtered, filler.scalars)
        }
        return filtered
    }

    private static func boundary(_ s: Scalars, _ p: Int) -> Bool {
        let before = p > 0 && Py.isWord(s[p - 1])
        let after = p < s.count && Py.isWord(s[p])
        return before != after
    }

    private static func removeFiller(_ s: Scalars, _ word: Scalars) -> Scalars {
        // An empty filler would make the pattern match "," or "." after any word; no rule
        // list contains one.
        guard !word.isEmpty else { return s }
        var out = Scalars()
        var i = 0
        let n = s.count, m = word.count
        while i < n {
            if i + m <= n, boundary(s, i), caseInsensitiveEqual(s, i, word), boundary(s, i + m) {
                var end = i + m
                if end < n, s[end] == "," || s[end] == "." { end += 1 }
                i = end
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return out
    }

    /// `re.IGNORECASE` for a literal: simple lowercase mappings are equal, plus the
    /// equivalence classes of Python's sre_compile (only the Latin ones can occur in fillers).
    private static func caseInsensitiveEqual(_ s: Scalars, _ start: Int, _ word: Scalars) -> Bool {
        for (k, w) in word.enumerated() where !sameIgnoringCase(s[start + k], w) { return false }
        return true
    }

    private static func simpleLower(_ c: Unicode.Scalar) -> UInt32 {
        let mapped = c.properties.lowercaseMapping.unicodeScalars
        if mapped.count == 1 { return mapped.first!.value }
        // U+0130 is the only character with a multi-character full lowercase mapping;
        // its simple lowercase is "i".
        return c.value == 0x130 ? 0x69 : c.value
    }

    private static let equivalents: [[UInt32]] = [[0x69, 0x131], [0x73, 0x17F]]

    private static func sameIgnoringCase(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> Bool {
        let la = simpleLower(a), lb = simpleLower(b)
        if la == lb { return true }
        return equivalents.contains { $0.contains(la) && $0.contains(lb) }
    }

    // MARK: Operator's clean_transcript

    private static let before: Set<Unicode.Scalar> = ["@", "/", "'", "\u{2019}", "\"", "\u{201C}", "\u{2018}", ".", "-"]
    private static let after: Set<Unicode.Scalar> = ["@", "/", "'", "\u{2019}", "\"", "\u{201D}", "-"]

    /// Word runs of `(?<![\w@/'’"“‘.\-])\w+(?![\w@/'’"”’\-]|\.[\w])`. A shorter run is always
    /// followed by a word character (rejected by the lookahead) and a later start is always
    /// preceded by one (rejected by the lookbehind), so only maximal runs can match.
    static func protectedWords(_ s: Scalars) -> [Range<Int>] {
        var matches: [Range<Int>] = []
        var i = 0
        let n = s.count
        while i < n {
            guard Py.isWord(s[i]) else { i += 1; continue }
            var j = i
            while j < n, Py.isWord(s[j]) { j += 1 }
            let okBefore = i == 0 || !before.contains(s[i - 1])
            var okAfter = j == n || !after.contains(s[j])
            if okAfter, j < n, s[j] == ".", j + 1 < n, Py.isWord(s[j + 1]) { okAfter = false }
            if okBefore && okAfter { matches.append(i..<j) }
            i = j
        }
        return matches
    }

    private static func isBlank(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" }

    /// Index after a run of spaces and tabs starting at `i`.
    private static func skipBlanks(_ s: Scalars, _ i: Int) -> Int {
        var j = i
        while j < s.count, isBlank(s[j]) { j += 1 }
        return j
    }

    /// `re.sub(r"[chars][ \t]*$", replacement, s)`: `$` matches at the end or before a final "\n".
    private static func replaceTrailing(_ s: Scalars, _ chars: Set<Unicode.Scalar>, _ replacement: String) -> Scalars {
        let n = s.count
        for i in 0..<n where chars.contains(s[i]) {
            let r = skipBlanks(s, i + 1)
            if r == n || (r == n - 1 && s[n - 1] == "\n") {
                return Array(s[..<i]) + replacement.scalars + Array(s[r...])
            }
        }
        return s
    }

    static func cleanTranscript(_ text: String, language: String, rules: CleanupRules) -> String {
        guard rules.enabled else { return text }
        var s = text.scalars
        let fillers = rules.fillers[language] ?? []
        if !fillers.isEmpty {
            let matches = protectedWords(s).filter { removeFillers(Array(s[$0]), fillers).isEmpty }
            for match in matches.reversed() {
                var left = Array(s[..<match.lowerBound])
                var right = Array(s[match.upperBound...])
                if rules.repairFillerPunctuation {
                    // Remove the filler separator, not the surrounding sentence.
                    var a = skipBlanks(right, 0)
                    if a < right.count, right[a] == "," {
                        left = replaceTrailing(left, [","], " ")
                    }
                    a = skipBlanks(right, 0)
                    if a < right.count, [",", ";", ":"].contains(right[a]) {
                        right = " ".scalars + Array(right[skipBlanks(right, a + 1)...])
                    }
                    if Py.strip(left).isEmpty {
                        let b = skipBlanks(right, 0)
                        var c = b
                        while c < right.count, [".", "!", "?", "\u{2026}"].contains(right[c]) { c += 1 }
                        if c > b { right = Array(right[skipBlanks(right, c)...]) }
                    } else {
                        let b = skipBlanks(right, 0)
                        if b < right.count, [".", "!", "?"].contains(right[b]) {
                            left = replaceTrailing(left, [",", ";", ":"], "")
                        }
                    }
                }
                s = left + right
            }
            if !matches.isEmpty {
                s = Py.strip(collapseBlankRuns(s))
                s = removeSpaceBeforePunctuation(s)
                if !s.contains(where: Py.isWord) { return "" }
                // Only capitalize a sentence whose opening filler was removed.
                if matches[0].lowerBound == 0, !s.isEmpty {
                    s = Py.upper([s[0]]) + Array(s[1...])
                }
            }
        }
        if rules.normalizeEllipses {
            s = normalizeEllipses(s)
        }
        return String(Py.strip(s))
    }

    /// `re.sub(r"[ \t]+", " ", s)`.
    private static func collapseBlankRuns(_ s: Scalars) -> Scalars {
        var out = Scalars()
        var i = 0
        while i < s.count {
            if isBlank(s[i]) {
                out.append(" ")
                i = skipBlanks(s, i)
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return out
    }

    /// `re.sub(r" +([,.;:!?])", r"\1", s)`.
    private static func removeSpaceBeforePunctuation(_ s: Scalars) -> Scalars {
        let punctuation: Set<Unicode.Scalar> = [",", ".", ";", ":", "!", "?"]
        var out = Scalars()
        var i = 0
        while i < s.count {
            if s[i] == " " {
                var j = i
                while j < s.count, s[j] == " " { j += 1 }
                if j < s.count, punctuation.contains(s[j]) {
                    out.append(s[j])
                    i = j + 1
                } else {
                    out += s[i..<j]
                    i = j
                }
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return out
    }

    /// `re.sub(r"(?<=[\w!?])(?:\.{3,}|…)(?=\s|$)([ \t]*)([a-z]?)", lambda m: "." + m[1] +
    /// m[2].upper(), s)`: prose pauses only; paths, spread operators and decimals stay.
    static func normalizeEllipses(_ s: Scalars) -> Scalars {
        var out = Scalars()
        let n = s.count
        var i = 0
        func lookahead(_ p: Int) -> Bool { p == n || Py.isSpace(s[p]) }
        while i < n {
            let behind = i > 0 && (Py.isWord(s[i - 1]) || s[i - 1] == "!" || s[i - 1] == "?")
            var end = -1
            if behind {
                if s[i] == "." {
                    var j = i
                    while j < n, s[j] == "." { j += 1 }
                    if j - i >= 3, lookahead(j) { end = j }
                } else if s[i] == "\u{2026}", lookahead(i + 1) {
                    end = i + 1
                }
            }
            if end < 0 {
                out.append(s[i])
                i += 1
                continue
            }
            let blanks = skipBlanks(s, end)
            out.append(".")
            out += s[end..<blanks]
            var next = blanks
            if next < n, ("a"..."z").contains(s[next]) {
                out.append(Unicode.Scalar(s[next].value - 32)!)
                next += 1
            }
            i = next
        }
        return out
    }
}
