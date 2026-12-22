import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// scripts/routine-executor.test.ts, ported by name.
@MainActor
@Suite("Sequence executor (routine-executor.test.ts)")
struct ExecutorTests {
    let inventory = Inventory(apps: [app("com.t3tools.t3code", "T3")], displays: [display("1", "Screen", pointer: true)])
    var plan: Plan { Grammar.parseLocal("Open T3 and open its browser", inventory)! }
    let ok = Outcome(status: .success, code: "verified", message: "Verified")

    @Test("sequential verification, duplicate IDs and original binding")
    func duplicates() async {
        let engine = SequenceExecutor()
        var calls: [String] = []
        let execute: StepExecutor = { step, id, _, _ in
            calls.append(id)
            #expect(step.appId == "com.t3tools.t3code")
            return ok
        }
        async let one = engine.run("same", plan: plan, inventory: inventory, context: CommandContext(), execute: execute)
        async let two = engine.run("same", plan: plan, inventory: inventory, context: CommandContext(), execute: execute)
        let (first, second) = await (one, two)
        #expect(first == second)
        #expect(first.status == .completed)
        _ = await engine.run("same", plan: plan, inventory: inventory, context: CommandContext(), execute: execute)
        #expect(calls == ["same:0", "same:1"])
    }

    @Test("whole-plan validation happens before any side effects")
    func validationFirst() async {
        var calls = 0
        let bad = Plan(steps: [plan.steps[0], .activateApp(.app("unknown.app"))])
        let result = await SequenceExecutor().run("bad", plan: bad, inventory: inventory, context: CommandContext()) { _, _, _, _ in calls += 1; return ok }
        #expect(result.status == .rejected)
        #expect(!result.attempted)
        #expect(calls == 0)
    }

    @Test("partial failure records prior success and prevents continuation")
    func partial() async {
        var calls = 0
        let result = await SequenceExecutor().run("partial", plan: Plan(steps: plan.steps + [plan.steps[0]]), inventory: inventory, context: CommandContext()) { _, _, _, _ in
            calls += 1
            return calls == 1 ? ok : Outcome(status: .failed, code: "missing", message: "Missing control")
        }
        #expect(result.status == .partial)
        #expect(result.attempted)
        #expect(calls == 2)
    }

    @Test("cancelled and superseded runs ignore late success")
    func superseded() async {
        let engine = SequenceExecutor()
        var release: CheckedContinuation<Outcome, Never>?
        var calls = 0
        let old = Task { @MainActor in
            await engine.run("old", plan: plan, inventory: inventory, context: CommandContext()) { _, _, _, _ in
                calls += 1
                return await withCheckedContinuation { release = $0 }
            }
        }
        while release == nil { await Task.yield() }
        let fresh = await engine.run("new", plan: plan, inventory: inventory, context: CommandContext()) { _, _, _, _ in ok }
        release?.resume(returning: ok)
        #expect(await old.value.status == .cancelled)
        #expect(calls == 1)
        #expect(fresh.status == .completed)
    }

    @Test("native rejection is still an attempted action, not permission to paste")
    func nativeRejection() async {
        struct Lost: Error, LocalizedError { var errorDescription: String? { "transport lost" } }
        let result = await SequenceExecutor().run("error", plan: plan, inventory: inventory, context: CommandContext()) { _, _, _, _ in throw Lost() }
        #expect(result.status == .failed)
        #expect(result.attempted)
        #expect(result.steps.count == 1)
    }

    @Test("cross-app references retain prior verified focus as a separate precondition")
    func crossApp() async {
        var inv = inventory
        inv.apps.append(app("test.claude", "Claude"))
        let p = Grammar.parseLocal("Open T3 then move this app right", inv)!
        var seen: [[String?]] = []
        let result = await SequenceExecutor().run("targets", plan: p, inventory: inv, context: context("test.claude")) { step, _, _, previous in
            seen.append([step.appId, previous])
            return ok
        }
        #expect(result.status == .completed)
        #expect(seen == [["com.t3tools.t3code", "test.claude"], ["test.claude", "com.t3tools.t3code"]])
    }
}

