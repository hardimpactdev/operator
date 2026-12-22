import Foundation

/// The Operator platform's and the engine's addresses (port of `server_account.rs`'s `platform_url`,
/// `endpoint`, `openai_base` and `dictionary_path`, and `guessPlatform` in `src/server.ts`).
public enum ServerAddresses {
    /// Only the legacy settings migration accepts a list.
    public static func legacyFirst(_ text: String) -> String {
        text.components(separatedBy: CharacterSet(charactersIn: ", \n\r\t")).first { !$0.isEmpty } ?? ""
    }

    /// The engine endpoint is supplied by the platform, never inferred from its web port.
    public static func engine(_ text: String) throws(ServerAccountError) -> URL {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(","), !text.contains(where: { $0.isWhitespace }),
              let url = URL(string: text.contains("://") ? text : "ws://" + text),
              ["ws", "wss"].contains(url.scheme ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil else {
            throw ServerAccountError("The platform did not provide a valid dictation server address.")
        }
        return url
    }

    /// The platform's base URL, checked: http(s) with a host. A bare "host:port" means http, a bare
    /// name ("operator.example.com") https.
    public static func platform(_ text: String) throws(ServerAccountError) -> URL {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        let full = trimmed.contains("://") ? trimmed : (trimmed.contains(":") ? "http://" : "https://") + trimmed
        guard let components = URLComponents(string: full), let scheme = components.scheme?.lowercased() else {
            throw ServerAccountError("Enter the platform's address, e.g. https://operator.example.com")
        }
        let host = components.host ?? ""
        guard scheme == "http" || scheme == "https" else {
            throw ServerAccountError("The platform's address must start with http:// or https://")
        }
        guard !host.isEmpty, !host.contains(" "), !trimmed.contains(","), var base = components.url else {
            throw ServerAccountError("Enter the platform's address, e.g. https://operator.example.com")
        }
        if base.path.isEmpty, let rooted = URL(string: full + "/") { base = rooted }
        return base
    }

    /// `path` (absolute, such as /api/devices/token) on the platform's host.
    public static func endpoint(_ base: URL, _ path: String) throws(ServerAccountError) -> URL {
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw ServerAccountError("Invalid platform address") }
        return url
    }

    /// "scheme://host:port" with the scheme's default port filled in, to compare origins.
    public static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(host):\(port)"
    }

    /// The OpenAI port on the engine's host, for Dictionary sync (`/v1/dictionary`): the first
    /// address; the worker's port 12330 becomes 12331. wss/https stay secure.
    public static func dictionaryBase(_ address: String) throws(ServerAccountError) -> URL {
        let first = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty, !first.contains(",") else { throw ServerAccountError("Sign in to use the server.") }
        var secure = false
        var rest = Substring(first)
        for (prefix, isSecure) in [("wss://", true), ("https://", true), ("ws://", false), ("http://", false)] where rest.hasPrefix(prefix) {
            rest = rest.dropFirst(prefix.count)
            secure = isSecure
            break
        }
        let hostPort = rest.split(separator: "/", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let invalid = ServerAccountError("The server address needs a host and a port.")
        guard let colon = hostPort.lastIndex(of: ":") else { throw invalid }
        let host = String(hostPort[..<colon])
        guard let parsed = UInt16(hostPort[hostPort.index(after: colon)...]), !host.isEmpty, !host.contains(" ") else { throw invalid }
        let port = parsed == 12330 ? 12331 : parsed
        let scheme = secure ? "https" : "http"
        // As Rust's Url, the scheme's default port is left out.
        let shown = (secure && port == 443) || (!secure && port == 80) ? "" : ":\(port)"
        guard let url = URL(string: "\(scheme)://\(host)\(shown)/") else { throw ServerAccountError("The server address is not valid.") }
        return url
    }

    /// A lowercase or uppercase UUID with dashes (8-4-4-4-12 hex digits).
    public static func isUUID(_ id: String) -> Bool {
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [8, 4, 4, 4, 12] && parts.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    /// The path of one Dictionary call: GET lists, PUT and DELETE name a word by its UUID.
    public static func dictionaryPath(_ call: DictionaryCall) throws(ServerAccountError) -> String {
        switch call {
        case .list: return "/v1/dictionary"
        case .put(let id, _), .delete(let id):
            let id = id.trimmingCharacters(in: .whitespaces).lowercased()
            guard isUUID(id) else { throw ServerAccountError("The word id must be a UUID.") }
            return "/v1/dictionary/\(id)"
        }
    }

    /// The platform's address guessed from the engine's (same host, port 12332), for the sign-in field.
    public static func guessPlatform(_ address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["wss://", "ws://"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        let host = text.split(separator: "/", omittingEmptySubsequences: false).first?
            .split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return host.isEmpty ? "" : "http://\(host):12332"
    }
}

/// A message for people: what went wrong and what to do (never a developer command).
public struct ServerAccountError: Error, Sendable, Equatable, CustomStringConvertible {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}
