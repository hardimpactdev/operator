import Foundation
import Observation
import OperatorCore

// The observable models behind the Commands, Saved commands and Triggers pages and the panel's
// Commands view. Each stores its key in commands.json on every change.

/// The command history (Commands page and the panel), newest first: up to 100 runs / 2 MB.
@MainActor @Observable
public final class CommandHistoryModel {
    public private(set) var runs: [CommandRun]
    /// Set when the history could not be saved (shown as a notice); cleared by the next save.
    public private(set) var saveError: String?
    @ObservationIgnored let storage: CommandStorage

    public init(storage: CommandStorage) {
        self.storage = storage
        runs = CommandHistory.read(storage.value(CommandHistory.storageKey))
        // A run still in progress belongs to an earlier launch: nothing finishes it now, and its
        // spinner would turn forever (one left in Preview cost 40 % CPU).
        if runs.contains(where: \.status.isActive) {
            write(runs.map { run in
                var run = run
                if run.status.isActive { run.status = .cancelled }
                return run
            })
        }
    }

    /// The IDs of the runs here: their transcripts belong to commands, not the Transcriptions list.
    public var ids: Set<String> { Set(runs.map(\.id)) }

    public func run(id: String) -> CommandRun? { runs.first { $0.id == id } }

    /// Adds a run at the top or replaces the one with its ID (`saveRun`).
    public func save(_ run: CommandRun) {
        write([run] + runs.filter { $0.id != run.id })
    }

    /// Delete from history.
    public func delete(id: String) { write(runs.filter { $0.id != id }) }

    /// Clear history (command logs only; transcripts and saved commands stay).
    public func clear() { write([]) }

    /// Copy diagnostic log.
    public func diagnostic(_ run: CommandRun) -> String { CommandHistory.diagnostic(run) }

    private func write(_ items: [CommandRun]) {
        do {
            let kept = try CommandHistory.kept(items)
            try storage.set(CommandHistory.storageKey, kept)
            runs = CommandHistory.read(kept)
            saveError = nil
        } catch {
            saveError = "Command history could not be saved. Clear older commands to free space."
        }
    }
}

/// Saved commands (Saved commands page): rename, turn on and off, edit steps and parameters, mark
/// wrong, use fixed steps, delete. Saving and running go through `VoiceCommands`.
@MainActor @Observable
public final class SavedCommandsModel {
    public private(set) var items: [SavedCommand]
    public private(set) var saveError: String?
    @ObservationIgnored let storage: CommandStorage
    @ObservationIgnored let now: () -> Date

    public init(storage: CommandStorage, now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
        items = SavedCommands.read(storage.value(SavedCommands.storageKey))
    }

    public func item(id: String) -> SavedCommand? { items.first { $0.id == id } }

    /// Save command (from a finished run): every step must have succeeded. An identical earlier
    /// save is returned instead of a copy.
    @discardableResult
    public func save(_ run: CommandRun, title: String? = nil) throws -> SavedCommand {
        let (saved, next) = try SavedCommands.saveVerified(run, title: title, in: items, now: now())
        if next != items { try store(next) }
        return saved
    }

    public func rename(id: String, to title: String) throws { try store(SavedCommands.edit(id, title: title, in: items)) }

    /// The switch: turning on needs a successful run first.
    public func setEnabled(id: String, _ enabled: Bool) throws { try store(SavedCommands.edit(id, enabled: enabled, in: items)) }

    /// A new revision of the steps and parameters: it needs a successful run before reuse.
    public func revise(id: String, plan: Plan, parameters: [CommandParameter]) throws {
        try store(SavedCommands.edit(id, plan: plan, parameters: parameters, in: items))
    }

    /// Edit steps and parameters from the editor's JSON text (semantic JSON only).
    public func revise(id: String, planJSON: String, parametersJSON: String) throws {
        guard let planValue = StoredJSON.parse(planJSON) else { throw CommandError("The steps are not valid JSON") }
        guard let parameterValue = StoredJSON.parse(parametersJSON) else { throw CommandError("The parameters are not valid JSON") }
        try revise(id: id, plan: validatePlan(planValue), parameters: CommandParameter.parse(parameterValue))
    }

