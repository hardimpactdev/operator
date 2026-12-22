import AppKit
import Foundation
import NaturalLanguage

/// Small, ephemeral text window immediately before and after the focused caret/selection.
/// Never leaves `operator-native` and is never persisted to transcript history or archives.
struct CursorContext: Equatable, Sendable {
    var before: String
    var after: String

    init(before: String, after: String) {
        self.before = before
        self.after = after
    }

    var isEmpty: Bool { before.isEmpty && after.isEmpty }
}

/// Live paste-time mid-sentence detection, proper-noun-aware capitalization adjustment, trailing
/// period stripping, and exact boundary spacing based on where the caret sits in the focused field.
enum CursorInsertion {
    private static let abbreviations: Set<String> = [
        "e.g.", "i.e.", "etc.", "vs.", "dr.", "mr.", "mrs.", "ms.", "prof.",
        "sr.", "jr.", "st.", "no.", "fig.", "approx.", "inc.", "ltd.", "co.",
    ]

    private static let firstPersonEnglish: Set<String> = [
        "I", "I'm", "I've", "I'll", "I'd", "I’m", "I’ve", "I’ll", "I’d",
    ]

    /// Portion of `before` on the current line (after the last newline).
    static func lineBefore(_ before: String) -> Substring {
        if let nl = before.lastIndex(where: { $0 == "\n" || $0 == "\r" }) {
            return before[before.index(after: nl)...]
        }
        return before[...]
    }

