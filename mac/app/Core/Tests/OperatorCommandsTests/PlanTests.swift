import Foundation
import Testing
import OperatorCore
@testable import OperatorCommands

/// scripts/routine-plan.test.ts, ported by name.
@Suite("Local grammar (routine-plan.test.ts)")
struct PlanTests {
    /// A plan that only opens one named app.
    func localOpenPlan(_ text: String, _ inventory: Inventory) -> Plan? {
        guard let plan = Grammar.parseLocal(text, inventory), plan.steps.count == 1, case .activateApp(.app) = plan.steps[0] else { return nil }
        return plan
    }

    let inventory = Inventory(apps: [
        app("com.t3tools.t3code", "T3 Code (Alpha)", ["t3", "d3", "t3 code"]),
        app("com.anthropic.claudefordesktop", "Claude"),
        app("org.test.research", "Research and Development"),
    ], displays: [display("1", "Test display", pointer: true)])

    @Test("compound steps bind its to previous app and capture current separately")
    func compoundSteps() throws {
        let plan = try #require(Grammar.parseLocal("Open T3 Code and open its browser", inventory))
        #expect(plan.steps.count == 2)
        let resolved = try resolvePlan(plan, inventory, context("com.anthropic.claudefordesktop"))
        #expect(resolved.map(\.appId) == ["com.t3tools.t3code", "com.t3tools.t3code"])
        #expect(resolved[1].control == .integratedBrowser)
        let another = try #require(Grammar.parseLocal("open t3 then move this app to the right", inventory))
        #expect(try resolvePlan(another, inventory, context("com.anthropic.claudefordesktop"))[1].appId == "com.anthropic.claudefordesktop")
    }

    @Test("the VM speech phrase needs Safari in inventory and accepts sentence punctuation")
    func safariSpeechPhrase() throws {
        var apps = inventory
        #expect(Grammar.parseLocal("Open Safari and move it left.", apps) == nil)
        apps.apps.append(app("com.apple.Safari", "Safari"))
        for request in ["open Safari and move it left", "Open Safari and move it left."] {
            let plan = try #require(Grammar.parseLocal(request, apps))
            let resolved = try resolvePlan(plan, apps, context("com.apple.TextEdit"))
            #expect(resolved.map(\.action) == [.activateApp, .positionWindow])
            #expect(resolved.map(\.appId) == ["com.apple.Safari", "com.apple.Safari"])
            #expect(resolved[1].layout == .leftHalf)
        }
    }

    @Test("AND in an installed name is not a separator")
    func andInName() {
        #expect(steps("Open Research and Development", inventory)?.count == 1)
        #expect(Grammar.parseLocal("Search for research and development", inventory) == nil)
    }

    @Test("unrecognized tails, quotes, narration and negation never become partial plans")
    func noPartialPlans() {
        for request in ["Don't open T3 and its browser", "I said open T3", "Type \"open T3 and open its browser\"", "Open T3 and delete my files",
                        "Open T3 then send a message", "Open Claude and open the unknown thing"] {
            #expect(Grammar.parseLocal(request, inventory) == nil, "\(request)")
        }
    }

    @Test("placement and multi-step order are retained")
    func placementOrder() throws {
        let plan = try #require(Grammar.parseLocal("Open T3 on the right and then open its integrated browser", inventory))
        let resolved = try resolvePlan(plan, inventory, CommandContext())
        #expect(resolved.map(\.action) == [.activateApp, .positionWindow, .ensureControl])
        #expect(resolved[1].layout == .rightHalf)
        #expect(resolved[1].displayId == "1")
    }

    @Test("unknown app, ambiguous alias and missing reference fail closed")
    func failClosed() {
        #expect(Grammar.parseLocal("Open Missing and open its browser", inventory) == nil)
        #expect(resolveError(Grammar.parseLocal("Open its browser", inventory), inventory) != nil)
        var duplicate = inventory
        duplicate.apps.append(app("other.t3", "Other", ["t3"]))
        #expect(Grammar.parseLocal("Open T3", duplicate) == nil)
    }

