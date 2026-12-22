import Foundation
import OperatorCore

/// Saved commands (port of `src/routines/store.ts`, `operator.routines.v1`): commands that finished
/// successfully, said again by name, by an earlier request or by the same steps.

/// A named value a saved command takes ("Arrange an app with app Claude and side left").
public struct CommandParameter: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable, CaseIterable { case app, layout, room }
    public var name: String
    public var kind: Kind
    /// Zero-based step indexes the value goes into.
    public var steps: [Int]
    public init(name: String, kind: Kind, steps: [Int]) { self.name = name; self.kind = kind; self.steps = steps }

    var json: StoredJSON { .object(["name": .string(name), "kind": .string(kind.rawValue), "steps": .array(steps.map { .int(Int64($0)) })]) }

    init?(json: StoredJSON) {
        guard let name = json["name"]?.string, let kind = json["kind"]?.string.flatMap(Kind.init(rawValue:)),
              let steps = json["steps"]?.array else { return nil }
        let indexes = steps.compactMap { $0.number.flatMap { $0.rounded() == $0 ? Int($0) : nil } }
        guard indexes.count == steps.count else { return nil }
        self.init(name: name, kind: kind, steps: indexes)
    }

    /// Parameters from an editor's JSON text (Saved commands → Edit steps and parameters).
    public static func parse(_ json: StoredJSON?) throws -> [CommandParameter] {
        guard let items = json?.array else { throw CommandError("Invalid parameters") }
        return try items.map { item in
            guard let parameter = CommandParameter(json: item) else { throw CommandError("Invalid parameter") }
            return parameter
        }
    }
}

/// One saved command (a "routine" in code and storage).
public struct SavedCommand: Sendable, Hashable, Identifiable {
    public enum Mode: String, Sendable, Hashable { case verified, deterministic }

    public var contractVersion: String?
    public var id: String
    /// Goes up with every edit; runs record the version they used.
    public var version: Int
    public var title: String
    public var description: String
    public var plan: Plan
    public var parameters: [CommandParameter]
    /// Earlier requests, normalized, that ran these steps.
    public var sourceRequests: [String]
    /// The runs behind it: the first, then the latest 99.
    public var provenance: [String]
    public var enabled: Bool
    public var needsVerification: Bool?
    public var successes: Int
    public var failures: Int
    /// Marked wrong.
    public var corrected: Bool
    /// ISO 8601, or empty.
    public var lastVerified: String
    public var mode: Mode
    public var stateEvidence: [String]
    public var appVersions: [String: String]?

    /// Needs a successful run before it may be used (`needsRun`).
    public var needsRun: Bool { corrected || needsVerification == true || successes == 0 }

    /// The card's state line ("Verified · 3 runs · 1 failed").
    public var stateText: String {
        if corrected { return "Marked wrong · edit and run to reuse" }
        if needsRun { return "Needs one successful run" }
        let runs = "\(successes) run\(successes == 1 ? "" : "s")"
        return "\(mode == .deterministic ? "Fixed steps" : "Verified") · \(runs)\(failures > 0 ? " · \(failures) failed" : "")"
    }

    var json: StoredJSON {
        var object: [String: StoredJSON] = [
            "schema": .int(1), "id": .string(id), "version": .int(Int64(version)), "title": .string(title),
            "description": .string(description), "plan": plan.json, "parameters": .array(parameters.map(\.json)),
            "sourceRequests": .array(sourceRequests.map(StoredJSON.string)), "provenance": .array(provenance.map(StoredJSON.string)),
            "enabled": .bool(enabled), "successes": .int(Int64(successes)), "failures": .int(Int64(failures)), "corrected": .bool(corrected),
            "lastVerified": .string(lastVerified), "mode": .string(mode.rawValue), "stateEvidence": .array(stateEvidence.map(StoredJSON.string)),
        ]
        if let contractVersion { object["contractVersion"] = .string(contractVersion) }
        if let needsVerification { object["needsVerification"] = .bool(needsVerification) }
        if let appVersions { object["appVersions"] = .object(appVersions.mapValues(StoredJSON.string)) }
        return .object(object)
    }

