import Foundation
import Observation
import OperatorCore

/// Voice commands in Operator (port of the command branches of `src/App.tsx`): the coordinator's
/// `CommandRouter`, and the models the Commands, Saved commands and Triggers pages show.
///
/// A command recording's transcript goes through `route`: the narration guard, a saved command,
/// the local grammar, then the closest calibrated target by sound. A complete plan runs step by
/// step through operator-native (never pasted once a step may have reached macOS); anything else is
/// dictation. Escape calls `cancel`: later steps stop and late results cannot act.
@MainActor @Observable
public final class VoiceCommands: CommandRouter {
    /// Settings → Commands → Use commands (`Settings.voiceCommands`).
    public var isEnabled: Bool
    public let history: CommandHistoryModel
    public let saved: SavedCommandsModel
    public let triggers: TriggersModel
    public let inventoryModel: CommandInventoryModel
    /// The command in progress (the Commands page's "Command in progress" row), until it ends.
    public private(set) var activeRun: CommandRun?

    /// The coordinator: calibration takes, test runs and the overlay. Set by the app.
    @ObservationIgnored public weak var coordinator: DictationCoordinator?
    /// A test run started (the menu-bar panel then opens on Commands).
    @ObservationIgnored public var onActivity: (() -> Void)?
    /// The online planner; used only while `Skills.onlinePlanner` is on (it is off).
    @ObservationIgnored public var planner: CommandPlanner?

    @ObservationIgnored let system: CommandSystem
    @ObservationIgnored let actions: NativeCommandActions
    @ObservationIgnored let sequence: SequenceExecutor
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored private var active: ActiveCommand?
    /// The command pasted as dictation, until its paste ends (Escape still marks it cancelled).
    @ObservationIgnored private var fallbackID: String?
    @ObservationIgnored private var previewGeneration = 0
    @ObservationIgnored private var previewBox: ActiveCommand?

    public init(storage: CommandStorage, channel: HelperChannel, system: CommandSystem, clock: DictationClock = SystemDictationClock(),
                now: @escaping () -> Date = Date.init, enabled: Bool = true) {
        isEnabled = enabled
        self.system = system
        self.now = now
        history = CommandHistoryModel(storage: storage)
        saved = SavedCommandsModel(storage: storage, now: now)
        triggers = TriggersModel(storage: storage)
        inventoryModel = CommandInventoryModel()
        actions = NativeCommandActions(channel: channel, system: system, clock: clock)
        sequence = SequenceExecutor(now: now)
        inventoryModel.commands = self
        triggers.changed = { [weak self] items in self?.inventoryModel.triggersChanged(items) }
    }

    // MARK: Inventory

    /// What commands can reach, with your triggers (`routine_inventory` + `withTrial`).
    public func inventory(refresh: Bool = false) async throws -> Inventory {
        Skills.withTrial(try await system.inventory(refresh: refresh), triggers: triggers.items)
    }

    /// The inventory for one request: with its spoken web address candidates (`commandInventory`).
    func commandInventory(_ text: String) async throws -> Inventory {
        var inventory = try await inventory()
        inventory.urls = VoiceURLs.candidates(text)
        return inventory
    }

    /// "This app" for Try a command and saved-command runs: the last recording's app.
    public var lastContext: CommandContext { CommandContext(navigationContext: coordinator?.lastNavigationContext) }

    // MARK: Helper events

    /// Every helper event: step verifications, and the end of a command's fallback paste.
    public func handle(_ event: HelperEvent) {
        if actions.handle(event) { return }
        guard let fallback = fallbackID else { return }
        switch event.kind {
        case .pasted, .pasteSkipped, .pasteFailed, .error:
            if event.requestId == fallback { endFallback() }
        case .exited:
            if event.engine == .native { endFallback() }
        default: break
        }
    }

    private func endFallback() {
        if let box = active, box.run.id == fallbackID { setActive(nil) }
        fallbackID = nil
    }

    // MARK: CommandRouter

