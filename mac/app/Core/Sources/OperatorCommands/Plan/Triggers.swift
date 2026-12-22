import Foundation
import OperatorCore

/// Your own triggers (port of `src/routines/triggers.ts`, `operator.customTriggers.v1`): a spoken
/// name that opens a link, names an app or names a room. Links run only as typed here; no model
/// may supply or alter a URL.

/// What a trigger does.
public enum TriggerAction: Sendable, Hashable {
    case link(url: String)
    case app(appId: String)
    /// A room by its slug: the trigger's words join that room's `learned` names.
    case room(slug: String)

    public var kind: Kind {
        switch self {
        case .link: .link
        case .app: .app
        case .room: .room
        }
    }

    public enum Kind: String, Sendable, CaseIterable, Hashable { case link, app, room }

    var json: StoredJSON {
        switch self {
        case .link(let url): .object(["kind": .string("link"), "url": .string(url)])
        case .app(let id): .object(["kind": .string("app"), "appId": .string(id)])
        case .room(let slug): .object(["kind": .string("room"), "room": .string(slug)])
        }
    }

    init?(json: StoredJSON?) {
        switch json?["kind"]?.string {
        case "link": guard let url = json?["url"]?.string else { return nil }; self = .link(url: url)
        case "app": guard let id = json?["appId"]?.string else { return nil }; self = .app(appId: id)
        case "room": guard let room = json?["room"]?.string else { return nil }; self = .room(slug: room)
        default: return nil
        }
    }
}

/// One trigger: a name, other ways it may be heard, and its action.
public struct CustomTrigger: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var phrases: [String]
    public var action: TriggerAction

    public init(id: String = newCommandID(), name: String, phrases: [String] = [], action: TriggerAction) {
        self.id = id; self.name = name; self.phrases = phrases; self.action = action
    }

    var json: StoredJSON {
        .object(["id": .string(id), "name": .string(name), "phrases": .array(phrases.map(StoredJSON.string)), "action": action.json])
    }

    /// A stored trigger, or nil when it is not a valid one (`valid`).
    init?(json: StoredJSON) {
        guard let id = json["id"]?.string, let name = json["name"]?.string, let phrases = json["phrases"]?.array,
              let action = TriggerAction(json: json["action"]) else { return nil }
        let words = phrases.compactMap(\.string)
        guard words.count == phrases.count else { return nil }
        self.init(id: id, name: name, phrases: words, action: action)
        guard isValid else { return nil }
    }

    var isValid: Bool {
        guard Triggers.validName(name), phrases.count <= Triggers.maxPhrases, phrases.allSatisfy(Triggers.validName) else { return false }
        switch action {
        case .link(let url): return validLink(url)
        case .app(let id): return JSRegex(#"^[A-Za-z0-9_.-]{3,200}$"#).test(id)
        case .room(let room): return validRoom(room)
        }
    }
}

public enum Triggers {
    /// Phrases per trigger.
    public static let maxPhrases = 50
    /// Triggers in all.
    public static let limit = 100
    public static let storageKey = "operator.customTriggers.v1"

    static func validName(_ name: String) -> Bool {
        name.jsTrimmed == name && (1...80).contains(name.jsLength) && !triggerKey(name).isEmpty
    }

    /// Stored triggers: invalid ones are left out, at most 100 (`customTriggers`).
    public static func read(_ json: StoredJSON?) -> [CustomTrigger] {
        Array((json?.array ?? []).compactMap(CustomTrigger.init(json:)).prefix(limit))
    }

    /// Checks a list before it is stored (`storeCustomTriggers`).
    public static func validate(_ items: [CustomTrigger]) throws {
        if items.count > limit { throw CommandError("Trigger limit reached (100)") }
        if let bad = items.first(where: { !$0.isValid }) {
            throw CommandError("Invalid trigger “\(bad.name)”: use 1–80 character names and a URL other than file:, javascript: or data:")
        }
        let keys = items.flatMap { [$0.name] + $0.phrases }.map(triggerKey)
        if Set(keys).count != keys.count { throw CommandError("Each trigger name and phrase must be unique") }
    }

