import Foundation

/// Settings → About (port of `src/About.tsx`): the links, the disclosures' details, and the
/// privacy statement (`docs/privacy.md`, bundled as `privacy.md`).
public enum AboutTexts {
    /// The only addresses About opens (Rust `open_about_link`).
    public enum Link: String, CaseIterable, Sendable {
        case source, issues
        public var url: URL {
            switch self {
            case .source: URL(string: ProductIdentity.repositoryURL)!
            case .issues: URL(string: ProductIdentity.repositoryURL + "/issues")!
            }
        }
    }

    public static let sourceDetail = String(ProductIdentity.repositoryURL.dropFirst("https://".count))
    public static let noticesDetail = "Cohere Transcribe, Whisper, MLX, Silero VAD, Qwen, wordfreq (CC BY-SA 4.0), Heroicons and the other software Operator is built with, with their licenses."
    public static let noticesMissing = "The notices could not be loaded."

    /// `server`: the Operator server's name (or first address) while it is set up.
    public static func privacyDetail(server: String?) -> String {
        if let server {
            return "Recordings and text go to your Operator server (\(server)) to be transcribed, and stay on this Mac when it cannot be reached. Signed-in transcripts and Dictionary words sync there. Recordings are saved on this Mac."
        }
        return "Speech stays on this Mac. Recordings are saved locally. No account or analytics. The internet is used only to download the models."
    }

    /// What the privacy detail names: the connected server's name, else its first address; nil
    /// when the server is off or not set up.
    public static func serverName(_ settings: DictationServerSettings, status: ServerConnectionStatus?) -> String? {
        guard settings.isReady else { return nil }
        if let name = status?.name, !name.isEmpty { return name }
        return settings.address.trimmingCharacters(in: .whitespaces)
    }
}

/// The privacy statement as paragraphs and lists, the subset About.tsx rendered: blocks are
/// separated by blank lines, a block starting with "- " is a list (one item per "- " line), the
/// "# " title is dropped, and `**bold**` is the only inline markup.
public enum PrivacyDocument {
    public enum Block: Equatable, Sendable {
        case paragraph(AttributedString)
        case list([AttributedString])
    }

    public static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var current: [String] = []
        func flush() {
            defer { current = [] }
            let block = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !block.isEmpty, !block.hasPrefix("# ") else { return }
            if block.hasPrefix("- ") {
                var items: [String] = []
                for line in block.components(separatedBy: "\n") {
                    if line.hasPrefix("- ") { items.append(String(line.dropFirst(2))) } else if !items.isEmpty { items[items.count - 1] += "\n" + line }
                }
                blocks.append(.list(items.map(inline)))
            } else {
                blocks.append(.paragraph(inline(block)))
            }
        }
        for line in markdown.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { flush() } else { current.append(line) }
        }
        flush()
        return blocks
    }

    /// One block's text with its bold runs; line breaks inside it read as spaces.
    static func inline(_ text: String) -> AttributedString {
        let joined = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: joined, options: options)) ?? AttributedString(joined)
    }

    /// The text without markup, for tests and accessibility.
    public static func plain(_ block: Block) -> String {
        switch block {
        case .paragraph(let text): String(text.characters)
        case .list(let items): items.map { "- " + String($0.characters) }.joined(separator: "\n")
        }
    }
}
