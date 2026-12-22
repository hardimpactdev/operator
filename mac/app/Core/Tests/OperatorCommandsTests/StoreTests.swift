import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// scripts/routine-store.test.ts, ported by name. Each test starts with empty storage, as the
/// TypeScript `beforeEach` did.
@MainActor
@Suite("Saved commands (routine-store.test.ts)")
struct StoreTests {
    let inventory = Inventory(apps: [app("com.t3tools.t3code", "T3 Code", ["t3"]), app("test.claude", "Claude")],
                              displays: [display("1", "Monitor", pointer: true)])
    let model = SavedCommandsModel(storage: CommandStorage(values: [:]))

    func run(_ request: String = "Open T3 and move it to the right", _ id: String = "one") -> CommandRun {
        var r = CommandRun(id: id, request: request, context: CommandContext())
        r.plan = Grammar.parseLocal(request, inventory)
        r.status = .completed
        r.steps = (r.plan?.steps ?? []).indices.map { i in
            StepRecord(id: "\(id):\(i)", step: ResolvedStep(action: .activateApp, appId: "com.t3tools.t3code"), started: r.created, milliseconds: 1,
                       status: .completed, outcome: Outcome(status: .success, code: "verified", message: "verified"))
        }
        return r
    }
    func match(_ query: String, _ inventory: Inventory? = nil) -> SavedCommandMatch { model.match(query, inventory ?? self.inventory, CommandContext()) }
    func record(_ id: String, _ version: Int, _ run: CommandRun) { try? model.recordOutcome(id: id, version: version, run: run) }
    var items: [SavedCommand] { model.items }

    @Test("only all verified steps can be saved; reload and duplicate save retain provenance")
    func onlyVerified() throws {
        var r = run()
        let saved = try model.save(r)
        #expect(try model.save(r).id == saved.id)
        #expect(items.count == 1)
        r.status = .partial
        #expect(throws: CommandError.self) { try model.save(r) }
        r.status = .completed
        r.steps.removeLast()
        #expect(throws: CommandError.self) { try model.save(r) }
    }

    @Test("title score never authorizes extra, missing, reordered or wrong-app actions")
    func titleScore() throws {
        try model.save(run())
        #expect(match("Open T3 then align it right").routine != nil)
        for query in ["Open T3", "Open Claude and move it to the right", "Open T3 and move it left", "Move T3 right then open T3",
                      "Don't open T3 and move it to the right", "I said open T3 and move it to the right"] {
            #expect(match(query).routine == nil, "\(query)")
        }
    }

    @Test("unique named routine works, ambiguous names abstain, renamed verified request survives")
    func uniqueNames() throws {
        let r = try model.save(run())
        try model.rename(id: r.id, to: "Prepare coding workspace")
        #expect(match("prepare coding workspace").routine?.id == r.id)
        #expect(match(run().request).routine?.id == r.id)
        let other = try model.save(run("Open Claude and move it left", "two"), title: "Prepare coding workspace")
        #expect(match("prepare coding workspace").routine == nil)
        model.markWrong(id: other.id)
        #expect(match("prepare coding workspace").routine?.id == r.id)
    }

    @Test("parameters validate inventory, layout, slots and missing values before execution")
    func parameters() throws {
        var r = try model.save(run())
        r.parameters = [CommandParameter(name: "app", kind: .app, steps: [0, 1]), CommandParameter(name: "side", kind: .layout, steps: [1])]
        #expect(try model.bind(r, values: ["app": "test.claude", "side": "left_half"], inventory: inventory, context: CommandContext()).steps[0].target == .app("test.claude"))
        for values in [["app": "missing.app", "side": "left_half"], ["app": "test.claude", "side": "infinite"], ["app": "test.claude"],
                       ["app": "test.claude", "side": "left_half", "evil": "x"]] {
            #expect(throws: CommandError.self) { try model.bind(r, values: values, inventory: inventory, context: CommandContext()) }
        }
    }

