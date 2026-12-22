import Foundation
@testable import OperatorCore

/// A transport that answers from a script and records every request.
final class ScriptedTransport: ServerTransport, @unchecked Sendable {
    struct Unreachable: Error {}
    private let lock = NSLock()
    private var recorded: [ServerRequest] = []
    private let answer: @Sendable (ServerRequest) throws -> ServerResponse

    init(_ answer: @escaping @Sendable (ServerRequest) throws -> ServerResponse) { self.answer = answer }

    var requests: [ServerRequest] { lock.withLock { recorded } }

    func send(_ request: ServerRequest) async throws -> ServerResponse {
        lock.withLock { recorded.append(request) }
        return try answer(request)
    }
}

extension ServerAccountClient {
    static func test(_ transport: ScriptedTransport, store: MemorySecretStore = MemorySecretStore(),
                     identity: DeviceIdentity = DeviceIdentity(key: String(repeating: "a", count: 64), name: "Nick's MacBook")) -> ServerAccountClient {
        ServerAccountClient(transport: transport, tokens: DeviceTokens(store: store),
                            identity: { () throws(ServerAccountError) -> DeviceIdentity in identity })
    }
}

func response(_ status: Int, _ body: HelperJSON?) -> ServerResponse { ServerResponse(status: status, body: body) }