    public func route(_ command: CommandTranscript, isCancelled: @escaping @MainActor () -> Bool) async -> CommandOutcome {
        let started = now()
        fallbackID = nil
        let context = CommandContext(navigationContext: command.navigationContext)
        let box = ActiveCommand(CommandRun(id: command.requestId, request: command.text, context: context, created: started))
        box.run.decisions.append(DecisionRecord(
            purpose: "speech_recognition", engine: command.model.isEmpty ? "unknown" : command.model, version: "1",
            milliseconds: Int((command.seconds * 1000).rounded()), input: .object(["mode": .string("routine")]),
            answer: .object(["model": .string(command.model), "duration": .double(command.duration)])))
        setActive(box)
        save(box)
        func record(_ status: CommandRun.Status, _ message: String) {
            box.run.status = status
            box.run.message = message
            box.run.milliseconds = milliseconds(from: started, to: now())
            save(box)
            if !(status == .running || status == .planning), active === box { setActive(nil) }
        }
        let cancelledText = "Command cancelled"
        do {
            let inventory = try await commandInventory(command.text)
            if isCancelled() { return .executed(message: cancelledText) }
            // The online planner (off) would see only compound or control requests and saved names.
            let planner = Skills.onlinePlanner && (Grammar.isCompoundOrControl(command.text, controlTrial: Skills.controlTrial) || saved.hasName(command.text))
                ? self.planner : nil
            let prepared = try await prepare(box, inventory, planner: planner, cancelled: isCancelled)
            if isCancelled() { return .executed(message: cancelledText) }
            var plan = prepared.plan
            // No rule matched the words: the closest calibrated target by sound, when close enough.
            if plan == nil, !Contracts.nonActionRequest(command.text), let match = PrintMatch(command.prints) {
                let byPrint = Calibration.printPlan(match, inventory)
                box.run.decisions.append(DecisionRecord(
                    purpose: "audio_fingerprint", engine: "whisper encoder + dtw", version: "1",
                    milliseconds: Int(((match.seconds ?? 0) * 1000).rounded()), input: .object(["heard": .string(command.text)]),
                    answer: match.json, reason: byPrint != nil ? "Close enough to a calibrated target" : "No calibrated target close enough"))
                if let byPrint, (try? resolvePlan(byPrint, inventory, box.run.context)) != nil { plan = byPrint }
            }
            if let plan {
                box.run.plan = plan
                record(.running, "Executing verified steps")
                let execution = await execute(box, plan, inventory, started: started, lastStepStarted: { [weak self] in
                    self?.coordinator?.commandLastStepStarted()
                })
                if let routine = prepared.routine { recordOutcome(routine, box, note: " (Command statistics could not be saved)") }
                if isCancelled() { return .executed(message: cancelledText) }
                if execution.attempted {
                    if active === box { setActive(nil) }
                    return .executed(message: execution.message)
                }
                record(.rejected, execution.message)
            } else {
                record(.dictation, "No command matched; handled as dictation")
            }
        } catch {
            if isCancelled() { return .executed(message: cancelledText) }
            record(.failed, "\(CommandPreparation.message(error)); no actions performed")
        }
        // Pasted as dictation: Escape until the paste is dispatched still marks it cancelled.
        fallbackID = box.run.id
        setActive(box)
        return .dictation(note: "\(box.run.status.rawValue): \(box.run.message)")
    }

    public func cancel() {
        sequence.cancel()
        if let box = active {
            box.run.status = .cancelled
            box.run.message = "Command cancelled"
            save(box)
            setActive(nil)
        }
        fallbackID = nil
    }

    // MARK: History actions

    /// Save command: a finished run becomes a saved command, linked from the run.
    @discardableResult
    public func saveCommand(from run: CommandRun, title: String? = nil) throws -> SavedCommand {
        let item = try saved.save(run, title: title)
        var linked = run
        linked.routineId = item.id
        linked.routineVersion = item.version
        history.save(linked)
        return item
    }

    /// Mark wrong: records the correction and suspends the saved command it used.
    public func markWrong(_ run: CommandRun) {
        if let id = run.routineId { saved.markWrong(id: id) }
        var corrected = run
        corrected.correction = "User marked interpretation incorrect"
        history.save(corrected)
    }

    /// Calibrate a room or app: nil without the coordinator (it records the takes).
    public func calibration(for action: TriggerAction, name: String) -> CalibrationSession? {
        coordinator.map { CalibrationSession(action: action, name: name, recorder: $0) }
    }

    // MARK: Try a command and test runs

    /// Try a command: plans it without running anything. Returns the preview run (status
    /// `preview` with a plan, `rejected` or `failed` with a message), or nil when cancelled.
    public func preview(_ request: String, context: CommandContext) async -> CommandRun? {
        previewGeneration += 1
        let generation = previewGeneration
        let started = now()
        let box = ActiveCommand(CommandRun(id: newCommandID(), request: request, context: context, source: .preview, created: started))
        previewBox = box
        let cancelled = { [weak self] in self?.previewGeneration != generation }
        do {
            let inventory = try await commandInventory(request)
            if cancelled() { return nil }
            let prepared = try await prepare(box, inventory, planner: Skills.onlinePlanner ? planner : nil, cancelled: cancelled)
            if cancelled() { save(box); return nil }
            box.run.plan = prepared.plan
            box.run.status = prepared.plan != nil ? .preview : .rejected
            box.run.message = prepared.plan != nil ? "Preview only; nothing ran" : "Operator can’t do this as one command"
        } catch {
            if cancelled() { save(box); return nil }
            box.run.status = .failed
            box.run.message = CommandPreparation.message(error)
        }
        previewBox = nil
        box.run.milliseconds = milliseconds(from: started, to: now())
        save(box)
        return box.run
    }