    @Test("schemas reject arbitrary execution and absent display or control adapters")
    func schemas() {
        #expect(rejects(#"{"version":1,"steps":[{"action":"shell","target":{"kind":"current"},"command":"whoami"}]}"#))
        #expect(rejects(#"{"version":1,"steps":[{"action":"activate_app","target":{"kind":"current"},"x":1}]}"#))
        #expect(resolveError(Grammar.parseLocal("Open Claude and open its browser", inventory), inventory)?.contains("adapter") == true)
        let gone = Plan(steps: [.positionWindow(.current, layout: .leftHalf, displayId: "gone")])
        #expect(resolveError(gone, inventory, context("com.t3tools.t3code"))?.contains("display") == true)
    }

    @Test("app opening with inline alignment preserves half-screen placement")
    func inlineAlignment() throws {
        var apps = inventory
        apps.apps.append(app("test.spark", "Spark"))
        for phrase in ["Open Spark align-left", "Open Spark align left", "Open Spark and align left"] {
            #expect(Grammar.isCompoundOrControl(phrase))
            let resolved = try resolvePlan(Grammar.parseLocal(phrase, apps), apps, CommandContext())
            #expect(resolved.map(\.action) == [.activateApp, .positionWindow])
            #expect(resolved[1].layout == .leftHalf)
            #expect(resolved[1].appId == "test.spark")
        }
        #expect(Grammar.parseLocal("Open Spark align left and delete mail", apps) == nil)
    }

    @Test("bare directions route locally and bind the recording app and pointer display")
    func bareDirections() throws {
        let cases: [(String, Layout)] = [("Right", .rightHalf), ("Left.", .leftHalf), ("Top", .topHalf), ("Bottom", .bottomHalf), ("Top-right", .topRight),
                                         ("top left", .topLeft), ("Bottom-right!", .bottomRight), ("bottom-left", .bottomLeft), ("right half", .rightHalf),
                                         ("top right corner", .topRight)]
        for (phrase, layout) in cases {
            #expect(Grammar.isCompoundOrControl(phrase), "\(phrase)")
            let plan = try #require(Grammar.parseLocal(phrase, inventory))
            #expect(plan.steps == [.positionWindow(.current, layout: layout, displayId: nil)])
            let step = try resolvePlan(plan, inventory, context("com.anthropic.claudefordesktop", display: "1"))[0]
            #expect(step.appId == "com.anthropic.claudefordesktop" && step.displayId == "1" && step.layout == layout)
        }
        let then = try resolvePlan(Grammar.parseLocal("Open T3 and then top-right", inventory), inventory, CommandContext())[1]
        #expect(then.appId == "com.t3tools.t3code" && then.layout == .topRight)
        #expect(resolveError(Grammar.parseLocal("Right", inventory), inventory)?.contains("target") == true)
        for phrase in ["right now", "the right thing", "Don't go right", "top right is fine", "Right right", "leftovers"] {
            #expect(!Grammar.isCompoundOrControl(phrase), "\(phrase)")
            #expect(Grammar.parseLocal(phrase, inventory) == nil, "\(phrase)")
        }
    }

    @Test("opening derives unique shorthand from names without stored aliases")
    func shorthand() {
        var apps = inventory
        apps.apps = apps.apps.map { var a = $0; a.aliases = []; return a }
        for phrase in ["T3", "Claude", "Open T3", "Open T3 Code", "Open Claude.", "Launch Claude"] {
            #expect(localOpenPlan(phrase, apps) != nil, "\(phrase)")
        }
        for phrase in ["T", "Claud", "Claude please", "T3 and delete files", "Open T", "Open Claud", "Open claude.ai", "Open Claude please and delete files",
                       "Don't open Claude", "Type \"Open Claude\"", "I open Claude", "Open missing"] {
            #expect(localOpenPlan(phrase, apps) == nil, "\(phrase)")
        }
        var ambiguous = apps
        ambiguous.apps.append(app("test.t3other", "T3 Studio"))
        #expect(localOpenPlan("Open T3", ambiguous) == nil)
        #expect(localOpenPlan("T3", ambiguous) == nil)
        #expect(localOpenPlan("Open T3 Code", ambiguous)?.steps[0].target == .app("com.t3tools.t3code"))
        var exact = ambiguous
        exact.apps.append(app("test.t3exact", "T3"))
        #expect(localOpenPlan("Open T3", exact)?.steps[0].target == .app("test.t3exact"))
    }

