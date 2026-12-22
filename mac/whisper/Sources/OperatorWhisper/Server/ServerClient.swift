import CryptoKit
import Foundation

/// An Operator server (server/README.md): Operator's three model calls on another machine, over one
/// WebSocket. The worker keeps every rule; the server only runs Cohere Transcribe, Whisper's
/// language detection and Qwen's decisions. Recordings stream to the server while they grow (the
/// fd 3 frame format), so a request names samples instead of sending them.
///
/// Every call returns a failure instead of waiting when the server is not connected, and fails
/// after its timeout; the worker then runs the call on this Mac (Worker.swift). A late call does
/// not drop the connection: the server is told to drop it (`cancel`), and the heartbeat decides
/// whether the server is still there. All state lives on `queue`; `call` blocks the calling
/// thread (the work queue) until the answer or the timeout.
final class ServerClient: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    struct Config: Equatable {
        var address: URL
        var token: String
        /// The server's model for Dictionary decisions (`ready`'s `decisions`); nil: the server's default.
        var decisionModel: String? = nil
    }

    enum State: String { case off, connecting, ready, unavailable }

    enum Failure: Error, CustomStringConvertible {
        case unavailable(String)
        case timeout(String)
        case failed(String)
        var description: String {
            switch self {
            case .unavailable(let why): return "unavailable (\(why))"
            case .timeout(let what): return "no answer in time (\(what))"
            case .failed(let why): return why
            }
        }
    }

    static let protocolVersion = 1
    /// How long connecting to one address may take, and the longest wait between retries.
    static let connectTimeout: TimeInterval = 2
    static let maxRetry: TimeInterval = 30
    /// Heartbeat: while a dictation runs, a ping every second; no answer within
    /// half a second drops the connection, so a server that went away without closing it (power,
    /// network) falls back to this Mac at once instead of after a call's timeout. The server
    /// answers pings without the GPU, so a busy model never delays one.
    static let heartbeatInterval: TimeInterval = 1
    static let heartbeatTimeout: TimeInterval = 0.5
    /// A dictation runs while its audio grew this recently, or while calls wait for answers.
    static let dictationIdle: TimeInterval = 1.5
    /// Late calls in a row (no answer in between) that drop the connection: a server that answers
    /// pings but not model calls (a stuck or overloaded GPU) then costs one more timeout, not one
    /// per call for the rest of the dictation.
    static let lateCallsBeforeDrop = 2

    private let queue = DispatchQueue(label: "operator-stt.server")
    private let sessions: SessionAudio
    private lazy var urlSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = ServerClient.connectTimeout
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()
    private(set) var config: Config?
    private var state = State.off
    private var task: URLSessionWebSocketTask?
    private var connectingTask: URLSessionWebSocketTask?
    /// Bumped by every new connection attempt and every lost connection: callbacks of older ones are ignored.
    private var generation = 0
    private var server: (name: String, address: URL)?
    private var lastError: String?
    private var latency: Double?
    private var retryDelay: TimeInterval = 1
    private var lastAttempt = Date.distantPast
    private final class Waiter {
        let semaphore = DispatchSemaphore(value: 0)
        /// A model call (`call`), not a ping or a background prefix.
        var call = false
        var result: Result<[String: Any], Failure> = .failure(.failed("no answer"))
        var completion: ((Result<[String: Any], Failure>) -> Void)?
    }
    private var pending: [Int: Waiter] = [:]
    private var nextId = 0
    /// Samples sent per session on this connection, and the decision prefixes the server holds.
    private var sent: [String: Int] = [:]
    private var prefixes: Set<String> = []
    /// The last decision prefix: sent again in the background after every connect, so a decision
    /// never waits for its prefill.
    private var knownPrefix: (ids: [Int], tokens: [String: Int], model: String?)?
    private var inlineCount = 0
    /// When a session last grew, whether the heartbeat runs, and whether the connection was lost
    /// during a dictation (it connects again when that dictation ends).
    private var lastAudio = Date.distantPast
    private var heartbeating = false
    private var lostInDictation = false
    /// Calls that timed out since the last answer.
    private var lateCalls = 0

    /// State changes for `serverStatus` events (called on `queue`).
    var onStatus: (([String: Any]) -> Void)?

    init(sessions: SessionAudio) {
        self.sessions = sessions
        super.init()
    }

    // Only the app can opt a recording in. The audio pipe is independent of
    // stdin and can deliver samples before adoption or replay them on restart.
    private var authorized = Set<String>()
    private var requestID: String?

    func authorize(_ id: String) {
        queue.async { [self] in
            guard config != nil else { return }
            authorized.insert(id)
            if state == .ready, let count = sessions.count(id) { push(id, to: count) }
        }
    }

    /// The worker executes one request at a time. Recheck on the socket queue
    /// so changing destination also revokes work already in progress.
    func select(_ id: String?) { queue.sync { requestID = id } }
    private var allowed: Bool { requestID.map(authorized.contains) == true }
    var mayUseServer: Bool { queue.sync { allowed && config != nil } }

    // MARK: Configuration and connection

    /// Applies Settings → Operator server; nil turns it off. A new address or token reconnects.
    func configure(_ new: Config?) {
        queue.async { [self] in
            let reconnect = new?.address != config?.address || new?.token != config?.token
            if reconnect || new == nil {
                testRun?.run.cancel()
                testRun = nil
                authorized.removeAll()
                knownPrefix = nil
            }
            config = new
            guard new != nil else {
                disconnect("off")
                setState(.off)
                return
            }
            if reconnect || state == .off { retryDelay = 1; connect() } else { report() }
        }
    }

    var enabled: Bool { queue.sync { config != nil } }
    var isReady: Bool { queue.sync { state == .ready } }
    var name: String? { queue.sync { server?.name } }

    /// A recording starts: try again at once when the server was unreachable a while ago.
    func nudge() {
        queue.async { [self] in
            guard config != nil, state == .unavailable, Date().timeIntervalSince(lastAttempt) > 3 else { return }
            retryDelay = 1
            connect()
        }
    }

    private var testRun: (id: String, run: ServerTest.Run)?
    private var cancelledTests: Set<String> = []

    func test(id: String, _ update: @escaping ([String: Any]) -> Void) {
        queue.async { [self] in
            guard cancelledTests.remove(id) == nil else { return }
            testRun?.run.cancel()
            let run = ServerTest.Run()
            testRun = (id, run)
            guard let config else {
                run.cancel()
                return update(["error": "No server address to test.", "done": true])
            }
            DispatchQueue.global(qos: .userInitiated).async {
                ServerTest.run(address: config.address, token: config.token, run: run, update: update)
            }
        }
    }

    func cancelTest(id: String) {
        queue.async { [self] in
            guard testRun?.id == id else {
                // The start may still be behind a model call on the worker queue.
                cancelledTests.insert(id)
                return
            }
            testRun?.run.cancel()
            testRun = nil
        }
    }

    /// Waits up to `timeout` until a connection attempt has an outcome; true when ready.
    func waitForOutcome(_ timeout: TimeInterval) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            let current = queue.sync { state }
            if current == .ready { return true }
            if current != .connecting { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    private func setState(_ new: State, error: String? = nil) {
        state = new
        if let error { lastError = error }
        if new == .ready { lastError = nil }
        report()
    }

    private func report() {
        var status: [String: Any] = ["state": state.rawValue]
        if let server { status["name"] = server.name; status["address"] = server.address.absoluteString }
        if let lastError, state != .ready { status["error"] = lastError }
        if let latency, state == .ready { status["latency"] = latency }
        onStatus?(status)
    }

    private func connect() {
        guard let config else { return }
        disconnect(nil)
        generation += 1
        lastAttempt = Date()
        setState(.connecting)
        attempt(config.address, generation: generation)
    }

    private func attempt(_ address: URL, generation attempt: Int) {
        guard attempt == generation, let config else { return }
        var request = URLRequest(url: address.appendingPathComponent("v1"), timeoutInterval: ServerClient.connectTimeout)
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        let socket = urlSession.webSocketTask(with: request)
        connectingTask = socket
        socket.maximumMessageSize = 16 << 20
        var settled = false
        let next = { [self] (why: String) in
            guard attempt == generation, !settled else { return }
            settled = true
            connectingTask = nil
            socket.cancel(with: .goingAway, reason: nil)
            lastError = "\(address.host ?? address.absoluteString): \(why)"
            setState(.unavailable, error: lastError)
            scheduleRetry(attempt)
        }
        socket.resume()
        queue.asyncAfter(deadline: .now() + ServerClient.connectTimeout) { next("no answer") }
        socket.receive { [self] result in
            queue.async { [self] in
                guard attempt == generation, !settled else { return }
                switch result {
                case .success(.string(let text)):
                    guard let ready = ServerClient.object(text), ready["type"] as? String == "ready" else { return next("not an Operator server") }
                    guard ready["protocol"] as? Int == ServerClient.protocolVersion else {
                        return next("protocol \(ready["protocol"] ?? "?") (Operator speaks \(ServerClient.protocolVersion))")
                    }
                    settled = true
                    connectingTask = nil
                    task = socket
                    server = (ready["server"] as? String ?? address.host ?? "server", address)
                    sent = [:]
                    prefixes = []
                    lateCalls = 0
                    retryDelay = 1
                    receive(socket, generation: attempt)
                    setState(.ready)
                    log("connected to \(server!.name) at \(address.absoluteString)")
                    replay()
                    measureLatency()
                    primePrefix()
                case .success:
                    next("not an Operator server")
                case .failure(let error):
                    let status = (socket.response as? HTTPURLResponse)?.statusCode
                    next(status == 401 ? "the server refused the token" : status.map { "HTTP \($0)" } ?? ServerClient.describe(error))
                }
            }
        }
    }

    private func scheduleRetry(_ attempt: Int) {
        let delay = retryDelay
        retryDelay = min(ServerClient.maxRetry, retryDelay * 2)
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard attempt == generation, config != nil, state == .unavailable else { return }
            connect()
        }
    }

    private func disconnect(_ reason: String?) {
        connectingTask?.cancel(with: .goingAway, reason: nil)
        connectingTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        generation += 1
        let waiting = pending
        pending = [:]
        for (_, waiter) in waiting { finish(waiter, .failure(.unavailable(reason ?? "disconnected"))) }
    }

    /// The connection broke or timed out: fail what waits, report, and connect again soon.
    private func lost(_ reason: String) {
        guard task != nil else { return }
        log("connection lost: \(reason)")
        let during = dictating
        disconnect(reason)
        setState(.unavailable, error: reason)
        // The rest of this dictation runs on this Mac; the heartbeat connects again once it ends.
        if during {
            lostInDictation = true
            if !heartbeating { heartbeating = true; beat() }
            return
        }
        let attempt = generation
        queue.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard attempt == generation, config != nil, state == .unavailable else { return }
            connect()
        }
    }

    private func receive(_ socket: URLSessionWebSocketTask, generation attempt: Int) {
        socket.receive { [self] result in
            queue.async { [self] in
                guard attempt == generation else { return }
                switch result {
                case .success(.string(let text)):
                    if let reply = ServerClient.object(text), let id = reply["id"] as? Int, let waiter = pending.removeValue(forKey: id) {
                        if waiter.call { lateCalls = 0 }
                        if reply["type"] as? String == "error" {
                            finish(waiter, .failure(.failed("\(reply["code"] ?? "error"): \(reply["message"] ?? "")")))
                        } else {
                            finish(waiter, .success(reply))
                        }
                    }
                    receive(socket, generation: attempt)
                case .success:
                    receive(socket, generation: attempt)
                case .failure(let error):
                    lost(ServerClient.describe(error))
                }
            }
        }
    }

    private func finish(_ waiter: Waiter, _ result: Result<[String: Any], Failure>) {
        waiter.result = result
        if let completion = waiter.completion { completion(result) } else { waiter.semaphore.signal() }
    }

    private func measureLatency() {
        let started = DispatchTime.now().uptimeNanoseconds
        let waiter = Waiter()
        waiter.completion = { [self] result in
            if case .success = result {
                latency = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e6
                report()
            }
        }
        _ = send(["type": "ping"], waiter: waiter)
    }

    // MARK: Heartbeat

    /// On `queue`.
    private var dictating: Bool { Date().timeIntervalSince(lastAudio) < ServerClient.dictationIdle || !pending.isEmpty }

    /// On `queue`: a session grew; the heartbeat runs until the dictation ends.
    private func startHeartbeat() {
        lastAudio = Date()
        guard !heartbeating else { return }
        heartbeating = true
        beat()
    }

    /// On `queue`: one ping, then the next a second later while the dictation runs.
    private func beat() {
        guard dictating else {
            heartbeating = false
            if lostInDictation {
                lostInDictation = false
                if config != nil, state == .unavailable { retryDelay = 1; connect() }
            }
            return
        }
        if state == .ready {
            let waiter = Waiter()
            var answered = false
            waiter.completion = { _ in answered = true }
            let attempt = generation
            if send(["type": "ping"], waiter: waiter) != nil {
                queue.asyncAfter(deadline: .now() + ServerClient.heartbeatTimeout) { [self] in
                    guard attempt == generation, !answered else { return }
                    lost("no heartbeat answer in \(ServerClient.heartbeatTimeout) s")
                }
            }
        }
        queue.asyncAfter(deadline: .now() + ServerClient.heartbeatInterval) { [self] in beat() }
    }

    /// On `queue`: prefills the known decision prefix on a new connection, without waiting.
    private func primePrefix() {
        guard let known = knownPrefix else { return }
        let key = ServerClient.prefixHash(known.ids) + (known.model.map { "@" + $0 } ?? "")
        let waiter = Waiter()
        waiter.completion = { [self] result in if case .success = result { prefixes.insert(key) } }
        var body: [String: Any] = ["type": "prefix", "ids": known.ids, "tokens": known.tokens]
        if let model = known.model { body["model"] = model }
        _ = send(body, waiter: waiter)
    }

    /// On `queue`: sends a request; false when not connected.
    private func send(_ body: [String: Any], waiter: Waiter) -> Int? {
        guard state == .ready, let task else { return nil }
        nextId += 1
        var body = body
        body["id"] = nextId
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        pending[nextId] = waiter
        let attempt = generation
        task.send(.string(String(decoding: data, as: UTF8.self))) { [self] error in
            guard let error else { return }
            queue.async { if attempt == self.generation { self.lost(ServerClient.describe(error)) } }
        }
        return nextId
    }

    /// One request: its answer, or a failure at once when not connected, or after `timeout`. A late
    /// call runs on this Mac; the connection stays (see `late`).
    func call(_ body: [String: Any], timeout: TimeInterval) -> Result<[String: Any], Failure> {
        let waiter = Waiter()
        waiter.call = true
        let what = body["type"] as? String ?? "request"
        guard let id = queue.sync(execute: { allowed ? send(body, waiter: waiter) : nil }) else {
            nudge()
            return .failure(.unavailable(queue.sync { lastError ?? state.rawValue }))
        }
        if waiter.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            let gaveUp = queue.sync {
                guard pending.removeValue(forKey: id) != nil else { return false }
                late(id, "\(what) took over \(String(format: "%.1f", timeout)) s")
                return true
            }
            if gaveUp { return .failure(.timeout(what)) }
            // The answer (or the connection's end) arrived just as the wait ended.
            waiter.semaphore.wait()
        }
        return waiter.result
    }

    /// On `queue`: call `id` got no answer in time and runs on this Mac. The server drops it
    /// (`cancel`; an older server answers `unknown-request` without an id, which is ignored), so
    /// later calls do not queue behind it. The connection stays while the heartbeat answers; a
    /// second late call in a row drops it as before.
    private func late(_ id: Int, _ reason: String) {
        lateCalls += 1
        guard lateCalls < ServerClient.lateCallsBeforeDrop else { return lost(reason) }
        log("\(reason): this call runs on this Mac, the connection stays")
        if let task, state == .ready {
            let attempt = generation
            task.send(.string("{\"type\":\"cancel\",\"call\":\(id)}")) { [self] error in
                guard let error else { return }
                queue.async { if attempt == self.generation { self.lost(ServerClient.describe(error)) } }
            }
        }
        // The heartbeat now decides whether the server is still there.
        if !heartbeating { heartbeating = true; beat() }
    }

    // MARK: Audio

    /// A session grew (the audio thread): send its new samples.
    func grew(_ id: String) {
        queue.async { [self] in
            guard authorized.contains(id) else { return }
            startHeartbeat()
            guard state == .ready, let count = sessions.count(id) else { return }
            push(id, to: count)
        }
    }

    /// A session was freed: the server frees its copy.
    func dropped(_ id: String) {
        queue.async { [self] in
            authorized.remove(id)
            guard sent.removeValue(forKey: id) != nil else { return }
            sendFrame(kind: 2, id: id, offset: 0, samples: [])
        }
    }

    /// On `queue`: sends a session's samples the server does not have yet, up to `end`.
    private func push(_ id: String, to end: Int) {
        guard authorized.contains(id) else { return }
        let from = sent[id] ?? 0
        guard end > from, let samples = sessions.samples(id, from: from, to: end, timeout: 0), !samples.isEmpty else { return }
        var offset = from
        for chunk in stride(from: 0, to: samples.count, by: 16000) {
            let part = Array(samples[chunk..<min(chunk + 16000, samples.count)])
            sendFrame(kind: 1, id: id, offset: offset, samples: part)
            offset += part.count
        }
        sent[id] = offset
    }

    /// Replay only recordings authorized for this destination.
    private func replay() {
        for session in sessions.snapshot() { push(session.id, to: session.count) }
    }

    /// The fd 3 frame: u8 kind, u8 id length, id, u32 offset, u32 count, count × i16, little-endian.
    private func sendFrame(kind: UInt8, id: String, offset: Int, samples: [Int16]) {
        guard let task else { return }
        let name = Array(id.utf8.prefix(255))
        var data = Data([kind, UInt8(name.count)] + name)
        for value in [UInt32(offset), UInt32(samples.count)] { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        samples.map { $0.littleEndian }.withUnsafeBytes { data.append(contentsOf: $0) }
        let attempt = generation
        task.send(.data(data)) { [self] error in
            guard let error else { return }
            queue.async { if attempt == self.generation { self.lost(ServerClient.describe(error)) } }
        }
    }

    /// The request field naming `audio`: the session range it came from (sent first when the
    /// server lacks part of it), or the samples sent as a session of their own, freed by `done`.
    private func reference(_ audio: [Float]) -> (ref: [String: Any], done: () -> Void)? {
        let samples = audio.map { Int16(clamping: Int(($0 * 32768).rounded())) }
        if let (id, offset) = sessions.locate(samples) {
            return queue.sync {
                guard allowed, authorized.contains(id), state == .ready else { return nil }
                push(id, to: offset + samples.count)
                return (["session": id, "start": offset, "end": offset + samples.count], {})
            }
        }
        return queue.sync {
            guard allowed, state == .ready else { return nil }
            inlineCount += 1
            let id = "inline-\(inlineCount)"
            for chunk in stride(from: 0, to: max(samples.count, 1), by: 16000) {
                sendFrame(kind: 1, id: id, offset: chunk, samples: Array(samples[chunk..<min(chunk + 16000, samples.count)]))
            }
            return (["session": id, "start": 0, "end": samples.count], { [self] in
                queue.async { self.sendFrame(kind: 2, id: id, offset: 0, samples: []) }
            })
        }
    }

    // MARK: Model calls

    /// Cohere Transcribe in `language`.
    func transcribe(_ audio: [Float], language: String) -> Result<(text: String, seconds: Double), Failure> {
        guard let (ref, done) = reference(audio) else { return .failure(.unavailable(queue.sync { lastError ?? state.rawValue })) }
        defer { done() }
        let timeout = 1.2 + Double(audio.count) / 16000 * 0.03
        return call(["type": "transcribe", "audio": ref, "language": language], timeout: timeout).flatMap { reply in
            guard let text = reply["text"] as? String else { return .failure(.failed("no text")) }
            return .success((text, reply["seconds"] as? Double ?? 0))
        }
    }

    /// Whisper Turbo's language probabilities, highest first (Transcriber.detect with `minimumFrames`).
    func detect(_ audio: [Float], minimumFrames: Int?) -> Result<[(language: String, probability: Double)], Failure> {
        guard let (ref, done) = reference(audio) else { return .failure(.unavailable(queue.sync { lastError ?? state.rawValue })) }
        defer { done() }
        var body: [String: Any] = ["type": "detect", "audio": ref]
        if let minimumFrames { body["frames"] = minimumFrames }
        return call(body, timeout: 1.0).flatMap { reply in
            guard let probabilities = reply["probabilities"] as? [String: Double] else { return .failure(.failed("no probabilities")) }
            return .success(probabilities.map { ($0.key, $0.value) }.sorted { $0.probability > $1.probability })
        }
    }

    /// Qwen's decisions (Cleaner.decide): the fixed prefix's token ids (prefilled on the server once
    /// per connection), the user turn's ids, and per item the forced ids and the allowed digits.
    /// `tokens`: special token ids the prompt relies on; the server refuses a different tokenizer.
    func decide(prefix: [Int], tokens: [String: Int], input: [Int], items: [(forced: [Int], allowed: [Int])],
                threshold: Double, model: String? = nil) -> Result<(choices: [Int], probabilities: [[Double]], seconds: Double), Failure> {
        queue.sync { if allowed { knownPrefix = (prefix, tokens, model) } }
        var body: [String: Any] = ["type": "decide", "prefix": ServerClient.prefixHash(prefix), "input": input, "threshold": threshold,
                                   "items": items.map { ["forced": $0.forced, "allowed": $0.allowed] }]
        if let model { body["model"] = model }
        return withPrefix(prefix, tokens: tokens, model: model, body: body, timeout: 1.0 + 0.2 * Double(items.count)).flatMap { reply in
            guard let choices = reply["choices"] as? [Int], choices.count == items.count else { return .failure(.failed("no choices")) }
            return .success((choices, reply["probabilities"] as? [[Double]] ?? [], reply["seconds"] as? Double ?? 0))
        }
    }

    /// Qwen's rewrite (Cleaner.complete, Operator Dev's Sentence rewrite): greedy reply ids after the
    /// prefix (fixed prefix plus the dictation's reference line, prefilled once per dictation) and
    /// `input`, until a `stop` id or `limit` tokens.
    func rewrite(prefix: [Int], tokens: [String: Int], input: [Int], limit: Int, stop: [Int], drafts: [[Int]] = [],
                 model: String? = nil) -> Result<(tokens: [Int], seconds: Double), Failure> {
        var body: [String: Any] = ["type": "rewrite", "prefix": ServerClient.prefixHash(prefix), "input": input, "limit": limit, "stop": stop]
        if !drafts.isEmpty { body["drafts"] = drafts }
        if let model { body["model"] = model }
        // The GPU writes a token in about 10–20 ms; the margin covers a long sentence.
        return withPrefix(prefix, tokens: tokens, model: model, body: body, timeout: 1.0 + 0.03 * Double(limit)).flatMap { reply in
            guard let ids = reply["tokens"] as? [Int] else { return .failure(.failed("no tokens")) }
            return .success((ids, reply["seconds"] as? Double ?? 0))
        }
    }

    /// Sends a prefix without waiting (the rewrite's reference line while the user still talks), so
    /// the dictation's first rewrite does not prefill it.
    func prefill(prefix: [Int], tokens: [String: Int], model: String? = nil) {
        queue.async { [self] in
            let key = ServerClient.prefixHash(prefix) + (model.map { "@" + $0 } ?? "")
            guard allowed, state == .ready, !prefixes.contains(key) else { return }
            let waiter = Waiter()
            waiter.completion = { [self] result in if case .success = result { prefixes.insert(key) } }
            var body: [String: Any] = ["type": "prefix", "ids": prefix, "tokens": tokens]
            if let model { body["model"] = model }
            _ = send(body, waiter: waiter)
        }
    }

    /// `body` after its prefix: the prefix is sent first when this connection has not, and again
    /// once when the server dropped it (it keeps 16).
    private func withPrefix(_ prefix: [Int], tokens: [String: Int], model: String?, body: [String: Any],
                            timeout: TimeInterval) -> Result<[String: Any], Failure> {
        // Prefixes are prefilled per model.
        let key = ServerClient.prefixHash(prefix) + (model.map { "@" + $0 } ?? "")
        var prefixBody: [String: Any] = ["type": "prefix", "ids": prefix, "tokens": tokens]
        if let model { prefixBody["model"] = model }
        for round in 0..<2 {
            if !queue.sync(execute: { prefixes.contains(key) }) {
                // A larger model's first prefill takes longer than a decision.
                switch call(prefixBody, timeout: 4) {
                case .success: queue.sync { _ = prefixes.insert(key) }
                case .failure(let failure): return .failure(failure)
                }
            }
            let result = call(body, timeout: timeout)
            if case .failure(.failed(let why)) = result, why.hasPrefix("unknown-prefix"), round == 0 {
                queue.sync { _ = prefixes.remove(key) }
                continue
            }
            return result
        }
        return .failure(.failed("unknown-prefix"))
    }

    /// The server's prefix key: SHA-256 of the ids as little-endian int32, 32 hex digits (server/engine/operator_server/models.py).
    static func prefixHash(_ ids: [Int]) -> String {
        var data = Data(capacity: ids.count * 4)
        for id in ids { withUnsafeBytes(of: Int32(truncatingIfNeeded: id).littleEndian) { data.append(contentsOf: $0) } }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(32).description
    }

    // MARK: Helpers

    /// One endpoint from the platform. Lists are rejected, never tried in order.
    static func address(_ value: Any?) -> URL? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, !text.contains(","), !text.contains(where: { $0.isWhitespace }) else { return nil }
        let full = text.contains("://") ? text : "ws://" + text
        guard let components = URLComponents(string: full), components.host?.isEmpty == false,
              ["ws", "wss"].contains(components.scheme ?? "") else { return nil }
        return components.url
    }

    private static func object(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotConnectToHost: return "connection refused"
            case NSURLErrorTimedOut: return "no answer"
            case NSURLErrorNotConnectedToInternet: return "no network"
            case NSURLErrorCannotFindHost: return "unknown host"
            case NSURLErrorNetworkConnectionLost: return "connection lost"
            default: break
            }
        }
        return ns.localizedDescription
    }

    private func log(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data("operator-stt: server: \(text)\n".utf8))
    }
}