    /// Portion of `after` on the current line (before the first newline).
    static func lineAfter(_ after: String) -> Substring {
        if let nl = after.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            return after[..<nl]
        }
        return after[...]
    }

    /// Trims horizontal spaces and tabs from both ends (never newlines).
    private static func trimHorizontal(_ s: Substring) -> Substring {
        var a = s.startIndex, b = s.endIndex
        while a < b, s[a] == " " || s[a] == "\t" { a = s.index(after: a) }
        while b > a {
            let prev = s.index(before: b)
            if s[prev] == " " || s[prev] == "\t" { b = prev } else { break }
        }
        return s[a..<b]
    }

    /// True when `trimmed` is only a list or blockquote prefix (`-`, `*`, `•`, `+`, `>`, `1.`, `2)`).
    private static func isListMarker(_ trimmed: Substring) -> Bool {
        if trimmed.count == 1, let c = trimmed.first, "-*•+>".contains(c) { return true }
        if trimmed.count >= 2, let last = trimmed.last, last == "." || last == ")" {
            let digits = trimmed.dropLast()
            if !digits.isEmpty && digits.allSatisfy(\.isNumber) { return true }
        }
        return false
    }

    /// True when text before the caret on the current line is an unfinished sentence,
    /// so an inserted clause should start lowercase unless its first word is a proper noun or `I`.
    static func continuesSentence(before: String) -> Bool {
        let trimmed = trimHorizontal(lineBefore(before))
        guard !trimmed.isEmpty, !isListMarker(trimmed) else { return false }
        guard let last = trimmed.last else { return false }
        if ".!?…".contains(last) { return false }
        return true
    }

    /// True when text after the caret continues the same sentence on the current line, so a
    /// pasted transcript should omit its trailing period.
    static func dropsTrailingPeriod(before: String, after: String) -> Bool {
        let trimmedAfter = trimHorizontal(lineAfter(after))
        guard let first = trimmedAfter.first else { return false }
        // Closing or continuing punctuation right after the caret: never create ".." or ".,".
        if ".,;:!?)]}”’»".contains(first) { return true }
        // Already mid-sentence and more text follows on this line.
        if continuesSentence(before: before) { return true }
        // Caret at start of line/sentence before a lowercase continuation (e.g. replacing the first word).
        if first.isLowercase { return true }
        return false
    }

    /// True when either side of the caret puts this insertion inside a sentence.
    static func isMidSentence(_ context: CursorContext) -> Bool {
        continuesSentence(before: context.before) || dropsTrailingPeriod(before: context.before, after: context.after)
    }

    /// Formats `text` for pasting into `context`: mid-sentence lowercasing (preserving proper nouns,
    /// Dictionary terms, acronyms, and `I`), trailing-period omission when followed by the rest of
    /// the sentence, and exact leading/trailing boundary spaces.
    static func apply(_ text: String, context: CursorContext, language: String? = nil,
                      protectedWords: Set<String> = [],
                      properNounResolver: ((String, CursorContext, String, String?) -> Bool)? = nil) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        let cont = continuesSentence(before: context.before)
        let dropPeriod = dropsTrailingPeriod(before: context.before, after: context.after)

        if cont {
            out = lowercaseStartIfSafe(out, context: context, language: language,
                                       protectedWords: protectedWords, properNounResolver: properNounResolver)
        }
        if dropPeriod {
            out = stripTrailingPeriodIfSafe(out)
        }
        out = applyBoundarySpaces(out, before: context.before, after: context.after)
        return out
    }

    /// Lowercases the first letter of `text` when safe, preserving `I` contractions, Dictionary
    /// words, acronyms/mixed-case identifiers, and proper nouns detected via macOS dictionaries
    /// and `NLTagger`.
    static func lowercaseStartIfSafe(_ text: String, context: CursorContext = CursorContext(before: "", after: ""),
                                     language: String? = nil, protectedWords: Set<String> = [],
                                     properNounResolver: ((String, CursorContext, String, String?) -> Bool)? = nil) -> String {
        guard let first = text.first, first.isUppercase else { return text }
        let wordEnd = text.firstIndex(where: { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "’" || $0 == "-") }) ?? text.endIndex
        let firstWord = String(text[..<wordEnd])
        guard !firstWord.isEmpty else { return text }
        if firstPersonEnglish.contains(firstWord) { return text }
        if matchesProtectedWord(firstWord, protectedWords: protectedWords) { return text }
        let letters = firstWord.filter(\.isLetter)
        // Preserve acronyms ("API", "PR", "CLI") and mixed-case names ("GitHub", "iPhone", "OpenAI").
        if letters.count >= 2 && letters.dropFirst().contains(where: \.isUppercase) {
            return text
        }
        // Preserve single-letter words followed by a hyphen or digit ("A-frame", "T3").
        if firstWord.count >= 2, let second = firstWord.dropFirst().first, second.isNumber || second == "-" {
            return text
        }
        let checkProper = properNounResolver ?? isSystemProperNoun
        if checkProper(firstWord, context, text, language) {
            return text
        }
        return first.lowercased() + text.dropFirst()
    }

    private static func matchesProtectedWord(_ word: String, protectedWords: Set<String>) -> Bool {
        guard !protectedWords.isEmpty else { return false }
        let stemEnd = word.firstIndex(where: { $0 == "'" || $0 == "’" || $0 == "-" }) ?? word.endIndex
        let stem = String(word[..<stemEnd])
        return protectedWords.contains { protected in
            guard protected.first?.isUppercase == true else { return false }
            return protected.caseInsensitiveCompare(word) == .orderedSame
                || (!stem.isEmpty && protected.caseInsensitiveCompare(stem) == .orderedSame)
        }
    }

    /// Uses macOS's built-in spell checker and `NLTagger` (~1.5 ms on main thread, zero network/LLM)
    /// to preserve proper nouns (`Amsterdam`, `Monday`, `Utrecht`, `Google`, `Mark sent ...`) while
    /// accurately lowercasing ordinary English/Dutch words (`Test`, `Dit`, `Maandag`, `Mark it ...`).
    static func isSystemProperNoun(_ firstWord: String, context: CursorContext, text: String, language: String?) -> Bool {
        let beforeLine = String(lineBefore(context.before))
        let afterLine = String(lineAfter(context.after))
        let beforeSep = beforeLine.isEmpty || beforeLine.last?.isWhitespace == true ? "" : " "
        let afterSep = afterLine.isEmpty || afterLine.first?.isWhitespace == true ? "" : " "
        let prefix = beforeLine + beforeSep
        let spliced = prefix + text + afterSep + afterLine

        let detectedLang: NLLanguage?
        if let language, !language.isEmpty, language != "auto" {
            detectedLang = NLLanguage(rawValue: language)
        } else {
            let recognizer = NLLanguageRecognizer()
            recognizer.languageConstraints = [.english, .dutch, .german, .french, .spanish]
            recognizer.processString(spliced)
            detectedLang = recognizer.dominantLanguage
        }

        let checker = NSSpellChecker.shared
        let available = Set(checker.availableLanguages)
        let candidateLangs: [String]
        if let code = detectedLang?.rawValue, available.contains(code) {
            candidateLangs = [code]
        } else {
            let defaults = ["en", "nl"].filter { available.contains($0) }
            candidateLangs = defaults.isEmpty ? ["en"] : defaults
        }

        // 1. If the lowercased form is NOT a valid lowercase word in the sentence's language,
        // it requires capitalization (e.g. "Amsterdam", "Monday", "Utrecht", "Nederland", "Sarah",
        // or capitalized German nouns; Dutch "maandag" IS valid lowercase so it lowercases!).
        let lower = firstWord.lowercased()
        let validLowercase = candidateLangs.contains { lang in
            checker.checkSpelling(of: lower, startingAt: 0, language: lang, wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
        if !validLowercase {
            return true
        }

        // 2. Ambiguous words that also exist lowercase ("Google", "Apple", "Mark sent..." vs "Mark it..."):
        // run NLTagger's contextual NER on `text` alone (where sentence-initial capitalization is expected,
        // avoiding false OrganizationName hits from mid-sentence capitals in spliced text).
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        if let detectedLang {
            tagger.setLanguage(detectedLang, range: text.startIndex..<text.endIndex)
        }
        let (tag, _) = tagger.tag(at: text.startIndex, unit: .word, scheme: .nameType)
        if let tag, tag == .personalName || tag == .placeName || tag == .organizationName {
            return true
        }
        return false
    }

    /// Strips a single trailing `.` when it is a plain sentence-final period (never `...`, `?`, `!`,
    /// standalone `.`, or common abbreviations like `e.g.` / `etc.`).
    static func stripTrailingPeriodIfSafe(_ text: String) -> String {
        guard text.count > 1, text.hasSuffix(".") else { return text }
        if text.hasSuffix("..") { return text }
        let lastTokenStart = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        let lastToken = String(text[lastTokenStart...]).lowercased()
        if abbreviations.contains(lastToken) { return text }
        // Keep dotted initialisms like "U.S." or "a.m.".
        if lastToken.dropLast().contains(".") { return text }
        return String(text.dropLast())
    }

    /// Adds a leading and/or trailing space only when adjacent text needs separation.
    static func applyBoundarySpaces(_ text: String, before: String, after: String) -> String {
        guard !text.isEmpty else { return text }
        var out = text
        if needsLeadingSpace(before: before, text: out) {
            out = " " + out
        }
        if needsTrailingSpace(text: out, after: after) {
            out += " "
        }
        return out
    }

    private static func needsLeadingSpace(before: String, text: String) -> Bool {
        guard let prev = before.last, let first = text.first else { return false }
        if prev.isWhitespace || first.isWhitespace { return false }
        // Never insert space after opening brackets, quotes, or path/code prefixes.
        if "([{/\\“‘«@#".contains(prev) { return false }
        // Straight quote right after whitespace or start of string is an opening quote.
        if prev == "\"" || prev == "'" {
            let beforeQuote = before.dropLast().last
            if beforeQuote == nil || beforeQuote!.isWhitespace || "([{\n\r".contains(beforeQuote!) {
                return false
            }
        }
        // Never insert space before attaching punctuation.
        if ".,;:!?)]}”’»".contains(first) { return false }
        return true
    }

    private static func needsTrailingSpace(text: String, after: String) -> Bool {
        guard let last = text.last, let next = after.first else { return false }
        if last.isWhitespace || next.isWhitespace { return false }
        // Never insert space before closing brackets/quotes, punctuation, or path separators.
        if ".,;:!?)]}/\\”’»…".contains(next) { return false }
        // Straight quote followed by whitespace, punctuation, or end is a closing quote.
        if next == "\"" || next == "'" {
            let afterQuote = after.dropFirst().first
            if afterQuote == nil || afterQuote!.isWhitespace || ".,;:!?)]}\n\r".contains(afterQuote!) {
                return false
            }
        }
        // Never insert space after an opening delimiter.
        if "([{/\\“‘«".contains(last) { return false }
        return true
    }
}
