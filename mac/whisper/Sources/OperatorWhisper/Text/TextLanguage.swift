import Foundation
import NaturalLanguage

/// Resolves `"auto"` to an ISO 639-1 language code from transcribed text using macOS's
/// `NLLanguageRecognizer`, constrained to Cohere Transcribe 2's supported languages.
///
/// With Cohere Transcribe 2 handling auto-detection natively (`<|unklang|>`), the speech route's
/// language stays `"auto"`. Post-processing, mechanical filler removal, `CleanupGuard`, and
/// `ProfanityFilter` all key off a concrete language code (`"en"`, `"nl"`, `"fr"`, …); resolving
/// the decoded text keeps English/Dutch Dictionary proposals active while still avoiding English
/// or Dutch phonetic replacements on other languages (French, German, Spanish, …).
enum TextLanguage {
    /// Cohere Transcribe 2's 14 supported languages.
    private static let supported: [NLLanguage] = [
        .english, .french, .german, .italian, .spanish, .portuguese, .greek,
        .dutch, .polish, .arabic, .vietnamese, .simplifiedChinese, .japanese, .korean,
    ]

    private static func isoCode(_ language: NLLanguage) -> String {
        let raw = language.rawValue.lowercased()
        return raw.split(separator: "-").first.map(String.init) ?? raw
    }

    /// Resolves `requested` when it is `"auto"` using `text`, falling back to `fallback` (such as
    /// an earlier sentence's detected language in the same dictation) on short or ambiguous inputs.
    static func resolve(_ requested: String, text: String, fallback: String? = nil, minConfidence: Double = 0.6) -> String {
        guard requested == "auto" else { return requested }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains(where: \.isLetter) else {
            return (fallback != nil && fallback != "auto") ? fallback! : "auto"
        }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = supported
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        if let best = hypotheses.max(by: { $0.value < $1.value }), best.value >= minConfidence {
            return isoCode(best.key)
        }
        if let fallback, fallback != "auto" { return fallback }
        // Short English/Dutch fragments with proper nouns (e.g. "Milu en Hauzer"): accept a clear
        // top English/Dutch hypothesis even below `minConfidence`.
        if let best = hypotheses.max(by: { $0.value < $1.value }),
           best.value >= 0.45,
           CleanupPrompt.languages.contains(isoCode(best.key)) {
            return isoCode(best.key)
        }
        return "auto"
    }
}

/// The language each dictation's text has settled on, for "auto": a short part ("Milu") inherits
/// it. Every resolution of a part with a clear language updates it, so the order of resolutions
/// decides what later parts inherit.
struct DictationLanguages {
    private var detected: [String: String] = [:]

    subscript(id: String) -> String? {
        get { detected[id] }
        set { detected[id] = newValue }
    }

    mutating func resolve(_ requested: String, text: String, id: String) -> String {
        guard requested == "auto" else { return requested }
        let resolved = TextLanguage.resolve(requested, text: text, fallback: detected[id])
        if resolved != "auto", !id.isEmpty { detected[id] = resolved }
        return resolved
    }
}
