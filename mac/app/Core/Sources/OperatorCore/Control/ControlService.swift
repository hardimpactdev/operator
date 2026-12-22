import Foundation
import Synchronization

/// The Local API without sockets: the Host check, admission (token, allowed websites, the
/// prompt), CORS, routing, body checks, and the handoff to the coordinator with its deadlines.
/// `ControlServer` (OperatorPlatform) feeds it parsed requests; tests call `respond(to:)` directly.
public final class ControlService: Sendable {
    public typealias KeyboardProvider = @Sendable () -> KeyboardStatus

    /// Browser requests: the allowed websites, the prompt and recent activity.
    public let gate: OriginGate
    private struct State {
        var token = ""
        /// The port the Host header must name.
        var port = ControlConfig.defaultPort
        var handler: (any ControlHandler)?
        var keyboard: KeyboardProvider = { .unknown }
        var sequence: UInt64 = 0
        var pending: [String: ReplySlot] = [:]
        /// How long the server waits for the coordinator (tests shorten it).
        var deadline: @Sendable (DictationRequest) -> Duration = ControlTimeouts.server(for:)
    }
    private let state = Mutex(State())

    public init(gate: OriginGate = OriginGate()) {
        self.gate = gate
    }

    /// Requests without an Origin header must carry it. Empty: every such request is refused.
    public var token: String {
        get { state.withLock { $0.token } }
        set { state.withLock { $0.token = newValue } }
    }
    public var port: UInt16 {
        get { state.withLock { $0.port } }
        set { state.withLock { $0.port = newValue } }
    }
    public func setHandler(_ handler: (any ControlHandler)?) { state.withLock { $0.handler = handler } }
    /// The live keyboard state for `/status` (Tauri `keyboard::status`). Called on the request's
    /// thread; keep it cheap and thread-safe.
    public func setKeyboardProvider(_ provider: @escaping KeyboardProvider) { state.withLock { $0.keyboard = provider } }
    /// Tests: shorter server deadlines than `ControlTimeouts`.
    func setDeadline(_ deadline: @escaping @Sendable (DictationRequest) -> Duration) { state.withLock { $0.deadline = deadline } }

    /// Turning the API off: requests waiting for the coordinator get 503 "Local API disabled",
    /// and the open website prompt closes (its requests get 403).
    public func cancelPending() {
        gate.cancelPrompt()
        let slots = state.withLock { state in
            defer { state.pending = [:] }
            return Array(state.pending.values)
        }
        for slot in slots { slot.resolve(.reply(ControlReply(code: 503, ["error": "Local API disabled"]))) }
    }

    /// The status body (`GET /status`), with the live keyboard state.
    public func statusBody() -> Data {
        let (handler, keyboard) = state.withLock { ($0.handler, $0.keyboard) }
        let live = keyboard()
        guard let snapshot = handler?.statusSnapshot() else { return StatusSnapshot.startingBody(keyboard: live) }
        return snapshot.body(keyboard: live)
    }

    public func respond(to request: HTTPRequest) async -> HTTPResponse {
        let cors: String?
        switch await admit(request) {
        case .refused(let response): return response
        case .admitted(let origin): cors = origin
        }
        if request.target == "/status" && request.method == "GET" {
            return ControlResponses.response(200, body: statusBody(), cors: cors)
        }
        guard let action = ControlRoutes.dictation(request.target) else {
            return ControlResponses.json(404, ControlResponses.unknownRoute, cors: cors)
        }
        guard request.method == "POST" else { return ControlResponses.json(405, ControlResponses.usePost, cors: cors) }
        // A bounded body only; no streaming bodies or upgrades.
        if request.bodyUnread || (request.contentLength ?? 0) > HTTPLimits.body || request.header("Transfer-Encoding") != nil
            || request.header("Upgrade") != nil || request.header("Connection")?.lowercased().contains("upgrade") == true {
            return ControlResponses.json(413, ControlResponses.tooLarge, cors: cors)
        }
        guard let body = String(data: request.body, encoding: .utf8) else {
            return ControlResponses.json(400, ControlResponses.invalidBody, cors: cors)
        }
        guard case .success(let options) = ControlRoutes.parseOptions(body, for: action) else {
            return ControlResponses.json(400, ControlResponses.invalidOptions, cors: cors)
        }
        switch await dispatch(action, options: options) {
        case .reply(let reply): return ControlResponses.json(reply.code, reply.body, cors: cors)
        case .timedOut: return ControlResponses.json(DictationRequest.waits(action, session: options.session) ? 504 : 503, ControlResponses.notInTime, cors: cors)
        }
    }

