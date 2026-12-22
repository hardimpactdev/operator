import Foundation
import OperatorCore

/// The typed plans of voice commands (port of `src/routines/plan.ts`). Semantic plans never
/// contain coordinates, shell commands, or Accessibility handles.

/// An error a person can read; plan checks, saved-command edits and trigger edits throw it.
public struct CommandError: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// A window layout on a display's usable area.
public enum Layout: String, Sendable, Codable, CaseIterable, Hashable {
    case leftHalf = "left_half", rightHalf = "right_half", topHalf = "top_half", bottomHalf = "bottom_half"
    case topLeft = "top_left", topRight = "top_right", bottomLeft = "bottom_left", bottomRight = "bottom_right"
    case maximize

    /// "left half", "full screen" (Saved commands' step list).
    public var spokenName: String {
        switch self {
        case .maximize: "full screen"
        default: rawValue.replacingOccurrences(of: "_", with: " ")
        }
    }
}

/// An installed app the commands can reach, with its aliases (built-in and your app triggers).
public struct AppChoice: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var aliases: [String]
    /// `CFBundleShortVersionString` (saved commands with fixed steps check it).
    public var version: String?
    public init(id: String, name: String, aliases: [String] = [], version: String? = nil) {
        self.id = id; self.name = name; self.aliases = aliases; self.version = version
    }
}

/// A room Rooms lists (`rooms list --json`), with the phrases your room triggers link to it.
public struct RoomChoice: Sendable, Hashable, Codable, Identifiable {
    public var slug: String
    public var name: String
    public var aliases: [String]
    public var learned: [String]?
    public var id: String { slug }
    public init(slug: String, name: String, aliases: [String] = [], learned: [String]? = nil) {
        self.slug = slug; self.name = name; self.aliases = aliases; self.learned = learned
    }
}

/// A connected display in AppKit points (y grows upward), as `displays.rs` reported it.
public struct DisplayChoice: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var containsPointer: Bool?
    public var primary: Bool?
    public var builtin: Bool?
    public var x: Double?
    public var y: Double?
    public var width: Double?
    public var height: Double?

    public init(id: String, name: String, containsPointer: Bool? = nil, primary: Bool? = nil, builtin: Bool? = nil,
                x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil) {
        self.id = id; self.name = name; self.containsPointer = containsPointer; self.primary = primary; self.builtin = builtin
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    enum CodingKeys: String, CodingKey {
        case id, name, primary, builtin, x, y, width, height
        case containsPointer = "contains_pointer"
    }
}

/// A link trigger, as the inventory carries it.
public struct LinkChoice: Sendable, Hashable, Codable {
    public var name: String
    public var phrases: [String]
    public var url: String
    public init(name: String, phrases: [String], url: String) { self.name = name; self.phrases = phrases; self.url = url }
}

/// What commands can act on: installed apps, connected displays, Rooms' rooms, your links, and
/// this request's spoken web address candidates (`voice_urls.rs`).
public struct Inventory: Sendable, Hashable, Codable {
    public var controlTrial: Bool
    public var apps: [AppChoice]
    public var displays: [DisplayChoice]
    public var rooms: [RoomChoice]?
    public var links: [LinkChoice]?
    public var urls: [String]?

    public init(controlTrial: Bool = false, apps: [AppChoice], displays: [DisplayChoice], rooms: [RoomChoice]? = nil,
                links: [LinkChoice]? = nil, urls: [String]? = nil) {
        self.controlTrial = controlTrial; self.apps = apps; self.displays = displays; self.rooms = rooms
        self.links = links; self.urls = urls
    }
}

/// The recording-start context a plan resolves against.
public struct CommandContext: Sendable, Hashable, Codable {
    public var appId: String?
    public var appName: String?
    public var pointerDisplayId: String?
    public init(appId: String? = nil, appName: String? = nil, pointerDisplayId: String? = nil) {
        self.appId = appId; self.appName = appName; self.pointerDisplayId = pointerDisplayId
    }

    /// From operator-native's `navigationContext` (`RecordingContext.swift`).
    public init(navigationContext: HelperJSON?) {
        self.init(appId: navigationContext?["appId"]?.string, appName: navigationContext?["appName"]?.string,
                  pointerDisplayId: navigationContext?["pointerDisplayId"]?.string)
    }

    var json: StoredJSON {
        var object: [String: StoredJSON] = [:]
        if let appId { object["appId"] = .string(appId) }
        if let appName { object["appName"] = .string(appName) }
        if let pointerDisplayId { object["pointerDisplayId"] = .string(pointerDisplayId) }
        return .object(object)
    }
}

