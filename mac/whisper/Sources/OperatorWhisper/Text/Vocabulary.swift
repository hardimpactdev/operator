import Foundation

/// Counts tokens like `len(tokenizer.encode(text))` in the Python worker.
protocol TokenCounter {
    func tokenCount(_ text: Scalars) -> Int
    /// True when, for every text `a` ending in `last` and every `b`,
    /// `tokenCount(a + ", " + b) == tokenCount(a) + tokenCount(", " + b)`: the tokenizer always cuts
    /// between `last` and a following comma. Lets the cleanup reference count a candidate term
    /// without encoding the whole selection again. False (the default) always counts it whole.
    func cutsBeforeComma(after last: Unicode.Scalar) -> Bool
}

extension TokenCounter {
    func cutsBeforeComma(after last: Unicode.Scalar) -> Bool { false }
}

struct VocabularyError: Error, CustomStringConvertible {
    let description: String
}

/// Screen-context evidence, the `screenContext` field of a result.
struct ContextInfo {
    var tokens: Int
    var promptTokens: Int
    var reason: String
    var text: String?
    var prompt: String?

    var json: [String: Any] {
        var out: [String: Any] = ["tokens": tokens, "promptTokens": promptTokens, "reason": reason]
        if let text { out["text"] = text }
        if let prompt { out["prompt"] = prompt }
        return out
    }
}

/// Port of the former Python worker's vocabulary.py: bounded vocabulary hints for Whisper's prompt, with
/// complete terms preserved. Reads the same vendored stop-word and common-word lists.
final class Vocabulary {
    /// Screen text is often in English or Dutch whatever the dictation language.
    static let screenLanguages = ["en", "nl"]
    private let stopwords: [String: [Scalars]]
    private let common: [String: [Scalars]]
    private var setCache: [String: (stop: Set<Scalars>, common: Set<Scalars>)] = [:]