    @Test("room <name> switches to any room and passes the room words through")
    func roomName() {
        for (request, words) in [("Room DLF", "dlf"), ("room dlf leden.", "dlf leden"), ("Room the Deep Work", "deep work"), ("Room R&D", "r&d"), ("room D.L.F.", "d.l.f")] {
            #expect(steps(request, inventory) == [.switchRoom(words)], "\(request)")
            #expect(Grammar.isRoomRequest(request), "\(request)")
            #expect(Grammar.isCompoundOrControl(request), "\(request)")
        }
        #expect(Grammar.parseLocal("room R and D", inventory) == nil)
        // A known room may have "and" in its name.
        var rnd = inventory
        rnd.rooms = [room("rnd", "R and D")]
        #expect(steps("room R and D", rnd) == [.switchRoom("r and d")])
        // The word "room" with a switching verb also passes any name through.
        for request in ["Switch to the DLF room", "go to DLF room", "open the DLF room", "Switch to room DLF", "switch room dlf.", "Show my DLF room"] {
            #expect(steps(request, inventory) == [.switchRoom("dlf")], "\(request)")
            #expect(Grammar.isRoomRequest(request), "\(request)")
        }
        for request in ["Switch to DLF", "Switch DLF", "DLF room", "open rooms", "clean the room", "room", "room --space 2", "switch to the room", "Tell him to go to room DLF"] {
            #expect(!(steps(request, inventory)?.contains { $0.action == .switchRoom } ?? false), "\(request)")
        }
    }

    @Test("a room switch chains with app steps but never becomes 'it'")
    func roomChain() throws {
        let plan = try #require(Grammar.parseLocal("room dlf and then open T3 on the right", inventory))
        let resolved = try resolvePlan(plan, inventory, context("com.anthropic.claudefordesktop"))
        #expect(resolved.map(\.action) == [.switchRoom, .activateApp, .positionWindow])
        #expect(resolved[0] == ResolvedStep(action: .switchRoom, appId: "com.nckrtl.rooms", room: "dlf"))
        #expect(resolved[2].appId == "com.t3tools.t3code")
        #expect(resolveError(Grammar.parseLocal("room dlf and move it left", inventory), inventory) != nil)
    }

    @Test("room steps accept only plain room names")
    func plainRoomNames() {
        #expect((try? validatePlan(json(#"{"version":1,"steps":[{"action":"switch_room","room":"dlf leden"}]}"#)))?.steps.count == 1)
        for room in [#""""#, #"" dlf""#, #""--space""#, #""dlf; rm -rf ~""#, #""a/b""#, "\"\(String(repeating: "x", count: 81))\"", "3"] {
            #expect(rejects(#"{"version":1,"steps":[{"action":"switch_room","room":\#(room)}]}"#), "\(room)")
        }
        #expect(rejects(#"{"version":1,"steps":[{"action":"switch_room","room":"dlf","target":{"kind":"current"}}]}"#))
    }

