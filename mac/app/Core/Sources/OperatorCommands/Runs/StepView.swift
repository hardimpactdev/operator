import Foundation

/// A step as the history shows it (port of `src/routines/stepView.ts`): the planned steps with
/// what was recorded. Never infer success from a planned step.
public struct VisibleStep: Sendable, Hashable {
    public enum Status: String, Sendable, Hashable {
        case running, completed, failed, cancelled, skipped, waiting
        case notRun = "not_run"

        /// The step card's label (`StepTimeline`).
        public var label: String {
            switch self {
            case .completed: "Done"
            case .skipped: "Already done"
            case .running: "Running"
            case .failed: "Failed"
            case .cancelled: "Cancelled"
            case .waiting: "Waiting"
            case .notRun: "Not run"
            }
        }
    }

    public var title: String
    /// An app name, a link, or "Rooms".
    public var target: String
    /// For the app icon.
    public var appId: String?
    public var status: Status
    public var milliseconds: Int?
    public var reason: String
    public var code: String?

    /// The code as the card's meta line words it ("context changed").
    public var codeText: String? {
        guard let code else { return nil }
        switch code {
        case "context_changed": return "context changed"
        case "context_unavailable": return "context unavailable"
        case "thread_changed": return "legacy log: thread changed or context unavailable"
        default: return code.replacingOccurrences(of: "_", with: " ")
        }
    }
}

public enum StepView {
    /// Only recorded success or an already-satisfied step counts as complete.
    public static func progress(_ run: CommandRun) -> String {
        let steps = visibleSteps(run)
        let completed = steps.filter { $0.status == .completed || $0.status == .skipped }.count
        return "\(completed)/\(steps.count) steps"
    }

    /// The step's title ("Position window · right half").
    public static func title(_ step: ResolvedStep) -> String {
        title(step.action, layout: step.layout, displayId: step.displayId, skill: step.skill, desired: step.desired, control: step.control, room: step.room)
    }

    public static func title(_ step: Step) -> String {
        switch step {
        case .positionWindow(_, let layout, let display): title(.positionWindow, layout: layout, displayId: display)
        case .ensureSkill(_, let skill, let desired): title(.ensureSkill, skill: skill, desired: desired)
        case .ensureControl(_, let control): title(.ensureControl, control: control)
        case .switchRoom(let room): title(.switchRoom, room: room)
        default: title(step.action)
        }
    }

    static func title(_ action: StepAction, layout: Layout? = nil, displayId: String? = nil, skill: Skill? = nil, desired: String? = nil,
                      control: AppControl? = nil, room: String? = nil) -> String {
        switch action {
        case .activateApp: return "Open app"
        case .positionWindow:
            guard let layout else { return "Move window to another display" }
            return "Position window · \(layout.rawValue.replacingOccurrences(of: "_", with: " "))\(displayId != nil ? " on another display" : "")"
        case .ensureSkill: return "\(skill == .sidebar ? "Sidebar" : "Select tab") · \(desired ?? "")"
        case .ensureControl: return control == .terminal ? "Show terminal" : "Open integrated browser"
        case .closeWindow: return "Close window"
        case .quitApp: return "Quit app"
        case .killApp: return "Force quit app"
        case .switchRoom: return "Switch room · \(room ?? "requested room")"
        case .openLink: return "Open link"
        case .openURL: return "Open website"
        }
    }

    /// The run's steps for its timeline (`visibleSteps`).
    public static func visibleSteps(_ run: CommandRun) -> [VisibleStep] {
        let count = run.plan?.steps.count ?? run.steps.count
        var previousAppId: String?
        let waiting = [CommandRun.Status.planning, .running, .preview].contains(run.status)
        return (0..<count).map { index in
            let record = index < run.steps.count ? run.steps[index] : nil
            let planned = run.plan.flatMap { index < $0.steps.count ? $0.steps[index] : nil }
            let action = record?.step.action ?? planned!.action
            let reference = planned?.target
            let link = action == .openLink || action == .openURL
            let url = record?.step.url ?? plannedURL(planned)
            let appId: String?
            if action == .openURL {
                appId = record?.step.browserId ?? plannedBrowser(planned)
            } else if link {
                appId = nil
            } else if let recorded = record?.step.appId, !recorded.isEmpty {
                appId = recorded
            } else {
                switch reference {
                case .app(let id): appId = id
                case .current: appId = run.context.appId
                default: appId = previousAppId
                }
            }
            previousAppId = action == .switchRoom || link ? nil : appId
            let target: String
            if link {
                target = url ?? "Link"
            } else if action == .switchRoom {
                target = "Rooms"
            } else if appId == run.context.appId, let name = run.context.appName, !name.isEmpty {
                target = name
            } else if let appId, !appId.isEmpty {
                target = appId
            } else {
                target = reference == .current ? "Recording-start app" : reference == .previous ? "Previous step’s app" : "Target app"
            }
            let status: VisibleStep.Status = record.map { VisibleStep.Status(rawValue: $0.status.rawValue)! } ?? (waiting ? .waiting : .notRun)
            let message = record?.outcome?.message ?? ""
            let reason = !message.isEmpty ? message
                : record?.status == .running ? "Waiting for the app to confirm the result."
                : record != nil ? "No additional details recorded."
                : waiting ? "This step has not started." : "Didn’t run because the command stopped before this step."
            let title = record.map { record in
                var step = record.step
                // Resolution adds the pointer display even when no display was spoken.
                if step.displayId == run.context.pointerDisplayId { step.displayId = nil }
                return title(step)
            } ?? planned.map(title) ?? ""
            return VisibleStep(title: title, target: target, appId: appId, status: status, milliseconds: record?.milliseconds, reason: reason,
                               code: record?.outcome?.code)
        }
    }

    private static func plannedURL(_ step: Step?) -> String? {
        switch step {
        case .openLink(let url), .openURL(let url, _): url
        default: nil
        }
    }

    private static func plannedBrowser(_ step: Step?) -> String? {
        if case .openURL(_, let browser) = step { return browser }
        return nil
    }
}

extension StepView {
    /// A planned step in plain words (Saved commands' and Try a command's step list), with app names
    /// from `appName` (the inventory's, else the bundle ID).
    public static func describe(_ step: Step, appName: (String) -> String) -> String {
        func app(_ target: Target) -> String {
            switch target {
            case .app(let id): appName(id)
            case .current: "this app"
            case .previous: "the same app"
            }
        }
        switch step {
        case .switchRoom(let room): return "Switch to room \(room)"
        case .openLink(let url): return "Open \(url)"
        case .openURL(let url, let browser): return "Open \(url)\(browser.map { " in \(appName($0))" } ?? "")"
        case .activateApp(let target): return "Open \(app(target))"
        case .positionWindow(let target, let layout, let display):
            let place = layout.map { " to the \($0.spokenName)" } ?? ""
            let screen = display.map { $0 == otherDisplay ? " on the other display" : " on another display" } ?? ""
            return "Move \(app(target))\(place)\(screen)"
        case .ensureControl(let target, let control): return "Show the \(control == .terminal ? "terminal" : "integrated browser") in \(app(target))"
        case .ensureSkill(let target, let skill, let desired): return "\(skill == .sidebar ? "Sidebar" : "Select tab") \(desired) in \(app(target))"
        case .closeWindow(let target): return "Close the window of \(app(target))"
        case .quitApp(let target): return "Quit \(app(target))"
        case .killApp(let target): return "Force quit \(app(target))"
        }
    }
}