    /// One editor submission: validate the name, plan and parameters before one atomic write.
    public func edit(id: String, title: String, planJSON: String, parametersJSON: String) throws {
        guard let planValue = StoredJSON.parse(planJSON) else { throw CommandError("The steps are not valid JSON") }
        guard let parameterValue = StoredJSON.parse(parametersJSON) else { throw CommandError("The parameters are not valid JSON") }
        try store(SavedCommands.edit(id, title: title, plan: validatePlan(planValue),
                                     parameters: CommandParameter.parse(parameterValue), in: items))
    }

    /// Mark wrong: suspends reuse until the steps are edited and run.
    public func markWrong(id: String) {
        if let next = SavedCommands.correct(id, in: items) { try? store(next) }
    }

    /// Use fixed steps: after three verified runs in two observed states, with no failures.
    public func useFixedSteps(id: String) throws { try store(SavedCommands.promote(id, in: items)) }

    public func delete(id: String) { try? store(items.filter { $0.id != id }) }

    /// The plan with these parameter values, checked against the inventory.
    public func bind(_ item: SavedCommand, values: [String: String], inventory: Inventory, context: CommandContext) throws -> Plan {
        try SavedCommands.bind(item, values, inventory, context)
    }

    /// The editor's text for a saved command's steps and parameters.
    public static func editorText(_ item: SavedCommand) -> (plan: String, parameters: String) {
        (pretty(item.plan.json), pretty(.array(item.parameters.map(\.json))))
    }

    func match(_ request: String, _ inventory: Inventory, _ context: CommandContext) -> SavedCommandMatch {
        SavedCommands.match(request, inventory, context, in: items)
    }

    func recordOutcome(id: String, version: Int, run: CommandRun) throws {
        if let next = SavedCommands.recordOutcome(id, version: version, run: run, in: items, now: now()) { try store(next) }
    }

    func hasName(_ request: String) -> Bool { SavedCommands.hasName(request, in: items) }

    /// Replaces the list (tests and the import).
    func store(_ next: [SavedCommand]) throws {
        do {
            try storage.set(SavedCommands.storageKey, SavedCommands.json(next))
            items = next
            saveError = nil
        } catch {
            saveError = "Saved commands could not be saved. \(error.localizedDescription)"
            throw error
        }
    }

    private static func pretty(_ json: StoredJSON) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(json), as: UTF8.self)) ?? ""
    }
}

/// Your triggers (Triggers page): names that open a link, an app or a room. They work at once.
@MainActor @Observable
public final class TriggersModel {
    public private(set) var items: [CustomTrigger]
    public private(set) var saveError: String?
    @ObservationIgnored let storage: CommandStorage
    /// The list changed (the inventory applies the triggers again).
    @ObservationIgnored var changed: (([CustomTrigger]) -> Void)?

    public init(storage: CommandStorage) {
        self.storage = storage
        items = Triggers.read(storage.value(Triggers.storageKey))
    }

    /// Add a trigger. `phrases` is the field's text, comma separated. Throws with the message to show.
    @discardableResult
    public func add(name: String, phrases: String, action: TriggerAction) throws -> CustomTrigger {
        let list = phrases.split(separator: ",").map { String($0).jsTrimmed }.filter { !$0.isEmpty }
        switch action {
        case .link(let url):
            if !validLink(url.jsTrimmed) { throw CommandError("Enter a full URL, like conn://… or https://…") }
        case .app(let id):
            if id.isEmpty { throw CommandError("Choose the app this name should open.") }
        case .room(let slug):
            if slug.isEmpty { throw CommandError("Choose the room this name should switch to.") }
        }
        let clean: TriggerAction = if case .link(let url) = action { .link(url: url.jsTrimmed) } else { action }
        let trigger = CustomTrigger(name: name.jsTrimmed, phrases: list, action: clean)
        try replace(items + [trigger])
        return trigger
    }

    public func delete(id: String) { try? replace(items.filter { $0.id != id }) }

