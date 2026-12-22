import Foundation

/// Tests one endpoint on an independent connection: protocol, token, ping, then Whisper language
/// detection on one second of silence. Progress and cancellation belong to the modal's run.
enum ServerTest {
    static let pingTimeout: TimeInterval = 1
    static let gpuTimeout: TimeInterval = 3

    /// Each run owns a session. Closing the modal cancels its sockets, including a blocked receive.
    final class Run: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        let session = URLSession(configuration: .ephemeral)
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        func cancel() {
            lock.lock(); stopped = true; lock.unlock()
            session.invalidateAndCancel()
        }
    }

    static func run(address: URL, token: String, run: Run, update: ([String: Any]) -> Void) {
        defer { run.cancel() }
        var fields: [String: Any] = ["phase": "address"]
        func publish(_ done: Bool = false) {
            guard !run.cancelled else { return }
            update(fields.merging(["done": done]) { $1 })
        }
        publish()
        guard !run.cancelled else { return }
        var upgrade = URLRequest(url: address.appendingPathComponent("v1"), timeoutInterval: ServerClient.connectTimeout)
        upgrade.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = run.session.webSocketTask(with: upgrade)
        socket.maximumMessageSize = 16 << 20
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        let ready: [String: Any]
        switch receive(socket, timeout: ServerClient.connectTimeout) {
        case .success(let message):
            guard message["type"] as? String == "ready",
                  message["protocol"] as? Int == ServerClient.protocolVersion else {
                fields["address"] = ["error": "not a compatible Operator server"]
                fields["token"] = ["error": "not checked: the server handshake failed"]
                publish(true); return
            }
            ready = message
        case .failure(let failure):
            guard !run.cancelled else { return }
            let status = (socket.response as? HTTPURLResponse)?.statusCode
            if status == 401 {
                fields["address"] = ["ok": true, "detail": "The server answers."]
                fields["token"] = ["error": "the server refused this Mac's token"]
            } else {
                fields["address"] = ["error": status.map { "HTTP \($0)" } ?? failure.why]
                fields["token"] = ["error": "not checked: the server did not accept a connection"]
            }
            publish(true); return
        }
        fields["token"] = ["ok": true, "user": ready["user"] ?? ""]
        fields["phase"] = "address"
        publish()
        let pinged = Date()
        guard case .success(let pong) = request(socket, ["type": "ping", "id": 1], timeout: pingTimeout),
              pong["type"] as? String == "result" else {
            fields["address"] = ["error": "no answer to a ping in \(Int(pingTimeout)) s"]
            publish(true); return
        }
        fields["address"] = ["ok": true, "server": ready["server"] ?? "The server",
                             "version": ready["version"] ?? "", "roundTrip": Date().timeIntervalSince(pinged) * 1000]
        fields["phase"] = "gpu"
        publish()
        guard !run.cancelled else { return }
        fields["gpu"] = gpuCall(socket)
        publish(true)
    }

    /// One second of silence as a session of its own, Whisper's detection on it, then the drop frame.
    private static func gpuCall(_ socket: URLSessionWebSocketTask) -> [String: Any] {
        let id = "connection-test"
        let samples = 16000
        var frame = Data([1, UInt8(id.utf8.count)] + Array(id.utf8))
        for value in [UInt32(0), UInt32(samples)] { withUnsafeBytes(of: value.littleEndian) { frame.append(contentsOf: $0) } }
        frame.append(Data(count: samples * 2))
        socket.send(.data(frame)) { _ in }
        defer {
            var drop = Data([2, UInt8(id.utf8.count)] + Array(id.utf8))
            drop.append(Data(count: 8))
            socket.send(.data(drop)) { _ in }
        }
        let started = Date()
        let body: [String: Any] = ["type": "detect", "id": 2, "audio": ["session": id, "start": 0, "end": samples]]
        switch request(socket, body, timeout: gpuTimeout) {
        case .success(let reply) where reply["type"] as? String == "error":
            return ["error": "\(reply["code"] ?? "error"): \(reply["message"] ?? "")"]
        case .success(let reply) where reply["type"] as? String == "result":
            var result: [String: Any] = ["ok": true, "call": "language detection", "total": Date().timeIntervalSince(started) * 1000]
            if let seconds = reply["seconds"] as? Double { result["gpu"] = seconds * 1000 }
            return result
        case .success:
            return ["error": "not a valid language detection response"]
        case .failure(let failure):
            let why = failure.why
            return ["error": why == "no answer" ? "no answer in \(Int(gpuTimeout)) s (busy, or the GPU does not answer)" : why]
        }
    }

    /// Sends `body` and waits for the reply with its `id`.
    private static func request(_ socket: URLSessionWebSocketTask, _ body: [String: Any], timeout: TimeInterval) -> Result<[String: Any], Failure> {
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return .failure(Failure("could not encode")) }
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return .failure(Failure("no answer")) }
            switch receive(socket, timeout: left) {
            case .success(let reply) where reply["id"] as? Int == body["id"] as? Int: return .success(reply)
            case .success: continue
            case .failure(let failure): return .failure(failure)
            }
        }
    }

    /// The next text message as JSON, or why there is none.
    private static func receive(_ socket: URLSessionWebSocketTask, timeout: TimeInterval) -> Result<[String: Any], Failure> {
        let box = Outcome()
        socket.receive { result in
            switch result {
            case .success(.string(let text)):
                if let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] { box.value = .success(object) }
                else { box.value = .failure(Failure("not an Operator server")) }
            case .success: box.value = .failure(Failure("not an Operator server"))
            case .failure(let error): box.value = .failure(Failure(ServerClient.describe(error)))
            }
            box.done.signal()
        }
        if box.done.wait(timeout: .now() + timeout) == .timedOut {
            socket.cancel(with: .goingAway, reason: nil)
            return .failure(Failure("no answer"))
        }
        return box.value
    }

    struct Failure: Error {
        let why: String
        init(_ why: String) { self.why = why }
    }

    private final class Outcome: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        var value: Result<[String: Any], Failure> = .failure(Failure("no answer"))
    }
}
