import Foundation
import OperatorCore

/// The command history's records (port of `src/routines/history.ts` and the record types of
/// `executor.ts`). Stored in `operator.commandHistory.v1` exactly as the Tauri app wrote them.

/// One decision on the way to a plan, with its input and answer (diagnostics).
public struct DecisionRecord: Sendable, Hashable {
    public var purpose: String
    /// A model call (local or remote); counts in `invocationCounts`.
    public var invocation: Bool?
    public var engine: String
    public var model: String?
    public var version: String
    public var milliseconds: Int
    public var input: StoredJSON
    public var answer: StoredJSON?
    public var reason: String?

    public init(purpose: String, invocation: Bool? = nil, engine: String, model: String? = nil, version: String, milliseconds: Int,
                input: StoredJSON, answer: StoredJSON? = nil, reason: String? = nil) {
        self.purpose = purpose; self.invocation = invocation; self.engine = engine; self.model = model; self.version = version
        self.milliseconds = milliseconds; self.input = input; self.answer = answer; self.reason = reason
    }

    var json: StoredJSON {
        var object: [String: StoredJSON] = ["purpose": .string(purpose), "engine": .string(engine), "version": .string(version),
                                            "milliseconds": .int(Int64(milliseconds)), "input": input]
        if let invocation { object["invocation"] = .bool(invocation) }
        if let model { object["model"] = .string(model) }
        if let answer { object["answer"] = answer }
        if let reason { object["reason"] = .string(reason) }
        return .object(object)
    }

    init?(json: StoredJSON) {
        guard let object = json.object, let purpose = object["purpose"]?.string else { return nil }
        self.init(purpose: purpose, invocation: object["invocation"]?.bool, engine: object["engine"]?.string ?? "unknown",
                  model: object["model"]?.string, version: object["version"]?.string ?? "",
                  milliseconds: Int((object["milliseconds"]?.number ?? 0).rounded()), input: object["input"] ?? .null,
                  answer: object["answer"], reason: object["reason"]?.string)
    }
}

/// What operator-native (or Rooms) said about one step.
public struct Outcome: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable, CaseIterable { case success, failed, partial }
    public var status: Status
    public var code: String
    public var message: String
    public var evidence: StoredJSON?
    /// Success without a change: it was already so.
    public var skipped: Bool?

    public init(status: Status, code: String, message: String, evidence: StoredJSON? = nil, skipped: Bool? = nil) {
        self.status = status; self.code = code; self.message = message; self.evidence = evidence; self.skipped = skipped
    }

    static func failed(_ code: String, _ message: String) -> Outcome { Outcome(status: .failed, code: code, message: message) }

    var json: StoredJSON {
        var object: [String: StoredJSON] = ["status": .string(status.rawValue), "code": .string(code), "message": .string(message)]
        if let evidence { object["evidence"] = evidence }
        if let skipped { object["skipped"] = .bool(skipped) }
        return .object(object)
    }

    init?(json: StoredJSON?) {
        guard let object = json?.object, let status = object["status"]?.string.flatMap(Status.init(rawValue:)) else { return nil }
        self.init(status: status, code: object["code"]?.string ?? "", message: object["message"]?.string ?? "",
                  evidence: object["evidence"], skipped: object["skipped"]?.bool)
    }
}

/// One attempted step.
public struct StepRecord: Sendable, Hashable, Identifiable {
    public enum Status: String, Sendable, Hashable, CaseIterable { case running, completed, failed, cancelled, skipped }
    /// `<request id>:<index>`.
    public var id: String
    public var contract: ActionContract?
    public var step: ResolvedStep
    /// ISO 8601.
    public var started: String
    public var milliseconds: Int
    public var status: Status
    public var outcome: Outcome?

    public init(id: String, contract: ActionContract? = nil, step: ResolvedStep, started: String, milliseconds: Int = 0,
                status: Status, outcome: Outcome? = nil) {
        self.id = id; self.contract = contract; self.step = step; self.started = started; self.milliseconds = milliseconds
        self.status = status; self.outcome = outcome
    }

    var json: StoredJSON {
        var object: [String: StoredJSON] = ["id": .string(id), "step": step.json, "started": .string(started),
                                            "milliseconds": .int(Int64(milliseconds)), "status": .string(status.rawValue)]
        if let contract { object["contract"] = contract.json }
        if let outcome { object["outcome"] = outcome.json }
        return .object(object)
    }

    init?(json: StoredJSON) {
        guard let object = json.object, let id = object["id"]?.string, let step = ResolvedStep(json: object["step"]),
              let status = object["status"]?.string.flatMap(Status.init(rawValue:)) else { return nil }
        self.init(id: id, contract: ActionContract(json: object["contract"]), step: step, started: object["started"]?.string ?? "",
                  milliseconds: Int((object["milliseconds"]?.number ?? 0).rounded()), status: status, outcome: Outcome(json: object["outcome"]))
    }
}

