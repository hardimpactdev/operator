import Foundation
import OperatorCore

/// The platform and the engine's OpenAI port over URLSession (`server_account.rs` `client`): an
/// ephemeral session (no cookies, no cache), 10 s per request, redirects refused so a token never
/// follows one to another host.
public final class URLSessionServerTransport: NSObject, ServerTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let session: URLSession

    public init(timeout: TimeInterval = 10) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
        super.init()
    }

    public func send(_ request: ServerRequest) async throws -> ServerResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer = request.bearer { urlRequest.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        if let body = request.body {
            urlRequest.httpBody = try JSONEncoder().encode(body)
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: urlRequest, delegate: self)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return ServerResponse(status: status, body: data.isEmpty ? nil : try? JSONDecoder().decode(HelperJSON.self, from: data))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
