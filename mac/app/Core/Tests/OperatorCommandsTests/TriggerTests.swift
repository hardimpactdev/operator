import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// scripts/routine-triggers.test.ts, ported by name.
@Suite("Triggers (routine-triggers.test.ts)")
struct TriggerTests {
    let base = Inventory(apps: [app("com.t3tools.t3code", "T3 Code", ["T3"]), app("com.readdle.smartemail-Mac", "Spark")],
                         displays: [display("1", "Screen", pointer: true)], rooms: [room("orbit", "Orbit")])
    let triggers = [
        CustomTrigger(id: "a", name: "T3 DLF", phrases: ["D3 DLF"], action: .link(url: "t3code://thread/dlf")),
        CustomTrigger(id: "b", name: "Mail", phrases: [], action: .app(appId: "com.readdle.smartemail-Mac")),
        CustomTrigger(id: "c", name: "Orbit", phrases: [], action: .link(url: "raycast://orbit")),
    ]
    var inventory: Inventory { applyCustomTriggers(base, triggers) }

    @Test("a trigger name or phrase opens its link, however speech spaces it")
    func linkSpacing() {
        for said in ["T3 DLF", "T3DLF.", "d3 dlf", "Open T3 DLF", "t3-dlf"] {
            #expect(steps(said, inventory) == [.openLink("t3code://thread/dlf")], "\(said)")
        }
    }

    @Test("custom app aliases work like built-in ones")
    func appAliases() {
        #expect(steps("Mail", inventory) == [.activateApp(.app("com.readdle.smartemail-Mac"))])
        #expect(steps("open mail on the left", inventory)?.map(\.action) == [.activateApp, .positionWindow])
    }

    @Test("your trigger wins over a room of the same name")
    func triggerWins() {
        #expect(steps("Orbit", inventory) == [.openLink("raycast://orbit")])
        #expect(steps("Room orbit", inventory) == [.switchRoom("orbit")])
    }

    @Test("links chain with other steps")
    func linksChain() {
        #expect(steps("T3 DLF and then open Spark", inventory)?.map(\.action) == [.openLink, .activateApp])
    }

    @Test("only links you entered can run")
    func onlyYourLinks() throws {
        let plan = try validatePlan(json(#"{"version":1,"steps":[{"action":"open_link","url":"t3code://somewhere-else"}]}"#))
        #expect(resolveError(plan, inventory)?.contains("custom triggers") == true)
        #expect(try resolvePlan(Plan(steps: [.openLink("t3code://thread/dlf")]), inventory, CommandContext())[0].url == "t3code://thread/dlf")
    }

    @Test("dangerous or malformed links are rejected")
    func dangerousLinks() {
        for url in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,x", "not a url", "t3code://a b"] { #expect(!validLink(url), "\(url)") }
        for url in ["t3code://thread/1", "raycast://extensions/x", "https://example.com"] { #expect(validLink(url), "\(url)") }
    }

    @Test("an ambiguous or unknown phrase matches no link")
    func noLink() {
        #expect(matchLink("T3", inventory) == nil)
        #expect(matchLink("DLF", inventory) == nil)
    }

    @Test("number words in a trigger name count as digits")
    func numberWords() {
        for said in ["T three DLF", "D three DLF.", "open t three dlf"] {
            #expect(steps(said, inventory) == [.openLink("t3code://thread/dlf")], "\(said)")
        }
    }

    @Test("a phrase linked to a room switches to it, and Rooms gets the room's name")
    func roomTriggers() {
        var rooms = base
        rooms.rooms = [room("conn", "Conn"), room("orbit", "Orbit")]
        let linked = applyCustomTriggers(rooms, [CustomTrigger(id: "r", name: "Khan", phrases: ["Kahn"], action: .room(slug: "conn"))])
        for said in ["Khan.", "kahn", "switch to Khan", "go to the Kahn", "room khan"] {
            #expect(steps(said, linked) == [.switchRoom("Conn")], "\(said)")
        }
        // Words Rooms knows still pass through unchanged.
        #expect(steps("Conn", linked) == [.switchRoom("conn")])
        #expect(steps("orbit", linked) == [.switchRoom("orbit")])
        // A room Rooms no longer lists matches nothing.
        var none = base
        none.rooms = []
        #expect(Grammar.parseLocal("Khan", applyCustomTriggers(none, [CustomTrigger(id: "r", name: "Khan", action: .room(slug: "conn"))])) == nil)
    }

    @Test("the recording-start app can be moved even when it is not in a scanned folder")
    func recordingStartApp() throws {
        let plan = try #require(Grammar.parseLocal("Full screen.", base))
        let start = context("com.nckrtl.conn.dev.conn", display: "1")
        let step = try resolvePlan(plan, base, start)[0]
        #expect(step.action == .positionWindow && step.appId == "com.nckrtl.conn.dev.conn" && step.layout == .maximize)
        #expect(resolveError(Grammar.parseLocal("Top right", base), base, context("com.nckrtl.operator.dev", display: "1"))?.contains("missing or unavailable") == true)
        // Another app still has to be installed.
        #expect(resolveError(Plan(steps: [.activateApp(.app("com.example.gone"))]), base, start)?.contains("missing or unavailable") == true)
    }

    // The Triggers page's model (InventoryPanel.tsx `add`, `storeCustomTriggers`).

    @MainActor @Test("the triggers model adds, refuses duplicates and bad links, and keeps them in commands.json")
    func triggersModel() throws {
        let storage = CommandStorage(values: [:])
        let model = TriggersModel(storage: storage)
        try model.add(name: " T3 DLF ", phrases: "D3 DLF, , d3-dlf2", action: .link(url: " t3code://thread/dlf "))
        #expect(model.items.first?.name == "T3 DLF")
        #expect(model.items.first?.phrases == ["D3 DLF", "d3-dlf2"])
        #expect(model.items.first?.action == .link(url: "t3code://thread/dlf"))
        #expect(throws: CommandError("Each trigger name and phrase must be unique")) { try model.add(name: "t3-dlf", phrases: "", action: .app(appId: "com.x.y")) }
        #expect(throws: CommandError("Enter a full URL, like conn://… or https://…")) { try model.add(name: "Bad", phrases: "", action: .link(url: "javascript:alert(1)")) }
        #expect(throws: CommandError("Choose the app this name should open.")) { try model.add(name: "Nothing", phrases: "", action: .app(appId: "")) }
        #expect(Triggers.read(storage.value(Triggers.storageKey)).count == 1)
        model.delete(id: model.items[0].id)
        #expect(model.items.isEmpty)
    }

    @Test("stored triggers from the Tauri app read back; invalid ones are left out")
    func storedTriggers() {
        let stored = json(#"""
        [{"id":"a","name":"T3 DLF","phrases":["D3 DLF"],"action":{"kind":"link","url":"t3code://thread/dlf"}},
         {"id":"b","name":"Bad","phrases":[],"action":{"kind":"link","url":"file:///etc/passwd"}},
         {"id":"c","name":"Khan","phrases":[],"action":{"kind":"room","room":"conn"}}]
        """#)
        #expect(Triggers.read(stored).map(\.id) == ["a", "c"])
        #expect(Triggers.read(Triggers.json(Triggers.read(stored))) == Triggers.read(stored))
    }
}