    /// A stored saved command, or nil when it is not a valid one (`routines()`'s filter).
    init?(json: StoredJSON) {
        guard let object = json.object, object["schema"]?.number == 1, let id = object["id"]?.string, let title = object["title"]?.string,
              let enabled = object["enabled"]?.bool, let version = object["version"]?.number, version.rounded() == version,
              let successes = object["successes"]?.number, successes.isFinite, let failures = object["failures"]?.number, failures.isFinite,
              let evidence = object["stateEvidence"]?.array, let sources = object["sourceRequests"]?.array,
              sources.allSatisfy({ $0.string != nil }), let provenance = object["provenance"]?.array,
              let plan = try? validatePlan(object["plan"]), let parameters = try? CommandParameter.parse(object["parameters"]),
              (try? SavedCommands.validate(parameters, plan)) != nil else { return nil }
        self.id = id; self.title = title; self.enabled = enabled; self.version = Int(version); self.plan = plan; self.parameters = parameters
        self.successes = Int(successes); self.failures = Int(failures)
        stateEvidence = evidence.compactMap(\.string)
        sourceRequests = sources.compactMap(\.string)
        self.provenance = provenance.compactMap(\.string)
        contractVersion = object["contractVersion"]?.string
        description = object["description"]?.string ?? ""
        needsVerification = object["needsVerification"]?.bool
        corrected = object["corrected"]?.bool ?? false
        lastVerified = object["lastVerified"]?.string ?? ""
        mode = object["mode"]?.string.flatMap(Mode.init(rawValue:)) ?? .verified
        appVersions = object["appVersions"]?.object.map { $0.compactMapValues(\.string) }
    }

    init(id: String, title: String, description: String, plan: Plan, sourceRequests: [String], provenance: [String], lastVerified: String,
         stateEvidence: [String], appVersions: [String: String]) {
        self.contractVersion = Contracts.version; self.id = id; self.version = 1; self.title = title; self.description = description
        self.plan = plan; self.parameters = []; self.sourceRequests = sourceRequests; self.provenance = provenance; self.enabled = true
        self.needsVerification = nil; self.successes = 1; self.failures = 0; self.corrected = false; self.lastVerified = lastVerified
        self.mode = .verified; self.stateEvidence = stateEvidence; self.appVersions = appVersions
    }
}

/// A saved command matched against a request, with every candidate's verdict (diagnostics).
public struct SavedCommandMatch: Sendable, Hashable {
    public struct Candidate: Sendable, Hashable {
        public var id: String
        public var title: String
        public var score: Double
        public var compatible: Bool
        public var reason: String

        var json: StoredJSON {
            .object(["id": .string(id), "title": .string(title), "score": .double(score), "compatible": .bool(compatible), "reason": .string(reason)])
        }
    }
    public var routine: SavedCommand?
    public var plan: Plan?
    public var candidates: [Candidate] = []
}

/// The saved-command rules over a list (`store.ts`). The model stores what they return.
public enum SavedCommands {
    public static let storageKey = "operator.routines.v1"
    public static let limit = 100

    /// Stored saved commands, at most 100.
    public static func read(_ json: StoredJSON?) -> [SavedCommand] {
        Array((json?.array ?? []).compactMap(SavedCommand.init(json:)).prefix(limit))
    }

    /// The list as stored (`storeRoutines`): at most 100, valid plans, within 1 MB.
    public static func json(_ items: [SavedCommand]) throws -> StoredJSON {
        if items.count > limit { throw CommandError("You can save up to 100 commands") }
        for item in items { try validatePlan(item.plan) }
        let json = StoredJSON.array(items.map(\.json))
        if json.compact.jsLength > 1_000_000 { throw CommandError("Saved commands are full. Delete ones you no longer use.") }
        return json
    }

    private static let parameterName = JSRegex("^[a-z][a-z0-9_]{0,30}$")