/// Which app a step acts on: a named one, the recording-start app, or the previous step's.
public enum Target: Sendable, Hashable {
    case app(String)
    case current
    case previous

    var json: StoredJSON {
        switch self {
        case .app(let id): .object(["kind": .string("app"), "appId": .string(id)])
        case .current: .object(["kind": .string("current")])
        case .previous: .object(["kind": .string("previous")])
        }
    }
}

/// The step actions, by their stored names.
public enum StepAction: String, Sendable, Codable, CaseIterable, Hashable {
    case activateApp = "activate_app"
    case positionWindow = "position_window"
    case ensureSkill = "ensure_skill"
    case ensureControl = "ensure_control"
    case closeWindow = "close_window"
    case quitApp = "quit_app"
    case killApp = "kill_app"
    case switchRoom = "switch_room"
    case openLink = "open_link"
    case openURL = "open_url"

    /// After these, "it" names no app.
    var clearsPrevious: Bool { [.closeWindow, .quitApp, .killApp, .switchRoom, .openLink, .openURL].contains(self) }
}

/// A registered control skill of the App controls trial.
public enum Skill: String, Sendable, Codable, CaseIterable, Hashable {
    case selectTab = "select_tab"
    case sidebar
}

/// A T3 named control.
public enum AppControl: String, Sendable, Codable, CaseIterable, Hashable {
    case integratedBrowser = "integrated_browser"
    case terminal
}

/// One typed step.
public enum Step: Sendable, Hashable {
    case activateApp(Target)
    /// A layout, a display, or both (a move to another display may keep the window's size).
    case positionWindow(Target, layout: Layout?, displayId: String?)
    case ensureSkill(Target, skill: Skill, desired: String)
    case ensureControl(Target, control: AppControl)
    case closeWindow(Target)
    case quitApp(Target)
    case killApp(Target)
    /// The spoken room words, passed to Rooms unchanged.
    case switchRoom(String)
    /// A URL from your link triggers.
    case openLink(String)
    /// A spoken web address, optionally in a named browser.
    case openURL(String, browserId: String?)

    public var action: StepAction {
        switch self {
        case .activateApp: .activateApp
        case .positionWindow: .positionWindow
        case .ensureSkill: .ensureSkill
        case .ensureControl: .ensureControl
        case .closeWindow: .closeWindow
        case .quitApp: .quitApp
        case .killApp: .killApp
        case .switchRoom: .switchRoom
        case .openLink: .openLink
        case .openURL: .openURL
        }
    }

    public var target: Target? {
        switch self {
        case .activateApp(let t), .positionWindow(let t, _, _), .ensureSkill(let t, _, _), .ensureControl(let t, _),
             .closeWindow(let t), .quitApp(let t), .killApp(let t): t
        case .switchRoom, .openLink, .openURL: nil
        }
    }

    /// The same step for another target (saved-command parameters).
    func with(target: Target) -> Step {
        switch self {
        case .activateApp: .activateApp(target)
        case .positionWindow(_, let layout, let display): .positionWindow(target, layout: layout, displayId: display)
        case .ensureSkill(_, let skill, let desired): .ensureSkill(target, skill: skill, desired: desired)
        case .ensureControl(_, let control): .ensureControl(target, control: control)
        case .closeWindow: .closeWindow(target)
        case .quitApp: .quitApp(target)
        case .killApp: .killApp(target)
        case .switchRoom, .openLink, .openURL: self
        }
    }

    /// The stored JSON, as `plan.ts` wrote it.
    public var json: StoredJSON {
        var object: [String: StoredJSON] = ["action": .string(action.rawValue)]
        if let target { object["target"] = target.json }
        switch self {
        case .positionWindow(_, let layout, let display):
            if let layout { object["layout"] = .string(layout.rawValue) }
            if let display { object["displayId"] = .string(display) }
        case .ensureSkill(_, let skill, let desired):
            object["skill"] = .string(skill.rawValue)
            object["desired"] = .string(desired)
        case .ensureControl(_, let control): object["control"] = .string(control.rawValue)
        case .switchRoom(let room): object["room"] = .string(room)
        case .openLink(let url): object["url"] = .string(url)
        case .openURL(let url, let browser):
            object["url"] = .string(url)
            if let browser { object["browserId"] = .string(browser) }
        default: break
        }
        return .object(object)
    }
}

/// A complete plan: 1–6 steps; version 2 only with registered-control steps.
public struct Plan: Sendable, Hashable {
    public var version: Int
    public var steps: [Step]
    public init(version: Int = 1, steps: [Step]) { self.version = version; self.steps = steps }

    public var json: StoredJSON { .object(["version": .int(Int64(version)), "steps": .array(steps.map(\.json))]) }
}