    @Test("edits reset eligibility; corrected and failed runs suspend reuse; duplicates do not inflate success")
    func edits() throws {
        let r = try model.save(run())
        record(r.id, 1, run())
        #expect(items[0].successes == 1)
        var next = run("Open T3 and move it to the right", "two")
        next.status = .failed
        record(r.id, 1, next)
        #expect(items[0].enabled == false)
        try model.revise(id: r.id, plan: Grammar.parseLocal("Open Claude", inventory)!, parameters: [])
        #expect(items[0].successes == 0)
        #expect(items[0].version == 2)
    }

    @Test("repeated successes without observed state diversity never promote")
    func noDiversity() throws {
        let r = try model.save(run())
        record(r.id, 1, run("Open T3 and move it to the right", "two"))
        record(r.id, 1, run("Open T3 and move it to the right", "three"))
        #expect(throws: CommandError.self) { try model.useFixedSteps(id: r.id) }
    }

    @Test("malformed stored plans are ignored and execution data is never truncated")
    func malformed() throws {
        let storage = CommandStorage(values: [SavedCommands.storageKey: json(#"[{"schema":1,"id":"bad","parameters":[],"sourceRequests":[],"provenance":[],"plan":{}}]"#)])
        #expect(SavedCommandsModel(storage: storage).items.isEmpty)
        let r = try model.save(run())
        try model.store([r])
        #expect(items[0].plan == r.plan)
    }

    @Test("named parameters bind explicit voice values and reject absent or ambiguous values")
    func namedParameters() throws {
        var parameterized = try model.save(run())
        parameterized.title = "Arrange an app"
        parameterized.parameters = [CommandParameter(name: "app", kind: .app, steps: [0, 1]), CommandParameter(name: "side", kind: .layout, steps: [1])]
        try model.store([parameterized])
        let found = match("Arrange an app with app Claude and side left")
        #expect(found.plan?.steps[0].target == .app("test.claude"))
        if case .positionWindow(_, let layout, _) = found.plan?.steps[1] { #expect(layout == .leftHalf) } else { Issue.record("no placement") }
        #expect(match("Arrange an app").routine == nil)
        #expect(match("Arrange an app with app missing and side left").routine == nil)
    }

    @Test("deterministic promotion needs distinct verified states and rejects app version operator")
    func promotion() throws {
        var a = run()
        for i in a.steps.indices { a.steps[i].outcome?.evidence = json(#"{"appVersion":"1","initialState":{"visible":false}}"#) }
        let r = try model.save(a)
        var b = run("Open T3 and move it to the right", "two")
        for i in b.steps.indices { b.steps[i].outcome?.evidence = json(#"{"appVersion":"1","initialState":{"visible":true}}"#) }
        record(r.id, 1, b)
        var c = b
        c.id = "three"
        record(r.id, 1, c)
        try model.useFixedSteps(id: r.id)
        #expect(items[0].mode == .deterministic)
        func versioned(_ version: String) -> Inventory { var i = inventory; i.apps = i.apps.map { var a = $0; a.version = version; return a }; return i }
        #expect(match(a.request, versioned("1")).routine != nil)
        #expect(match(a.request, versioned("2")).routine == nil)
    }

    @Test("a failed routine cannot bypass reverification through Enable")
    func noBypass() throws {
        let saved = try model.save(run())
        var failure = run("Open T3 and move it to the right", "failed")
        failure.status = .partial
        record(saved.id, 1, failure)
        #expect(throws: CommandError("Run this command once before turning it on")) { try model.setEnabled(id: saved.id, true) }
        var success = run("Open T3 and move it to the right", "verified-again")
        success.source = .test
        record(saved.id, 1, success)
        #expect(items[0].enabled == true)
        #expect(items[0].needsVerification == false)
    }

    @Test("original provenance survives bounded run retention")
    func provenance() throws {
        let saved = try model.save(run())
        for i in 0..<105 { record(saved.id, 1, run("Open T3 and move it to the right", "later-\(i)")) }
        #expect(items[0].provenance.count == 100)
        #expect(items[0].provenance.first == "one")
        #expect(items[0].provenance.last == "later-104")
    }

    @Test("a saved request colliding with a different explicit name never picks the first task list")
    func collision() throws {
        try model.save(run())
        var list = items
        list[0].sourceRequests = ["coding workspace"]
        try model.store(list)
        try model.save(run("Open Claude and move it left", "two"), title: "Coding workspace")
        #expect(match("Coding workspace").routine == nil)
    }

    @Test("verified execution does not erase an interpretation correction or count as failure")
    func correction() throws {
        let saved = try model.save(run())
        model.markWrong(id: saved.id)
        var success = run("Open T3 and move it to the right", "corrected-test")
        success.source = .test
        record(saved.id, 2, success)
        #expect(items[0].successes == 2)
        #expect(items[0].failures == 0)
        #expect(items[0].corrected == true)
        #expect(items[0].enabled == false)
        #expect(throws: CommandError("Edit the steps and run it once before turning it back on")) { try model.setEnabled(id: saved.id, true) }
        try model.revise(id: saved.id, plan: Grammar.parseLocal("Open Claude and move it left", inventory)!, parameters: [])
        var revised = run("Open Claude and move it left", "revised")
        revised.source = .test
        record(saved.id, 3, revised)
        #expect(items[0].corrected == false)
        #expect(items[0].enabled == true)
    }

    @Test("saved routines switch rooms, with the room as an explicit parameter")
    func rooms() throws {
        let request = "Room DLF and open T3"
        var r = CommandRun(id: "room", request: request, context: CommandContext())
        r.plan = Grammar.parseLocal(request, inventory)
        r.status = .completed
        r.steps = [
            StepRecord(id: "room:0", step: ResolvedStep(action: .switchRoom, appId: "com.nckrtl.rooms", room: "dlf"), started: r.created, milliseconds: 1,
                       status: .completed, outcome: Outcome(status: .success, code: "room_completed", message: "Entered DLF")),
            StepRecord(id: "room:1", step: ResolvedStep(action: .activateApp, appId: "com.t3tools.t3code"), started: r.created, milliseconds: 1,
                       status: .completed, outcome: Outcome(status: .success, code: "verified", message: "verified")),
        ]
        let saved = try model.save(r)
        #expect(match(request).routine?.id == saved.id)
        #expect(match("Room Deep Work and open T3").routine == nil)
        try model.rename(id: saved.id, to: "Morning")
        var withRoom = items[0]
        withRoom.parameters = [CommandParameter(name: "room", kind: .room, steps: [0])]
        try model.store([withRoom])
        let bound = try model.bind(items[0], values: ["room": "deep work"], inventory: inventory, context: CommandContext())
        #expect(bound.steps[0] == .switchRoom("deep work"))
        #expect(throws: CommandError("Invalid room for parameter room")) {
            try model.bind(items[0], values: ["room": "--space 2"], inventory: inventory, context: CommandContext())
        }
        var wrongSlot = items[0]
        wrongSlot.parameters = [CommandParameter(name: "room", kind: .room, steps: [1])]
        #expect(throws: CommandError.self) { try model.bind(wrongSlot, values: ["room": "dlf"], inventory: inventory, context: CommandContext()) }
        #expect(throws: CommandError.self) { try model.useFixedSteps(id: saved.id) }
    }

    // Storage round trip: the Tauri app's saved commands read back unchanged.

    @Test("saved commands written here read back the same, and the editor text parses back")
    func roundTrip() throws {
        let saved = try model.save(run())
        let again = SavedCommands.read(try SavedCommands.json(items))
        #expect(again == items)
        let text = SavedCommandsModel.editorText(saved)
        try model.revise(id: saved.id, planJSON: text.plan, parametersJSON: #"[{"name":"app","kind":"app","steps":[0,1]}]"#)
        #expect(items[0].parameters == [CommandParameter(name: "app", kind: .app, steps: [0, 1])])
        #expect(items[0].needsVerification == true)
    }
}