    static func validate(_ parameters: [CommandParameter], _ plan: Plan) throws {
        if parameters.count > 6 { throw CommandError("Invalid parameters") }
        var slots = Set<String>(), names = Set<String>()
        for parameter in parameters {
            guard parameterName.test(parameter.name), !names.contains(parameter.name), !parameter.steps.isEmpty else {
                throw CommandError("Invalid parameter")
            }
            names.insert(parameter.name)
            for index in parameter.steps {
                let slot = "\(index):\(parameter.kind.rawValue)"
                guard plan.steps.indices.contains(index), !slots.contains(slot) else { throw CommandError("Invalid or overlapping parameter step") }
                let step = plan.steps[index]
                if (parameter.kind == .layout && step.action != .positionWindow) || (parameter.kind == .app && step.target == nil)
                    || ((parameter.kind == .room) != (step.action == .switchRoom)) {
                    throw CommandError("Invalid or overlapping parameter step")
                }
                slots.insert(slot)
            }
        }
    }

    /// The saved list with the run saved (`saveVerifiedRoutine`); an identical earlier save is returned instead.
    static func saveVerified(_ run: CommandRun, title: String? = nil, in items: [SavedCommand], now: Date) throws -> (SavedCommand, [SavedCommand]) {
        guard run.status == .completed, let runPlan = run.plan, run.steps.count == runPlan.steps.count,
              run.steps.allSatisfy({ ($0.status == .completed || $0.status == .skipped) && $0.outcome?.status == .success }),
              run.correction == nil else {
            throw CommandError("Only commands that finished successfully can be saved")
        }
        let title = CommandHistory.sanitize(.string(title ?? run.request)).string ?? ""
        let plan = try validatePlan(runPlan)
        let request = Grammar.normalized(run.request)
        if let existing = items.first(where: { !$0.corrected && $0.plan == plan && $0.sourceRequests.contains(request) }) { return (existing, items) }
        let trimmed = title.jsTrimmed
        if trimmed.isEmpty || title.jsLength > 200 { throw CommandError("Names need 1–200 characters") }
        let clean = CommandHistory.sanitize(.string(run.request)).string ?? ""
        let routine = SavedCommand(id: newCommandID(), title: trimmed, description: clean.jsLength > 1200 ? clean.utf16Slice(0, 1200) : clean,
                                   plan: plan, sourceRequests: [Grammar.normalized(clean)], provenance: [run.id], lastVerified: run.created,
                                   stateEvidence: initialStates(run), appVersions: appVersions(run))
        return (routine, [routine] + items)
    }

    /// An edit (`editRoutine`). A changed plan or parameters resets its runs: it needs a new
    /// successful run before reuse.
    static func edit(_ id: String, title: String? = nil, plan newPlan: Plan? = nil, parameters newParameters: [CommandParameter]? = nil,
                     enabled: Bool? = nil, in items: [SavedCommand]) throws -> [SavedCommand] {
        var items = items
        guard let index = items.firstIndex(where: { $0.id == id }) else { throw CommandError("This saved command no longer exists") }
        var item = items[index]
        if let title, title.jsTrimmed.isEmpty || title.jsLength > 200 { throw CommandError("Names need 1–200 characters") }
        if enabled == true && item.corrected { throw CommandError("Edit the steps and run it once before turning it back on") }
        if enabled == true && (item.needsVerification == true || item.successes == 0) { throw CommandError("Run this command once before turning it on") }
        let plan = try newPlan.map { try validatePlan($0) } ?? item.plan
        let parameters = newParameters ?? item.parameters
        try validate(parameters, plan)
        let changed = plan != item.plan || parameters != item.parameters
        if let title { item.title = title }
        if let enabled { item.enabled = enabled }
        item.plan = plan
        item.parameters = parameters
        item.version += 1
        if changed {
            item.successes = 0; item.failures = 0; item.sourceRequests = []; item.stateEvidence = []; item.mode = .verified
            item.enabled = false; item.needsVerification = true; item.corrected = false; item.lastVerified = ""
        }
        items[index] = item
        return items
    }

