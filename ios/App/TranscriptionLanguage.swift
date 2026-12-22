import Foundation

/// Cohere Transcribe's 14 languages, matching the Operator server's COHERE_LANGUAGES.
enum TranscriptionLanguage {
    static let key = "dictation.language"
    static let automatic = "auto"

    struct Option: Identifiable {
        let id: String
        let name: String
    }

    static let supported: [Option] = [
        .init(id: "ar", name: "Arabic"),
        .init(id: "zh", name: "Chinese"),
        .init(id: "nl", name: "Dutch"),
        .init(id: "en", name: "English"),
        .init(id: "fr", name: "French"),
        .init(id: "de", name: "German"),
        .init(id: "el", name: "Greek"),
        .init(id: "it", name: "Italian"),
        .init(id: "ja", name: "Japanese"),
        .init(id: "ko", name: "Korean"),
        .init(id: "pl", name: "Polish"),
        .init(id: "pt", name: "Portuguese"),
        .init(id: "es", name: "Spanish"),
        .init(id: "vi", name: "Vietnamese"),
    ]

    /// Automatic omits the language from the request so the server detects it.
    static func code(_ selection: String?) -> String? {
        supported.first { $0.id == selection }?.id
    }

    static var current: String? { code(UserDefaults.standard.string(forKey: key)) }
}
