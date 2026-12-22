import Foundation
import Network
import OperatorCore
import Synchronization

/// The Local API's listener: Network.framework on `127.0.0.1` only, one request per connection,
/// at most 32 requests handled at once (more get 503). Requests go to `ControlService`, which
/// answers `/status` from its lock-protected snapshot without the main actor.
///
/// Like Tauri's `Socket`, a listener that fails on its own (not `stop()`) binds the same port
/// again every 200 ms until it works or the server stops, so the API never stops by itself.
public final class ControlServer: Sendable {
    public static let maxHandlers = 32
    /// A connection that has not sent a whole request by then is closed with 408.
    public static let readTimeout: Duration = .seconds(10)

    public let service: ControlService
    private let queue = DispatchQueue(label: "com.nckrtl.operator.control", attributes: .concurrent)
    private struct State {
        var listener: NWListener?
        var stopped = false
        var port: UInt16 = 0
        var handlers = 0
    }
    private let state = Mutex(State())

    public init(service: ControlService) {
        self.service = service
    }

    /// The bound port, once started.
    public var port: UInt16 { state.withLock { $0.port } }
    /// The current listener (tests).
    var listener: NWListener? { state.withLock { $0.listener } }
    /// Requests being handled now.
    public var activeHandlers: Int { state.withLock { $0.handlers } }

    /// Binds `127.0.0.1:port` (0: any free port) and returns the bound port.
    @discardableResult
    public func start(port: UInt16) async throws(ControlError) -> UInt16 {
        let listener = try await Self.bind(port: port, queue: queue)
        let bound = listener.port?.rawValue ?? port
        let keep = state.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.listener = listener
            state.port = bound
            return true
        }
        guard keep else { listener.cancel(); throw ControlError("The Local API was turned off.") }
        attach(listener)
        return bound
    }

    /// Stops listening. Requests already received finish.
    public func stop() {
        let listener = state.withLock { state in
            state.stopped = true
            defer { state.listener = nil }
            return state.listener
        }
        listener?.cancel()
    }

    private static func parameters(port: UInt16) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        return parameters
    }

    /// A listener in the ready state, or the reason it could not bind.
    private static func bind(port: UInt16, queue: DispatchQueue) async throws(ControlError) -> NWListener {
        let listener: NWListener
        do { listener = try NWListener(using: parameters(port: port)) } catch { throw ControlError(Self.message(error, port: port)) }
        let result: Result<NWListener, ControlError> = await withCheckedContinuation { continuation in
            let once = Mutex(false)
            let finish: @Sendable (Result<NWListener, ControlError>) -> Void = { result in
                guard once.withLock({ done in defer { done = true }; return !done }) else { return }
                continuation.resume(returning: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(listener))
                case .failed(let error), .waiting(let error):
                    listener.cancel()
                    finish(.failure(ControlError(Self.message(error, port: port))))
                case .cancelled: finish(.failure(ControlError("The Local API listener was cancelled.")))
                default: break
                }
            }
            // Connections that arrive before attach() are held until it replaces the handler.
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }
        return try result.get()
    }

    private static func message(_ error: any Error, port: UInt16) -> String {
        if case NWError.posix(let code) = error, code == .EADDRINUSE { return "Port \(port) is in use by another app." }
        return "\(error)"
    }

    private func attach(_ listener: NWListener) {
        listener.newConnectionHandler = { [self] connection in accept(connection) }
        listener.stateUpdateHandler = { [self] state in
            if case .failed(let error) = state {
                FileHandle.standardError.write(Data("Local API: the listener stopped (\(error)); listening again.\n".utf8))
                listener.cancel()
                relisten(replacing: listener)
            }
        }
    }

    /// A new listener on the same port, retried until it binds or the server stops.
    func relisten(replacing old: NWListener) {
        Task.detached { [self] in
            while true {
                try? await Task.sleep(for: .milliseconds(200))
                let (stopped, port, current) = state.withLock { ($0.stopped, $0.port, $0.listener) }
                if stopped || current !== old { return }
                guard let listener = try? await Self.bind(port: port, queue: queue) else { continue }
                let keep = state.withLock { state -> Bool in
                    guard !state.stopped, state.listener === old else { return false }
                    state.listener = listener
                    return true
                }
                if keep { attach(listener) } else { listener.cancel() }
                return
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        ControlConnection(connection: connection, server: self).start(queue: queue)
    }

    /// Counts a request in; false when 32 are already being handled.
    fileprivate func enter() -> Bool {
        state.withLock { state in
            guard state.handlers < Self.maxHandlers else { return false }
            state.handlers += 1
            return true
        }
    }
    fileprivate func leave() { state.withLock { $0.handlers -= 1 } }
}

/// One connection: read one request (bounded), answer it, close.
private final class ControlConnection: @unchecked Sendable {
    // Mutated only on the connection's callbacks, which Network.framework runs one at a time.
    private let connection: NWConnection
    private let server: ControlServer
    private var buffer = Data()
    private let finished = Mutex(false)

    init(connection: NWConnection, server: ControlServer) {
        self.connection = connection
        self.server = server
    }

    func start(queue: DispatchQueue) {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled: _ = finish()
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "com.nckrtl.operator.control.connection", target: queue))
        Task { [self] in
            try? await Task.sleep(for: ControlServer.readTimeout)
            if finish() { send(ControlResponses.json(408, ["error": "Request timed out"], cors: nil)) }
        }
        receive()
    }

    /// Marks the request as answered; false when it already was.
    private func finish() -> Bool {
        finished.withLock { done in defer { done = true }; return !done }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            if let data { buffer.append(data) }
            switch HTTPRequestParser.parse(buffer) {
            case .complete(let request):
                guard finish() else { return }
                handle(request)
            case .invalid(let response):
                if finish() { send(response) }
            case .incomplete:
                if isComplete || error != nil {
                    if finish() { connection.cancel() }
                } else {
                    receive()
                }
            }
        }
    }

    private func handle(_ request: HTTPRequest) {
        guard server.enter() else {
            send(ControlResponses.json(503, ControlResponses.tooMany, cors: nil))
            return
        }
        Task { [self] in
            let response = await server.service.respond(to: request)
            server.leave()
            send(response)
        }
    }

    private func send(_ response: HTTPResponse) {
        connection.send(content: response.serialized(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }
}
