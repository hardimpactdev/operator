import Foundation
import OperatorCore
@testable import OperatorCommands

/// The fakes of scripts/warmup.test.tsx for commands: a helper channel that records every request
/// and answers operator-native's command actions, a manual clock, and a fake macOS side (inventory,
/// app opening, Rooms). Nothing touches the real desktop.

@MainActor
final class FakeChannel: HelperChannel {
    struct Sent { var engine: HelperEngine; var command: HelperJSON }
    var sent: [Sent] = []
    /// Answers each command action with this outcome (`navigationOutcome`); nil answers nothing.
    var navigationOutcome: HelperJSON? = ["status": "success", "code": "app_focused", "message": "Verified"]
    var answer: ((HelperEvent) -> Void)?

    func send(_ engine: HelperEngine, line: String) throws {
        let command = try HelperJSON.parse(line)
        sent.append(Sent(engine: engine, command: command))
        let actions = ["ensureAppControl", "positionNavigationWindow", "openNavigationURL", "manageNavigationApp", "openLink"]
        if engine == .native, let action = command["action"]?.string, actions.contains(action), let outcome = navigationOutcome?.object,
           let id = command["requestId"]?.string {
            Task { @MainActor [weak self] in
                self?.answer?(HelperEvent("navigationPositioned", engine: .native, outcome.merging(["requestId": .string(id)]) { $1 }))
            }
        }
    }
    func restart(_ engine: HelperEngine) { restarts.append(engine) }
    func retry(_ engine: HelperEngine) throws {}
    var restarts: [HelperEngine] = []

    func commands(_ action: String) -> [HelperJSON] { sent.filter { $0.command["action"]?.string == action }.map(\.command) }
}

@MainActor
final class ManualClock: DictationClock {
    final class Timer: DictationTimer {
        var due: Date
        var action: (@MainActor () -> Void)?
        init(due: Date, action: @escaping @MainActor () -> Void) { self.due = due; self.action = action }
        func cancel() { action = nil }
    }
    var now = Date(timeIntervalSince1970: 1_791_000_000)
    private var timers: [Timer] = []

    func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> any DictationTimer {
        let timer = Timer(due: now.addingTimeInterval(seconds), action: action)
        timers.append(timer)
        return timer
    }

    func advance(_ seconds: Double) {
        let end = now.addingTimeInterval(seconds)
        while let next = timers.filter({ $0.action != nil && $0.due <= end }).min(by: { $0.due < $1.due }) {
            now = max(now, next.due)
            let action = next.action
            next.action = nil
            action?()
        }
        now = end
    }
}

@MainActor
final class FakeKeys: PasteKeySending {
    func sendPaste() throws {}
    func sendReturn() throws {}
}

@MainActor
final class FakeRuns: DictationRunSink {
    var runs: [DictationRunRecord] = []
    func save(_ run: DictationRunRecord) { runs = [run] + runs.filter { $0.id != run.id } }
    func setDelivery(_ delivery: DictationDelivery, forRun id: String) {
        if let index = runs.firstIndex(where: { $0.id == id }) { runs[index].delivery = delivery }
    }
    var previousLanguage: String? { nil }
}

/// The macOS side: warmup.test.tsx's `routine_inventory`, `open_navigation_app` and `switch_room`.
@MainActor
final class FakeSystem: CommandSystem {
    var inventory = Inventory(apps: [app("com.t3tools.t3code", "T3 Code", ["T3", "D3", "T3 Code", "D3 Code"])],
                              displays: [display("1", "Test", pointer: true, primary: true, builtin: true, x: 0, y: 0, width: 1512, height: 982),
                                         display("2", "Pro Display XDR", primary: false, builtin: false, x: 1512, y: 0, width: 3008, height: 1692)],
                              rooms: [room("orbit", "Orbit")])
    var inventoryFails = false
    /// Holds inventory answers until `release()` (`inventoryGate`).
    var holds = false
    private var gate: [CheckedContinuation<Void, Never>] = []
    var inventories = 0
    var opened: [String] = []
    var rooms: [String] = []
    /// Every call in order: "inventory", "open:<id>", "room:<words>".
    var calls: [String] = []