    @Test("a known room's bare name switches rooms; open keeps the app")
    func knownRoom() {
        var withRooms = inventory
        withRooms.apps.append(app("dev.example.roomsapp", "Orbit"))
        withRooms.rooms = [room("orbit", "Orbit"), room("dlf", "DLF Leden", ["leden"])]
        func roomSteps(_ request: String) -> [Step]? { steps(request, withRooms) }
        for (request, words) in [("Orbit", "orbit"), ("orbit.", "orbit"), ("Leden", "leden"), ("dlf", "dlf"), ("DLF Leden", "dlf leden"), ("Room Orbit", "orbit")] {
            #expect(roomSteps(request) == [.switchRoom(words)], "\(request)")
            #expect(Grammar.isRoomRequest(request, withRooms), "\(request)")
        }
        #expect(roomSteps("Open Orbit") == [.activateApp(.app("dev.example.roomsapp"))])
        #expect(roomSteps("orbit and open T3")?.map(\.action) == [.switchRoom, .activateApp])
        // The maintainer's own words, which went to dictation or moved a window: "Switch Orbit", "Switch DLF".
        for (request, words) in [("Switch Orbit", "orbit"), ("Switch DLF", "dlf"), ("Switch to Orbit.", "orbit"), ("Switch, Orbit.", "orbit"),
                                 ("switch over to the orbit", "orbit"), ("Go to Orbit", "orbit"), ("Back to orbit", "orbit"), ("Enter Leden", "leden"),
                                 ("Switch or bit", "or bit"), ("Orbit room", "orbit"), ("Switch orbit room.", "orbit"), ("Switch to the orbit room.", "orbit")] {
            #expect(roomSteps(request) == [.switchRoom(words)], "\(request)")
            #expect(Grammar.isRoomRequest(request, withRooms), "\(request)")
        }
        #expect(roomSteps("switch to orbit and open T3")?.map(\.action) == [.switchRoom, .activateApp])
        for request in ["Switch to Claude", "Switch", "Claude", "move orbit left", "Open Orbit"] {
            #expect(!(roomSteps(request)?.contains { $0.action == .switchRoom } ?? false), "\(request)")
        }
        // A room whose own name ends in "room" keeps it.
        var war = inventory
        war.rooms = [room("war-room", "War Room")]
        for request in ["War room", "Switch to the war room", "Open the war room"] {
            #expect(steps(request, war) == [.switchRoom("war room")], "\(request)")
        }
        // Without Rooms' list, only "room <name>" switches rooms.
        #expect(Grammar.parseLocal("Orbit", inventory) == nil)
        #expect(!Grammar.isRoomRequest("Orbit"))
    }

    // Local rules that replaced the Laya and Jev routers on 2026-09-30.
    static let apps = Inventory(apps: [
        app("com.t3tools.t3code", "T3 Code (Alpha)", ["T3", "D3", "T3 Code", "D3 Code"]),
        app("com.anthropic.claudefordesktop", "Claude"),
        app("com.google.Chrome", "Google Chrome"),
        app("com.apple.Safari", "Safari"),
        app("com.apple.Notes", "Notes"),
    ], displays: [display("1", "Built-in Retina Display", pointer: true, primary: true, builtin: true, x: 0, y: 0, width: 1512, height: 982)],
        rooms: [room("dlf", "DLF")])
    var apps: Inventory { Self.apps }
    let t3 = Target.app("com.t3tools.t3code")
    func open(_ id: String) -> Step { .activateApp(.app(id)) }

