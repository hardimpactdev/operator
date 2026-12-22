import Foundation

/// One HTTP request to the platform or the engine's OpenAI port.
public struct ServerRequest: Sendable, Equatable {
    public enum Method: String, Sendable { case get = "GET", post = "POST", put = "PUT", delete = "DELETE" }
    public var method: Method
    public var url: URL
    /// The bearer token, trimmed; nil for calls before sign-in.
    public var bearer: String?
    /// A JSON body (`Content-Type: application/json`).
    public var body: HelperJSON?

    public init(_ method: Method, _ url: URL, bearer: String? = nil, body: HelperJSON? = nil) {
        self.method = method; self.url = url; self.bearer = bearer; self.body = body
    }
}

/// Its answer: the status and the body as JSON (nil when it is not JSON).
public struct ServerResponse: Sendable, Equatable {
    public var status: Int
    public var body: HelperJSON?
    public init(status: Int, body: HelperJSON?) { self.status = status; self.body = body }
    public var isSuccess: Bool { (200..<300).contains(status) }
}

/// Sends requests: URLSession in the app (OperatorPlatform's `URLSessionServerTransport`: 10 s, no
/// redirects, no cookies), a script in tests. Throws only when no answer came at all.
public protocol ServerTransport: Sendable {
    func send(_ request: ServerRequest) async throws -> ServerResponse
}

/// One Dictionary call for the signed-in Mac (`server_dictionary`).
public enum DictionaryCall: Sendable, Equatable {
    /// The words changed since a server time, or all of them.
    case list(since: Double?)
    /// A generic word: `{word, apps: []}`. Only words for every app are shared with the phone.
    case put(id: String, word: String)
    case delete(id: String)
}
