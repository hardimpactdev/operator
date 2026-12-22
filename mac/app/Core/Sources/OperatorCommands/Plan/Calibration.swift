import Foundation
import OperatorCore

/// Calibration (port of `src/routines/calibration.ts`): the user says a room or
/// app name ten times, with some variation; the speech worker keeps each take as a print, and a
/// command no rule matches goes to the closest calibrated target by sound
/// (`whisper/…/Model/CommandPrints.swift`).
public enum Calibration {
    /// Accept a target this close (measured on the maintainer's takes with the worker's 5 s window,
    /// 2026-10-11: 77 of 80 commands right, none wrong; of 20 plain words only 5 near sound-alikes,
    /// such as "Cloud", "Gone" and "Korn", came closer).
    public static let printLimit = 0.28
    /// Takes per round (ten). Rounds add up; on the maintainer's recordings 10 takes per target
    /// found 23 of 30 commands and 20 found 77 of 80, none wrong either way.
    public static let takes = 10
    /// A take stops by itself after this long: a command name fits easily.
    public static let takeSeconds: Double = 3

    /// A plan for the matched target ("room-<slug>" or "app-<bundle id>"), or none when not close enough.
    public static func printPlan(_ match: PrintMatch, _ inventory: Inventory) -> Plan? {
        guard match.distance < printLimit else { return nil }
        if match.target.hasPrefix("room-") {
            guard let room = inventory.rooms?.first(where: { printFolder(.room(slug: $0.slug)) == match.target }), validRoom(room.name) else { return nil }
            return Plan(steps: [.switchRoom(room.name)])
        }
        if match.target.hasPrefix("app-") {
            guard let app = inventory.apps.first(where: { printFolder(.app(appId: $0.id)) == match.target }) else { return nil }
            return Plan(steps: [.activateApp(.app(app.id))])
        }
        return nil
    }

    private static let unsafe = JSRegex("[^A-Za-z0-9._-]")
    private static let leadingDots = JSRegex(#"^\.+"#)

    /// A target's print folder: "room-conn" or "app-com.nckrtl.conn".
    public static func printFolder(_ action: TriggerAction) -> String {
        let raw: String = switch action {
        case .room(let slug): "room-\(slug)"
        case .app(let id): "app-\(id)"
        case .link: "link"
        }
        let folder = leadingDots.replace(unsafe.replace(raw, with: "-"), with: "", global: false)
        let short = folder.jsLength > 120 ? folder.utf16Slice(0, 120) : folder
        return short.isEmpty ? "link" : short
    }

    /// What each take asks for: like Touch ID, a little variation covers more of how it is heard.
    public static func hints(_ kind: TriggerAction.Kind, name: String) -> [String] {
        let verb = kind == .room ? "Switch to" : "Open"
        return Array(["Say “\(name)”", "Again, the same way", "A bit faster", "A bit slower", "“\(verb) \(name)”",
                      "Louder", "Softer", "“Go to \(name)”", "Short and sharp", "“\(name)”, the way you say it most"].prefix(takes))
    }
}

/// The speech worker's closest calibrated target for a command recording, by sound.
public struct PrintMatch: Sendable, Hashable {
    public var target: String
    public var distance: Double
    public var runnerUp: Double?
    public var seconds: Double?

    public init(target: String, distance: Double, runnerUp: Double? = nil, seconds: Double? = nil) {
        self.target = target; self.distance = distance; self.runnerUp = runnerUp; self.seconds = seconds
    }

    /// From the result's `prints`.
    public init?(_ json: HelperJSON?) {
        guard let target = json?["target"]?.string, let distance = json?["distance"]?.double else { return nil }
        self.init(target: target, distance: distance, runnerUp: json?["runnerUp"]?.double, seconds: json?["seconds"]?.double)
    }

    var json: StoredJSON {
        var object: [String: StoredJSON] = ["target": .string(target), "distance": .double(distance)]
        if let runnerUp { object["runnerUp"] = .double(runnerUp) }
        if let seconds { object["seconds"] = .double(seconds) }
        return .object(object)
    }
}
