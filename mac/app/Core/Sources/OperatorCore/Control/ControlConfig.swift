import Foundation

/// `control.json` in `~/Library/Application Support/com.nckrtl.operator/`, shared with the Tauri
/// app: `enabled`, `token`, `allowedOrigins` (canonical entries), `askOrigins`, and `port` only
/// when it is not the default. Files from older builds lack fields and get defaults (no token: a
/// new one; no list: empty; asking on).
public struct ControlConfig: Sendable, Equatable {
    /// nil: no file, a new installation (the API starts off).
    public var enabled: Bool?
    /// nil: the default port.
    public var port: UInt16?
    public var token: String?
    public var allowedOrigins: [String]
    public var askOrigins: Bool

    public init(enabled: Bool? = nil, port: UInt16? = nil, token: String? = nil, allowedOrigins: [String] = [], askOrigins: Bool = true) {
        self.enabled = enabled; self.port = port; self.token = token; self.allowedOrigins = allowedOrigins; self.askOrigins = askOrigins
    }

    /// Operator listens on 12321.
    public static let defaultPort: UInt16 = 12321
    /// Ports Settings accepts: not the privileged ones below 1024.
    public static func validPort(_ port: UInt16) -> Bool { port >= 1024 }

    public static var defaultURL: URL {
        ProductIdentity.dataURL(home: FileManager.default.homeDirectoryForCurrentUser)
            .appending(path: "control.json", directoryHint: .notDirectory)
    }

    /// 32 random bytes as 64 hex digits (the system generator is cryptographically secure).
    public static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }
    public static func validToken(_ token: String) -> Bool {
        token.utf8.count == 64 && token.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) || ($0 >= 97 && $0 <= 102) }
    }

    /// The saved settings. A missing or unreadable file means a new installation; a missing or
    /// malformed token (installs from before the token) reads as nil.
    public static func load(from url: URL) -> ControlConfig {
        guard let data = try? Data(contentsOf: url), let saved = ControlJSON.parse(data) else { return ControlConfig() }
        let port = saved["port"].flatMap { value -> UInt16? in
            guard case .int(let number) = value, let port = UInt16(exactly: number), validPort(port) else { return nil }
            return port
        }
        var allowed: [String] = []
        if case .array(let list)? = saved["allowedOrigins"] { allowed = list.compactMap(\.stringValue) }
        return ControlConfig(
            enabled: saved["enabled"]?.boolValue ?? false,
            port: port,
            token: saved["token"]?.stringValue.flatMap { validToken($0) ? $0 : nil },
            allowedOrigins: allowed,
            askOrigins: saved["askOrigins"]?.boolValue ?? true
        )
    }

    /// The file's text, as Tauri's `serde_json::to_string_pretty` wrote it.
    public func text() -> String {
        func quote(_ string: String) -> String {
            String(decoding: (try? JSONEncoder.controlPlain.encode(string)) ?? Data("\"\"".utf8), as: UTF8.self)
        }
        let list = allowedOrigins.isEmpty ? "[]" : "[\n" + allowedOrigins.map { "    " + quote($0) }.joined(separator: ",\n") + "\n  ]"
        var lines = [
            "  \"enabled\": \(enabled ?? false)",
            "  \"token\": \(token.map(quote) ?? "null")",
            "  \"allowedOrigins\": \(list)",
            "  \"askOrigins\": \(askOrigins)",
        ]
        if let port { lines.append("  \"port\": \(port)") }
        return "{\n" + lines.joined(separator: ",\n") + "\n}"
    }

    /// Writes the file atomically, readable by its owner only (0600): it holds the token.
    public func save(to url: URL) throws(ControlError) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch { throw ControlError(error.localizedDescription) }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ControlError(String(cString: strerror(errno))) }
        let bytes = Array(text().utf8)
        var written = 0
        while written < bytes.count {
            let result = bytes[written...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if result < 0 {
                if errno == EINTR { continue }
                let message = String(cString: strerror(errno))
                close(fd); unlink(temp.path)
                throw ControlError(message)
            }
            written += result
        }
        fchmod(fd, 0o600)
        close(fd)
        guard rename(temp.path, url.path) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(temp.path)
            throw ControlError(message)
        }
    }
}

private extension JSONEncoder {
    static let controlPlain: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }()
}
