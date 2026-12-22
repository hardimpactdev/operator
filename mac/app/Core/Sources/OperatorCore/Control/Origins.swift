import Foundation

// Which websites may use the Local API (port of `src-tauri/src/origins.rs`; see mac/AGENTS.md,
// HTTP API contract). A browser request names its page in the `Origin` header. Operator lets it in
// when the origin matches the allowed list. An unknown origin is held while Operator asks
// (`OriginGate.admit`): one prompt at a time, concurrent requests from that origin join it, a
// denial lasts until Operator quits. Entries are exact origins (`http://myapp.test:8000`), hosts
// (`myapp.test`, any scheme and port) or leading-wildcard patterns (`*.test`,
// `https://*.abc.test:8443`).

/// An error with a message for Settings or a log.
public struct ControlError: Error, Equatable, CustomStringConvertible, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public enum Origins {
    /// Suffixes shared by many owners (not exhaustive): `*.co.uk` or `*.github.io` would let
    /// strangers in, so they count as top-level here.
    static let sharedSuffixes: Set<String> = [
        "github.io", "netlify.app", "vercel.app", "pages.dev", "workers.dev", "web.app", "firebaseapp.com",
        "herokuapp.com", "azurewebsites.net", "cloudfront.net", "ngrok.io", "ngrok-free.app", "ngrok.app",
        "trycloudflare.com", "onrender.com", "fly.dev", "glitch.me", "repl.co", "home.arpa",
    ]
    /// Second-level labels that make `<label>.<country>` a registry suffix (co.uk, com.au, ...).
    static let countrySecondLevel: Set<String> = ["co", "com", "net", "org", "gov", "edu", "ac", "ne", "or", "go", "gob", "mil", "ltd", "plc"]