    /// The plan with the parameter values bound and checked against the inventory (`bindRoutine`).
    public static func bind(_ routine: SavedCommand, _ values: [String: String], _ inventory: Inventory, _ context: CommandContext) throws -> Plan {
        var plan = try validatePlan(routine.plan)
        try validate(routine.parameters, plan)
        for name in values.keys where !routine.parameters.contains(where: { $0.name == name }) { throw CommandError("Unknown parameter") }
        for parameter in routine.parameters {
            guard let value = values[parameter.name], !value.isEmpty else { throw CommandError("Missing parameter: \(parameter.name)") }
            for index in parameter.steps {
                let step = plan.steps[index]
                if step.action == .switchRoom {
                    guard validRoom(value) else { throw CommandError("Invalid room for parameter \(parameter.name)") }
                    plan.steps[index] = .switchRoom(value)
                } else if parameter.kind == .app, step.target != nil {
                    plan.steps[index] = step.with(target: .app(value))
                } else if case .positionWindow(let target, _, let display) = step {
                    guard let layout = Layout(rawValue: value) else { throw CommandError("Invalid window placement") }
                    plan.steps[index] = .positionWindow(target, layout: layout, displayId: display)
                }
            }
        }
        _ = try resolvePlan(plan, inventory, context)
        return plan
    }

    private static let wordSeparators = JSRegex("[^A-Za-z0-9_]+")

    static func titleScore(_ request: String, _ title: String) -> Double {
        let a = Grammar.normalized(request), b = Grammar.normalized(title)
        if a == b { return 1 }
        func words(_ text: String) -> Set<String> {
            Set(splitWords(text).filter { $0.jsLength > 1 && !["the", "and", "then", "its"].contains($0) })
        }
        let x = words(a), y = words(b)
        return Double(x.intersection(y).count) / Double(max(1, x.union(y).count))
    }

    /// `s.split(/\W+/)`.
    private static func splitWords(_ text: String) -> [String] {
        var parts: [String] = []
        var last = 0
        for match in wordSeparators.matchAll(text) {
            parts.append(text.utf16Slice(last, match.index))
            last = match.index + match.length
        }
        parts.append(text.utf16Slice(last))
        return parts
    }

    private static let refusal = JSRegex(#"^(?:do not|don't|never|i said|i usually|someone|type|write)\b"#)

    /// Title rank is retrieval only; stage two compares all resolved steps (`matchRoutine`).
    public static func match(_ request: String, _ inventory: Inventory, _ context: CommandContext, in items: [SavedCommand]) -> SavedCommandMatch {
        let query = Grammar.normalized(request)
        if refusal.test(query) || request.contains("\"") { return SavedCommandMatch() }
        let proposed = Grammar.parseLocal(request, inventory)
        let candidates = items.filter { $0.enabled && !$0.corrected && $0.needsVerification != true && $0.successes > 0 }
            .map { routine -> (routine: SavedCommand, score: Double) in
                let named = routine.sourceRequests.contains(query)
                    || (!routine.parameters.isEmpty && query.hasPrefix(Grammar.normalized(routine.title) + " with "))
                return (routine, max(titleScore(request, routine.title), named ? 1 : 0))
            }
            .filter { $0.score >= 0.2 }
            .enumerated().sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element).prefix(5)
        var result = SavedCommandMatch()
        let exactNames = candidates.filter { Grammar.normalized($0.routine.title) == query }
        for (routine, score) in candidates {
            var compatible = false
            var reason = "No full-step match"
            do {
                let binding = try namedBinding(request, routine, inventory, context)
                if !routine.parameters.isEmpty && binding == nil { throw CommandError("Say a value for each parameter") }
                let stored = try resolvePlan(binding ?? routine.plan, inventory, context)
                if routine.mode == .deterministic, routine.contractVersion != Contracts.version || routine.appVersions == nil || stored.contains(where: { step in
                    guard let version = routine.appVersions?[step.appId], !version.isEmpty else { return true }
                    return inventory.apps.first { $0.id == step.appId }?.version != version
                }) {
                    throw CommandError("App or executor version changed or unavailable; verify the routine again")
                }
                if binding != nil {
                    compatible = candidates.filter { Grammar.normalized($0.routine.title) == Grammar.normalized(routine.title) }.count == 1
                    reason = compatible ? "Unique explicit name and validated typed parameter values" : "More than one saved command has this name"
                } else if let proposed {
                    compatible = try resolvePlan(proposed, inventory, context) == stored
                    reason = compatible ? "All resolved steps match in order" : "Steps, targets, or parameters differ"
                } else if exactNames.count == 1 && Grammar.normalized(routine.title) == query {
                    compatible = true
                    reason = "Unique explicit routine name; stored steps validated"
                } else if routine.sourceRequests.contains(query) {
                    compatible = true
                    reason = "Exact previously verified request; stored steps validated"
                }
            } catch {
                reason = (error as? CommandError)?.message ?? "Invalid saved command"
            }
            result.candidates.append(.init(id: routine.id, title: routine.title, score: score, compatible: compatible, reason: reason))
            if compatible && result.routine == nil {
                result.routine = routine
                result.plan = (try? namedBinding(request, routine, inventory, context)) ?? routine.plan
            }
        }
        let compatible = result.candidates.indices.filter { result.candidates[$0].compatible }
        if compatible.count > 1 {
            let plans = compatible.compactMap { index -> [ResolvedStep]? in
                guard let routine = candidates.first(where: { $0.routine.id == result.candidates[index].id })?.routine else { return nil }
                return try? resolvePlan((try? namedBinding(request, routine, inventory, context)) ?? routine.plan, inventory, context)
            }
            if Set(plans).count > 1 {
                result.routine = nil
                result.plan = nil
                for index in compatible {
                    result.candidates[index].compatible = false
                    result.candidates[index].reason = "Ambiguous match: compatible names or prior requests resolve to different task lists"
                }
            }
        }
        return result
    }