    @Test("spoken variants of T3 open T3 Code; number words and a final period do not matter")
    func spokenT3() {
        for said in ["T3", "T3.", "T three.", "t three", "D3", "D three", "T3 Code", "D3 Code", "T three code", "d3 code.", "Open T three", "Launch D three code"] {
            #expect(steps(said, apps) == [open("com.t3tools.t3code")], "\(said)")
        }
        // Ambiguous aliases never take the fast path.
        var twice = apps
        twice.apps.append(app("other.t3", "Other", ["T3"]))
        for said in ["T three", "T3 left", "T3 full screen", "Close T3"] { #expect(steps(said, twice) == nil, "\(said)") }
        for said in ["T", "T three D", "D three D left.", "T3 please", "Three"] { #expect(steps(said, apps) == nil, "\(said)") }
    }

    @Test("<app> <direction> opens the app and places it on the pointer display")
    func appDirection() throws {
        let cases: [(String, String, Layout)] = [
            ("T3 left", "com.t3tools.t3code", .leftHalf), ("D three left.", "com.t3tools.t3code", .leftHalf), ("T three on the right", "com.t3tools.t3code", .rightHalf),
            ("Chrome top right", "com.google.Chrome", .topRight), ("Chrome top-right corner", "com.google.Chrome", .topRight),
            ("Claude to the bottom half of the screen", "com.anthropic.claudefordesktop", .bottomHalf),
            ("Open T3 left", "com.t3tools.t3code", .leftHalf), ("T3 Code left", "com.t3tools.t3code", .leftHalf),
        ]
        for (said, appId, layout) in cases {
            #expect(steps(said, apps) == [open(appId), .positionWindow(.previous, layout: layout, displayId: nil)], "\(said)")
            let step = try resolvePlan(Grammar.parseLocal(said, apps), apps, context("com.apple.Notes", display: "1"))[1]
            #expect(step.appId == appId && step.layout == layout && step.displayId == "1", "\(said)")
        }
        for said in ["left T3", "T3 lefty", "the right thing", "Chrome is on the left"] { #expect(steps(said, apps) == nil, "\(said)") }
    }

    @Test("full screen and maximize fill the usable area of the recording-start or named app")
    func fullScreen() throws {
        for said in ["Full screen.", "Fullscreen", "full-screen", "Maximize", "Maximized!"] {
            #expect(steps(said, apps) == [.positionWindow(.current, layout: .maximize, displayId: nil)], "\(said)")
            #expect(Grammar.isCompoundOrControl(said), "\(said)")
            let step = try resolvePlan(Grammar.parseLocal(said, apps), apps, context("com.anthropic.claudefordesktop", display: "1"))[0]
            #expect(step.appId == "com.anthropic.claudefordesktop" && step.layout == .maximize && step.displayId == "1")
        }
        for said in ["T3 full screen", "D three fullscreen.", "Maximize Chrome", "Full screen T3"] {
            #expect(steps(said, apps)?.map(\.action) == [.activateApp, .positionWindow], "\(said)")
        }
        #expect(steps("Maximize this app", apps) == [.positionWindow(.current, layout: .maximize, displayId: nil)])
        // Without a recording-start app there is nothing to maximize.
        #expect(resolveError(Grammar.parseLocal("Full screen", apps), apps) != nil)
        for said in ["full screen mode is nice", "maximize profits"] { #expect(steps(said, apps) == nil, "\(said)") }
    }

    @Test("room grammar keeps priority over the new app rules")
    func roomPriority() {
        #expect(steps("Switch DLF", apps) == [.switchRoom("dlf")])
        #expect(steps("DLF", apps) == [.switchRoom("dlf")])
        #expect(steps("Room DLF and T3 left", apps)?.map(\.action) == [.switchRoom, .activateApp, .positionWindow])
    }

    @Test("close, quit, force quit and kill use the named or recording-start app")
    func lifecycle() throws {
        let cases: [(String, Step)] = [
            ("Close T3", .closeWindow(t3)), ("close the T3 window", .closeWindow(t3)), ("Close window", .closeWindow(.current)),
            ("Close the window.", .closeWindow(.current)), ("close this window", .closeWindow(.current)), ("Close", .closeWindow(.current)),
            ("Quit Chrome", .quitApp(.app("com.google.Chrome"))), ("Quit.", .quitApp(.current)), ("quit the app", .quitApp(.current)),
            ("Force quit T3", .killApp(t3)), ("force-quit D three", .killApp(t3)), ("Kill T3", .killApp(t3)), ("Force quit", .killApp(.current)),
        ]
        for (said, step) in cases { #expect(steps(said, apps) == [step], "\(said)") }
        let quit = try resolvePlan(Grammar.parseLocal("Quit", apps), apps, context("com.google.Chrome"))[0]
        #expect(quit.action == .quitApp && quit.appId == "com.google.Chrome")
        for said in ["Close Missing", "quit smoking", "Don't quit T3"] { #expect(steps(said, apps) == nil, "\(said)") }
    }

    // Synthetic display inventories of different Macs (AppKit points, y grows upward).
    static let laptop = display("1", "Built-in Retina Display", pointer: true, primary: true, builtin: true, x: 0, y: 0, width: 1512, height: 982)
    static func with(_ displays: [DisplayChoice]) -> Inventory { var i = apps; i.displays = displays; return i }
    static func laptopAt(x: Double, primary: Bool = false) -> DisplayChoice { var d = laptop; d.x = x; d.primary = primary; return d }
    let single = with([laptop])
    let withLG = with([laptopAt(x: -1512), display("2", "LG HDR 4K", primary: true, builtin: false, x: 0, y: 0, width: 2560, height: 1440)])
    let threeDells = with([laptopAt(x: -3024), display("2", "DELL U2723QE", primary: true, builtin: false, x: -1280, y: 0, width: 1280, height: 720),
                           display("3", "DELL U2723QE", primary: false, builtin: false, x: 0, y: 0, width: 1280, height: 720)])
    let stacked = with([laptopAt(x: 0), display("2", "Pro Display XDR", primary: true, builtin: false, x: -748, y: 982, width: 3008, height: 1692)])

    struct Moved: Equatable { var layout: Layout?; var displayId: String? }
    func moved(_ said: String, _ inventory: Inventory) -> [Moved]? {
        Grammar.parseLocal(said, inventory)?.steps.compactMap {
            if case .positionWindow(_, let layout, let display) = $0 { return Moved(layout: layout, displayId: display) }
            return nil
        }
    }

    @Test("displays are named by the words of their own names, never by a built-in list")
    func displayNames() throws {
        #expect(moved("T3 to the LG", withLG) == [Moved(displayId: "2")])
        #expect(moved("Chrome left on the LG", withLG) == [Moved(layout: .leftHalf, displayId: "2")])
        #expect(moved("T three full screen on the LG monitor", withLG) == [Moved(layout: .maximize, displayId: "2")])
        #expect(steps("Move T3 to the LG", withLG) == [.positionWindow(t3, layout: nil, displayId: "2")])
        #expect(steps("Move this to the LG", withLG) == [.positionWindow(.current, layout: nil, displayId: "2")])
        #expect(steps("Move to the LG", withLG) == [.positionWindow(.current, layout: nil, displayId: "2")])
        #expect(moved("Open T3 on the Pro Display", stacked) == [Moved(displayId: "2")])
        #expect(moved("T3 to the XDR", stacked) == [Moved(displayId: "2")])
        // Unknown, disconnected or ambiguous displays leave no local plan.
        for (said, inventory) in [("T3 to the XDR", withLG), ("T3 to the Studio", withLG), ("T3 to the Dell", threeDells), ("T3 to the display", withLG), ("T3 to the LG", single)] {
            #expect(steps(said, inventory) == nil, "\(said)")
        }
        let step = try resolvePlan(Grammar.parseLocal("Chrome left on the LG", withLG), withLG, context(display: "1"))[1]
        #expect(step.appId == "com.google.Chrome" && step.layout == .leftHalf && step.displayId == "2")
    }

    @Test("generic display words work on any Mac when they are unambiguous")
    func genericDisplayWords() throws {
        for said in ["T3 to the laptop", "T3 on the built-in display", "T3 to the MacBook screen"] {
            #expect(moved(said, single) == [Moved(displayId: "1")], "\(said)")
            #expect(moved(said, withLG) == [Moved(displayId: "1")], "\(said)")
            #expect(moved(said, threeDells) == [Moved(displayId: "1")], "\(said)")
        }
        #expect(moved("T3 to the main screen", withLG) == [Moved(displayId: "2")])
        #expect(moved("T3 to the primary display", threeDells) == [Moved(displayId: "2")])
        #expect(moved("T3 to the external display", withLG) == [Moved(displayId: "2")])
        #expect(steps("T3 to the external display", threeDells) == nil)
        // "The other screen" needs exactly two displays; the helper picks the one the window is not on.
        #expect(moved("T3 to the other screen", withLG) == [Moved(displayId: "other")])
        let other = try resolvePlan(Grammar.parseLocal("T3 left on the other screen", withLG), withLG, CommandContext())[1]
        #expect(other.layout == .leftHalf && other.displayId == "other")
        for inventory in [single, threeDells] { #expect(steps("T3 to the other screen", inventory) == nil) }
        #expect(resolveError(Plan(steps: [.positionWindow(t3, layout: nil, displayId: "other")]), threeDells)?.contains("display") == true)
        // Sides follow the actual arrangement and must be unambiguous.
        #expect(moved("T3 to the left screen", withLG) == [Moved(displayId: "1")])
        #expect(moved("T3 to the right-hand screen", withLG) == [Moved(displayId: "2")])
        #expect(moved("T3 to the left screen", threeDells) == [Moved(displayId: "1")])
        #expect(moved("T3 to the right screen", threeDells) == [Moved(displayId: "3")])
        #expect(moved("T3 to the upper screen", stacked) == [Moved(displayId: "2")])
        #expect(moved("T3 on the bottom screen", stacked) == [Moved(displayId: "1")])
        let studio = Self.with([display("9", "Studio Display", builtin: false)])
        for (said, inventory) in [("T3 to the left screen", stacked), ("T3 to the upper screen", withLG), ("T3 to the left screen", single), ("T3 to the laptop", studio)] {
            #expect(steps(said, inventory) == nil, "\(said)")
        }
        // "Left screen" is a display; "left" alone is a layout.
        #expect(moved("T3 to the left", withLG) == [Moved(layout: .leftHalf)])
    }

    @Test("a spoken web address opens only when it is the request's sole candidate, said in full")
    func webAddresses() throws {
        func web(_ urls: [String]) -> Inventory { var i = apps; i.urls = urls; return i }
        for said in ["Open github dot com", "go to github.com.", "github dot com", "Visit GitHub.com", "OpenGithub.com"] {
            #expect(steps(said, web(["https://github.com/"])) == [.openURL("https://github.com/", browserId: nil)], "\(said)")
        }
        #expect(steps("Open github dot com in Safari", web(["https://github.com/"])) == [.openURL("https://github.com/", browserId: "com.apple.Safari")])
        #expect(steps("Go to example.com in the Chrome browser", web(["https://example.com/"])) == [.openURL("https://example.com/", browserId: "com.google.Chrome")])
        #expect(steps("Open example.com/Docs", web(["https://example.com/Docs"])) == [.openURL("https://example.com/Docs", browserId: nil)])
        let none: [(String, [String])] = [
            ("Open dutch laravel foundation dot nl", ["https://dutchlaravelfoundation.nl/", "https://laravelfoundation.nl/", "https://foundation.nl/"]),
            ("Open github dot com please", ["https://github.com/"]), ("Open github dot com in Notes", ["https://github.com/"]), ("Open github dot com", []),
            ("Open the website github dot com", ["https://github.com/"]), ("Open github dot com", ["javascript:alert(1)"]),
        ]
        for (said, urls) in none { #expect(steps(said, web(urls)) == nil, "\(said)") }
        let step = try resolvePlan(Grammar.parseLocal("Open github dot com in Safari", web(["https://github.com/"])), apps, CommandContext())[0]
        #expect(step == ResolvedStep(action: .openURL, appId: "com.apple.Safari", url: "https://github.com/", browserId: "com.apple.Safari"))
        #expect(resolveError(Plan(steps: [.openURL("https://github.com/", browserId: "org.mozilla.firefox")]), apps)?.contains("browser") == true)
        for url in ["javascript:alert(1)", "file:///etc/passwd", "https://user:pass@example.com/", "https://localhost/", "t3code://thread/1"] {
            #expect(rejects(#"{"version":1,"steps":[{"action":"open_url","url":"\#(url)"}]}"#), "\(url)")
        }
        #expect(rejects(#"{"version":1,"steps":[{"action":"open_url","url":"https://github.com/","browserId":"com.example.evil"}]}"#))
    }
}
