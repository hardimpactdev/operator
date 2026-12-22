import Foundation

/// The local grammar (port of `parseLocal` and its helpers in `src/routines/plan.ts`). Every form
/// chains with "and"/"then"; "it" means the previous step's app; unmatched or ambiguous wording
/// takes no plan.
public enum Grammar {
    private static let trailingPunctuation = JSRegex("[.!?]+$")
    private static let spaces = JSRegex(#"\s+"#)
    private static let dashes = JSRegex("[-‐‑–]")

    /// Trimmed, lowercased, without a final ".", "!" or "?", single spaces (`normalized`).
    public static func normalized(_ text: String) -> String {
        let lower = text.jsTrimmed.lowercased()
        return spaces.replace(trailingPunctuation.replace(lower, with: "", global: false), with: " ")
    }

    // MARK: Apps

    private static let leadingThe = JSRegex("^the ")
    private static let trailingApplication = JSRegex(" application$")
    private static let plainWord = JSRegex(#"^[\p{L}\p{N}]+$"#)
    private static let parenthetical = JSRegex(#"\s*\(.*?\)$"#)
    private static let nameSeparators = JSRegex(#"[^\p{L}\p{N}]+"#)

    static func appTarget(_ text: String, _ inventory: Inventory) -> Target? {
        let phrase = trailingApplication.replace(leadingThe.replace(normalized(text), with: "", global: false), with: "", global: false)
        if ["it", "its", "that app"].contains(phrase) { return .previous }
        if ["this", "this app", "current app", "current window", "this window", "window", "app"].contains(phrase) { return .current }
        let exact = inventory.apps.indices.filter { normalized(inventory.apps[$0].name) == phrase }
        // Shorthand comes from whole words of the installed name, never substrings. Exact names win.
        let words = phrase.components(separatedBy: " ")
        var shorthand = Set<Int>()
        if words.allSatisfy(plainWord.test), phrase.jsLength >= 2 {
            for index in inventory.apps.indices {
                let name = split(normalized(stripParenthetical(inventory.apps[index].name)))
                let found = name.indices.contains { start in
                    words.indices.allSatisfy { offset in start + offset < name.count && name[start + offset] == words[offset] }
                }
                if found { shorthand.insert(index) }
            }
        }
        // Names and aliases compare letters and digits, with spoken number words as digits: "T three",
        // "D3 code" and "t3-code" all name the alias "T3 Code".
        let spoken = spokenKeys(phrase).filter { $0.jsLength >= 2 }
        let named = { (alias: String) in spokenKeys(alias).contains(where: spoken.contains) }
        let candidates = !exact.isEmpty ? exact : inventory.apps.indices.filter { index in
            let app = inventory.apps[index]
            return shorthand.contains(index) || ([stripParenthetical(app.name)] + app.aliases).contains(where: named)
        }
        return candidates.count == 1 ? .app(inventory.apps[candidates[0]].id) : nil
    }

    private static func stripParenthetical(_ name: String) -> String { parenthetical.replace(name, with: "", global: false) }

    /// `split(/[^\p{L}\p{N}]+/u)`, empty ends kept.
    private static func split(_ text: String) -> [String] {
        var parts: [String] = []
        var last = 0
        for match in nameSeparators.matchAll(text) {
            parts.append(text.utf16Slice(last, match.index))
            last = match.index + match.length
        }
        parts.append(text.utf16Slice(last))
        return parts
    }

    // MARK: Layouts

    private static let direction: [String: Layout] = [
        "left": .leftHalf, "right": .rightHalf, "top": .topHalf, "bottom": .bottomHalf, "top left": .topLeft, "top right": .topRight,
        "bottom left": .bottomLeft, "bottom right": .bottomRight, "full screen": .maximize, "maximize": .maximize,
    ]
    private static let maximized = JSRegex("^maximi[sz]ed?$")

    /// "Top-right", "fullscreen" and "maximized" name the same layouts as "top right", "full screen" and "maximize".
    static func layoutOf(_ word: String) -> Layout? {
        var key = dashes.replace(word, with: " ")
        if key == "fullscreen" { key = "full screen" }
        key = maximized.replace(key, with: "maximize", global: false)
        return direction[key]
    }

    private static let dash = "[-‐‑– ]"
    private static let sides = "(?:top|bottom)\(dash)(?:left|right)|left|right|top|bottom|full\(dash)?screen|maximi[sz]ed?"
    private static let shortLayoutPattern = JSRegex("^(left|right|top|bottom|top left|top right|bottom left|bottom right)(?: half| corner)?$|^(full ?screen|maximi[sz]ed?)$")

    /// Exact layout-only commands ("Right", "Top-right", "Full screen").
    static func shortLayout(_ text: String) -> Layout? {
        let phrase = spaces.replace(dashes.replace(normalized(text), with: " "), with: " ")
        guard let match = shortLayoutPattern.exec(phrase), let word = match[1] ?? match[2] else { return nil }
        return layoutOf(word)
    }

    // MARK: Displays

    private static func tokens(_ text: String) -> [String] {
        split(text.foldedLowercase).filter { !$0.isEmpty }
    }

    /// A display lying wholly on one side of every other display.
    private static func arranged(_ side: String, _ displays: [DisplayChoice]) -> String? {
        struct Box { var left, right, bottom, top: Double }
        func box(_ d: DisplayChoice) -> Box? {
            guard let x = d.x, let y = d.y, let w = d.width, let h = d.height else { return nil }
            return Box(left: x, right: x + w, bottom: y, top: y + h)
        }
        guard displays.count >= 2, displays.allSatisfy({ box($0) != nil }) else { return nil }
        func beyond(_ a: DisplayChoice, _ b: DisplayChoice) -> Bool {
            let p = box(a)!, q = box(b)!
            switch side {
            case "left": return p.right <= q.left
            case "right": return p.left >= q.right
            case "upper", "top": return p.bottom >= q.top
            default: return p.top <= q.bottom
            }
        }
        let hits = displays.indices.filter { i in displays.indices.allSatisfy { j in i == j || beyond(displays[i], displays[j]) } }
        return hits.count == 1 ? displays[hits[0]].id : nil
    }

    private static let theOrMy = JSRegex("^(?:the|my) ")
    private static let noun = "(?: screen| display| monitor)?"
    private static let builtinWords = JSRegex("^(?:laptop|built ?in|internal|macbook(?: pro| air)?)\(noun)$")
    private static let mainWords = JSRegex("^(?:main|primary)\(noun)$")
    private static let externalWords = JSRegex("^external\(noun)$")
    private static let otherWords = JSRegex("^other (?:screen|display|monitor|one)$")
    private static let sideWords = JSRegex("^(left|right|upper|top|lower|bottom)(?: hand)?(?: side)? (?:screen|display|monitor)$")

    /// Words that name exactly one connected display. No display names are built in: whole words
    /// of a connected display's name ("Studio", "XDR", "Dell", "LG"), or the built-in, main,
    /// external or other display, or one side of the arrangement.
    static func displayTarget(_ words: String, _ inventory: Inventory) -> String? {
        let displays = inventory.displays
        let phrase = theOrMy.replace(spaces.replace(dashes.replace(normalized(words), with: " "), with: " "), with: "", global: false)
        func one(_ list: [DisplayChoice]) -> String? { list.count == 1 ? list[0].id : nil }
        if builtinWords.test(phrase) { return one(displays.filter { $0.builtin == true }) }
        if mainWords.test(phrase) { return one(displays.filter { $0.primary == true }) }
        if externalWords.test(phrase) { return one(displays.filter { $0.builtin == false }) }
        if otherWords.test(phrase) { return displays.count == 2 ? otherDisplay : nil }
        if let side = sideWords.exec(phrase) { return arranged(side[1] ?? "", displays) }
        let said = tokens(phrase).filter { !["screen", "display", "monitor"].contains($0) }
        return said.isEmpty ? nil : one(displays.filter { display in said.allSatisfy(tokens(display.name).contains) })
    }

    struct Placement { var layout: Layout?; var displayId: String? }

    private static let placementTail = JSRegex("^(?:(?:on|to|in|at|into) (?:the )?|align\(dash)+(?:to )?(?:the )?)?(\(sides))(?: half| corner| side)?(?: of (?:the )?screen)?(?: (?:on|to|at|onto) (.+))?$")
    private static let movePattern = JSRegex("^(?:on|to|onto|at) (.+)$")

    /// "on the left", "top right", "full screen on the XDR", "to the other screen".
    static func placement(_ text: String, _ inventory: Inventory) -> Placement? {
        if let match = placementTail.exec(text) {
            guard let display = match[2] else { return Placement(layout: layoutOf(match[1] ?? "")) }
            return displayTarget(display, inventory).map { Placement(layout: layoutOf(match[1] ?? ""), displayId: $0) }
        }
        guard let move = movePattern.exec(text), let words = move[1], let display = displayTarget(words, inventory) else { return nil }
        return Placement(displayId: display)
    }

    /// "<app> <placement>": "T3 left", "Chrome top right", "T three on the Studio".
    static func appPlacement(_ text: String, _ inventory: Inventory) -> (target: Target, placement: Placement)? {
        let units = Array(text.utf16)
        let space: UInt16 = 0x20
        var index = units.firstIndex(of: space) ?? -1
        while index > 0 {
            if let place = placement(text.utf16Slice(index + 1), inventory), let target = appTarget(text.utf16Slice(0, index), inventory) {
                return (target, place)
            }
            index = units[(index + 1)...].firstIndex(of: space) ?? -1
        }
        return nil
    }

    /// Opening a named app first and then placing "it" keeps the placement on that app.
    static func placed(_ target: Target, _ place: Placement, open: Bool) -> [Step] {
        let position = Step.positionWindow(open ? .previous : target, layout: place.layout, displayId: place.displayId)
        return open ? [.activateApp(target), position] : [position]
    }

    // MARK: Web addresses

    private static let webVerb = JSRegex("^(?:open|go to|visit|navigate to|browse to) ")
    private static let spokenDot = JSRegex(#"\s+(?:dot|punt)\s+"#)
    private static let scheme = JSRegex(#"^https?://"#)
    private static let finalSlash = JSRegex("/$")
    private static let browserWord = JSRegex(" browser$")

    /// "open github dot com", "go to example.com in Safari": only the request's sole candidate, spoken whole.
    static func webRequest(_ text: String, _ inventory: Inventory) -> [Step]? {
        guard let urls = inventory.urls, urls.count == 1, webAddress(urls[0]) else { return nil }
        let url = urls[0]
        var rest = text
        var browserId: String?
        if let at = text.range(of: " in ", options: .backwards), at.lowerBound > text.startIndex {
            let browser = appTarget(browserWord.replace(String(text[at.upperBound...]), with: "", global: false), inventory)
            if case .app(let id) = browser, browserIds.contains(id) {
                browserId = id
                rest = String(text[..<at.lowerBound])
            }
        }
        var address = webVerb.replace(rest, with: "", global: false)
        address = spaces.replace(spokenDot.replace(address, with: "."), with: "")
        address = finalSlash.replace(scheme.replace(address, with: "", global: false), with: "", global: false)
        let candidate = finalSlash.replace(scheme.replace(url, with: "", global: false), with: "", global: false).lowercased()
        // Speech can fuse the verb into the address: "OpenGoogle.com".
        guard address == candidate || address == "open\(candidate)" else { return nil }
        return [.openURL(url, browserId: browserId)]
    }

    // MARK: Rooms

    /// Rooms' own lookup key: case and diacritics folded, letters and digits only.
    static func roomKey(_ text: String) -> String { text.foldedLowercase.lettersAndDigits }

    /// The one room that words name: its slug, name or alias, or a phrase you linked to it ("learned").
    static func matchedRoom(_ words: String, _ inventory: Inventory?) -> (room: RoomChoice, learned: Bool)? {
        let key = roomKey(words)
        func names(_ room: RoomChoice) -> [String] { [room.slug, room.name] + room.aliases }
        let hits = key.isEmpty ? [] : (inventory?.rooms ?? []).filter { room in
            (names(room) + (room.learned ?? [])).contains { roomKey($0) == key }
        }
        guard hits.count == 1 else { return nil }
        return (hits[0], !names(hits[0]).contains { roomKey($0) == key })
    }

    static func knownRoom(_ words: String, _ inventory: Inventory?) -> Bool { matchedRoom(words, inventory) != nil }

    /// What Rooms gets: the spoken words, or the room's name when only Operator knows the words.
    static func roomWords(_ words: String, _ inventory: Inventory?) -> String {
        guard let match = matchedRoom(words, inventory), match.learned else { return words }
        return match.room.name
    }

    // A verb in front of a room: "switch to", "go to", "back to", "enter". "Open" and "show" count only with the word "room".
    private static let roomVerb = JSRegex("^(?:(?:switch|go|change|back)(?: over)?(?: to| into)?|enter|(open|show)),? ")
    private static let theOrMyRoom = JSRegex("^(?:the |my )")
    private static let conjunction = JSRegex(#"\b(?:and|then)\b|,"#)
    private static let trailingRoom = JSRegex(" room$")

    // With the word "room", any name goes to Rooms: "room dlf", "switch to room dlf", "open the dlf room".
    // Without it, the words must name a known room: "orbit", "switch orbit", "go to the orbit".
    static func roomClause(_ text: String, _ inventory: Inventory?) -> String? {
        let verb = roomVerb.exec(text)
        let appVerb = verb?[1] != nil
        let rest = theOrMyRoom.replace(text.utf16Slice(verb?.length ?? 0), with: "", global: false)
        let known = { (name: String) in validRoom(name) && knownRoom(name, inventory) }
        let roomWord = rest.hasPrefix("room ") || rest.hasSuffix(" room")
        // A known room first, so "switch to the war room" finds a room called War Room.
        if let whole = (appVerb && !roomWord ? [text] : [text, rest]).first(where: known) { return roomWords(whole, inventory) }
        var named: String?
        if rest.hasPrefix("room ") {
            named = theOrMyRoom.replace(rest.utf16Slice(5), with: "", global: false).jsTrimmed
        } else if verb != nil, rest.hasSuffix(" room") {
            named = rest.utf16Slice(0, rest.jsLength - 5)
        }
        // "room dlf and open T3" is two steps, unless the whole phrase names a known room.
        if let named, !named.isEmpty, validRoom(named), !conjunction.test(named) || knownRoom(named, inventory) {
            return roomWords(named, inventory)
        }
        let short = trailingRoom.replace(rest, with: "", global: false)
        return !appVerb && known(short) ? roomWords(short, inventory) : nil
    }

    public static func isRoomRequest(_ text: String, _ inventory: Inventory? = nil) -> Bool { roomClause(normalized(text), inventory) != nil }

    // MARK: Clauses

    private static let controlPattern = JSRegex("^(?:open|show)(?: (its|the|this app's))? (integrated browser|browser|terminal)(?: (?:in|of) (.+))?$")
    private static let openPattern = JSRegex("^(?:open|launch|activate|focus) (.+)$")
    private static let alignPattern = JSRegex("^(?:move|put|position|align|make)(?: (.+?))? (?:to |on |in )?(?:the )?(left|right|top|bottom|top left|top right|bottom left|bottom right|full screen|fullscreen|maximized)(?: half| corner)?(?: of (?:the )?screen)?$")
    private static let movePlacePattern = JSRegex("^(?:move|put|position|send) (.+)$")
    private static let maximizePattern = JSRegex("^(?:maximi[sz]e|full ?screen) (.+)$")
    private static let lifecyclePattern = JSRegex("^(close|quit|kill|force[- ]?quit)(?: (?:the |this )?(.+?))?(?: window)?$")

    static func parseClause(_ text: String, _ inventory: Inventory, hasPrevious: Bool) -> [Step]? {
        if let link = matchLink(text, inventory) { return [.openLink(link.url)] }
        if let room = roomClause(text, inventory) { return [.switchRoom(room)] }
        let current: Target = hasPrevious ? .previous : .current
        if let layout = shortLayout(text) { return [.positionWindow(current, layout: layout, displayId: nil)] }
        if inventory.controlTrial, let requested = Skills.requested(text) {
            return [.ensureSkill(current, skill: requested.skill, desired: requested.desired)]
        }
        // Full-string matches protect ordinary prose and "and" inside app names.
        if let m = controlPattern.exec(text) {
            let target: Target? = m[3].map { appTarget($0, inventory) } ?? (m[1] == "its" ? .previous : current)
            return target.map { [.ensureControl($0, control: m[2] == "terminal" ? .terminal : .integratedBrowser)] }
        }
        if let m = openPattern.exec(text), let rest = m[1] {
            if let target = appTarget(rest, inventory) { return [.activateApp(target)] }
            if let place = appPlacement(rest, inventory) { return placed(place.target, place.placement, open: true) }
        }
        if let m = alignPattern.exec(text) {
            let target: Target? = m[1].map { appTarget($0, inventory) } ?? current
            return target.map { [.positionWindow($0, layout: layoutOf(m[2] ?? ""), displayId: nil)] }
        }
        if let m = movePlacePattern.exec(text), let rest = m[1] {
            if let place = appPlacement(rest, inventory) { return placed(place.target, place.placement, open: false) }
            if let place = placement(rest, inventory) { return placed(current, place, open: false) }
        }
        if let m = maximizePattern.exec(text), let rest = m[1], let full = appTarget(rest, inventory) {
            if case .app = full { return placed(full, Placement(layout: .maximize), open: true) }
            return placed(full, Placement(layout: .maximize), open: false)
        }
        // Bare verbs act on the recording-start app; "window" means its focused window.
        if let m = lifecyclePattern.exec(text) {
            guard let target = m[2].map({ appTarget($0, inventory) }) ?? current else { return nil }
            switch m[1] {
            case "close": return [.closeWindow(target)]
            case "quit": return [.quitApp(target)]
            default: return [.killApp(target)]
            }
        }
        if let place = appPlacement(text, inventory) {
            if case .app = place.target { return placed(place.target, place.placement, open: true) }
            return placed(place.target, place.placement, open: false)
        }
        return webRequest(text, inventory)
    }

    private static let separators = JSRegex(#",?\s+(?:and then|and|then)\s+|,\s*(?:then\s+)?"#)

    /// Conservative grammar baseline (`parseLocal`). Unknown language takes no plan, never a partial one.
    public static func parseLocal(_ text: String, _ inventory: Inventory) -> Plan? {
        let phrase = normalized(text)
        guard !phrase.isEmpty, phrase.jsLength <= 1200 else { return nil }
        func parse(_ rest: String, previous: Bool, depth: Int) -> [Step]? {
            if depth > 3 { return nil }
            if let whole = parseClause(rest, inventory, hasPrevious: previous) { return whole }
            for match in separators.matchAll(rest) {
                guard let left = parseClause(rest.utf16Slice(0, match.index), inventory, hasPrevious: previous) else { continue }
                if let right = parse(rest.utf16Slice(match.index + match.length), previous: true, depth: depth + 1) { return left + right }
            }
            return nil
        }
        // Your own trigger names win over rooms and apps with the same name.
        if let link = matchLink(phrase, inventory) { return Plan(steps: [.openLink(link.url)]) }
        // A room name ("orbit", "switch to orbit") is a room switch, even when an app has the same
        // name ("open Orbit" opens the app).
        if knownRoom(phrase, inventory), validRoom(phrase) { return Plan(steps: [.switchRoom(roomWords(phrase, inventory))]) }
        if case .app(let id) = appTarget(phrase, inventory) { return Plan(steps: [.activateApp(.app(id))]) }
        guard let steps = parse(phrase, previous: false, depth: 1), steps.count <= 6 else { return nil }
        let version = steps.contains { $0.action == .ensureSkill } ? 2 : 1
        return try? validatePlan(Plan(version: version, steps: steps))
    }

    private static let alignWords = JSRegex(#"\balign[- ]+(?:left|right|top|bottom)\b"#, ignoreCase: true)
    private static let compoundWords = JSRegex(#"\b(and|then|integrated browser|terminal)\b|,"#)

    /// Compound or control phrasing (the online planner would see only these).
    public static func isCompoundOrControl(_ text: String, controlTrial: Bool = false) -> Bool {
        shortLayout(text) != nil || isRoomRequest(text) || alignWords.test(text) || (controlTrial && Skills.isControlRequest(text))
            || compoundWords.test(normalized(text))
    }
}
