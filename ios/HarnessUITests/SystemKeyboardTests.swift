import XCTest
import UIKit

/// The system's keyboards over a real text view (the test app's -cursorProbe screen). Unlike
/// KeyboardUITests, which run the keyboard's view inside the test app, these drive the installed
/// Operator keyboard extension as iOS hosts it, and Apple's keyboard as the reference for the
/// space bar trackpad. The simulator needs the Operator app installed and its keyboard in
/// AppleKeyboards; scripts/test-system-keyboard-vm.sh does both and sets OPERATOR_SYSTEM_KEYBOARD.
/// Without that the tests are skipped (scripts/test-vm.sh runs this target on a plain simulator).
@MainActor
final class SystemKeyboardTests: XCTestCase {
    private var app: XCUIApplication!
    enum Board { case apple, operatorBoard }

    struct Cursor: Equatable, CustomStringConvertible {
        var sel = -1, line = -1, x = -1, col = -1
        var description: String { "sel=\(sel) line=\(line) x=\(x) col=\(col)" }
    }

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPERATOR_SYSTEM_KEYBOARD"] == "1",
                          "needs the Operator keyboard installed: scripts/test-system-keyboard-vm.sh")
    }

    private func launch(caret: Int?, text: String? = nil, singleLine: Bool = false, dark: Bool = false) {
        app = XCUIApplication()
        app.launchArguments = ["-cursorProbe"] + (caret.map { ["-probeCaret", String($0)] } ?? [])
            + (text.map { ["-probeText", $0] } ?? []) + (singleLine ? ["-probeSingleLine"] : []) + (dark ? ["-dark"] : [])
        app.launch()
        XCTAssertTrue(app.staticTexts["probe"].waitForExistence(timeout: 8))
    }

    private var cursor: Cursor {
        var cursor = Cursor()
        for part in app.staticTexts["probe"].label.split(separator: " ") {
            let pair = part.split(separator: "=")
            guard pair.count == 2, let value = Double(pair[1]) else { continue }
            switch pair[0] {
            case "sel": cursor.sel = Int(value)
            case "line": cursor.line = Int(value)
            case "x": cursor.x = Int(value)
            case "col": cursor.col = Int(value)
            default: break
            }
        }
        return cursor
    }

    /// Shows the wanted keyboard (the globe's menu), and passes Apple's first-run tips.
    private func use(_ board: Board) {
        for _ in 0..<4 {
            let tip = app.staticTexts["Continue"]
            if tip.exists { tip.tap(); usleep(600_000) }
            let shown: Board? = app.otherElements["operatorKeyboard"].exists ? .operatorBoard : app.keys["space"].exists ? .apple : nil
            if shown == board { return }
            let globe = app.buttons["Next keyboard"]
            guard globe.waitForExistence(timeout: 5) else { continue }
            globe.press(forDuration: 1.0)
            let item = board == .apple ? app.staticTexts["English (US)"] : app.staticTexts["Operator"]
            if item.waitForExistence(timeout: 3) { item.tap() }
            usleep(1_500_000)
        }
        XCTFail("keyboard \(board) did not show: \(app.debugDescription.prefix(1500))")
    }

    /// The space bar's centre.
    private func space(_ board: Board) -> XCUICoordinate {
        if board == .apple { return app.keys["space"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)) }
        let frame = app.otherElements["operatorKeyboard"].frame
        let key = KeyboardLayout.keys(width: frame.width, numbers: false).first { $0.id == "space" }!.frame
        let keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + key.midX, dy: frame.minY + keysTop + key.midY))
    }

    /// Space held, then dragged by `offset` at `velocity` points a second, held and released.
    private func drag(_ board: Board, by offset: CGVector, velocity: CGFloat) {
        let start = space(board)
        start.press(forDuration: 0.9, thenDragTo: start.withOffset(offset), withVelocity: XCUIGestureVelocity(velocity), thenHoldForDuration: 0.4)
        usleep(500_000)
    }

    /// How the Operator keyboard's result must relate to Apple's for the same drag.
    enum Rule {
        /// The same place in the text.
        case same
        /// The same line, and at least as far sideways: Operator's sideways travel is 1.5 times
        /// the finger's (the maintainer's choice), Apple's is 1.
        case sameLineFurther
        /// The end of a wrapped line. Apple shows the cursor after the space the line wraps at;
        /// a keyboard extension can only name a place in the text, and that place shows on the
        /// next line. So Operator stops before that space.
        case wrappedEnd
    }

    struct Case {
        let name: String
        var text: String? = nil
        var caret: Int? = nil
        let offset: CGVector
        var velocity: CGFloat = 50
        var single = false
        var rule = Rule.same
    }

    static let sentences = "Dit is de eerste zin van deze ene lange alinea hier. Dit is de tweede zin en die is ook best wel lang. De derde zin volgt meteen daarna in dezelfde alinea. Nummer vier is er ook nog bij om het af te maken. En dan komt de vijfde zin als laatste van allemaal."
    static let paragraphs = "Eerste alinea kort.\\nTweede alinea is ook kort en loopt net wat verder door dan de eerste regel lang is.\\nDerde alinea.\\n\\nVijfde alinea, na een lege regel, en ook die is lang genoeg om te moeten omlopen."
    static let oneLine = "yes thats really good"

    /// The default probe text: three paragraphs, six lines on a 440 pt phone.
    static let cases: [Case] = [
        Case(name: "left 100 slowly from the end", offset: CGVector(dx: -100, dy: 0), rule: .sameLineFurther),
        Case(name: "left 100 fast from the end", offset: CGVector(dx: -100, dy: 0), velocity: 600, rule: .sameLineFurther),
        Case(name: "right 150 past the end of the text", caret: 213, offset: CGVector(dx: 150, dy: 0)),
        Case(name: "right 150 past the end of Kort.", caret: 131, offset: CGVector(dx: 150, dy: 0)),
        Case(name: "left 100 past the start of line 4", caret: 132, offset: CGVector(dx: -100, dy: 0)),
        Case(name: "right 190 past the end of wrapped line 0", caret: 25, offset: CGVector(dx: 190, dy: 0), velocity: 70, rule: .wrappedEnd),
        Case(name: "up 8", caret: 228, offset: CGVector(dx: 0, dy: -8), velocity: 20),
        Case(name: "up 12", caret: 228, offset: CGVector(dx: 0, dy: -12), velocity: 20),
        Case(name: "up 25", caret: 228, offset: CGVector(dx: 0, dy: -25), velocity: 25),
        Case(name: "up 45", caret: 228, offset: CGVector(dx: 0, dy: -45), velocity: 30),
        Case(name: "up 65", caret: 228, offset: CGVector(dx: 0, dy: -65), velocity: 30),
        Case(name: "up 110 past the first line", caret: 228, offset: CGVector(dx: 0, dy: -110), velocity: 40),
        Case(name: "up 60 fast", caret: 228, offset: CGVector(dx: 0, dy: -60), velocity: 500),
        Case(name: "down 25 from line 1", caret: 70, offset: CGVector(dx: 0, dy: 25), velocity: 25),
        Case(name: "down 45 from line 1", caret: 70, offset: CGVector(dx: 0, dy: 45), velocity: 30),
        Case(name: "down 110 past the last line", caret: 70, offset: CGVector(dx: 0, dy: 110), velocity: 40),
        Case(name: "right 100 with 8 up", caret: 191, offset: CGVector(dx: 100, dy: -8), rule: .sameLineFurther),
        Case(name: "right 100 with 14 up", caret: 191, offset: CGVector(dx: 100, dy: -14), rule: .sameLineFurther),
        Case(name: "left 40 and up 40", caret: 200, offset: CGVector(dx: -40, dy: -40)),
        // One paragraph of five sentences: the app shows the keyboard two of them at a time.
        Case(name: "sentences: up 12 from the end", text: sentences, offset: CGVector(dx: 0, dy: -12), velocity: 20),
        Case(name: "sentences: up 32 from the end", text: sentences, offset: CGVector(dx: 0, dy: -32), velocity: 30),
        Case(name: "sentences: up 75 from the end", text: sentences, offset: CGVector(dx: 0, dy: -75), velocity: 40),
        Case(name: "sentences: down 32 from the middle", text: sentences, caret: 70, offset: CGVector(dx: 0, dy: 32), velocity: 30),
        Case(name: "sentences: up 12 from the middle", text: sentences, caret: 150, offset: CGVector(dx: 0, dy: -12), velocity: 20),
        Case(name: "sentences: right 300 past the end", text: sentences, caret: 240, offset: CGVector(dx: 300, dy: 0), velocity: 100),
        // Paragraphs, with an empty line: the app shows nothing beyond a line break.
        Case(name: "paragraphs: up 12 from the end", text: paragraphs, offset: CGVector(dx: 0, dy: -12), velocity: 20),
        Case(name: "paragraphs: up 32 to the empty line", text: paragraphs, offset: CGVector(dx: 0, dy: -32), velocity: 30),
        Case(name: "paragraphs: up 52", text: paragraphs, offset: CGVector(dx: 0, dy: -52), velocity: 30),
        Case(name: "paragraphs: up 95", text: paragraphs, offset: CGVector(dx: 0, dy: -95), velocity: 40),
        Case(name: "paragraphs: down 32 from the first", text: paragraphs, caret: 10, offset: CGVector(dx: 0, dy: 32), velocity: 30),
        Case(name: "paragraphs: down 75 from the first", text: paragraphs, caret: 10, offset: CGVector(dx: 0, dy: 75), velocity: 40),
        Case(name: "paragraphs: left 200 past a paragraph's start", text: paragraphs, caret: 30, offset: CGVector(dx: -200, dy: 0), velocity: 80),
        Case(name: "one line: right 80 past the end", text: oneLine, offset: CGVector(dx: 80, dy: 0), single: true),
        Case(name: "one line: up 30", text: oneLine, offset: CGVector(dx: 0, dy: -30), velocity: 30, single: true),
        Case(name: "one line: left 50 with 12 up", text: oneLine, offset: CGVector(dx: -50, dy: -12), single: true, rule: .sameLineFurther),
        Case(name: "one line: left 60 past the start", text: oneLine, caret: 3, offset: CGVector(dx: -60, dy: 0), single: true),
    ]

    private func run(_ item: Case, on board: Board) -> (before: Cursor, after: Cursor) {
        launch(caret: item.caret, text: item.text, singleLine: item.single)
        use(board)
        let before = cursor
        drag(board, by: item.offset, velocity: item.velocity)
        return (before, cursor)
    }

    /// The space bar trackpad of the installed Operator keyboard against Apple's, drag by drag,
    /// in a real text view. Apple's result is measured in the same run, not written down here.
    func testTrackpadFollowsApples() {
        var report: [String] = []
        var wrong: [String] = []
        let slice: ArraySlice<Case>
        if let spec = ProcessInfo.processInfo.environment["OPERATOR_TRACKPAD_RANGE"],
           let lo = spec.split(separator: ":").first.flatMap({ Int($0) }),
           let hi = spec.split(separator: ":").dropFirst().first.flatMap({ Int($0) }) {
            slice = Self.cases[max(0, lo)..<min(Self.cases.count, hi)]
        } else {
            slice = Self.cases[...]
        }
        for item in slice {
            let apple = run(item, on: .apple), ours = run(item, on: .operatorBoard)
            XCTAssertEqual(apple.before, ours.before, "both start at the same place (\(item.name))")
            let ok: Bool
            switch item.rule {
            case .same: ok = ours.after.sel == apple.after.sel
            case .sameLineFurther:
                let appleTravel = abs(apple.after.x - apple.before.x), ourTravel = abs(ours.after.x - ours.before.x)
                ok = ours.after.line == apple.after.line && ourTravel >= appleTravel && (appleTravel == 0 || ourTravel > 0)
            case .wrappedEnd: ok = ours.after.line == apple.after.line && (ours.after.sel == apple.after.sel || ours.after.sel == apple.after.sel - 1)
            }
            let line = "\(ok ? "ok  " : "FAIL") \(item.name) | (\(Int(item.offset.dx)),\(Int(item.offset.dy))) at \(Int(item.velocity)) | from \(apple.before) | Apple \(apple.after) | Operator \(ours.after)"
            print("TRACKPAD " + line)
            report.append(line)
            if !ok { wrong.append(line) }
        }
        let attachment = XCTAttachment(string: report.joined(separator: "\n"))
        attachment.name = "trackpad-against-apple"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(wrong.isEmpty, "\(wrong.count) of \(slice.count) drags differ from Apple's:\n" + wrong.joined(separator: "\n"))
    }

    /// The keyboard's frame and a key's centre in it, from the keyboard's own layout.
    private func key(_ id: String, search: Bool = false) -> XCUICoordinate {
        let frame = app.otherElements["operatorKeyboard"].frame
        let spec = KeyboardLayout.keys(width: frame.width, numbers: false, search: search).first { $0.id == id }!.frame
        let keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + spec.midX, dy: frame.minY + keysTop + spec.midY))
    }

    private func capture(_ name: String) {
        usleep(700_000)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The keyboard opens as one layout: a fresh presentation (a tap in the field) shows every row,
    /// the bottom row too, where it stays. Accessibility frames are the layout's, not what is on
    /// screen, and this test queries nothing for 3 s after each tap (an accessibility snapshot can
    /// itself make iOS lay the keyboard out again), so a row misplaced during those 3 s passes
    /// here. The proof is the screen recording around this test (scripts/test-keyboard-open.sh):
    /// keyboard-open-frames.py judges every frame of every opening, the launch's too, against the
    /// visible sheet, and the script fails on a row missing or out of place. After the wait, the
    /// bottom row's marks must sit on their keys: centred across them, over the key's middle,
    /// ending at its bottom edge at most (the accessibility frames of 123 and return also cover
    /// their hidden recording marks above the key, which the drawing clips).
    func testKeyboardOpensInOnePlace() {
        XCUIDevice.shared.appearance = .dark
        launch(caret: nil, text: "Hoi", dark: true)
        use(.operatorBoard)
        let board = app.otherElements["operatorKeyboard"]
        for round in 0..<5 {
            app.buttons["probeHide"].tap()
            XCTAssertTrue(board.waitForNonExistence(timeout: 3), "the keyboard closes (round \(round))")
            usleep(1_200_000)
            print("OPEN round \(round) tap \(ProcessInfo.processInfo.systemUptime)")
            app.textViews["probeField"].tap()
            usleep(3_000_000)
            XCTAssertTrue(board.exists, "the Operator keyboard opened (round \(round))")
            let keysTop = board.frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
            for id in ["numbers", "period", "return", "space"] {
                let mark = app.descendants(matching: .any)[id].firstMatch
                XCTAssertTrue(mark.exists, "\(id) exists")
                let key = KeyboardLayout.keys(width: board.frame.width, numbers: false).first { $0.id == id }!.frame
                    .offsetBy(dx: board.frame.minX, dy: board.frame.minY + keysTop)
                XCTAssertEqual(mark.frame.midX, key.midX, accuracy: 3, "\(id) x (round \(round))")
                XCTAssertTrue(mark.frame.minY <= key.midY && key.midY <= mark.frame.maxY && mark.frame.maxY <= key.maxY + 1.5,
                              "\(id) \(mark.frame) on its key \(key) (round \(round))")
            }
            usleep(500_000)
        }
        XCUIDevice.shared.appearance = .light
    }

    /// The emoji view and its search inside the real keyboard, in both appearances, to look at:
    /// iOS draws its own sheet and effects around an extension, which the test app does not
    /// (build 35 shipped with a scroll-edge blur over the emoji that only showed here).
    func testEmojiViewInTheRealKeyboard() {
        for dark in [true, false] {
            let name = dark ? "dark" : "light"
            XCUIDevice.shared.appearance = dark ? .dark : .light
            launch(caret: nil, text: "Hoi", dark: dark)
            use(.operatorBoard)
            capture("system-\(name)-keys")
            key("emoji").tap()
            capture("system-\(name)-emoji")
            let frame = app.otherElements["operatorKeyboard"].frame
            let grid = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.maxY - 150))
            grid.press(forDuration: 0.05, thenDragTo: grid.withOffset(CGVector(dx: -300, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
            capture("system-\(name)-emoji-scrolled")
            XCTAssertTrue(app.otherElements["emoji-search"].waitForExistence(timeout: 3), "the search field shows in the real keyboard")
            app.otherElements["emoji-search"].tap()
            usleep(600_000)
            for id in ["r1-f", "r0-e", "r0-e", "r1-s", "r0-t"] { key(id, search: true).tap() }
            capture("system-\(name)-emoji-search")
            XCTAssertTrue(app.buttons["emoji-result-0"].waitForExistence(timeout: 3), "results show for a query")
            key("done", search: true).tap()
        }
        XCUIDevice.shared.appearance = .light
    }
}