    static func json(_ items: [CustomTrigger]) -> StoredJSON { .array(items.map(\.json)) }
}

private let blockedSchemes = ["file", "javascript", "data", "about", "blob", "vbscript"]
private let schemePattern = JSRegex("^([a-z][a-z0-9+.-]*):", ignoreCase: true)
private let anyWhitespace = JSRegex(#"\s"#)

/// A link a trigger may open: a URL with a scheme other than file, javascript, data, about, blob
/// and vbscript (operator-native's `openCustomLink` blocks them again).
public func validLink(_ url: String?) -> Bool {
    guard let url, !url.isEmpty, url.jsLength <= 2000, !anyWhitespace.test(url),
          let scheme = schemePattern.exec(url)?[1]?.lowercased(), !blockedSchemes.contains(scheme),
          let parsed = URL(string: url) else { return false }
    // As `new URL()`: the web schemes need a host.
    if ["http", "https", "ftp", "ws", "wss"].contains(scheme), (parsed.host ?? "").isEmpty { return false }
    return true
}

/// Letters and digits only: "T3 DLF", "t3-dlf" and a glued "T3DLF." say the same thing.
public func triggerKey(_ text: String) -> String { text.foldedLowercase.lettersAndDigits }

private let numberWords = ["zero": "0", "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6",
                           "seven": "7", "eight": "8", "nine": "9", "ten": "10"]
private let letterRuns = JSRegex(#"\p{L}+"#)

/// Keys for a spoken name. Speech writes some digits as words ("T three"), so the reading with
/// digits counts too: "T three DLF" says "T3 DLF".
public func spokenKeys(_ text: String) -> [String] {
    let key = triggerKey(text)
    let lower = text.lowercased()
    var digits = ""
    var last = lower.startIndex
    for match in letterRuns.expression.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)) {
        guard let range = Range(match.range, in: lower) else { continue }
        digits += lower[last..<range.lowerBound]
        let word = String(lower[range])
        digits += numberWords[word] ?? word
        last = range.upperBound
    }
    digits += lower[last...]
    let digitKey = triggerKey(digits)
    return key == digitKey ? [key] : [key, digitKey]
}

/// Adds your triggers to an inventory (`applyCustomTriggers`): app triggers join the app's aliases,
/// room triggers the room's learned names (by slug), links become the inventory's links. A room
/// Rooms no longer lists keeps its trigger but matches nothing.
public func applyCustomTriggers(_ inventory: Inventory, _ items: [CustomTrigger]) -> Inventory {
    var result = inventory
    result.apps = inventory.apps.map { app in
        let extra = items.flatMap { trigger -> [String] in
            if case .app(let id) = trigger.action, id == app.id { return [trigger.name] + trigger.phrases }
            return []
        }
        var app = app
        if !extra.isEmpty { app.aliases += extra }
        return app
    }
    result.rooms = inventory.rooms?.map { room in
        let learned = items.flatMap { trigger -> [String] in
            if case .room(let slug) = trigger.action, slug == room.slug { return [trigger.name] + trigger.phrases }
            return []
        }
        var room = room
        if !learned.isEmpty { room.learned = learned }
        return room
    }
    result.links = items.compactMap { trigger in
        if case .link(let url) = trigger.action { return LinkChoice(name: trigger.name, phrases: trigger.phrases, url: url) }
        return nil
    }
    return result
}

private let linkVerb = JSRegex(#"^(?:open|launch|go to)\s+"#, ignoreCase: true)

/// A whole phrase that names exactly one link, optionally after "open".
public func matchLink(_ text: String, _ inventory: Inventory?) -> LinkChoice? {
    let phrase = linkVerb.replace(text.jsTrimmed, with: "", global: false)
    let keys = spokenKeys(phrase).filter { !$0.isEmpty }
    let hits = inventory?.links?.filter { link in
        ([link.name] + link.phrases).contains { name in spokenKeys(name).contains(where: keys.contains) }
    } ?? []
    return !keys.isEmpty && hits.count == 1 ? hits[0] : nil
}
