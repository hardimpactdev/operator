import Foundation
import NaturalLanguage

enum Language: String, CaseIterable {
    case nl, en

    /// The space bar's label, as on Apple's keyboards.
    var spaceLabel: String { self == .nl ? "spatie" : "space" }
    var other: Language { self == .nl ? .en : .nl }
    var nlLanguage: NLLanguage { self == .nl ? .dutch : .english }
}

/// Word suggestions from Dictus's engine (Engine/), one dictionary per language, and the typing
/// language: it follows what you type (NaturalLanguage, only when sure), the suggestions you choose
/// and your dictations (the Operator server reports their language).
@MainActor
final class Suggestions {
    struct Strip: Equatable {
        /// The word being typed, shown first in quotes; nil after a space.
        var typed: String?
        var words: [String]
        /// Emojis for the typed word (messaging apps only), shown after one suggested word.
        var emojis: [String] = []
    }

    private(set) var language: Language
    /// One engine per language for the whole process: iOS reuses the keyboard's process when the
    /// keyboard shows again, and every new keyboard instance must not load its own copy.
    private static var engines: [Language: OperatorWordEngine] = [:]
    private let recognizer = NLLanguageRecognizer()

    init(language: Language) {
        self.language = language
        recognizer.languageConstraints = Language.allCases.map(\.nlLanguage)
    }

    private func engine(_ language: Language) -> OperatorWordEngine? {
        if let engine = Self.engines[language] { return engine }
        Breadcrumbs.note("loading \(language.rawValue) dictionary")
        guard let words = Bundle.main.path(forResource: "\(language.rawValue)_spellcheck", ofType: "bin"),
              let ngrams = Bundle.main.path(forResource: "\(language.rawValue)_ngrams", ofType: "bin"),
              let engine = OperatorWordEngine(wordsPath: words, ngramsPath: ngrams) else { return nil }
        Self.engines[language] = engine
        Breadcrumbs.note("loaded \(language.rawValue) dictionary")
        return engine
    }

    // MARK: Suggestions

    /// Three suggestions for the text before the cursor: the word as typed, the best guess and one
    /// more while typing; next words after a space. The current language first, the other after.
    /// `starters`: an empty field gets sentence starters, as Apple's keyboard shows in normal text
    /// fields (fields without suggestions have no bar at all).
    func strip(before: String, emojis: Bool = false, starters: Bool = false) -> Strip {
        let partial = Self.partialWord(before)
        guard !partial.isEmpty else {
            // Next words within the current sentence; at its start the n-grams' sentence-start
            // context "<s>" (prediction-test/ngrams: built from OpenSubtitles with sentence starts).
            let words = Self.words(Self.currentSentence(before))
            guard let last = words.last else {
                if before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return Strip(typed: nil, words: starters ? (language == .nl ? ["Ik", "Ja", "Hoi"] : ["I", "The", "I'm"]) : [])
                }
                let next = engine(language)?.next(after: Self.sentenceStart, before: nil, max: 3) ?? []
                return Strip(typed: nil, words: next.map { $0.prefix(1).uppercased() + $0.dropFirst() })
            }
            let previous = words.count >= 2 ? words[words.count - 2] : Self.sentenceStart
            var next = engine(language)?.next(after: last, before: previous, max: 3) ?? []
            if next.isEmpty { next = engine(language.other)?.next(after: last, before: previous, max: 3) ?? [] }
            return Strip(typed: nil, words: Array(next.prefix(3)))
        }
        let lower = partial.lowercased()
        let capital = partial.first?.isUppercase == true
        var picks: [String] = []
        func add(_ words: [String]) {
            for word in words where picks.count < 2 && word != lower && !picks.contains(word) { picks.append(word) }
        }
        // Completions in the current language first ("goe" → goed, goede, as Apple's keyboard), then
        // corrections for an unknown word when there is room, then the other language.
        add(engine(language)?.completions(forPrefix: lower, max: 3) ?? [])
        if picks.count < 2, lower.count >= 3, (engine(language)?.frequency(of: lower) ?? 0) == 0 { add(engine(language)?.corrections(for: lower, max: 2) ?? []) }
        if picks.isEmpty { add(engine(language.other)?.completions(forPrefix: lower, max: 2) ?? []) }
        let found = emojis ? EmojiSuggestions.emojis(for: lower, language: language) : []
        return Strip(typed: partial, words: picks.map { capital ? $0.prefix(1).uppercased() + $0.dropFirst() : $0 }, emojis: found)
    }

    // MARK: Language

    /// After typing: switch when the last five words are surely the other language (at least
    /// three words, 80% confidence). Returns true when the language changed.
    @discardableResult
    func noteTyping(before: String) -> Bool {
        let words = Self.words(before).suffix(5)
        guard words.count >= 3 else { return false }
        recognizer.reset()
        recognizer.processString(words.joined(separator: " "))
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        guard let best = Language.allCases.max(by: { (hypotheses[$0.nlLanguage] ?? 0) < (hypotheses[$1.nlLanguage] ?? 0) }),
              (hypotheses[best.nlLanguage] ?? 0) >= 0.8 else { return false }
        return set(best)
    }

    /// A chosen suggestion only one language uses often switches at once.
    @discardableResult
    func noteChosen(_ word: String) -> Bool {
        let lower = word.lowercased()
        let nl = engine(.nl)?.frequency(of: lower) ?? 0
        let en = engine(.en)?.frequency(of: lower) ?? 0
        // Above the floor every OpenTaal word gets (about 2,800), so rare Dutch spellings of English
        // words do not count.
        if nl > 3000 && en == 0 { return set(.nl) }
        if en > 0 && nl <= 3000 { return set(.en) }
        return false
    }

    /// A dictation's language, as the server reported it.
    @discardableResult
    func noteDictation(language code: String?) -> Bool {
        guard let code, let spoken = Language(rawValue: String(code.prefix(2))) else { return false }
        return set(spoken)
    }

    private func set(_ new: Language) -> Bool {
        guard new != language else { return false }
        language = new
        return true
    }

    // MARK: Text

    static func partialWord(_ before: String) -> String {
        String(before.reversed().prefix { $0.isLetter || $0 == "'" }.reversed())
    }

    /// The n-grams' token for the start of a sentence.
    static let sentenceStart = "<s>"

    /// The text after the last sentence end (. ! ? or a line break).
    static func currentSentence(_ text: String) -> String {
        guard let end = text.lastIndex(where: { ".!?\n".contains($0) }) else { return text }
        return String(text[text.index(after: end)...])
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0 == "'") }.map(String.init)
    }
}
