import Foundation

/// The vendored list of common English and Dutch words. The speech worker's screen hints use the
/// same file, so the app bundle already has it (scripts/native-copy-helpers.sh).
struct CommonWords: Sendable {
    private let words: Set<String>

    init(_ words: some Sequence<String>) { self.words = Set(words) }

    init?(contentsOf url: URL) {
        guard let data = try? Data(contentsOf: url),
              let lists = try? JSONDecoder().decode([String: [String]].self, from: data) else { return nil }
        self.init(lists.values.joined())
    }

    /// Nil when the list is missing; callers then offer nothing that depends on it.
    static let bundled: CommonWords? = {
        let path = "vendor/common_words/common-words.json"
        if let resources = Bundle.main.resourceURL,
           let list = CommonWords(contentsOf: resources.appending(path: "speech/\(path)")) { return list }
        #if DEBUG
        // Swift tests and command-line builds have no app bundle: read the checkout's copy.
        var mac = URL(filePath: #filePath)
        for _ in 0..<6 { mac.deleteLastPathComponent() }
        return CommonWords(contentsOf: mac.appending(path: "whisper/Resources/\(path)"))
        #else
        return nil
        #endif
    }()

    /// The list holds base forms more often than plurals or -ing/-ed forms.
    func contains(_ word: String) -> Bool { !words.isDisjoint(with: Self.stems(word)) }

    /// "deploys" and "deployed" share the stem "deploy".
    static func inflected(_ a: String, _ b: String) -> Bool {
        a != b && !stems(a).isDisjoint(with: stems(b))
    }

    private static let suffixes: [(String, [String])] = [
        ("ies", ["y"]), ("es", ["", "e"]), ("s", [""]), ("ing", ["", "e"]), ("ed", ["", "e"]), ("en", [""]),
    ]

    /// The word itself and its possible base forms, as Vocabulary.isCommon in the speech worker.
    private static func stems(_ word: String) -> Set<String> {
        let word = word.lowercased().replacingOccurrences(of: "’", with: "'")
        var result: Set<String> = [word]
        for (suffix, endings) in suffixes where word.count > suffix.count + 2 && word.hasSuffix(suffix) {
            for ending in endings { result.insert(word.dropLast(suffix.count) + ending) }
        }
        return result
    }
}