extension Plan: Codable {
    public init(from decoder: any Decoder) throws { self = try validatePlan(StoredJSON(from: decoder)) }
    public func encode(to encoder: any Encoder) throws { try json.encode(to: encoder) }
}

/// A step resolved against the inventory and context: what the executor runs.
public struct ResolvedStep: Sendable, Hashable {
    public var action: StepAction
    public var appId: String
    /// A registered control on the recording-start window.
    public var recordingWindow: Bool?
    public var layout: Layout?
    public var displayId: String?
    public var skill: Skill?
    public var desired: String?
    public var control: AppControl?
    public var room: String?
    public var url: String?
    public var browserId: String?

    public init(action: StepAction, appId: String, recordingWindow: Bool? = nil, layout: Layout? = nil, displayId: String? = nil,
                skill: Skill? = nil, desired: String? = nil, control: AppControl? = nil, room: String? = nil, url: String? = nil,
                browserId: String? = nil) {
        self.action = action; self.appId = appId; self.recordingWindow = recordingWindow; self.layout = layout
        self.displayId = displayId; self.skill = skill; self.desired = desired; self.control = control; self.room = room
        self.url = url; self.browserId = browserId
    }

    public var json: StoredJSON {
        var object: [String: StoredJSON] = ["action": .string(action.rawValue), "appId": .string(appId)]
        if let recordingWindow { object["recordingWindow"] = .bool(recordingWindow) }
        if let layout { object["layout"] = .string(layout.rawValue) }
        if let displayId { object["displayId"] = .string(displayId) }
        if let skill { object["skill"] = .string(skill.rawValue) }
        if let desired { object["desired"] = .string(desired) }
        if let control { object["control"] = .string(control.rawValue) }
        if let room { object["room"] = .string(room) }
        if let url { object["url"] = .string(url) }
        if let browserId { object["browserId"] = .string(browserId) }
        return .object(object)
    }

    /// Reads a stored step; nil when it is not one.
    public init?(json: StoredJSON?) {
        guard let object = json?.object, let action = object["action"]?.string.flatMap(StepAction.init(rawValue:)) else { return nil }
        self.init(action: action, appId: object["appId"]?.string ?? "", recordingWindow: object["recordingWindow"]?.bool,
                  layout: object["layout"]?.string.flatMap(Layout.init(rawValue:)), displayId: object["displayId"]?.string,
                  skill: object["skill"]?.string.flatMap(Skill.init(rawValue:)), desired: object["desired"]?.string,
                  control: object["control"]?.string.flatMap(AppControl.init(rawValue:)), room: object["room"]?.string,
                  url: object["url"]?.string, browserId: object["browserId"]?.string)
    }
}

extension ResolvedStep: Codable {
    public init(from decoder: any Decoder) throws {
        guard let step = ResolvedStep(json: try StoredJSON(from: decoder)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not a resolved step"))
        }
        self = step
    }
    public func encode(to encoder: any Encoder) throws { try json.encode(to: encoder) }
}

/// Display ID for "the other screen": with exactly two displays, the one the window is not on
/// (resolved by operator-native).
public let otherDisplay = "other"
/// Browsers a spoken web address may name ("in Safari"); operator-native accepts the same list.
public let browserIds = ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser",
                         "company.thebrowser.Browser", "com.operasoftware.Opera"]
/// Rooms (a separate app) switches the Mac between projects; room steps name it as their app.
public let roomsAppId = "com.nckrtl.rooms"

private let blockedWhitespace = JSRegex(#"\s"#)

/// An http(s) address with a dotted host and no credentials, as NavigationURL.swift checks it again.
public func webAddress(_ url: String?) -> Bool {
    guard let url, !url.isEmpty, url.jsLength <= 2000, !blockedWhitespace.test(url),
          let components = URLComponents(string: url), let scheme = components.scheme?.lowercased(),
          ["http", "https"].contains(scheme), (components.user ?? "").isEmpty, components.password == nil,
          let host = components.host?.lowercased(), host.contains(".") else { return false }
    let label = JSRegex("^[a-z0-9-]+$", ignoreCase: true)
    return host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
        label.test(String(part)) && !part.hasPrefix("-") && !part.hasSuffix("-")
    }
}

private let roomPattern = JSRegex(#"^[\p{L}\p{N}][\p{L}\p{N} .'&-]{0,79}$"#)

/// Room words as plans allow them: 1–80 letters, digits, spaces and . ' & -, starting with a
/// letter or digit (so Rooms never reads them as an option).
public func validRoom(_ room: String?) -> Bool {
    guard let room else { return false }
    return room == room.jsTrimmed && roomPattern.test(room)
}
