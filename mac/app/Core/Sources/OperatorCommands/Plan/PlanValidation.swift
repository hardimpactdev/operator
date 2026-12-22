import Foundation
import OperatorCore

private let appIdentifier = JSRegex(#"^[A-Za-z0-9_.-]{3,200}$"#)

/// Checks a plan from storage, a planner or an editor field by field (`validatePlan`): known
/// fields only, 1–6 steps, plain room names, your links, http(s) web addresses, supported actions.
public func validatePlan(_ value: StoredJSON?) throws -> Plan {
    guard let plan = value?.object else { throw CommandError("Plan must be an object") }
    try allowed(plan, ["version", "steps"])
    let version = plan["version"]?.number
    guard version == 1 || version == 2, let steps = plan["steps"]?.array, (1...6).contains(steps.count) else {
        throw CommandError("Plan requires 1–6 steps and version 1 or 2")
    }
    var typed: [Step] = []
    for value in steps {
        let step = value.object
        let action = step?["action"]?.string
        if let step, action == "switch_room" {
            try allowed(step, ["action", "room"])
            guard let room = step["room"]?.string, validRoom(room) else { throw CommandError("Invalid room name") }
            typed.append(.switchRoom(room))
            continue
        }
        if let step, action == "open_link" {
            try allowed(step, ["action", "url"])
            guard let url = step["url"]?.string, validLink(url) else { throw CommandError("Invalid link") }
            typed.append(.openLink(url))
            continue
        }
        if let step, action == "open_url" {
            try allowed(step, ["action", "url", "browserId"])
            let browser = step["browserId"]
            guard let url = step["url"]?.string, webAddress(url),
                  browser == nil || browser?.string.map(browserIds.contains) == true else {
                throw CommandError("Invalid web address or browser")
            }
            typed.append(.openURL(url, browserId: browser?.string))
            continue
        }
        guard let step, let target = step["target"]?.object else { throw CommandError("Invalid step target") }
        let kind = target["kind"]?.string
        try allowed(target, kind == "app" ? ["kind", "appId"] : ["kind"])
        let resolved: Target
        switch kind {
        case "app":
            guard let appId = target["appId"]?.string, appIdentifier.test(appId) else { throw CommandError("Invalid application identifier") }
            resolved = .app(appId)
        case "current": resolved = .current
        case "previous": resolved = .previous
        default: throw CommandError("Unknown target kind")
        }
        switch action {
        case "position_window":
            try allowed(step, ["action", "target", "layout", "displayId"])
            let layoutValue = step["layout"], displayValue = step["displayId"]
            let layout = layoutValue?.string.flatMap(Layout.init(rawValue:))
            // A move to another display may keep the window's size (no layout).
            let badLayout = layoutValue == nil ? displayValue == nil : layout == nil
            let badDisplay = displayValue != nil && (displayValue?.string.map { $0.isEmpty || $0.jsLength > 100 } ?? true)
            if badLayout || badDisplay { throw CommandError("Invalid window placement") }
            typed.append(.positionWindow(resolved, layout: layout, displayId: displayValue?.string))
        case "ensure_skill":
            try allowed(step, ["action", "target", "skill", "desired"])
            guard version == 2, let skill = step["skill"]?.string.flatMap(Skill.init(rawValue:)),
                  let desired = step["desired"]?.string, !desired.isEmpty, desired.jsLength <= 80 else {
                throw CommandError("Invalid registered skill")
            }
            typed.append(.ensureSkill(resolved, skill: skill, desired: desired))
        case "ensure_control":
            try allowed(step, ["action", "target", "control"])
            guard let control = step["control"]?.string.flatMap(AppControl.init(rawValue:)) else { throw CommandError("Unsupported control") }
            typed.append(.ensureControl(resolved, control: control))
        case "activate_app", "close_window", "quit_app", "kill_app":
            try allowed(step, ["action", "target"])
            switch action {
            case "activate_app": typed.append(.activateApp(resolved))
            case "close_window": typed.append(.closeWindow(resolved))
            case "quit_app": typed.append(.quitApp(resolved))
            default: typed.append(.killApp(resolved))
            }
        default: throw CommandError("Unsupported action")
        }
    }
    return Plan(version: Int(version!), steps: typed)
}

/// Checks a typed plan as storage would (`validatePlan` on a plan the grammar or an edit made).
@discardableResult
public func validatePlan(_ plan: Plan?) throws -> Plan { try validatePlan(plan?.json) }

private func allowed(_ object: [String: StoredJSON], _ keys: Set<String>) throws {
    if object.keys.contains(where: { !keys.contains($0) }) { throw CommandError("Unknown plan field") }
}

/// Resolves the whole plan before any side effect (`resolvePlan`): every app installed (or the
/// recording-start app), displays connected, links your own. "Current" never follows focus.
public func resolvePlan(_ value: Plan?, _ inventory: Inventory, _ context: CommandContext) throws -> [ResolvedStep] {
    let plan = try validatePlan(value)
    var previous: String?
    return try plan.steps.map { step in
        switch step {
        case .switchRoom(let room):
            // A room switch changes which apps and windows are in front: nothing after it may mean "it".
            previous = nil
            return ResolvedStep(action: .switchRoom, appId: roomsAppId, room: room)
        case .openLink(let url):
            // Only links you entered as triggers run; a stored or planned URL must still be one of them.
            guard inventory.links?.contains(where: { $0.url == url }) == true else {
                throw CommandError("Link is not one of your custom triggers")
            }
            previous = nil
            return ResolvedStep(action: .openLink, appId: "", url: url)
        case .openURL(let url, let browser):
            if let browser, !inventory.apps.contains(where: { $0.id == browser }) { throw CommandError("That browser is not installed") }
            previous = nil
            return ResolvedStep(action: .openURL, appId: browser ?? "", url: url, browserId: browser)
        default: break
        }
        let target = step.target!
        let appId: String? = switch target {
        case .app(let id): id
        case .current: context.appId
        case .previous: previous
        }
        // The recording-start app counts even when it is not installed in a scanned folder (a dev
        // build such as Conn (Dev)): it was running and in front when the recording started.
        guard let appId, !appId.isEmpty, !appId.hasPrefix(ProductIdentity.bundleID),
              appId == context.appId || inventory.apps.contains(where: { $0.id == appId }) else {
            throw CommandError("Application target is missing or unavailable")
        }
        var result = ResolvedStep(action: step.action, appId: appId)
        switch step {
        case .ensureSkill(let target, let skill, let desired):
            guard inventory.controlTrial, Skills.supports(appId: appId, skill: skill, desired: desired) else {
                throw CommandError("Control trial is disabled or this desired state has no verified adapter")
            }
            result.skill = skill
            result.desired = desired
            if target == .current { result.recordingWindow = true }
        case .ensureControl(_, let control):
            guard ["com.nckrtl.conn", "com.t3tools.t3code"].contains(appId) else {
                throw CommandError("This app has no verified control adapter yet")
            }
            result.control = control
        case .positionWindow(_, let layout, let requested):
            let display = requested ?? context.pointerDisplayId ?? inventory.displays.first { $0.containsPointer == true }?.id
            guard let display, display == otherDisplay ? inventory.displays.count == 2 : inventory.displays.contains(where: { $0.id == display }) else {
                throw CommandError("Requested display is unavailable")
            }
            result.layout = layout
            result.displayId = display
        default: break
        }
        previous = appId
        return result
    }
}