    /// Counts a run of a saved command (`recordRoutineOutcome`): a full success adds to its runs (and
    /// turns a tested one on), a failure turns it off until it runs again.
    static func recordOutcome(_ id: String, version: Int, run: CommandRun, in items: [SavedCommand], now: Date) -> [SavedCommand]? {
        var items = items
        guard let index = items.firstIndex(where: { $0.id == id && $0.version == version }), !items[index].provenance.contains(run.id) else { return nil }
        var r = items[index]
        r.provenance = Array(r.provenance.prefix(1)) + Array((Array(r.provenance.dropFirst()) + [run.id]).suffix(99))
        let versions = appVersions(run)
        if run.status == .completed, !versions.isEmpty, versions != (r.appVersions ?? [:]) || r.contractVersion != Contracts.version {
            r.stateEvidence = []; r.successes = 0; r.mode = .verified
        }
        if run.status == .completed, run.correction == nil, run.steps.count == r.plan.steps.count, run.steps.allSatisfy({ $0.outcome?.status == .success }) {
            r.successes += 1
            if run.source == .test && !r.corrected { r.enabled = true; r.needsVerification = false }
            r.lastVerified = isoString(now)
            r.stateEvidence = Array((r.stateEvidence + initialStates(run)).uniqued().suffix(20))
            r.appVersions = versions
            r.contractVersion = Contracts.version
        } else if run.status != .cancelled {
            r.failures += 1; r.mode = .verified; r.enabled = false; r.needsVerification = true
        }
        items[index] = r
        return items
    }

    /// Mark wrong (`correctRoutine`): suspends reuse.
    static func correct(_ id: String, in items: [SavedCommand]) -> [SavedCommand]? {
        var items = items
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        items[index].corrected = true
        items[index].enabled = false
        items[index].mode = .verified
        items[index].version += 1
        return items
    }