    static func defaultPort(_ scheme: String) -> UInt16 { scheme == "https" ? 443 : 80 }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isASCIIDigit)
                && (part.count == 1 || part.first != "0") && Int(part)! <= 255
        }
    }
    static func isIP(_ host: String) -> Bool { host.hasPrefix("[") || isIPv4(host) }
    static func validName(_ host: String) -> Bool {
        !host.isEmpty && host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" || $0 == "_" }
        }
    }
    static func validHost(_ host: String) -> Bool {
        if host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2 {
            var address = in6_addr()
            return inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &address) == 1
        }
        return validName(host)
    }
    /// Splits `host[:port]`, with IPv6 hosts in brackets.
    static func splitPort(_ text: String) -> Result<(host: String, port: UInt16?), ControlError> {
        let host: String
        let portText: String?
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return .failure(ControlError("Close the IPv6 address with ].")) }
            host = String(text[...end])
            let rest = text[text.index(after: end)...]
            if rest.isEmpty { portText = nil }
            else if rest.hasPrefix(":") { portText = String(rest.dropFirst()) }
            else { return .failure(ControlError("Put the port after a colon, as in [::1]:3000.")) }
        } else if let colon = text.lastIndex(of: ":") {
            host = String(text[..<colon])
            portText = String(text[text.index(after: colon)...])
        } else {
            host = text; portText = nil
        }
        guard let portText else { return .success((host, nil)) }
        guard !portText.isEmpty, portText.allSatisfy(\.isASCIIDigit), let port = UInt16(portText), port > 0 else {
            return .failure(ControlError("The port must be a number from 1 to 65535."))
        }
        return .success((host, port))
    }
    /// The suffix a host's owner does not control: the last label, or two for `co.uk`,
    /// `github.io` and the like.
    static func publicSuffixLength(_ labels: [Substring]) -> Int {
        let n = labels.count
        if n >= 2 {
            let lastTwo = "\(labels[n - 2]).\(labels[n - 1])"
            let country = labels[n - 1].count == 2 && labels[n - 1].allSatisfy { $0.isASCII && $0.isLetter }
            if sharedSuffixes.contains(lastTwo) || (country && countrySecondLevel.contains(String(labels[n - 2]))) { return 2 }
        }
        return 1
    }
    /// The site a host belongs to: its domain directly under the public suffix (`foo.abc.test` →
    /// `abc.test`). nil for single-label hosts (`localhost`), IP addresses and bare suffixes.
    public static func site(_ host: String) -> String? {
        if isIP(host) { return nil }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let keep = publicSuffixLength(labels) + 1
        return labels.count >= keep ? labels.suffix(keep).joined(separator: ".") : nil
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// A browser origin: http or https, a host and a port.
public struct WebOrigin: Sendable, Equatable, CustomStringConvertible {
    public var scheme: String
    public var host: String
    public var port: UInt16

    /// An `Origin` header as browsers send it: `scheme://host[:port]`, nothing else. `null`
    /// and other schemes (extensions, files) are not websites and get nil.
    public init?(_ header: String) {
        let value = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard let separator = value.range(of: "://") else { return nil }
        let scheme = String(value[..<separator.lowerBound])
        let rest = String(value[separator.upperBound...])
        guard scheme == "http" || scheme == "https", !rest.contains(where: { "/?#@*".contains($0) }),
              case .success(let parts) = Origins.splitPort(rest), Origins.validHost(parts.host) else { return nil }
        self.scheme = scheme; self.host = parts.host; self.port = parts.port ?? Origins.defaultPort(scheme)
    }
    public init(scheme: String, host: String, port: UInt16) { self.scheme = scheme; self.host = host; self.port = port }

    /// The serialized origin, without a default port, as browsers send it.
    public var description: String {
        port == Origins.defaultPort(scheme) ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
    }
}

/// One allowed-list entry. A missing scheme means http and https; a missing port any port,
/// except in an exact origin (`http://myapp.test` is port 80, as in the browser's origin).
public struct OriginEntry: Sendable, Equatable, CustomStringConvertible {
    enum Host: Sendable, Equatable {
        case exact(String)
        /// `*.abc.test`: any host ending in `.abc.test`, at any depth, not `abc.test` itself.
        case under(String)
    }
    var scheme: String?
    var host: Host
    var port: UInt16?

    init(scheme: String?, host: Host, port: UInt16?) { self.scheme = scheme; self.host = host; self.port = port }

    public static func parse(_ input: String) -> Result<OriginEntry, ControlError> {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix("/") { text.removeLast() }
        if text.isEmpty { return .failure(ControlError("Enter a website, such as http://myapp.test:8000 or *.test.")) }
        if text == "null" {
            return .failure(ControlError("null is not a website. Pages without an origin (sandboxed frames, files) are never allowed."))
        }
        var scheme: String?
        var rest = text
        if let separator = text.range(of: "://") {
            let name = String(text[..<separator.lowerBound])
            guard name == "http" || name == "https" else { return .failure(ControlError("Only http and https websites can use the Local API.")) }
            scheme = name
            rest = String(text[separator.upperBound...])
        }
        if rest.contains(where: { "/?#@".contains($0) }) {
            return .failure(ControlError("Enter only the scheme, host and port, without a path."))
        }
        let parts: (host: String, port: UInt16?)
        switch Origins.splitPort(rest) {
        case .success(let value): parts = value
        case .failure(let error): return .failure(error)
        }
        if parts.host == "*" || parts.host == "*." {
            return .failure(ControlError("* would allow every website. Use a pattern such as *.test or *.example.com."))
        }
        let leading = "Only a leading *. wildcard is supported, as in *.test or *.abc.test."
        let host: Host
        if parts.host.hasPrefix("*.") {
            let suffix = String(parts.host.dropFirst(2))
            if suffix.contains("*") || !Origins.validName(suffix) { return .failure(ControlError(leading)) }
            if let last = suffix.split(separator: ".").last, last.allSatisfy(\.isASCIIDigit) {
                return .failure(ControlError("Wildcards do not work with IP addresses."))
            }
            // Any domain ending is allowed: entries are added by hand in
            // Settings, so the user decides how wide a pattern is.
            host = .under(suffix)
        } else if parts.host.contains("*") {
            return .failure(ControlError(leading))
        } else if Origins.validHost(parts.host) {
            host = .exact(parts.host)
        } else {
            return .failure(ControlError("\(parts.host) is not a valid host name."))
        }
        var port = parts.port
        if let scheme, case .exact = host { port = port ?? Origins.defaultPort(scheme) }
        return .success(OriginEntry(scheme: scheme, host: host, port: port))
    }

    public func matches(_ origin: WebOrigin) -> Bool {
        guard scheme.map({ $0 == origin.scheme }) ?? true, port.map({ $0 == origin.port }) ?? true else { return false }
        switch host {
        case .exact(let name): return name == origin.host
        case .under(let suffix):
            guard origin.host.hasSuffix(suffix) else { return false }
            let head = origin.host.dropLast(suffix.count)
            return head.count > 1 && head.hasSuffix(".")
        }
    }

    /// What the entry covers, for Settings.
    public var detail: String {
        if scheme != nil, case .exact = host, port != nil { return "This website only" }
        let sites = switch host {
        case .exact: "Only this host"
        case .under(let suffix) where !suffix.contains("."): "Every site under .\(suffix)"
        case .under(let suffix): "Sites under .\(suffix), not \(suffix) itself"
        }
        let schemes = scheme.map { "\($0) only" } ?? "http and https"
        let ports = port.map { "port \($0)" } ?? "any port"
        return "\(sites) · \(schemes) · \(ports)"
    }

    /// The canonical text, stored in control.json.
    public var description: String {
        var text = scheme.map { "\($0)://" } ?? ""
        switch host {
        case .exact(let name): text += name
        case .under(let suffix): text += "*.\(suffix)"
        }
        if let port {
            if let scheme, case .exact = host, port == Origins.defaultPort(scheme) { return text }
            text += ":\(port)"
        }
        return text
    }
}

/// What the person chose in the prompt.
public enum ApprovalAnswer: Sendable, Equatable {
    /// Allow this exact origin.
    case allow
    /// Allow the whole site: `abc.test` and `*.abc.test`.
    case allowSite(String)
    case deny
    /// Timed out or dismissed.
    case none
}

/// The prompt's content.
public struct ApprovalAsk: Sendable, Equatable {
    public var origin: String
    public var host: String
    /// What the request wants, e.g. "start dictation".
    public var action: String
    /// The site for "Allow all of <site>", when the host has a domain above its suffix.
    public var site: String?
    public init(origin: String, host: String, action: String, site: String?) {
        self.origin = origin; self.host = host; self.action = action; self.site = site
    }
}

extension ApprovalAnswer {
    /// The answer for the debug test hook `OPERATOR_TEST_PROMPT` (allow, site or deny). Anything
    /// else, or "site" for a host without a site, is no answer.
    public static func testHook(_ value: String, site: String?) -> ApprovalAnswer {
        switch (value, site) {
        case ("allow", _): .allow
        case ("site", let site?): .allowSite(site)
        case ("deny", _): .deny
        default: .none
        }
    }
}

/// Shows the website approval prompt. The app shows a non-activating DesignKit panel
/// (`WebsitePrompt`); tests inject answers.
public protocol ApprovalPrompting: Sendable {
    /// Shows the prompt and waits for the answer, at most `timeout`.
    func ask(_ ask: ApprovalAsk, timeout: Duration) async -> ApprovalAnswer
    /// Closes an open prompt (the Local API was turned off); its requests then get 403.
    func cancel()
}

/// A prompter that never shows anything and never approves.
public struct NoApprovalPrompt: ApprovalPrompting {
    public init() {}
    public func ask(_ ask: ApprovalAsk, timeout: Duration) async -> ApprovalAnswer { .none }
    public func cancel() {}
}

/// Why a website was refused.
public enum OriginRefusal: Error, Sendable, Equatable {
    /// `null`, another scheme or a malformed origin.
    case notWebsite
    /// Not on the list, and asking is off.
    case notAllowed
    /// Another website's prompt is open.
    case busy
    case denied
    case timedOut

    /// The 403 body: `{"error", "origin", "message"}`.
    public func body(origin: String, product: String = ProductIdentity.localAPIProductName, timeout: Duration) -> ControlJSON {
        let settings = "\(product) → Settings → Local API"
        let (error, message): (String, String) = switch self {
        case .notWebsite: ("origin_not_allowed", "\(product) answers only http and https websites. Pages without an origin (null) are never allowed.")
        case .notAllowed: ("origin_not_allowed", "This website is not allowed. Allow it in \(settings).")
        case .busy: ("origin_not_allowed", "\(product) is asking about another website. Try again in a moment, or allow this website in \(settings).")
        case .denied: ("origin_denied", "This website was denied in \(product). Allow it in \(settings).")
        case .timedOut: ("approval_timed_out", "Timed out waiting for approval in \(product) (\(timeout.components.seconds) seconds). Try again, or allow this website in \(settings).")
        }
        return ["error": .string(error), "origin": .string(origin), "message": .string(message)]
    }
}

/// The product's user-facing name (only Operator is built natively).
public enum ControlProduct {
    public static let name = "Operator"
}
