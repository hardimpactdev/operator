// Compiles the real ServerAccountModel with a small app boundary. No UI, Keychain or network.
import AppKit
import Observation
import OperatorCore

@MainActor @Observable final class TestCoordinator {
    var settings = DictationSettings()
    var serverStatus: ServerConnectionStatus?
}
@MainActor @Observable final class AppModel {
    var settings = Settings()
    let dictionary = DictionaryModel(store: nil)
    let coordinator = TestCoordinator()
    let server: ServerAccountModel
    init(_ server: ServerAccountModel) { self.server = server }
    var dictationSettings: DictationSettings {
        DictationSettings(settings, dictionaryEnabled: true, memoryBytes: 32 << 30, deviceToken: server.deviceToken)
    }
}
@MainActor final class SignInWindowController {
    init(account: ServerAccountModel) {}
    func show() {}
    func close() {}
}
@MainActor final class Clock: DictationClock {
    final class Timer: DictationTimer {
        var cancelled = false
        let due: Date
        let action: @MainActor () -> Void
        init(_ due: Date, _ action: @escaping @MainActor () -> Void) { self.due = due; self.action = action }
        func cancel() { cancelled = true }
    }
    var now = Date(timeIntervalSince1970: 1000)
    var timers: [Timer] = []
    func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> any DictationTimer {
        let timer = Timer(now.addingTimeInterval(seconds), action)
        timers.append(timer)
        return timer
    }
    func advance(_ seconds: Double) {
        now += seconds
        let due = timers.filter { $0.due <= now && !$0.cancelled }
        timers.removeAll { $0.due <= now || $0.cancelled }
        for timer in due { timer.action() }
    }
}
final class Transport: ServerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var status = 200
    var count: Int { lock.withLock { calls } }
    func fail(_ code: Int) { lock.withLock { status = code } }
    func send(_ request: ServerRequest) async throws -> ServerResponse {
        lock.withLock {
            calls += 1
            return ServerResponse(status: status, body: status == 200 ? ["words": [], "now": .number(Double(calls))] : nil)
        }
    }
}
@main struct Checks {
    @MainActor static func settle() async { try? await Task.sleep(for: .milliseconds(40)) }
    @MainActor static func main() async throws {
        let clock = Clock()
        let account = ServerAccountModel(clock: clock)
        let model = AppModel(account)
        let secret = MemorySecretStore()
        let tokens = DeviceTokens(store: secret)
        try tokens.save("saved-device-token")
        let transport = Transport()
        let client = ServerAccountClient(transport: transport, tokens: tokens,
                                         identity: { DeviceIdentity(key: "test", name: "Mac") })
        model.settings.server = ServerSettings(json: [
            "enabled": .bool(true), "addresses": .string("gpuhost:12330, old:12330"),
            "platform": .string("http://gpuhost:12332"), "token": .string(""),
            "account": .object(["user": .string("Nick"), "team": .string("Rivera"), "device": .string("Mac")]),
        ])
        let signedIn = model.settings.server.account
        account.attach(model, client: client)
        await settle()
        clock.advance(0.4); await settle()
        precondition(transport.count == 1 && account.lastSynced != nil, "launch pulls after Keychain read")
        model.coordinator.serverStatus = ServerConnectionStatus(state: "ready", name: "gpuhost")
        await settle(); clock.advance(0); await settle()
        precondition(transport.count == 2, "connection established pulls")
        clock.advance(599); await settle()
        precondition(transport.count == 2)
        clock.advance(1); await settle()
        precondition(transport.count == 3, "ten-minute pull")
        model.coordinator.serverStatus = ServerConnectionStatus(state: "unavailable")
        await settle(); clock.advance(600); await settle()
        precondition(transport.count == 3, "no periodic pull while disconnected")
        model.coordinator.serverStatus = ServerConnectionStatus(state: "ready")
        await settle(); clock.advance(0); await settle()
        precondition(transport.count == 4, "reconnection pulls")
        transport.fail(401)
        clock.advance(600); await settle()
        precondition(transport.count == 5 && account.syncError != nil)
        clock.advance(1); await settle()
        precondition(transport.count == 5)
        clock.advance(1); await settle()
        precondition(transport.count == 6, "retry at two seconds")
        clock.advance(4); await settle()
        precondition(transport.count == 7, "retry at four seconds")
        precondition(model.settings.server.account == signedIn && tokens.read() == "saved-device-token")
        account.platformDraft = "http://edited:12332"
        account.startSignIn() // Editing/submitting cannot replace an existing account.
        await settle()
        precondition(account.signIn == nil && transport.count == 7)
        model.settings.server.address = "edited:12330"
        transport.fail(200)
        await settle(); clock.advance(0.4); await settle()
        precondition(transport.count == 8 && account.syncError == nil)
        precondition(model.settings.server.account == signedIn && tokens.read() == "saved-device-token")
        model.settings.server.provider = .openAI
        await settle(); clock.advance(600); await settle()
        precondition(transport.count == 8 && !model.dictationSettings.server.isReady)
        model.settings.server.provider = .selfHosted
        await settle(); clock.advance(0.4); await settle()
        precondition(transport.count == 9 && model.settings.server.account == signedIn && tokens.read() == "saved-device-token")
        model.settings.server.enabled = false
        await settle(); clock.advance(600); await settle()
        precondition(transport.count == 9, "disabled server does not sync")
        model.settings.server.enabled = true
        account.signOut(); await settle()
        precondition(model.settings.server.account == nil && tokens.read() == nil)
        print("ServerAccountModel: launch, reconnect, periodic pull, disconnect, retry/backoff, recovery, edited fields, credential preservation, explicit sign-out: PASS")
    }
}
