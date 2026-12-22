import Foundation
import OperatorCore

/// A command's cancellation (JavaScript's `AbortSignal`): Escape aborts it; steps watch it.
@MainActor
public final class CommandSignal {
    public private(set) var aborted = false
    private var handlers: [Int: () -> Void] = [:]
    private var next = 0

    public init() {}

    public func abort() {
        guard !aborted else { return }
        aborted = true
        let current = handlers
        handlers.removeAll()
        for key in current.keys.sorted() { current[key]?() }
    }

    /// Runs `handler` once on abort; returns a token for `remove`.
    @discardableResult
    public func onAbort(_ handler: @escaping () -> Void) -> Int {
        next += 1
        handlers[next] = handler
        return next
    }

    public func remove(_ token: Int) { handlers[token] = nil }
}

/// Runs one step and verifies it: `(step, step request ID, signal, previous step's app)`.
public typealias StepExecutor = @MainActor (ResolvedStep, String, CommandSignal, String?) async throws -> Outcome

/// The result of running a plan.
public struct Execution: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable { case completed, rejected, failed, partial, cancelled }
    public var status: Status
    public var steps: [StepRecord]
    /// An action may have reached macOS: the transcript is never pasted after this.
    public var attempted: Bool
    public var message: String
    public var milliseconds: Int
}

/// Owns one active sequence (port of `SequenceExecutor` in `src/routines/executor.ts`). The whole
/// plan resolves before any step; steps run in order and the first failure stops the rest.
/// Duplicate IDs never dispatch twice, including after completion.
@MainActor
public final class SequenceExecutor {
    private var runs: [String: Task<Execution, Never>] = [:]
    private var order: [String] = []
    private var active: (id: String, signal: CommandSignal)?
    private let now: () -> Date

    public init(now: @escaping () -> Date = Date.init) { self.now = now }

    /// Escape: the active sequence stops before its next step; a step in flight is told to stop.
    public func cancel() { active?.signal.abort() }

    public func run(_ id: String, plan: Plan, inventory: Inventory, context: CommandContext, execute: @escaping StepExecutor,
                    onStep: @escaping @MainActor (StepRecord) -> Void = { _ in }) async -> Execution {
        if let existing = runs[id] { return await existing.value }
        cancel()
        let signal = CommandSignal()
        active = (id, signal)
        let task = Task { @MainActor [weak self] () -> Execution in
            let result = await Self.perform(id, plan, inventory, context, execute, signal, onStep, now: self?.now ?? Date.init)
            if self?.active?.id == id { self?.active = nil }
            return result
        }
        runs[id] = task
        order.append(id)
        // Recent IDs are kept to refuse duplicate worker results without unbounded growth.
        if order.count > 200 { runs[order.removeFirst()] = nil }
        return await task.value
    }

    private static func perform(_ id: String, _ plan: Plan, _ inventory: Inventory, _ context: CommandContext, _ execute: StepExecutor,
                                _ signal: CommandSignal, _ onStep: @MainActor (StepRecord) -> Void, now: () -> Date) async -> Execution {
        let start = now()
        var records: [StepRecord] = []
        var attempted = false
        func finish(_ status: Execution.Status, _ message: String) -> Execution {
            Execution(status: status, steps: records, attempted: attempted, message: message, milliseconds: milliseconds(from: start, to: now()))
        }
        let steps: [ResolvedStep]
        do { steps = try resolvePlan(plan, inventory, context) } catch {
            return finish(.rejected, (error as? CommandError)?.message ?? "Invalid plan")
        }
        var previousAppId = context.appId
        for (index, step) in steps.enumerated() {
            if signal.aborted { return finish(.cancelled, "Command cancelled") }
            var record = StepRecord(id: "\(id):\(index)", contract: Contracts.contract(step.action), step: step, started: isoString(now()), status: .running)
            records.append(record)
            onStep(record)
            let stepStart = now()
            // Attempted: an action might have reached operator-native. Never paste after this point.
            attempted = true
            do {
                let outcome = try await execute(step, record.id, signal, previousAppId)
                record.outcome = outcome
                record.status = signal.aborted ? .cancelled : outcome.status == .success ? (outcome.skipped == true ? .skipped : .completed) : .failed
            } catch {
                record.status = signal.aborted ? .cancelled : .failed
                record.outcome = .failed(signal.aborted ? "cancelled" : "execution_error", (error as? LocalizedError)?.errorDescription ?? "Action failed")
            }
            record.milliseconds = milliseconds(from: stepStart, to: now())
            records[records.count - 1] = record
            onStep(record)
            if signal.aborted { return finish(.cancelled, "Command cancelled") }
            if record.status == .failed {
                let partial = records.contains { $0.status == .completed || $0.status == .skipped } || record.outcome?.status == .partial
                let message = record.outcome?.message ?? ""
                return finish(partial ? .partial : .failed, message.isEmpty ? "Action failed" : message)
            }
            previousAppId = step.action.clearsPrevious ? nil : step.appId
        }
        return finish(.completed, "\(records.count) step\(records.count == 1 ? "" : "s") verified")
    }
}
