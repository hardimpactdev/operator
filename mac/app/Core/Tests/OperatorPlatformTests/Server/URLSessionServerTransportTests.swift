import Foundation
import Network
import Testing
import OperatorCore
@testable import OperatorPlatform

/// The URLSession transport against a one-shot HTTP responder on 127.0.0.1.
@Suite("Operator server transport")
struct URLSessionServerTransportTests {
    /// Answers one request with `reply` and hands over what it received.
    final class Responder: @unchecked Sendable {
        let listener: NWListener
        private let lock = NSLock()
        private var received = Data()
        var request: String { lock.withLock { String(decoding: received, as: UTF8.self) } }

        init(reply: String) throws {
            listener = try NWListener(using: .tcp, on: .any)
            listener.newConnectionHandler = { [self] connection in
                connection.start(queue: .global())
                read(connection, reply: reply)
            }
        }

        private func read(_ connection: NWConnection, reply: String) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, _ in
                if let data { lock.withLock { received.append(data) } }
                let text = request
                if let end = text.range(of: "\r\n\r\n") {
                    let length = text.split(separator: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                        .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                    if text[end.upperBound...].utf8.count >= length {
                        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                }
                if !done { read(connection, reply: reply) }
            }
        }

        func start() async throws -> UInt16 {
            listener.start(queue: .global())
            for _ in 0..<100 {
                if let port = listener.port?.rawValue, port != 0 { return port }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw CancellationError()
        }
    }

    @Test func requests_carry_the_token_and_json_and_answers_come_back_as_json() async throws {
        let body = #"{"status":"ok","now":5}"#
        let responder = try Responder(reply: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)")
        let port = try await responder.start()
        defer { responder.listener.cancel() }
        let answer = try await URLSessionServerTransport(timeout: 5).send(
            ServerRequest(.put, URL(string: "http://127.0.0.1:\(port)/v1/dictionary/x")!, bearer: "drd_secret", body: ["word": "Operator", "apps": []]))
        #expect(answer == ServerResponse(status: 200, body: ["status": "ok", "now": 5]))
        let request = responder.request
        #expect(request.hasPrefix("PUT /v1/dictionary/x HTTP/1.1\r\n"))
        #expect(request.contains("Authorization: Bearer drd_secret\r\n"))
        #expect(request.contains("Accept: application/json\r\n"))
        #expect(request.contains("Content-Type: application/json\r\n"))
        #expect(request.hasSuffix(#"{"apps":[],"word":"Operator"}"#) || request.hasSuffix(#"{"word":"Operator","apps":[]}"#))
    }

    @Test func a_redirect_is_never_followed() async throws {
        // The token must not follow a redirect to another host.
        let responder = try Responder(reply: "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:9/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        let port = try await responder.start()
        defer { responder.listener.cancel() }
        let answer = try await URLSessionServerTransport(timeout: 5).send(
            ServerRequest(.post, URL(string: "http://127.0.0.1:\(port)/api/devices/transcripts")!, bearer: "drd_secret", body: [:]))
        #expect(answer.status == 302)
        #expect(answer.body == nil)
    }
}
