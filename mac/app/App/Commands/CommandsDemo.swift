#if DEBUG
import Foundation
import OperatorCore
import OperatorCommands

/// Fixtures in the temporary demo store. Demo actions never reach macOS.
@MainActor enum CommandsDemo {
    final class System: CommandSystem {
        func inventory(refresh: Bool) async throws -> Inventory { CommandsDemo.inventory }
        func openApp(_ appId: String) async throws {}
        func switchRoom(_ room: String) async throws -> StoredJSON { .object([:]) }
    }

    static let inventory = Inventory(apps: [
        AppChoice(id: "com.apple.Safari", name: "Safari"),
        AppChoice(id: "com.apple.TextEdit", name: "TextEdit"),
        AppChoice(id: "com.apple.Notes", name: "Notes"),
    ], displays: [DisplayChoice(id: "1", name: "Studio Display", containsPointer: true, primary: true)],
        rooms: [RoomChoice(slug: "operator", name: "Operator"), RoomChoice(slug: "orbit", name: "Orbit")])

    static func attach(_ model: AppModel, empty: Bool) {
        let commands = VoiceCommands(storage: CommandStorage(store: model.store), channel: MacDemo.Channel(), system: System())
        model.commands = commands
        commands.coordinator = model.coordinator
        model.coordinator.commandRouter = commands
        guard !empty else { return }
        let context = CommandContext(appId: "com.apple.Safari", appName: "Safari", pointerDisplayId: "1")
        var success = CommandRun(id: "demo-command-1", request: "Open Safari and move it left", context: context)
        success.plan = Plan(steps: [.activateApp(.app("com.apple.Safari")), .positionWindow(.previous, layout: .leftHalf, displayId: nil)])
        success.status = .completed; success.message = "2 steps verified"; success.milliseconds = 482
        success.steps = [
            StepRecord(id: "demo-command-1:0", step: ResolvedStep(action: .activateApp, appId: "com.apple.Safari"), started: success.created,
                       milliseconds: 124, status: .completed, outcome: Outcome(status: .success, code: "verified", message: "Safari is in front.")),
            StepRecord(id: "demo-command-1:1", step: ResolvedStep(action: .positionWindow, appId: "com.apple.Safari", layout: .leftHalf, displayId: "1"),
                       started: success.created, milliseconds: 358, status: .completed,
                       outcome: Outcome(status: .success, code: "verified", message: "Window placed on the left half of Studio Display.")),
        ]
        success.decisions = [DecisionRecord(purpose: "local_grammar", engine: "local", version: "1", milliseconds: 2,
                                            input: .string(success.request), answer: success.plan?.json)]
        commands.history.save(success)
        _ = try? commands.saveCommand(from: success, title: "Reading space")
        var failed = CommandRun(id: "demo-command-2", request: "Move Notes right", context: context, created: Date().addingTimeInterval(-1800))
        failed.plan = Plan(steps: [.positionWindow(.app("com.apple.Notes"), layout: .rightHalf, displayId: nil)])
        failed.status = .failed; failed.message = "Notes has no window to move."
        failed.steps = [StepRecord(id: "demo-command-2:0", step: ResolvedStep(action: .positionWindow, appId: "com.apple.Notes", layout: .rightHalf),
                                   started: failed.created, milliseconds: 1200, status: .failed,
                                   outcome: Outcome(status: .failed, code: "no_window", message: "Open a Notes window and try again."))]
        commands.history.save(failed)
        commands.history.save(commands.history.run(id: success.id) ?? success)
        for index in 1..<MacDemo.fixtureCopies {
            for fixture in [success, failed] {
                var run = fixture
                run.id += "-copy-\(index)"
                commands.history.save(run)
            }
        }
        _ = try? commands.triggers.add(name: "Project notes", phrases: "My notes", action: .link(url: "https://example.com/notes"))
        _ = try? commands.triggers.add(name: "Writing", phrases: "Write", action: .app(appId: "com.apple.TextEdit"))
        _ = try? commands.triggers.add(name: "My workspace", phrases: "", action: .room(slug: "operator"))
    }
}
#endif