/// scripts/routine-history.test.ts, ported by name.
@MainActor
@Suite("Command history (routine-history.test.ts)")
struct HistoryTests {
    @Test("bounded command history survives reader reload and masks common credentials")
    func bounded() {
        let storage = CommandStorage(values: [:])
        let history = CommandHistoryModel(storage: storage)
        for i in 0..<105 { history.save(CommandRun(id: String(i), request: "open t3", context: CommandContext())) }
        let reloaded = CommandHistoryModel(storage: storage)
        #expect(reloaded.runs.count == 100)
        #expect(reloaded.runs.first?.id == "104")
        var run = CommandRun(id: "105", request: "api_key=hidden", context: CommandContext())
        run.decisions.append(DecisionRecord(purpose: "test", engine: "laya", version: "v3", milliseconds: 4,
                                            input: json(#"{"password":"secret","text":"Bearer abcdef"}"#)))
        history.save(run)
        let log = CommandHistory.diagnostic(CommandHistoryModel(storage: storage).runs[0])
        #expect(!log.contains("hidden"))
        #expect(!log.contains("abcdef"))
        #expect(CommandHistory.sanitize(json(#"{"html":"private","screenshot":"pixels"}"#)) == json(#"{"html":"[redacted]","screenshot":"[redacted]"}"#))
        history.clear()
        #expect(CommandHistoryModel(storage: storage).runs.isEmpty)
    }

    @Test("a run left in progress by an earlier launch reads back cancelled")
    func staleActive() {
        let storage = CommandStorage(values: [:])
        let history = CommandHistoryModel(storage: storage)
        for (id, status) in [("p", CommandRun.Status.preview), ("r", .running), ("l", .planning), ("d", .completed)] {
            var run = CommandRun(id: id, request: "open safari", context: CommandContext())
            run.status = status
            history.save(run)
        }
        #expect(history.runs.filter(\.status.isActive).count == 3)
        let reloaded = CommandHistoryModel(storage: storage)
        #expect(reloaded.runs.map(\.status) == [.completed, .cancelled, .cancelled, .cancelled])
        #expect(CommandHistoryModel(storage: storage).runs.map(\.status) == [.completed, .cancelled, .cancelled, .cancelled])
    }

    @Test("records from the removed Laya and Jev routers still read and render")
    func legacy() throws {
        var legacy = CommandRun(id: "legacy", request: "T three.", context: context("com.t3tools.t3code", name: "T3 Code"))
        legacy.status = .completed
        legacy.message = "Laya · Open T3 Code"
        legacy.decisions = [
            DecisionRecord(purpose: "command_route", invocation: true, engine: "laya", version: "operator-laya-v3", milliseconds: 54, input: json(#"{"text":"T three."}"#),
                           answer: json(#"{"answers":{"operation":{"choice":"open"}}}"#)),
            DecisionRecord(purpose: "route_outcome", engine: "laya", version: "existing-command-route", milliseconds: 60, input: json("{}"),
                           answer: json(#"{"action":"open_app","app_id":"com.t3tools.t3code"}"#)),
            DecisionRecord(purpose: "command_route", invocation: true, engine: "jev", version: "website-questions-v1", milliseconds: 900, input: json("{}"),
                           reason: "Dictation: Jev request timed out"),
        ]
        let storage = CommandStorage(values: [CommandHistory.storageKey: .array([legacy.json])])
        let run = try #require(CommandHistoryModel(storage: storage).runs.first)
        #expect(run.decisions.map(\.engine) == ["laya", "laya", "jev"])
        let counts = CommandHistory.invocationCounts(run)
        #expect(counts.inferenceAttempts == 2 && counts.remoteAttempts == 1 && counts.localAttempts == 1)
        #expect(StepView.visibleSteps(run).isEmpty)
        #expect(CommandHistory.diagnostic(run).contains("operator-laya-v3"))
    }

    @Test("a run written here reads back unchanged")
    func roundTrip() throws {
        var run = CommandRun(id: "r", request: "Open T3 left", context: context("com.apple.Notes", name: "Notes", display: "1"))
        run.plan = Plan(steps: [.activateApp(.app("com.t3tools.t3code")), .positionWindow(.previous, layout: .leftHalf, displayId: nil)])
        run.status = .completed
        run.steps = [StepRecord(id: "r:0", contract: Contracts.contract(.activateApp), step: ResolvedStep(action: .activateApp, appId: "com.t3tools.t3code"),
                                started: run.created, milliseconds: 12, status: .completed,
                                outcome: Outcome(status: .success, code: "app_focused", message: "Verified", evidence: json(#"{"appVersion":"1.0"}"#)))]
        run.routineId = "x"
        run.routineVersion = 2
        let back = CommandHistory.read(try CommandHistory.kept([run]))
        #expect(back == [run])
    }
}

/// scripts/routine-prepare.test.ts, ported by name.
@MainActor
@Suite("Preparation (routine-prepare.test.ts)")
struct PrepareTests {
    let inv = Inventory(apps: [app("com.t3tools.t3code", "T3")], displays: [display("1", "Screen", pointer: true)])

    func prepare(_ run: inout CommandRun, _ planner: CommandPlanner?, cancelled: @escaping () -> Bool = { false }) async throws -> Plan? {
        try await CommandPreparation.prepare(&run, inv, saved: [], planner: planner, cancelled: cancelled).plan
    }
    func answer(_ plan: String) -> PlannerAnswer {
        PlannerAnswer(plan: json(plan), decision: DecisionRecord(purpose: "decomposition", engine: "llm", version: "1", milliseconds: 1, input: .null))
    }

    @Test("local compound avoids planner; unsupported adapter validates before actions")
    func localCompound() async throws {
        var calls = 0
        var r = CommandRun(id: "1", request: "Open T3 and open its browser", context: CommandContext())
        let plan = try await prepare(&r) { _, _ in calls += 1; throw CommandError("") }
        #expect(plan?.steps.count == 2)
        #expect(calls == 0)
    }

    @Test("late planner completion after cancellation cannot produce a plan")
    func lateCompletion() async throws {
        var cancel = false
        var r = CommandRun(id: "2", request: "Bring T3 up and reveal its browser", context: CommandContext())
        let plan = try await prepare(&r, { _, _ in
            cancel = true
            return answer(#"{"version":1,"steps":[{"action":"activate_app","target":{"kind":"app","appId":"com.t3tools.t3code"}}]}"#)
        }, cancelled: { cancel })
        #expect(plan == nil)
    }

    @Test("malformed, unsupported and unavailable planner outputs fail closed and log errors")
    func failClosed() async {
        for plan in [#"{"version":1,"steps":[{"action":"shell"}]}"#, #"{"version":1,"steps":[{"action":"activate_app","target":{"kind":"app","appId":"missing.app"}}]}"#] {
            var r = CommandRun(id: "3", request: "Bring up T3 and its browser", context: CommandContext())
            await #expect(throws: (any Error).self) { try await prepare(&r) { _, _ in answer(plan) } }
            #expect(r.decisions.contains { $0.purpose == "decomposition" })
        }
        var r = CommandRun(id: "4", request: "Bring T3 up and show browser", context: CommandContext())
        await #expect(throws: CommandError("timeout")) { try await prepare(&r) { _, _ in throw CommandError("timeout") } }
        #expect(r.decisions.last?.reason == "timeout")
    }

    @Test("planner abstention is preserved")
    func abstention() async throws {
        var r = CommandRun(id: "5", request: "Don't open T3 and its browser", context: CommandContext())
        #expect(try await prepare(&r) { _, _ in answer(#"{"version":1,"steps":[]}"#) } == nil)
    }

    @Test("planner must preserve explicit current references and cannot expand its action schema")
    func plannerSchema() {
        #expect(throws: CommandError("Planner did not preserve the recording-start app reference")) {
            try CommandPreparation.validatePlannerPlan(json(#"{"version":1,"steps":[{"action":"activate_app","target":{"kind":"app","appId":"com.t3tools.t3code"}},{"action":"position_window","target":{"kind":"previous"},"layout":"bottom_half"}]}"#),
                                                       request: "Activate T3 and shift this app into the bottom half")
        }
        #expect(throws: CommandError("Planner returned an unsupported operation")) {
            try CommandPreparation.validatePlannerPlan(json(#"{"version":1,"steps":[{"action":"kill_app","target":{"kind":"current"}}]}"#), request: "kill this app")
        }
    }

    @Test("short tiling directions prepare without a model request")
    func shortTiling() async throws {
        for phrase in ["Right", "Top-right"] {
            var calls = 0
            var run = CommandRun(id: "short-tiling", request: phrase, context: context("com.t3tools.t3code", display: "1"))
            let plan = try await prepare(&run) { _, _ in calls += 1; throw CommandError("must remain local") }
            #expect(plan?.steps[0].action == .positionWindow)
            #expect(calls == 0)
        }
    }
}

/// scripts/routine-skills.test.ts, ported by name.
@MainActor
@Suite("Registered controls (routine-skills.test.ts)")
struct SkillsTests {
    let inventory = Inventory(controlTrial: true, apps: [app("com.apple.clock", "Clock"), app("com.apple.calculator", "Calculator")], displays: [])
    let plan = #"{"version":2,"steps":[{"action":"activate_app","target":{"kind":"app","appId":"com.apple.clock"}},{"action":"ensure_skill","target":{"kind":"previous"},"skill":"select_tab","desired":"Stopwatch"}]}"#

    @Test("registered steps resolve previous and require an explicit trial")
    func trialRequired() throws {
        let typed = try validatePlan(json(plan))
        #expect(try resolvePlan(typed, inventory, CommandContext())[1].appId == "com.apple.clock")
        var off = inventory
        off.controlTrial = false
        #expect(resolveError(typed, off) != nil)
        #expect(rejects(plan.replacingOccurrences(of: #""version":2"#, with: #""version":1"#)))
    }

    @Test("unknown apps, desired states, coordinates and authorization cannot enter a plan")
    func noUnknowns() {
        let steps = json(plan)["steps"]!.array!
        for patch in [#"{"desired":"Start timer"}"#, #"{"skill":"click"}"#, #"{"authorized":true}"#, #"{"x":1}"#, #"{"desired":"visible"}"#] {
            let step = StoredJSON.object(steps[1].object!.merging(json(patch).object!) { $1 })
            let typed = try? validatePlan(.object(["version": .int(2), "steps": .array([steps[0], step])]))
            #expect(typed == nil || resolveError(typed, inventory) != nil, "\(patch)")
        }
    }

    @Test("current remains recording-start app and complete planner schema is checked")
    func currentApp() throws {
        let current = #"{"version":2,"steps":[{"action":"ensure_skill","target":{"kind":"current"},"skill":"sidebar","desired":"visible"}]}"#
        let checked = try CommandPreparation.validatePlannerPlan(json(current), request: "Show the sidebar in this app")
        #expect(try resolvePlan(checked, inventory, context("com.apple.calculator"))[0].appId == "com.apple.calculator")
        #expect(resolveError(try validatePlan(json(current)), inventory, context("com.apple.clock")) != nil)
        #expect(throws: CommandError.self) { try CommandPreparation.validatePlannerPlan(json(plan), request: "Show a tab in this app") }
    }

    @Test("informational requests cannot execute even when a planner returns commands")
    func informational() {
        for request in ["Tell me how to open Clock and select Stopwatch", "I usually open Calculator and show its sidebar", "Yesterday I opened Clock", "Write open Calculator"] {
            #expect(throws: CommandError.self) { try CommandPreparation.validatePlannerPlan(json(plan), request: request) }
        }
    }

    @Test("non-action gate never calls a planner or retrieves a routine")
    func nonAction() async throws {
        var run = CommandRun(id: "narration", request: "Tell me how to open Clock and select Stopwatch", context: CommandContext())
        var called = false
        let result = try await CommandPreparation.prepare(&run, inventory, saved: [], planner: { _, _ in called = true; throw CommandError("Must not call") }, cancelled: { false })
        #expect(result.plan == nil && result.routine == nil)
        #expect(!called)
        #expect(run.decisions[0].purpose == "request_kind")
    }

    @Test("standalone selection enters trial route and binds the recording-start window's app")
    func standaloneSelection() throws {
        #expect(Grammar.isCompoundOrControl("Select Alarms", controlTrial: true))
        #expect(!Grammar.isCompoundOrControl("Select Alarms", controlTrial: false))
        let plan = try #require(Grammar.parseLocal("Select Alarms", inventory))
        #expect(try resolvePlan(plan, inventory, context("com.apple.clock"))[0]
                == ResolvedStep(action: .ensureSkill, appId: "com.apple.clock", recordingWindow: true, skill: .selectTab, desired: "Alarms"))
        #expect(resolveError(plan, inventory, context("com.apple.calculator")) != nil)
        let compound = try #require(Grammar.parseLocal("Open Clock and select Stopwatch", inventory))
        #expect(compound.steps.count == 2)
        #expect(try resolvePlan(compound, inventory, context("com.apple.calculator"))[1].appId == "com.apple.clock")
        #expect(!Grammar.isCompoundOrControl("Open google.com", controlTrial: true))
    }

    @Test("open stays on app routing; unsupported local control targets try planning before action")
    func openStays() async throws {
        #expect(!Grammar.isCompoundOrControl("Open stopwatch", controlTrial: true))
        #expect(Grammar.isCompoundOrControl("Click Alarms", controlTrial: true))
        #expect(Grammar.isCompoundOrControl("Select the alarm tab", controlTrial: true))
        var selection = CommandRun(id: "select-stopwatch", request: "Select stopwatch", context: context("com.apple.calculator"))
        var calls = 0
        let result = try await CommandPreparation.prepare(&selection, inventory, saved: [], planner: { _, _ in
            calls += 1
            return PlannerAnswer(plan: json(#"{"version":2,"steps":[]}"#), decision: DecisionRecord(purpose: "decomposition", engine: "llm", version: "test", milliseconds: 0, input: .null))
        }, cancelled: { false })
        #expect(calls == 1)
        #expect(result.plan == nil)
        #expect(selection.decisions.contains { $0.purpose == "local_resolution" })
    }
}

/// scripts/routine-step-view.test.ts and routine-calibration.test.ts, ported by name.
@Suite("Step view and calibration (routine-step-view.test.ts, routine-calibration.test.ts)")
struct StepViewTests {
    @Test("step progress counts only recorded completion and already-satisfied steps")
    func progress() {
        var run = CommandRun(id: "progress", request: "Open app then position it", context: CommandContext())
        run.plan = Plan(steps: [.activateApp(.app("test")), .positionWindow(.previous, layout: .leftHalf, displayId: nil)])
        #expect(StepView.progress(run) == "0/2 steps")
        run.steps = [StepRecord(id: "1", step: ResolvedStep(action: .activateApp, appId: "test"), started: "", status: .completed)]
        #expect(StepView.progress(run) == "1/2 steps")
        run.steps.append(StepRecord(id: "2", step: ResolvedStep(action: .positionWindow, appId: "test", layout: .leftHalf), started: "", status: .failed))
        #expect(StepView.progress(run) == "1/2 steps")
        run.steps[1].status = .skipped
        #expect(StepView.progress(run) == "2/2 steps")
        run.steps[0].status = .running
        #expect(StepView.progress(run) == "1/2 steps")
        run.plan = nil; run.steps = []
        #expect(StepView.progress(run) == "0/0 steps")
    }

    @Test("failed routine preserves successful, failed and unattempted steps in order")
    func failedRoutine() {
        var run = CommandRun(id: "test", request: "Open T3 then browser then position", context: context("t3", name: "T3 Code"))
        run.plan = Plan(steps: [.activateApp(.app("t3")), .ensureControl(.previous, control: .integratedBrowser), .positionWindow(.previous, layout: .rightHalf, displayId: nil)])
        run.status = .partial
        run.steps = [
            StepRecord(id: "0", step: ResolvedStep(action: .activateApp, appId: "t3"), started: "", milliseconds: 10, status: .completed,
                       outcome: Outcome(status: .success, code: "active", message: "Active")),
            StepRecord(id: "1", step: ResolvedStep(action: .ensureControl, appId: "t3", control: .integratedBrowser), started: "", milliseconds: 20, status: .failed,
                       outcome: Outcome(status: .failed, code: "context_changed", message: "The selected thread changed.")),
        ]
        let steps = StepView.visibleSteps(run)
        #expect(steps.map(\.status) == [.completed, .failed, .notRun])
        #expect(steps[1].title == "Open integrated browser")
        #expect(steps[1].reason == "The selected thread changed.")
        #expect(steps[0].target == "T3 Code")
        #expect(steps[2].title == "Position window · right half")
        run.status = .running
        #expect(StepView.visibleSteps(run)[2].status == .waiting)
        run.status = .cancelled
        #expect(StepView.visibleSteps(run)[2].status == .notRun)
    }

    @Test("context requirements depend on action, not an app-specific thread type")
    func contextRequirements() {
        #expect(Contracts.requiredContext(.positionWindow) == [.application, .window])
        #expect(Contracts.requiredContext(.ensureControl) == [.application, .window, .content])
        #expect(Contracts.requiredContext(.quitApp) == [.application])
    }

    let base = Inventory(apps: [app("com.nckrtl.conn", "Conn"), app("com.spotify.client", "Spotify")], displays: [display("1", "Screen", pointer: true)],
                         rooms: [room("conn", "Conn"), room("spark", "Spark")])

    @Test("there is a prompt for every take")
    func prompts() {
        #expect(Calibration.hints(.room, name: "Conn").count == Calibration.takes)
        #expect(Calibration.hints(.app, name: "Conn").contains { $0.contains("Open Conn") })
    }

    @Test("prints go to a folder named after the target, safe as a path")
    func printFolders() {
        #expect(Calibration.printFolder(.room(slug: "conn")) == "room-conn")
        #expect(Calibration.printFolder(.app(appId: "com.nckrtl.conn")) == "app-com.nckrtl.conn")
        #expect(Calibration.printFolder(.room(slug: "../x y")) == "room-..-x-y")
    }

    @Test("a print match runs only when close enough, and only for a target that still exists")
    func printMatch() {
        #expect(Calibration.printPlan(PrintMatch(target: "room-conn", distance: 0.14), base)?.steps == [.switchRoom("Conn")])
        #expect(Calibration.printPlan(PrintMatch(target: "app-com.spotify.client", distance: 0.2), base)?.steps == [.activateApp(.app("com.spotify.client"))])
        #expect(Calibration.printPlan(PrintMatch(target: "room-conn", distance: Calibration.printLimit), base) == nil)
        #expect(Calibration.printPlan(PrintMatch(target: "room-gone", distance: 0.1), base) == nil)
        #expect(Calibration.printPlan(PrintMatch(target: "plain", distance: 0.1), base) == nil)
    }
}

/// The Rust tests of voice_urls.rs, rooms.rs, displays.rs and navigation.rs, ported by name.
@Suite("Web addresses, Rooms, displays and aliases (Rust tests)")
struct RustPortTests {
    @Test("spoken_domains")
    func spokenDomains() {
        for (text, url) in [("Open Open Google.com", "https://google.com/"), ("OpenGoogle.com", "https://google.com/"), ("open openai.com", "https://openai.com/"),
                            ("open Dutch Laravel foundation.com", "https://dutchlaravelfoundation.com/"), ("open Google dot com", "https://google.com/"),
                            ("Open dutchlaravelfoundation.nl in Chrome", "https://dutchlaravelfoundation.nl/")] {
            #expect(VoiceURLs.candidates(text).contains(url), "\(text): \(VoiceURLs.candidates(text))")
        }
    }

    @Test("command_is_not_part_of_domain")
    func commandNotDomain() {
        for text in ["Open Google.com", "Open Open Google.com", "OpenGoogle.com"] { #expect(VoiceURLs.candidates(text) == ["https://google.com/"], "\(text)") }
        #expect(VoiceURLs.candidates("open openai.com") == ["https://openai.com/"])
    }

    @Test("validates_schemes_and_credentials")
    func schemes() {
        #expect(VoiceURLs.validURL("javascript:alert(1)") == nil)
        #expect(VoiceURLs.validURL("file:///etc/passwd") == nil)
        #expect(VoiceURLs.validURL("https://user:pass@example.com") == nil)
        #expect(VoiceURLs.validURL("https://example.com/docs") != nil)
    }

    @Test("room_words_are_plain_names")
    func roomWords() {
        for ok in ["dlf", "dlf leden", "d.l.f", "deep work", "r&d", "o'neil", "café"] { #expect(validRoom(ok), "\(ok)") }
        for bad in ["", " dlf", "dlf ", "--space", "-x", "dlf\n", "dlf; rm", "a/b", String(repeating: "x", count: 81)] { #expect(!validRoom(bad), "\(bad)") }
    }

    @Test("reads_rooms_results")
    func roomsResults() throws {
        #expect(try Rooms.parseResult(stdout: #"{"version":1,"status":"completed","room":"dlf","message":"Entered DLF"}"#, stderr: "")["status"]?.string == "completed")
        #expect(try Rooms.parseResult(stdout: #"{"version":1,"status":"partial","message":"Entered DLF with problems"}"#, stderr: "")["status"]?.string == "partial")
        #expect(throws: CommandError("Rooms: rooms: Lost the connection to Rooms.app")) { try Rooms.parseResult(stdout: "", stderr: "rooms: Lost the connection to Rooms.app") }
        #expect(throws: CommandError("Rooms answered with an unknown result version; update Operator or Rooms")) {
            try Rooms.parseResult(stdout: #"{"version":2,"status":"completed","message":"x"}"#, stderr: "")
        }
        #expect(throws: CommandError.self) { try Rooms.parseResult(stdout: #"{"version":1,"status":"weird","message":"x"}"#, stderr: "") }
        #expect(Rooms.parseList(#"[{"slug":"orbit","name":"Orbit","aliases":["o",3]},{"slug":5}]"#) == [room("orbit", "Orbit", ["o"])])
    }

    @Test("pointer_uses_appkit_points_and_unambiguous_edges")
    func pointerEdges() {
        func inside(_ px: Double, _ py: Double, _ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Bool {
            MacCommandSystem.pointerInFrame(CGPoint(x: px, y: py), CGRect(x: x, y: y, width: w, height: h))
        }
        #expect(inside(-100, 100, -2560, 0, 2560, 1440))
        #expect(!inside(0, 100, -2560, 0, 2560, 1440))
        #expect(inside(0, 100, 0, 0, 1512, 982))
        #expect(inside(100, 1100, 0, 982, 3008, 1692))
        #expect(!inside(100, 1100, 0, 0, 1512, 982))
    }

    @Test("aliases_are_scoped_to_the_known_installed_bundle")
    func aliases() {
        #expect(AppAliases.aliases("com.t3tools.t3code").contains("D3"))
        #expect(AppAliases.aliases("com.nckrtl.conn").contains("D3"))
        #expect(AppAliases.aliases("unknown").isEmpty)
    }
}