    func inventory(refresh: Bool) async throws -> Inventory {
        inventories += 1
        calls.append("inventory")
        if holds { await withCheckedContinuation { gate.append($0) } }
        if inventoryFails { throw CommandError("Inventory unavailable") }
        return inventory
    }
    func release() { holds = false; gate.forEach { $0.resume() }; gate = [] }

    func openApp(_ appId: String) async throws {
        opened.append(appId)
        calls.append("open:\(appId)")
    }

    func switchRoom(_ room: String) async throws -> StoredJSON {
        rooms.append(room)
        calls.append("room:\(room)")
        return .object(["version": .int(1), "status": .string("completed"), "room": .string(room), "message": .string("Entered \(room)")])
    }
}

/// The real coordinator and the real command router, with the fakes.
@MainActor
final class CommandHarness {
    let channel = FakeChannel()
    let clock = ManualClock()
    let runs = FakeRuns()
    let system = FakeSystem()
    let storage = CommandStorage(values: [:])
    let coordinator: DictationCoordinator
    let voice: VoiceCommands
    var replies: [String: DictationControlResult] = [:]

    init() {
        var counter = 0
        coordinator = DictationCoordinator(channel: channel, clock: clock, keys: FakeKeys(), runs: runs, words: StaticWordSource(),
                                           makeID: { counter += 1; return "r\(counter)" })
        voice = VoiceCommands(storage: storage, channel: channel, system: system, clock: clock, now: { [clock] in clock.now })
        coordinator.commandRouter = voice
        voice.coordinator = coordinator
        channel.answer = { [weak self] event in self?.deliver(event) }
        coordinator.launch()
    }

    var c: DictationCoordinator { coordinator }

    /// A helper event, as the app's pump delivers it: the command router, then the coordinator.
    func deliver(_ event: HelperEvent) {
        voice.handle(event)
        coordinator.handle(event)
    }
    func emit(_ type: String, _ fields: [String: HelperJSON] = [:], _ engine: HelperEngine = .native) {
        deliver(HelperEvent(type, engine: engine, fields))
    }
    func gesture(_ gesture: DictationGesture) { coordinator.gesture(gesture) }

    @discardableResult
    func control(_ action: String, id: String? = nil, paste: Bool = false) -> DictationControlResult? {
        if action == "stopAndWait" {
            let key = id ?? action
            coordinator.stopAndWait { [weak self] in self?.replies[key] = $0 }
            return replies[key]
        }
        let result = coordinator.control(DictationControlAction(rawValue: action)!, paste: paste)
        replies[id ?? action] = result
        return result
    }

    func loaded() { emit("loaded", ["model": "cohere-transcribe", "detector": "none", "seconds": 3], .speech) }
    func audio() { emit("audio", ["samples": 16000, "recorded": true, "duration": 1]) }
    func result(_ requestId: String, _ text: String, _ extra: [String: HelperJSON] = [:]) {
        emit("result", ["requestId": .string(requestId), "model": "cohere-transcribe", "text": .string(text)].merging(extra) { $1 }, .speech)
    }
    func commands(_ action: String) -> [HelperJSON] { channel.commands(action) }
    func feedback() -> [String] { commands("feedback").compactMap { $0["state"]?.string } }
    var transcribeID: String { commands("transcribe").last?["requestId"]?.string ?? "" }

    /// `hotkeyResult`: the model loaded, a recording by `gesture`, stopped, and its result.
    @discardableResult
    func hotkeyResult(_ text: String = "Open Chrome", gesture: DictationGesture = .command, context: HelperJSON? = nil) -> String {
        loaded()
        coordinator.gesture(gesture)
        emit("recording", context.map { ["navigationContext": $0] } ?? [:])
        control("stop")
        audio()
        let id = transcribeID
        result(id, text)
        return id
    }

    /// Lets main-actor tasks (routing, steps, verification) run.
    func settle() async { for _ in 0..<60 { await Task.yield() } }

    /// The command history's run for a request.
    func run(_ id: String) -> CommandRun? { voice.history.run(id: id) }
    func native(_ action: String) -> [HelperJSON] { commands(action) }
}
