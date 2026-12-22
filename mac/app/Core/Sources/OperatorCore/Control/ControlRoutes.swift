import Foundation

/// The Local API's routes and request checks (port of `src-tauri/src/control.rs`).
///
/// | Request | Auth | Answers |
/// | --- | --- | --- |
/// | `GET /status` | token or allowed website | 200 snapshot |
/// | `POST /dictate` | token or allowed website | 202/200/409 (`toggle`) |
/// | `POST /dictate/start` | " | 202, 200 unchanged, 409 busy |
/// | `POST /dictate/stop` | " | 202; with a session 200, 404, 409, 500, 504 |
/// | `POST /dictate-stop` | " | 200, 409, 422, 500, 504 |
/// | `POST /dictate/cancel` | " | 202, 200 unchanged |
/// | `POST /dictate/wait` | " | with a session 200, 404, 409, 500, 504 |
/// | `OPTIONS` known route | Origin + preflight shape | 204, 403; unknown route 404 |
public enum ControlRoutes {
    /// What a request wants, for the approval prompt; nil for unknown routes and methods.
    public static func action(_ target: String, _ method: String) -> String? {
        switch (target, method) {
        case ("/status", "GET"): "read the dictation status"
        case ("/dictate", "POST"): "start or stop dictation"
        case ("/dictate/start", "POST"): "start dictation"
        case ("/dictate/stop", "POST"): "stop dictation"
        case ("/dictate-stop", "POST"): "stop dictation and paste the text"
        case ("/dictate/cancel", "POST"): "cancel dictation"
        case ("/dictate/wait", "POST"): "wait for a dictation's text"
        default: nil
        }
    }
    /// The dictation route at a path, any method.
    public static func dictation(_ target: String) -> DictationAction? {
        switch target {
        case "/dictate": .toggle
        case "/dictate/start": .start
        case "/dictate/stop": .stop
        case "/dictate-stop": .stopAndWait
        case "/dictate/cancel": .cancel
        case "/dictate/wait": .wait
        default: nil
        }
    }

    /// Host must be `127.0.0.1` or `localhost` with the API's port.
    public static func trustedHost(_ request: HTTPRequest, port: UInt16) -> Bool {
        guard let host = request.header("Host"), host.hasSuffix(":\(port)") else { return false }
        let name = host.dropLast(":\(port)".count)
        return name == "127.0.0.1" || name == "localhost"
    }