    /// Stores a whole list: at most 100, unique names and phrases, valid links.
    public func replace(_ next: [CustomTrigger]) throws {
        do {
            try Triggers.validate(next)
            try storage.set(Triggers.storageKey, Triggers.json(next))
            items = next
            saveError = nil
            changed?(next)
        } catch {
            saveError = "Triggers could not be saved. \(error.localizedDescription)"
            throw error
        }
    }
}

/// What commands can reach (Triggers → Apps, rooms and displays; the target pickers): the
/// installed apps with aliases, connected displays, Rooms' rooms and your links.
@MainActor @Observable
public final class CommandInventoryModel {
    /// The inventory with your triggers applied; nil until it loaded once.
    public private(set) var inventory: Inventory?
    public private(set) var syncing = false
    public private(set) var failed = false
    /// When it last loaded.
    public private(set) var updated: Date?
    @ObservationIgnored weak var commands: VoiceCommands?

    init() {}

    /// Loads it; `refresh` (Sync now) rescans the app folders instead of using the five-minute list.
    public func load(refresh: Bool = false) async {
        guard let commands else { return }
        syncing = true
        failed = false
        defer { syncing = false }
        do {
            inventory = try await commands.inventory(refresh: refresh)
            updated = commands.now()
        } catch {
            failed = true
        }
    }

    /// The triggers changed: apply them again without a rescan.
    func triggersChanged(_ triggers: [CustomTrigger]) {
        guard var current = inventory else { return }
        current.apps = current.apps.map { app in
            var app = app
            app.aliases = AppAliases.aliases(app.id)
            return app
        }
        current.rooms = current.rooms?.map { RoomChoice(slug: $0.slug, name: $0.name, aliases: $0.aliases) }
        inventory = Skills.withTrial(current, triggers: triggers)
    }

