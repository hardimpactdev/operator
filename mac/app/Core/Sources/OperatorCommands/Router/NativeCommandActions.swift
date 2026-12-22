import Foundation
import OperatorCore

/// The macOS side of commands that does not go through operator-native: the inventory, opening an
/// app, and Rooms (`MacCommandSystem`; tests use a fake).
@MainActor
public protocol CommandSystem: AnyObject {
    /// Installed apps with their built-in aliases and versions, connected displays and Rooms'
    /// rooms; without your triggers or web addresses. `refresh` rescans the app folders.
    func inventory(refresh: Bool) async throws -> Inventory
    /// Opens an installed app (`/usr/bin/open <path>`); a frontmost copy of a shared bundle ID counts.
    func openApp(_ appId: String) async throws
    /// `rooms switch <words> --json`: Rooms' checked result (`Rooms.parseResult`).
    func switchRoom(_ room: String) async throws -> StoredJSON
}

/// Runs resolved steps through operator-native and waits for its verification (port of
/// `src/routines/native.ts`): request-scoped IDs, a 12-second deadline, and `navigationPositioned`
/// results matched by ID. Escape tells operator-native to stop (`cancelNavigationWindow`); a late
/// result cannot act.
@MainActor
final class NativeCommandActions {
    static let deadline: Double = 12

    private let channel: HelperChannel
    private let system: CommandSystem
    private let clock: DictationClock
    private var waiting: [String: (HelperEvent) -> Void] = [:]

    init(channel: HelperChannel, system: CommandSystem, clock: DictationClock) {
        self.channel = channel; self.system = system; self.clock = clock
    }

    /// A helper event: true when it answered a step.
    @discardableResult
    func handle(_ event: HelperEvent) -> Bool {
        guard event.kind == .navigationPositioned, let id = event.requestId, let resolve = waiting[id] else { return false }
        resolve(event)
        return true
    }

    func perform(_ step: ResolvedStep, _ requestId: String, _ signal: CommandSignal, _ previousAppId: String?) async -> Outcome {
        if step.action == .switchRoom { return await switchRoom(step.room ?? "", signal) }
        if step.action == .ensureSkill && !Skills.controlTrial { return .failed("trial_disabled", "App controls trial is disabled") }
        // Moving from a prior step's app to another target needs focus: check it before addressing a
        // control or window. Never retarget to whichever app happens to be frontmost.
        var focus: StoredJSON?
        if [.positionWindow, .ensureControl, .ensureSkill].contains(step.action), step.appId != previousAppId {
            let focused = await perform(ResolvedStep(action: .activateApp, appId: step.appId), "\(requestId):focus", signal, nil)
            if focused.status != .success || signal.aborted { return focused }
            focus = focused.evidence
        }
        let line = Self.command(step, requestId: requestId)
        return await withCheckedContinuation { continuation in
            let pending = Pending(continuation)
            let cancelNative = { [channel] in
                try? channel.send(.native, line: (try? HelperJSON.object(["action": "cancelNavigationWindow", "requestId": .string(requestId)]).encodedLine()) ?? "")
            }
            pending.cleanup = { [weak self] in self?.waiting[requestId] = nil }
            waiting[requestId] = { event in
                var evidence = StoredJSON(.object(event.fields)).object ?? [:]
                if let focus { evidence["focusPrecondition"] = focus }
                pending.finish(Outcome(status: event["status"]?.string.flatMap(Outcome.Status.init(rawValue:)) ?? .failed,
                                       code: event["code"]?.string ?? "", message: event.message ?? "", evidence: .object(evidence),
                                       skipped: event["skipped"]?.bool))
            }
            pending.timer = clock.schedule(after: Self.deadline) {
                cancelNative()
                pending.finish(.failed("verification_timeout", "Action verification timed out"))
            }
            let token = signal.onAbort {
                cancelNative()
                pending.finish(.failed("cancelled", "Command cancelled"))
            }
            pending.cleanupSignal = { signal.remove(token) }
            if signal.aborted {
                cancelNative()
                pending.finish(.failed("cancelled", "Command cancelled"))
                return
            }
            Task { @MainActor [system, channel] in
                do {
                    if step.action == .activateApp {
                        if signal.aborted || pending.finished { return }
                        try await system.openApp(step.appId)
                    }
                    if signal.aborted || pending.finished { return }
                    try channel.send(.native, line: line)
                } catch {
                    let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                    pending.finish(.failed("native_unavailable", "Native action could not be verified: \(text.prefix(400))"))
                }
            }
        }
    }

    private func switchRoom(_ room: String, _ signal: CommandSignal) async -> Outcome {
        if signal.aborted { return .failed("cancelled", "Command cancelled") }
        do {
            let result = try await system.switchRoom(room)
            // A switch that already started finishes; cancellation stops the steps after it.
            if signal.aborted { return .failed("cancelled", "Command cancelled") }
            return Rooms.outcome(result)
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            return .failed("rooms_unavailable", String(text.prefix(400)))
        }
    }

    /// The operator-native request for a step.
    static func command(_ step: ResolvedStep, requestId: String) -> String {
        var command: [String: HelperJSON]
        switch step.action {
        case .openLink:
            command = ["action": "openLink", "url": .string(step.url ?? "")]
        case .openURL:
            command = ["action": "openNavigationURL", "url": .string(step.url ?? ""), "layout": "none"]
            if let browser = step.browserId { command["browserId"] = .string(browser) }
        case .ensureSkill:
            command = ["action": "ensureRegisteredControl", "bundleId": .string(step.appId), "skill": .string(step.skill?.rawValue ?? ""),
                       "desired": .string(step.desired ?? ""), "recordingWindow": .bool(step.recordingWindow == true), "trial": .bool(Skills.controlTrial)]
        case .ensureControl:
            command = ["action": "ensureAppControl", "bundleId": .string(step.appId), "control": .string(step.control?.rawValue ?? "")]
        case .closeWindow, .quitApp, .killApp:
            command = ["action": "manageNavigationApp", "operation": .string(step.action.rawValue), "bundleId": .string(step.appId)]
        default:
            // Opening an app verifies it with a placement that changes nothing ("none").
            command = ["action": "positionNavigationWindow", "bundleId": .string(step.appId), "layout": .string(step.layout?.rawValue ?? "none")]
            if let display = step.displayId { command["displayId"] = .string(display) }
        }
        command["requestId"] = .string(requestId)
        return (try? HelperJSON.object(command).encodedLine()) ?? "{}"
    }

    /// One step waiting for operator-native; finishes once.
    @MainActor private final class Pending {
        let continuation: CheckedContinuation<Outcome, Never>
        var finished = false
        var timer: (any DictationTimer)?
        var cleanup: (() -> Void)?
        var cleanupSignal: (() -> Void)?
        init(_ continuation: CheckedContinuation<Outcome, Never>) { self.continuation = continuation }

        func finish(_ outcome: Outcome) {
            guard !finished else { return }
            finished = true
            timer?.cancel()
            cleanup?()
            cleanupSignal?()
            continuation.resume(returning: outcome)
        }
    }
}