extension ActionContract {
    var json: StoredJSON {
        .object(["context": .array(context.map { .string($0.rawValue) }), "version": .string(version),
                 "preconditions": .array(preconditions.map(StoredJSON.string)), "postconditions": .array(postconditions.map(StoredJSON.string))])
    }

    init?(json: StoredJSON?) {
        guard let object = json?.object else { return nil }
        self.init(context: (object["context"]?.array ?? []).compactMap { $0.string.flatMap(Contracts.Dimension.init(rawValue:)) },
                  version: object["version"]?.string ?? "", preconditions: (object["preconditions"]?.array ?? []).compactMap(\.string),
                  postconditions: (object["postconditions"]?.array ?? []).compactMap(\.string))
    }
}

/// One spoken (or tried, or previewed) command.
public struct CommandRun: Sendable, Hashable, Identifiable {
    public enum Source: String, Sendable, Hashable, CaseIterable { case voice, preview, test }
    public enum Status: String, Sendable, Hashable, CaseIterable {
        case preview, planning, running, completed, rejected, failed, partial, cancelled, dictation

        /// The history card's label (`statusText`).
        public var label: String {
            switch self {
            case .completed: "Done"
            case .dictation, .rejected: "No command matched"
            case .partial: "Stopped partway"
            case .failed: "Failed"
            case .cancelled: "Cancelled"
            case .running: "Running"
            case .planning: "Planning"
            case .preview: "Preview"
            }
        }

        /// Still in progress.
        public var isActive: Bool { self == .running || self == .planning || self == .preview }
        /// Shown with the unsuccessful indicator.
        public var isUnsuccessful: Bool { [.failed, .rejected, .dictation, .partial].contains(self) }
    }

    public var id: String
    /// ISO 8601.
    public var created: String
    public var request: String
    public var source: Source
    public var context: CommandContext
    public var status: Status
    public var plan: Plan?
    public var steps: [StepRecord]
    public var decisions: [DecisionRecord]
    public var milliseconds: Int
    public var message: String
    public var planSourceRunId: String?
    public var routineId: String?
    public var routineVersion: Int?
    /// "User marked interpretation incorrect".
    public var correction: String?

    /// A new run (`newRun`): planning, "Checking command".
    public init(id: String, request: String, context: CommandContext, source: Source = .voice, created: Date = Date()) {
        self.id = id; self.request = request; self.context = context; self.source = source; self.created = isoString(created)
        status = .planning; plan = nil; steps = []; decisions = []; milliseconds = 0; message = "Checking command"
    }

    /// The creation time, for the history's day headers.
    public var createdDate: Date? { CommandHistory.date(created) }

    public var json: StoredJSON {
        var object: [String: StoredJSON] = [
            "version": .int(1), "id": .string(id), "created": .string(created), "request": .string(request),
            "source": .string(source.rawValue), "context": context.json, "status": .string(status.rawValue),
            "steps": .array(steps.map(\.json)), "decisions": .array(decisions.map(\.json)),
            "milliseconds": .int(Int64(milliseconds)), "message": .string(message),
        ]
        if let plan { object["plan"] = plan.json }
        if let planSourceRunId { object["planSourceRunId"] = .string(planSourceRunId) }
        if let routineId { object["routineId"] = .string(routineId) }
        if let routineVersion { object["routineVersion"] = .int(Int64(routineVersion)) }
        if let correction { object["correction"] = .string(correction) }
        return .object(object)
    }

    /// A stored run (`readHistory`'s filter), or nil.
    public init?(json: StoredJSON) {
        guard let object = json.object, object["version"]?.number == 1, let id = object["id"]?.string,
              let request = object["request"]?.string, let created = object["created"]?.string,
              let status = object["status"]?.string.flatMap(Status.init(rawValue:)), let ms = object["milliseconds"]?.number, ms.isFinite,
              let context = object["context"]?.object, let steps = object["steps"]?.array, let decisions = object["decisions"]?.array else { return nil }
        self.id = id; self.request = request; self.created = created; self.status = status
        source = object["source"]?.string.flatMap(Source.init(rawValue:)) ?? .voice
        self.context = CommandContext(appId: context["appId"]?.string, appName: context["appName"]?.string,
                                      pointerDisplayId: context["pointerDisplayId"]?.string)
        plan = try? validatePlan(object["plan"])
        self.steps = steps.compactMap(StepRecord.init(json:))
        self.decisions = decisions.compactMap(DecisionRecord.init(json:))
        milliseconds = Int(ms.rounded())
        message = object["message"]?.string ?? ""
        planSourceRunId = object["planSourceRunId"]?.string
        routineId = object["routineId"]?.string
        routineVersion = object["routineVersion"]?.number.map { Int($0) }
        correction = object["correction"]?.string
    }
}