    init(vendor: URL) throws {
        func load(_ path: String) throws -> [String: [Scalars]] {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: vendor.appendingPathComponent(path)))
            guard let table = json as? [String: [String]] else { throw VocabularyError(description: "Unreadable word list \(path)") }
            return table.mapValues { $0.map(\.scalars) }
        }
        stopwords = try load("stopwords_iso/stopwords-iso.json")
        common = try load("common_words/common-words.json")
    }

    private static let suffixes: [(String, [String])] = [
        ("ies", ["y"]), ("es", ["", "e"]), ("s", [""]), ("ing", ["", "e"]), ("ed", ["", "e"]), ("en", [""]),
    ]

    /// Word lists hold base forms more often than plurals or -ing/-ed forms.
    static func isCommon(_ key: Scalars, _ common: Set<Scalars>) -> Bool {
        if common.contains(key) { return true }
        for (suffix, replacements) in suffixes {
            let s = suffix.scalars
            if key.count > s.count + 2, Array(key.suffix(s.count)) == s {
                let stem = Array(key.dropLast(s.count))
                for r in replacements where common.contains(stem + r.scalars) { return true }
            }
        }
        return false
    }

    /// `normalize_words`: validated, whitespace-collapsed, 80 characters, case-insensitively
    /// unique, at most 50 (`limit`: the term fix takes all stored words).
    static func normalizeWords(_ words: Any?, limit: Int = 50) throws -> [Scalars] {
        guard let list = words as? [Any] else { throw VocabularyError(description: "Dictionary must be a list of words or phrases.") }
        var cleaned: [Scalars] = []
        var seen = Set<Scalars>()
        for item in list {
            guard let word = item as? String else { throw VocabularyError(description: "Dictionary entries must be text.") }
            let joined = Py.strip(Py.join(Py.split(word.scalars), " "))
            let cut = Array(joined.prefix(80))
            let key = Py.casefold(cut)
            if !cut.isEmpty && !seen.contains(key) {
                cleaned.append(cut)
                seen.insert(key)
            }
            if cleaned.count == limit { break }
        }
        return cleaned
    }

    static func whisperWords(_ words: Any?, _ tokenizer: TokenCounter, _ budget: Int) throws -> [Scalars] {
        var kept: [Scalars] = []
        for word in try normalizeWords(words) {
            if tokenizer.tokenCount(" ".scalars + Py.join(kept + [word], ", ")) > budget { break }
            kept.append(word)
        }
        return kept
    }

    /// Matches of `[^\W\d_][\w.+-]*`.
    static func terms(_ s: Scalars) -> [Scalars] {
        var out: [Scalars] = []
        var i = 0
        let n = s.count
        while i < n {
            let c = s[i]
            guard Py.isWord(c), !Py.isDecimal(c), c != "_" else { i += 1; continue }
            var j = i + 1
            while j < n, Py.isWord(s[j]) || s[j] == "." || s[j] == "+" || s[j] == "-" { j += 1 }
            out.append(Array(s[i..<j]))
            i = j
        }
        return out
    }

    func sets(_ language: String) -> (stop: Set<Scalars>, common: Set<Scalars>) {
        let base = String(language.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        if let hit = setCache[base] { return hit }
        let languages = Set(Vocabulary.screenLanguages + [base])
        let result = (Set(languages.flatMap { stopwords[$0] ?? [] }), Set(languages.flatMap { common[$0] ?? [] }))
        setCache[base] = result
        return result
    }

    /// Whether `word` is a stop word or one of the most common words of English, Dutch or
    /// `language` (with the plural/-ing/-ed stem check). For the Dictionary term fix.
    func isCommonWord(_ word: String, language: String) -> Bool {
        let key = Py.casefold(word.scalars)
        let (stop, common) = sets(language)
        return stop.contains(key) || Vocabulary.isCommon(key, common)
    }

    private var rankCache: [String: [Scalars: Int]] = [:]

    /// Whether `word` is a stop word or among the `top` (5,000) most common words of English, Dutch or
    /// `language` (the vendored lists are ordered by frequency). For the term fix's name rule.
    func isVeryCommonWord(_ word: String, language: String, top: Int = 5000) -> Bool {
        let key = Py.casefold(word.scalars)
        if sets(language).stop.contains(key) { return true }
        let base = String(language.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        for lang in Set(Vocabulary.screenLanguages + [base]) {
            if rankCache[lang] == nil {
                var ranks: [Scalars: Int] = [:]
                for (i, w) in (common[lang] ?? []).enumerated() where ranks[w] == nil { ranks[w] = i }
                rankCache[lang] = ranks
            }
            if let rank = rankCache[lang]?[key], rank < top { return true }
        }
        return false
    }

    /// `whisper_prompt_details`: dictionary gets priority; screen text uses at most 96 of the
    /// remaining tokens. Returns the prompt, the dictionary words used and the evidence.
    func promptDetails(context: Any?, words: Any?, tokenizer: TokenCounter, budget: Int, language: String = "en")
        throws -> (prompt: String, vocabulary: [String], info: ContextInfo)
    {
        let vocabulary = try Vocabulary.whisperWords(words, tokenizer, budget)
        let hints = Py.join(vocabulary, ", ")
        let screen = Array(Vocabulary.pythonStr(context).prefix(8000))
        let (stop, common) = sets(language)
        var seen = Set<Scalars>()
        for hint in vocabulary {
            for match in Vocabulary.terms(hint) { seen.insert(Py.casefold(Py.rstrip(match, ".-+"))) }
        }
        var candidates: [Scalars] = []
        // Screen text arrives nearest-first, so keep that order.
        for match in Vocabulary.terms(screen) {
            let term = Py.rstrip(match, ".-+")
            let key = Py.casefold(term)
            if term.count < 3 || term.count > 60 || seen.contains(key) || stop.contains(key) { continue }
            seen.insert(key)
            let technical = term.contains { "_+-.".unicodeScalars.contains($0) }
                || term.dropFirst().contains { Py.isDigit($0) || Py.isUpper($0) }
            if !technical && (term.count < 4 || Vocabulary.isCommon(key, common)) { continue }
            candidates.append(term)
        }
        var terms: [Scalars] = []
        for term in candidates {
            let trial = Py.join(terms + [term], ", ")
            let combined = Py.join([trial, hints].filter { !$0.isEmpty }, " ")
            if tokenizer.tokenCount(" ".scalars + trial) <= 96 && tokenizer.tokenCount(" ".scalars + combined) <= budget {
                terms.append(term)
            }
        }
        let contextText = Py.join(terms, ", ")
        let prompt = Py.join([contextText, hints].filter { !$0.isEmpty }, " ")
        let reason = !contextText.isEmpty ? "included" : !candidates.isEmpty ? "budget_full"
            : !Py.strip(screen).isEmpty ? "filtered" : "unavailable"
        let info = ContextInfo(
            tokens: contextText.isEmpty ? 0 : tokenizer.tokenCount(" ".scalars + contextText),
            promptTokens: prompt.isEmpty ? 0 : tokenizer.tokenCount(" ".scalars + prompt),
            reason: reason, text: String(contextText), prompt: String(prompt))
        return (String(prompt), vocabulary.map { String($0) }, info)
    }

    /// Qwen gets its own screen budget. Reserve half for phrases so a distant wall of
    /// technical identifiers cannot crowd out ordinary words beside the caret.
    static let cleanupScreenTokens = 320

    /// One selection for recording-time prefill, live cleanup, Stop and Settings. Use the
    /// request's configured language throughout (including "auto"), not a later detection.
    /// Whisper's promptDetails and its 96/223-token limits stay independent.
    func cleanupDetails(context: Any?, dictionary: [String], tokenizer: TokenCounter,
                        language: String, budget: Int = Vocabulary.cleanupScreenTokens)
        -> (terms: [String], info: ContextInfo)
    {
        let hints = CleanupPrompt.referenceTerms(dictionary, limit: CleanupPrompt.maxDictionaryTerms)
        let screen = Array(Vocabulary.pythonStr(context).prefix(8000))
        let (stop, common) = sets(language)
        // Only dedupe against Dictionary terms actually in the Reference. A Dictionary
        // entry beyond its cap may still earn a screen slot when it is beside the caret.
        var seen = Set(hints.map { Py.casefold($0.scalars) })
        for hint in hints {
            for word in Vocabulary.terms(hint.scalars) { seen.insert(Py.casefold(Py.rstrip(word, ".-+"))) }
        }
        var selected: [String] = []
        var candidates = false
        func count(_ terms: [String]) -> Int {
            terms.isEmpty ? 0 : tokenizer.tokenCount((" " + terms.joined(separator: ", ")).scalars)
        }
        // `count(selected)`, and whether the tokenizer cuts after the selection's last character
        // (then a candidate's count is the selection's plus its own ", term", and it adds at least
        // two tokens: the comma and one for the term). Both change only when a term is selected.
        var selectedTokens = 0
        var additive = false
        // A term that did not fit, with its count, while the selection stays the same (screen text
        // repeats words; their count cannot change until another term is selected).
        var tried: [String: Int] = [:]
        func countWith(_ term: String) -> Int {
            if let known = tried[term] { return known }
            let tokens = additive ? selectedTokens + tokenizer.tokenCount((", " + term).scalars) : count(selected + [term])
            tried[term] = tokens
            return tokens
        }
        let hintLower = Set(hints.map { $0.lowercased() })
        let hintChars = hints.filter { !$0.contains(" ") }.map { Array($0.lowercased()) }
        func collidesWithDictionary(_ term: String) -> Bool {
            guard !hintChars.isEmpty else { return false }
            let words = term.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
            if words.count == 1 {
                let w = words[0]
                guard !hintLower.contains(w) else { return false }
                let chars = Array(w)
                return hintChars.contains { TermFix.similarity(chars, $0) >= 0.72 }
            }
            for w in words {
                guard !hintLower.contains(w), !Vocabulary.isCommon(w.scalars, common) else { continue }
                let chars = Array(w)
                if hintChars.contains(where: { TermFix.similarity(chars, $0) >= 0.72 }) { return true }
            }
            return false
        }
        func add(_ term: String, limit: Int) {
            let key = Py.casefold(term.scalars)
            guard !seen.contains(key), !term.isEmpty, term.count <= 80, !collidesWithDictionary(term) else { return }
            candidates = true
            // Nothing fits any more: every candidate costs at least two more tokens.
            if additive && selectedTokens + 2 > max(0, limit) { return }
            let tokens = countWith(term)
            guard tokens <= max(0, limit) else { return }
            seen.insert(key)
            selected.append(term)
            selectedTokens = tokens
            additive = tokenizer.cutsBeforeComma(after: term.unicodeScalars.last!)
            tried.removeAll(keepingCapacity: true)
        }
        // Today's distinctive words first, in OCR's nearest-first order.
        for match in Vocabulary.terms(screen) {
            let term = Py.rstrip(match, ".-+")
            let key = Py.casefold(term)
            guard term.count >= 3, term.count <= 60, !stop.contains(key) else { continue }
            let technical = term.contains { "_+-.".unicodeScalars.contains($0) }
                || term.dropFirst().contains { Py.isDigit($0) || Py.isUpper($0) }
            if technical || (term.count >= 4 && !Vocabulary.isCommon(key, common)) {
                add(String(term), limit: budget / 2)
            }
        }
        // Phrase runs never cross a line, punctuation, stop word, short word or number.
        // Internal technical punctuation is kept ("doctor-read", "node.js", "C++").
        for line in String(screen).components(separatedBy: .newlines) {
            let ns = line as NSString
            var end = 0
            var run: [String] = []
            func flush() {
                if !run.isEmpty { add(run.joined(separator: " "), limit: budget); run.removeAll() }
            }
            for match in Self.cleanupWordPattern.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let gap = ns.substring(with: NSRange(location: end, length: match.range.location - end))
                if !gap.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
                let word = ns.substring(with: match.range)
                let key = Py.casefold(word.scalars)
                if word.count < 3 || word.count > 60 || stop.contains(key)
                    || word.unicodeScalars.allSatisfy({ Py.isDigit($0) }) {
                    flush()
                } else {
                    run.append(word)
                    if run.count == 3 { flush() }
                }
                end = NSMaxRange(match.range)
            }
            flush()
        }
        let terms = hints + selected
        let reference = CleanupPrompt.reference(terms)
        let reason = !selected.isEmpty ? "included" : candidates ? "budget_full"
            : !Py.strip(screen).isEmpty ? "filtered" : "unavailable"
        return (terms, ContextInfo(tokens: count(selected),
                                   promptTokens: tokenizer.tokenCount(reference.scalars),
                                   reason: reason, text: selected.joined(separator: ", "), prompt: reference))
    }

    private static let cleanupWordPattern = try! NSRegularExpression(
        pattern: #"[\p{L}_][\p{L}\p{M}\p{N}_]*(?:[.+-][\p{L}\p{M}\p{N}_]+)*\+{0,2}|\p{N}+"#)

    /// `str(value or "")` for JSON values.
    static func pythonStr(_ value: Any?) -> Scalars {
        switch value {
        case nil, is NSNull: return []
        case let s as String: return s.scalars
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "True".scalars : [] }
            if n.doubleValue == 0 { return [] }
            return (n.doubleValue == n.doubleValue.rounded() && abs(n.doubleValue) < 1e16
                ? String(n.int64Value) : String(n.doubleValue)).scalars
        default:
            return String(describing: value!).scalars
        }
    }
}