    /// Apps by name.
    public var apps: [AppChoice] { (inventory?.apps ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    /// Rooms by name.
    public var rooms: [RoomChoice] { (inventory?.rooms ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    public func appName(_ id: String) -> String { inventory?.apps.first { $0.id == id }?.name ?? id }
    public func roomName(_ slug: String) -> String { inventory?.rooms?.first { $0.slug == slug }?.name ?? slug }

    /// "212 apps · 4 rooms · 2 displays", or why there is none.
    public var summary: String {
        guard let inventory else { return failed ? "Unavailable right now. Try Sync now." : "Loading…" }
        let displays = inventory.displays.count
        return "\(inventory.apps.count) apps · \(inventory.rooms?.count ?? 0) rooms · \(displays) display\(displays == 1 ? "" : "s")"
    }

    /// What a trigger does, in words ("Opens Spark", "Switches to Orbit (room)").
    public func describe(_ action: TriggerAction) -> String {
        switch action {
        case .link(let url): "Opens \(url)"
        case .app(let id): "Opens \(appName(id))"
        case .room(let slug): "Switches to \(roomName(slug)) (room)"
        }
    }

    /// What you can say (Triggers → What you can say): your triggers, saved commands, rooms, apps,
    /// layouts, displays and web addresses.
    public func phrases(triggers: [CustomTrigger], saved: [SavedCommand]) -> [CommandPhrase] {
        guard let inventory else { return [] }
        var phrases = triggers.map { CommandPhrase(say: ([$0.name] + $0.phrases).joined(separator: " · "), does: describe($0.action)) }
        phrases += saved.filter { $0.enabled && !$0.corrected }.map {
            CommandPhrase(say: $0.title, does: "Runs a saved command (\($0.plan.steps.count) step\($0.plan.steps.count == 1 ? "" : "s"))")
        }
        phrases += (inventory.rooms ?? []).map {
            CommandPhrase(say: ([$0.name] + $0.aliases + ($0.learned ?? []) + ["Switch to \($0.name)"]).joined(separator: " · "), does: "Switches room")
        }
        phrases += apps.map {
            CommandPhrase(say: ([$0.name] + $0.aliases).joined(separator: " · "),
                          does: "Opens the app; also “… left”, “… full screen”, “… to the <display>”, “Close …”, “Quit …”, “Force quit …”")
        }
        let layoutWords: [Layout: String] = [.leftHalf: "Left", .rightHalf: "Right", .topHalf: "Top", .bottomHalf: "Bottom", .topLeft: "Top left",
                                             .topRight: "Top right", .bottomLeft: "Bottom left", .bottomRight: "Bottom right", .maximize: "Full screen"]
        phrases += Layout.allCases.map { CommandPhrase(say: layoutWords[$0]!, does: "Moves the current window") }
        phrases += inventory.displays.map {
            CommandPhrase(say: ([$0.name] + ($0.builtin == true ? ["Laptop", "Built-in"] : []) + ($0.primary == true ? ["Main"] : [])).joined(separator: " · "),
                          does: "A display: “T3 to the …”, “Chrome left on the …”")
        }
        if inventory.displays.count == 2 { phrases.append(CommandPhrase(say: "The other screen", does: "The display the window is not on")) }
        phrases.append(CommandPhrase(say: "Open github dot com · Go to example.com in Safari", does: "Opens a web address you say in full"))
        return phrases
    }
}

/// One line of What you can say.
public struct CommandPhrase: Sendable, Hashable {
    public var say: String
    public var does: String

    /// The filter field: case-insensitive, in either part.
    public func matches(_ filter: String) -> Bool {
        filter.isEmpty || "\(say) \(does)".lowercased().contains(filter.lowercased())
    }
}

/// Records calibration takes; `DictationCoordinator` does.
@MainActor
public protocol CalibrationRecording: AnyObject {
    func recordCalibration(keepPrint: String) async throws -> String
    func stopCalibration()
}

extension DictationCoordinator: CalibrationRecording {}

/// Calibrating one room or app (Triggers → Calibrate a command, or a command in the history →
/// Calibrate): ten takes after a beep; the speech worker keeps each as a print. Another round
/// adds ten more. Main window only.
@MainActor @Observable
public final class CalibrationSession {
    public let action: TriggerAction
    public let name: String
    /// What each take asked for.
    public let prompts: [String]
    /// What speech heard in each take so far.
    public private(set) var heard: [String] = []
    public private(set) var recording = false
    public private(set) var error: String?
    @ObservationIgnored private weak var recorder: (any CalibrationRecording)?
    @ObservationIgnored private var stopped = false

    public init(action: TriggerAction, name: String, recorder: any CalibrationRecording) {
        self.action = action
        self.name = name
        self.recorder = recorder
        prompts = Calibration.hints(action.kind, name: name)
    }

    public var takes: Int { Calibration.takes }
    public var isComplete: Bool { heard.count >= takes }
    /// "3/10: A bit faster", or "Done".
    public var prompt: String { isComplete ? "Done" : "\(heard.count + 1)/\(takes): \(prompts[heard.count])" }
    /// Start, or Continue after a pause.
    public var startTitle: String { heard.isEmpty ? "Start" : "Continue" }
    /// Finish, or Cancel before any take.
    public var finishTitle: String { heard.isEmpty ? "Cancel" : "Finish" }

    /// Records takes until there are ten, Pause, or an error. Returns the closing message when all
    /// ten were heard ("Calibrated “Conn” with 10 takes. …"), else nil.
    @discardableResult
    public func run() async -> String? {
        guard let recorder, !recording else { return nil }
        stopped = false
        error = nil
        recording = true
        defer { recording = false }
        do {
            while heard.count < takes && !stopped {
                heard.append(try await recorder.recordCalibration(keepPrint: Calibration.printFolder(action)).jsTrimmed)
            }
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        return isComplete ? "Calibrated “\(name)” with \(heard.count) takes. Calibrate again to add \(takes) more." : nil
    }

    /// Pause: the take in progress still counts; no new take starts.
    public func pause() {
        stopped = true
        recorder?.stopCalibration()
    }

    /// Finish or Cancel: the message to show ("Kept 4 takes for “Conn”."), or "" for none.
    public func finish() -> String {
        pause()
        return heard.isEmpty ? "" : "Kept \(heard.count) takes for “\(name)”."
    }
}