    /// Use fixed steps (`promoteRoutine`).
    static func promote(_ id: String, in items: [SavedCommand]) throws -> [SavedCommand] {
        var items = items
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw CommandError("Promotion needs at least three verified runs across two observed initial states, with no failures or corrections")
        }
        let r = items[index]
        guard r.contractVersion == Contracts.version, !r.corrected, r.failures == 0, r.successes >= 3, Set(r.stateEvidence).count >= 2 else {
            throw CommandError("Promotion needs at least three verified runs across two observed initial states, with no failures or corrections")
        }
        let plan = try validatePlan(r.plan)
        let fixed: Set<StepAction> = [.closeWindow, .quitApp, .killApp, .ensureSkill, .switchRoom, .openLink, .openURL]
        if plan.steps.contains(where: { fixed.contains($0.action) }) || (r.appVersions ?? [:]).isEmpty {
            throw CommandError("This plan has no verified deterministic compilation path")
        }
        items[index].mode = .deterministic
        items[index].version += 1
        return items
    }

    /// A saved command's name or earlier request (`hasRoutineName`).
    public static func hasName(_ request: String, in items: [SavedCommand]) -> Bool {
        let query = Grammar.normalized(request)
        return items.contains { r in
            r.enabled && !r.corrected && (Grammar.normalized(r.title) == query || r.sourceRequests.contains(query)
                || (!r.parameters.isEmpty && query.hasPrefix(Grammar.normalized(r.title) + " with ")))
        }
    }

    private static func initialStates(_ run: CommandRun) -> [String] {
        let states = run.steps.map { step -> String? in
            guard let evidence = step.outcome?.evidence, let state = evidence["initialState"], truthy(state),
                  let version = evidence["appVersion"]?.string, !version.isEmpty else { return nil }
            // In the Tauri app's key order, so earlier evidence compares equal.
            let parts = [("appId", StoredJSON.string(step.step.appId)), ("action", .string(step.step.action.rawValue)), ("state", state), ("appVersion", .string(version))]
            return "{" + parts.map { "\(StoredJSON.string($0.0).compact):\($0.1.compact)" }.joined(separator: ",") + "}"
        }
        guard !states.isEmpty, states.allSatisfy({ $0 != nil }) else { return [] }
        return ["[" + states.compactMap { $0 }.joined(separator: ",") + "]"]
    }

    private static func truthy(_ value: StoredJSON) -> Bool {
        switch value {
        case .null: false
        case .bool(let b): b
        case .int(let i): i != 0
        case .double(let d): d != 0 && !d.isNaN
        case .string(let s): !s.isEmpty
        case .array, .object: true
        }
    }

    private static func appVersions(_ run: CommandRun) -> [String: String] {
        var versions: [String: String] = [:]
        for step in run.steps {
            if let version = step.outcome?.evidence?["appVersion"]?.string, !version.isEmpty, version != "unknown" { versions[step.step.appId] = version }
        }
        return versions
    }

    private static let layoutWords: [String: String] = [
        "left": "left_half", "right": "right_half", "top": "top_half", "bottom": "bottom_half", "top left": "top_left", "top right": "top_right",
        "bottom left": "bottom_left", "bottom right": "bottom_right", "full screen": "maximize", "fullscreen": "maximize",
    ]

    /// Explicit parameter syntax only; no guessing which app or layout a free-form value means.
    static func namedBinding(_ request: String, _ routine: SavedCommand, _ inventory: Inventory, _ context: CommandContext) throws -> Plan? {
        let prefix = Grammar.normalized(routine.title) + " with "
        let query = Grammar.normalized(request)
        guard !routine.parameters.isEmpty, query.hasPrefix(prefix) else { return nil }
        let tail = query.utf16Slice(prefix.jsLength)
        let markers = routine.parameters.map(\.name).joined(separator: "|")
        let separator = JSRegex(#"\s+and\s+(?=(?:\#(markers))\s)"#)
        var parts: [String] = []
        var last = 0
        for match in separator.matchAll(tail) {
            parts.append(tail.utf16Slice(last, match.index))
            last = match.index + match.length
        }
        parts.append(tail.utf16Slice(last))
        var values: [String: String] = [:]
        for part in parts {
            guard let space = part.firstIndex(of: " ") else { throw CommandError("Invalid or duplicate named parameter") }
            let name = String(part[..<space]), value = String(part[part.index(after: space)...])
            guard let parameter = routine.parameters.first(where: { $0.name == name }), values[name] == nil, space > part.startIndex else {
                throw CommandError("Invalid or duplicate named parameter")
            }
            switch parameter.kind {
            case .app:
                let apps = inventory.apps.filter { app in ([app.id, app.name] + app.aliases).contains { Grammar.normalized($0) == value } }
                guard apps.count == 1 else { throw CommandError("Parameter app is missing or ambiguous") }
                values[name] = apps[0].id
            case .room: values[name] = value
            case .layout: values[name] = layoutWords[value] ?? value
            }
        }
        return try bind(routine, values, inventory, context)
    }
}