    /// Cancel while Try a command plans: nothing runs.
    public func cancelPreview() {
        previewGeneration += 1
        if let box = previewBox {
            box.run.status = .cancelled
            box.run.message = "Preview cancelled; nothing ran"
            save(box)
            previewBox = nil
        }
    }

    /// Try a command → Run: runs the previewed plan as a test.
    public func runPreview(_ preview: CommandRun) async throws {
        var run = preview
        run.id = newCommandID()
        run.created = isoString(now())
        run.source = .test
        run.status = .planning
        run.steps = []
        run.planSourceRunId = preview.id
        run.decisions = preview.decisions.map { var decision = $0; decision.invocation = false; return decision }
        try await test(run, routine: preview.routineId.flatMap(saved.item(id:)))
    }

    /// Saved commands → Run: binds the parameter values and runs it as a test. A full success turns
    /// a saved command that needed a run back on.
    public func run(_ item: SavedCommand, values: [String: String] = [:], context: CommandContext) async throws {
        let inventory = try await inventory()
        let plan = try saved.bind(item, values: values, inventory: inventory, context: context)
        var run = CommandRun(id: newCommandID(), request: item.title, context: context, source: .test, created: now())
        run.plan = plan
        run.routineId = item.id
        run.routineVersion = item.version
        try await test(run, routine: item)
    }

    /// A test run (App.tsx `testRoutine`): the coordinator shows it in progress; Escape cancels it.
    func test(_ run: CommandRun, routine: SavedCommand?) async throws {
        guard let coordinator else { throw CommandError("Commands are not ready yet") }
        guard let plan = run.plan else { throw CommandError("Preview a supported plan first") }
        guard coordinator.beginCommandTest(id: run.id) else { throw CommandError("Finish the active recording or command first") }
        let started = now()
        let box = ActiveCommand(run)
        setActive(box)
        save(box)
        onActivity?()
        do {
            let inventory = try await inventory()
            guard coordinator.isCommandTestActive(id: run.id) else { return }
            _ = await execute(box, plan, inventory, started: started, lastStepStarted: {})
            if let routine { recordOutcome(routine, box, note: " (Could not save command statistics)") }
            coordinator.endCommandTest(id: run.id, message: box.run.message, failed: box.run.status == .failed)
        } catch {
            box.run.status = .failed
            box.run.message = CommandPreparation.message(error)
            save(box)
            coordinator.endCommandTest(id: run.id, message: box.run.message, failed: true)
            if active === box { setActive(nil) }
            throw error
        }
        if active === box { setActive(nil) }
    }

    // MARK: Shared steps

    private func prepare(_ box: ActiveCommand, _ inventory: Inventory, planner: CommandPlanner?, cancelled: @escaping () -> Bool) async throws -> (plan: Plan?, routine: SavedCommand?) {
        // A copy: Escape may mark the shared run cancelled meanwhile.
        var run = box.run
        defer {
            box.run.decisions = run.decisions
            box.run.routineId = run.routineId
            box.run.routineVersion = run.routineVersion
        }
        return try await CommandPreparation.prepare(&run, inventory, saved: saved.items, planner: planner, cancelled: cancelled, now: now)
    }

    /// Runs the plan and records each step and the result (`completeRun`).
    private func execute(_ box: ActiveCommand, _ plan: Plan, _ inventory: Inventory, started: Date,
                         lastStepStarted: @escaping @MainActor () -> Void) async -> Execution {
        let id = box.run.id
        let lastStep = "\(id):\(plan.steps.count - 1)"
        let actions = self.actions
        let execution = await sequence.run(id, plan: plan, inventory: inventory, context: box.run.context,
                                           execute: { step, stepID, signal, previous in await actions.perform(step, stepID, signal, previous) },
                                           onStep: { [weak self] record in
            box.run.steps = box.run.steps.filter { $0.id != record.id } + [record]
            self?.save(box)
            if record.id == lastStep && record.status == .running { lastStepStarted() }
        })
        box.run.status = CommandRun.Status(rawValue: execution.status.rawValue) ?? .failed
        box.run.steps = execution.steps
        box.run.message = execution.message
        box.run.milliseconds = milliseconds(from: started, to: now())
        save(box)
        return execution
    }

    private func recordOutcome(_ routine: SavedCommand, _ box: ActiveCommand, note: String) {
        do { try saved.recordOutcome(id: routine.id, version: routine.version, run: box.run) } catch {
            box.run.message += note
            save(box)
        }
    }

    private func save(_ box: ActiveCommand) {
        history.save(box.run)
        if active === box { activeRun = box.run }
    }

    private func setActive(_ box: ActiveCommand?) {
        active = box
        activeRun = box?.run
    }
}

/// A run shared between the router and Escape (JavaScript shared the object).
@MainActor
final class ActiveCommand {
    var run: CommandRun
    init(_ run: CommandRun) { self.run = run }
}