    enum Admission { case admitted(cors: String?), refused(HTTPResponse) }

    /// Host check, CORS preflight and access, before routing. A request with an `Origin` header
    /// comes from a web page: it gets in when its origin is allowed (or approved in the prompt,
    /// while the request waits) or when it carries the token. A request without one (scripts,
    /// curl) needs the token.
    func admit(_ request: HTTPRequest) async -> Admission {
        let (token, port) = state.withLock { ($0.token, $0.port) }
        guard ControlRoutes.trustedHost(request, port: port) else {
            return .refused(ControlResponses.json(403, ControlResponses.wrongHost, cors: nil))
        }
        let origin = request.header("Origin")
        // Name the origin in CORS headers whenever it is a website, so a refused page can read why.
        let reflect = origin.flatMap(WebOrigin.init)?.description
        let refuse = { (refusal: OriginRefusal) -> Admission in
            .refused(ControlResponses.json(403, refusal.body(origin: origin ?? "", timeout: self.gate.timeout), cors: reflect))
        }
        if request.method == "OPTIONS" {
            let expected = request.target == "/status" ? "GET" : "POST"
            let wanted = request.header("Access-Control-Request-Method").flatMap { ControlRoutes.action(request.target, $0) }
            if ControlRoutes.action(request.target, expected) == nil {
                return .refused(ControlResponses.json(404, ControlResponses.unknownRoute, cors: nil))
            }
            guard ControlRoutes.validPreflight(request), let origin, let wanted else {
                return .refused(ControlResponses.json(403, ControlResponses.badPreflight, cors: nil))
            }
            switch await gate.admit(origin, action: wanted) {
            case .success(let allowed): return .refused(ControlResponses.json(204, .null, cors: allowed))
            case .failure(let refusal): return refuse(refusal)
            }
        }
        let withToken = ControlRoutes.authorized(request, token: token)
        let wanted = ControlRoutes.action(request.target, request.method)
        guard let origin else {
            return withToken ? .admitted(cors: nil) : .refused(ControlResponses.json(401, ControlResponses.needsToken, cors: nil))
        }
        if withToken {
            gate.noteToken(origin, action: wanted ?? "use the Local API")
            return .admitted(cors: reflect)
        }
        // Unknown routes and methods never prompt: only an allowed website learns more.
        let result = if let wanted { await gate.admit(origin, action: wanted) } else { gate.check(origin) }
        switch result {
        case .success(let allowed): return .admitted(cors: allowed)
        case .failure(let refusal): return refuse(refusal)
        }
    }

    enum Outcome: Sendable { case reply(ControlReply), timedOut }

    /// Hands the request to the coordinator and waits for its reply, at most 3 s (120 s for
    /// `stopAndWait` and a session's stop). Without a coordinator the request times out at once, as Tauri's failed emit did.
    func dispatch(_ action: DictationAction, options: ControlRoutes.Options) async -> Outcome {
        let slot = ReplySlot()
        let (request, handler, deadline) = state.withLock { state in
            state.sequence += 1
            let request = DictationRequest(id: String(state.sequence - 1), action: action, paste: options.paste, session: options.session,
                                           expires: .now + ControlTimeouts.acknowledgement)
            state.pending[request.id] = slot
            return (request, state.handler, state.deadline(request))
        }
        defer { _ = state.withLock { $0.pending.removeValue(forKey: request.id) } }
        guard let handler else { return .timedOut }
        let work = Task { slot.resolve(.reply(await handler.handleDictation(request))) }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            slot.resolve(.timedOut)
        }
        let outcome = await slot.value()
        timer.cancel()
        _ = work
        return outcome
    }
}

/// One answer, from whichever comes first: the coordinator, the deadline, or turning the API off.
final class ReplySlot: Sendable {
    private struct State {
        var outcome: ControlService.Outcome?
        var waiter: CheckedContinuation<ControlService.Outcome, Never>?
    }
    private let state = Mutex(State())

    func resolve(_ outcome: ControlService.Outcome) {
        let waiter: CheckedContinuation<ControlService.Outcome, Never>? = state.withLock { state in
            guard state.outcome == nil else { return nil }
            state.outcome = outcome
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: outcome)
    }
    func value() async -> ControlService.Outcome {
        await withCheckedContinuation { continuation in
            let ready: ControlService.Outcome? = state.withLock { state in
                if let outcome = state.outcome { return outcome }
                state.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}
