import Foundation
import Network
import Synchronization
import Testing
import OperatorCore
@testable import OperatorPlatform

/// A raw HTTP exchange over a blocking socket, on a GCD thread (never the test's cooperative
/// pool). Returns the status, the headers (lowercased names) and the body.
func controlSend(_ port: UInt16, _ method: String, _ path: String, _ headers: [(String, String)] = [], body: String = "", host: String? = nil, raw: String? = nil) async -> (status: Int, headers: [String: String], body: String) {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(returning: controlSendBlocking(port, method, path, headers, body: body, host: host ?? "127.0.0.1:\(port)", raw: raw))
        }
    }
}

private func controlSendBlocking(_ port: UInt16, _ method: String, _ path: String, _ headers: [(String, String)], body: String, host: String, raw: String?) -> (status: Int, headers: [String: String], body: String) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard connected == 0 else { return (0, [:], "connect failed") }
    var text = raw ?? "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n"
    if raw == nil {
        for (name, value) in headers { text += "\(name): \(value)\r\n" }
        text += "\r\n" + body
    }
    _ = text.utf8CString.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count - 1) }
    var response = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let count = read(fd, &buffer, buffer.count)
        if count <= 0 { break }
        response.append(contentsOf: buffer[0..<count])
    }
    let string = String(decoding: response, as: UTF8.self)
    guard let split = string.range(of: "\r\n\r\n") else { return (0, [:], string) }
    var lines = string[..<split.lowerBound].components(separatedBy: "\r\n")
    let status = Int(lines.removeFirst().split(separator: " ")[1]) ?? 0
    var parsed: [String: String] = [:]
    for line in lines { if let colon = line.firstIndex(of: ":") { parsed[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces) } }
    return (status, parsed, String(string[split.upperBound...]))
}

final class ControlTestHandler: ControlHandler {
    let board = StatusBoard()
    let delay: Duration
    init(delay: Duration = .zero) { self.delay = delay }
    func handleDictation(_ request: DictationRequest) async -> ControlReply {
        if delay > .zero { try? await Task.sleep(for: delay) }
        return .accepted("start", .arming)
    }
    func statusSnapshot() -> StatusSnapshot? { board.current }
}

final class ControlNoPrompt: ApprovalPrompting {
    func ask(_ ask: ApprovalAsk, timeout: Duration) async -> ApprovalAnswer { .deny }
    func cancel() {}
}

/// A server on a random free port with the token `t…t`; the Host check follows the bound port.
func startedControlServer(handler: ControlTestHandler = ControlTestHandler()) async throws -> (ControlServer, UInt16, String) {
    let service = ControlService(gate: OriginGate(prompter: ControlNoPrompt()))
    let token = String(repeating: "7", count: 64)
    service.token = token
    service.setHandler(handler)
    let server = ControlServer(service: service)
    let port = try await server.start(port: 0)
    service.port = port
    return (server, port, token)
}

@Suite struct ControlServerTests {
    @Test func the_server_answers_over_http() async throws {
        let (server, port, token) = try await startedControlServer()
        defer { server.stop() }
        #expect(port != 0 && port != 12321 && port != 12322)
        // 401 without the token, 200 with it.
        let missing = await controlSend(port, "GET", "/status")
        #expect(missing.status == 401)
        #expect(missing.headers["vary"]?.hasPrefix("Origin") == true)
        let status = await controlSend(port, "GET", "/status", [("Authorization", "Bearer \(token)")])
        #expect(status.status == 200)
        #expect(ControlJSON.parse(Data(status.body.utf8))?["status"] == "starting")
        #expect(status.headers["content-type"] == "application/json")
        #expect(status.headers["connection"] == "close")
        // A CORS preflight from an allowed website.
        _ = try server.service.gate.add("*.test")
        let preflight = await controlSend(port, "OPTIONS", "/dictate", [("Origin", "http://tool.test:8000"), ("Access-Control-Request-Method", "POST"), ("Access-Control-Request-Headers", "content-type"), ("Access-Control-Request-Private-Network", "true")])
        #expect(preflight.status == 204)
        #expect(preflight.headers["access-control-allow-origin"] == "http://tool.test:8000")
        #expect(preflight.headers["access-control-allow-private-network"] == "true")
        let post = await controlSend(port, "POST", "/dictate", [("Origin", "http://tool.test:8000")], body: #"{"paste":false}"#)
        #expect(post.status == 202)
        #expect(post.headers["access-control-allow-origin"] == "http://tool.test:8000")
        // A refused website: readable 403 naming it.
        let refused = await controlSend(port, "GET", "/status", [("Origin", "https://evil.example")])
        #expect(refused.status == 403)
        #expect(refused.headers["access-control-allow-origin"] == "https://evil.example")
        #expect(ControlJSON.parse(Data(refused.body.utf8))?["error"] == "origin_denied")
        // Unknown route, wrong host, body too large, malformed request.
        #expect(await controlSend(port, "GET", "/missing", [("X-Operator-Token", token)]).status == 404)
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)], host: "example.com:\(port)").status == 403)
        let large = await controlSend(port, "POST", "/dictate", [("X-Operator-Token", token)], body: String(repeating: " ", count: 2048))
        #expect(large.status == 413)
        #expect(await controlSend(port, "", "", raw: "NONSENSE\r\n\r\n").status == 400)
    }

    @Test func at_most_32_requests_are_handled_at_once() async throws {
        let (server, port, token) = try await startedControlServer(handler: ControlTestHandler(delay: .seconds(2)))
        defer { server.stop() }
        let statuses = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<(ControlServer.maxHandlers + 4) {
                group.addTask { await controlSend(port, "POST", "/dictate/start", [("X-Operator-Token", token)]).status }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        #expect(statuses.filter { $0 == 202 }.count == ControlServer.maxHandlers)
        #expect(statuses.filter { $0 == 503 }.count == 4)
        // /status stays responsive afterwards; nothing is left counted.
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 200)
        #expect(server.activeHandlers == 0)
    }

    @Test func only_loopback_is_bound() async throws {
        let (server, port, _) = try await startedControlServer()
        defer { server.stop() }
        if let address = controlNonLoopbackAddress() {
            #expect(!controlCanConnect(address, port), "reachable on \(address)")
        }
        // A second server cannot take the same port.
        let other = ControlServer(service: ControlService())
        await #expect(throws: ControlError("Port \(port) is in use by another app.")) { try await other.start(port: port) }
    }

    @Test func turning_the_api_off_ends_the_blocking_receive() async throws {
        let (server, port, token) = try await startedControlServer()
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 200)
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 0)
        // The port is free again.
        let again = ControlServer(service: ControlService())
        #expect(try await again.start(port: port) == port)
        again.stop()
    }

    @Test func a_listener_that_stops_on_its_own_listens_again() async throws {
        let (server, port, token) = try await startedControlServer()
        defer { server.stop() }
        let first = try #require(server.listener)
        // What a failing listener does: cancelled, then relisten.
        first.cancel()
        server.relisten(replacing: first)
        let deadline = ContinuousClock.now + .seconds(3)
        while server.listener === first && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(server.listener !== first)
        #expect(server.port == port)
        #expect(await controlSend(port, "GET", "/status", [("X-Operator-Token", token)]).status == 200)
    }
}

/// This Mac's first IPv4 address that is not loopback, if any.
func controlNonLoopbackAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
        let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) }
        if !ip.hasPrefix("127.") { return ip }
    }
    return nil
}

func controlCanConnect(_ ip: String, _ port: UInt16) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr(ip)
    return withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
}