    static let preflightHeaders = ["content-type", "authorization", ProductIdentity.localAPITokenHeader.lowercased()]
    public static func validPreflight(_ request: HTTPRequest) -> Bool {
        let expected = request.target == "/status" ? "GET" : "POST"
        guard request.header("Origin") != nil, request.header("Access-Control-Request-Method") == expected else { return false }
        guard let names = request.header("Access-Control-Request-Headers") else { return true }
        return names.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { name in
            let name = name.trimmingCharacters(in: .whitespaces)
            return preflightHeaders.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    /// `Authorization: Bearer <token>` or `X-Operator-Token: <token>`, compared in constant time.
    /// An empty token (it could not be created) admits nothing.
    public static func authorized(_ request: HTTPRequest, token: String) -> Bool {
        var given: Substring?
        if let value = request.header("Authorization")?.trimmingCharacters(in: .whitespaces),
           let space = value.firstIndex(of: " "), value[..<space].caseInsensitiveCompare("bearer") == .orderedSame {
            given = Substring(value[value.index(after: space)...].trimmingCharacters(in: .whitespaces))
        }
        if given == nil, let value = request.header(ProductIdentity.localAPITokenHeader) { given = Substring(value.trimmingCharacters(in: .whitespaces)) }
        guard let given, !token.isEmpty else { return false }
        return constantTimeEqual(Array(given.utf8), Array(token.utf8))
    }
    public static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    public enum OptionsError: Error, Equatable { case invalid }
    /// A dictation request's body: optional `paste`, and an optional caller `session`.
    public struct Options: Sendable, Equatable {
        public var paste: Bool?
        public var session: String?
        public init(paste: Bool? = nil, session: String? = nil) { self.paste = paste; self.session = session }
    }
    /// An empty body or a JSON object with optional boolean `paste` and optional `session`
    /// (1–200 of `A-Z a-z 0-9 _ -`), nothing else. A session never pastes, and only start, stop,
    /// cancel and wait take one; wait needs one.
    public static func parseOptions(_ body: String, for action: DictationAction = .start) -> Result<Options, OptionsError> {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return action == .wait ? .failure(.invalid) : .success(Options()) }
        guard case .object(let fields)? = ControlJSON.parse(Data(trimmed.utf8)), fields.keys.allSatisfy({ $0 == "paste" || $0 == "session" }) else {
            return .failure(.invalid)
        }
        var options = Options()
        switch fields["paste"] {
        case nil, .null?: break
        case .bool(let paste)?: options.paste = paste
        default: return .failure(.invalid)
        }
        switch fields["session"] {
        case nil, .null?: break
        case .string(let session)? where validSession(session): options.session = session
        default: return .failure(.invalid)
        }
        if options.session != nil && (options.paste == true || ![.start, .stop, .cancel, .wait].contains(action)) { return .failure(.invalid) }
        if action == .wait && options.session == nil { return .failure(.invalid) }
        return .success(options)
    }
    public static func validSession(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "_"), UInt8(ascii: "-"): true
            default: false
            }
        }
    }

    /// `Vary` always; with an origin, the CORS headers naming it (never `*`).
    public static func corsHeaders(_ origin: String?) -> [HTTPHeader] {
        var headers = [HTTPHeader("Vary", "Origin, Access-Control-Request-Method, Access-Control-Request-Headers, Access-Control-Request-Private-Network")]
        if let origin {
            headers += [
                HTTPHeader("Access-Control-Allow-Origin", origin),
                HTTPHeader("Access-Control-Allow-Methods", "GET, POST, OPTIONS"),
                HTTPHeader("Access-Control-Allow-Headers", "Content-Type, Authorization, \(ProductIdentity.localAPITokenHeader)"),
                HTTPHeader("Access-Control-Allow-Private-Network", "true"),
            ]
        }
        return headers
    }
}

/// The Local API's JSON responses.
public enum ControlResponses {
    public static func json(_ status: Int, _ body: ControlJSON, cors: String?) -> HTTPResponse {
        response(status, body: status == 204 ? Data() : body.data(), cors: cors)
    }
    public static func response(_ status: Int, body: Data, cors: String?) -> HTTPResponse {
        HTTPResponse(status: status, headers: [HTTPHeader("Content-Type", "application/json"), HTTPHeader("Cache-Control", "no-store")]
                     + ControlRoutes.corsHeaders(cors), body: body)
    }

    public static let wrongHost: ControlJSON = ["error": .string("Use localhost or 127.0.0.1 to reach \(ProductIdentity.localAPIProductName).")]
    public static let needsToken: ControlJSON = ["error": .string("Send the Local API token as Authorization: Bearer <token> or \(ProductIdentity.localAPITokenHeader). Settings → Local API shows it.")]
    public static let badPreflight: ControlJSON = ["error": "Preflight method or headers not allowed"]
    public static let unknownRoute: ControlJSON = ["error": "Unknown route"]
    public static let usePost: ControlJSON = ["error": "Use POST for recording controls"]
    public static let tooLarge: ControlJSON = ["error": "Body must be at most 1024 bytes; streaming bodies and upgrades are unsupported"]
    public static let invalidBody: ControlJSON = ["error": "Invalid body"]
    public static let invalidOptions: ControlJSON = ["error": "Expected an empty body or JSON object with optional boolean paste and optional session (1-200 of A-Z a-z 0-9 _ -); a session only on /dictate/start, /dictate/stop, /dictate/cancel and /dictate/wait (which needs one), never with paste true"]
    public static let notInTime: ControlJSON = ["error": .string("\(ProductIdentity.localAPIProductName) did not finish the request in time. Check /status before retrying.")]
    public static let tooMany: ControlJSON = ["error": "Too many pending requests"]
    public static let disabled: ControlJSON = ["error": "Local API disabled"]
}
