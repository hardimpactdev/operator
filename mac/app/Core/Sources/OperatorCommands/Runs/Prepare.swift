import Foundation
import OperatorCore

/// The online planner's answer: a plan to validate and the decision to record.
public struct PlannerAnswer: Sendable {
    public var plan: StoredJSON?
    public var decision: DecisionRecord
    public init(plan: StoredJSON?, decision: DecisionRecord) { self.plan = plan; self.decision = decision }
}

/// Asks a planner for a typed plan (the online planner; off, see `Skills.onlinePlanner`).
public typealias CommandPlanner = @MainActor (_ request: String, _ context: CommandContext) async throws -> PlannerAnswer

/// From a request to a checked plan (port of `src/routines/prepare.ts`): the narration guard, a
/// saved command, the local grammar, then the optional planner. All candidates and complete
/// plans are checked before any native action.
public enum CommandPreparation {
    @MainActor
    public static func prepare(_ run: inout CommandRun, _ inventory: Inventory, saved: [SavedCommand], planner: CommandPlanner?,
                               cancelled: () -> Bool, now: () -> Date = Date.init) async throws -> (plan: Plan?, routine: SavedCommand?) {
        let start = now()
        let request = run.request
        if Contracts.nonActionRequest(request) {
            run.decisions.append(DecisionRecord(purpose: "request_kind", engine: "local", version: "1", milliseconds: 0,
                                                input: .object(["request": .string(request)]), answer: .object(["kind": .string("non_action")]),
                                                reason: "Narration, information or quoted text; no actions performed"))
            return (nil, nil)
        }
        let match = SavedCommands.match(request, inventory, run.context, in: saved)
        run.decisions.append(DecisionRecord(
            purpose: "routine_title_ranking", engine: "local lexical", version: "1", milliseconds: milliseconds(from: start, to: now()),
            input: .object(["request": .string(request)]),
            answer: .array(match.candidates.map { .object(["id": .string($0.id), "title": .string($0.title), "score": .double($0.score)]) }),
            reason: "Retrieval scores only, not calibrated probabilities"))
        run.decisions.append(DecisionRecord(
            purpose: "routine_compatibility", engine: "full semantic comparison", version: "1", milliseconds: milliseconds(from: start, to: now()),
            input: .object(["request": .string(request)]), answer: .array(match.candidates.map(\.json)),
            reason: match.routine != nil ? "Full compatible routine selected" : "No compatible routine"))
        if cancelled() { return (nil, nil) }
        if let plan = match.plan, let routine = match.routine {
            run.routineId = routine.id
            run.routineVersion = routine.version
            return (plan, routine)
        }
        var plan = Grammar.parseLocal(request, inventory)
        if let local = plan {
            do { _ = try resolvePlan(local, inventory, run.context) } catch {
                run.decisions.append(DecisionRecord(
                    purpose: "local_resolution", engine: "local", version: "1", milliseconds: 0,
                    input: .object(["request": .string(request), "context": run.context.json]),
                    answer: .object(["status": .string("rejected"), "plan": local.json]),
                    reason: "Error: \(message(error)). Trying the constrained planner before any action."))
                plan = nil
            }
        }
        run.decisions.append(DecisionRecord(purpose: "typed_plan", engine: "local grammar", version: "1", milliseconds: milliseconds(from: start, to: now()),
                                            input: .object(["request": .string(request)]), answer: plan?.json ?? .null,
                                            reason: plan != nil ? "Complete supported plan" : "No complete supported plan"))
        if plan == nil, let planner {
            let before = now()
            var received = false
            do {
                let result = try await planner(request, run.context)
                received = true
                var decision = result.decision
                decision.invocation = true
                run.decisions.append(decision)
                if cancelled() { return (nil, nil) }
                if result.plan?["steps"]?.array?.isEmpty == true { return (nil, nil) }
                plan = try validatePlannerPlan(result.plan, request: request)
            } catch {
                run.decisions.append(DecisionRecord(purpose: "decomposition_error", invocation: !received, engine: "llm", version: "routine-planner-v2",
                                                    milliseconds: milliseconds(from: before, to: now()), input: .object(["request": .string(request)]),
                                                    reason: message(error)))
                throw error
            }
        }
        if let plan { _ = try resolvePlan(plan, inventory, run.context) }
        return cancelled() ? (nil, nil) : (plan, nil)
    }

    private static let currentReference = JSRegex(#"\b(this app|this window|current app|current window)\b"#, ignoreCase: true)

    /// A planner's plan: only open, place and control steps, and "this app" kept.
    public static func validatePlannerPlan(_ value: StoredJSON?, request: String) throws -> Plan {
        if Contracts.nonActionRequest(request) {
            throw CommandError("This request describes or asks about an action rather than requesting execution")
        }
        let plan = try validatePlan(value)
        let allowed: Set<StepAction> = [.activateApp, .positionWindow, .ensureControl, .ensureSkill]
        if plan.steps.contains(where: { step in
            if !allowed.contains(step.action) { return true }
            if case .positionWindow(_, _, let display) = step, display != nil { return true }
            return false
        }) {
            throw CommandError("Planner returned an unsupported operation")
        }
        if currentReference.test(request), !plan.steps.contains(where: { $0.target == .current }) {
            throw CommandError("Planner did not preserve the recording-start app reference")
        }
        return plan
    }

    static func message(_ error: Error) -> String {
        (error as? CommandError)?.message ?? (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}
