import XCTest
import UIKit

/// The keyboard in the test app (Harness/), driven like a finger: taps at key centres, in gaps and
/// at edges (positions from the keyboard's own KeyboardLayout), the trackpad, shift and caps lock,
/// numbers and symbols, suggestions; plus the design's numbers (Apple's: 50.5 pt from the sheet
/// edge to the keys, 25.5 without suggestions; words centred) and screenshots for a look.
/// Run: ios/scripts/test-keyboard.sh
@MainActor
final class KeyboardUITests: XCTestCase {
    private var app: XCUIApplication!
    private var frame: CGRect = .zero
    private var keys: [KeySpec] = []
    private var keysTop: CGFloat = 0

    private func launch(_ arguments: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = arguments
        app.launch()
        let marker = app.otherElements["keyboardFrame"]
        XCTAssertTrue(marker.waitForExistence(timeout: 5))
        frame = marker.frame
        keys = KeyboardLayout.keys(width: frame.width, numbers: false)
        keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
    }

    private func screen(_ p: CGPoint) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + p.x, dy: frame.minY + keysTop + p.y))
    }

    private func key(_ id: String, numbers: Bool = false, symbols: Bool = false) -> CGRect {
        let set = KeyboardLayout.keys(width: frame.width, numbers: numbers, symbols: symbols)
        return set.first { $0.id == id }!.frame
    }

    private func tap(_ id: String, numbers: Bool = false, symbols: Bool = false) {
        let f = key(id, numbers: numbers, symbols: symbols)
        screen(CGPoint(x: f.midX, y: f.midY)).tap()
    }

    private var output: String { app.staticTexts["output"].label }
    private var state: String { app.staticTexts["state"].label }

    // MARK: Typing

    func testTypesKeysAtTheirCentres() {
        launch()
        for id in ["r1-h", "r0-e", "r1-l", "r1-l", "r0-o"] { tap(id) }
        XCTAssertEqual(output, "Hello|")  // capital at the sentence start
    }

    func testGapsBetweenKeysTypeTheNearestKey() {
        launch(["-text", "x"])
        let g = key("r1-g"), h = key("r1-h")
        screen(CGPoint(x: (g.maxX + h.minX) / 2 + 1, y: g.midY)).tap()  // in the gap, nearer h
        screen(CGPoint(x: (g.maxX + h.minX) / 2 - 1, y: g.midY)).tap()  // in the gap, nearer g
        let t = key("r0-t"), between = (t.maxY + g.minY) / 2           // between rows 1 and 2
        screen(CGPoint(x: t.midX, y: between - 1)).tap()                // nearer the top row: t
        screen(CGPoint(x: g.midX, y: between + 1)).tap()                // nearer row 2: g
        XCTAssertEqual(output, "xhgtg|")
    }

    func testEdgesTypeTheOuterKeys() {
        launch(["-text", "x"])
        screen(CGPoint(x: 1, y: key("r1-a").midY)).tap()              // left of a (row 2 is inset)
        screen(CGPoint(x: frame.width - 1, y: key("r0-p").midY)).tap() // right edge of the top row
        XCTAssertEqual(output, "xap|")
    }

    func testFastTypingLosesNothing() {
        launch(["-text", "x"])
        for id in ["r0-q", "r0-w", "r0-e", "r0-r", "r0-t", "r0-y"] { tap(id) }
        XCTAssertEqual(output, "xqwerty|")
    }

    // MARK: Shift, caps lock, numbers

    func testShiftDoubleTapLocksCapitals() {
        launch(["-text", "x"])
        let shift = key("shift")
        screen(CGPoint(x: shift.midX, y: shift.midY)).doubleTap()
        XCTAssertTrue(state.contains("caps=true"), state)
        tap("r1-a"); tap("r2-b")
        XCTAssertEqual(output, "xAB|")
        tap("shift")
        XCTAssertTrue(state.contains("caps=false"), state)
    }

    func testNumbersAndSymbolsPages() {
        launch(["-text", "x"])
        tap("numbers")
        XCTAssertTrue(state.contains("numbers=true"), state)
        tap("r0-1", numbers: true)
        tap("shift", numbers: true)  // #+= in number mode
        XCTAssertTrue(state.contains("symbols=true"), state)
        tap("r0-[", numbers: true, symbols: true)
        XCTAssertEqual(output, "x1[|")
    }

    func testSwipeDownOnTheTopRowTypesTheNumber() {
        launch(["-text", "x"])
        let e = key("r0-e")
        screen(CGPoint(x: e.midX, y: e.midY - 10)).press(forDuration: 0.05, thenDragTo: screen(CGPoint(x: e.midX, y: e.midY + 22)))
        XCTAssertEqual(output, "x3|")
    }

    // MARK: Space bar

    /// Space held, then dragged by `offset` at `velocity` points a second. Returns how many
    /// characters stand after the cursor.
    private func trackpadDrag(_ offset: CGVector, velocity: CGFloat) -> Int {
        let space = key("space")
        let start = screen(CGPoint(x: space.midX + 40, y: space.midY))
        let end = screen(CGPoint(x: space.midX + 40 + offset.dx, y: space.midY + offset.dy))
        start.press(forDuration: 0.6, thenDragTo: end, withVelocity: XCUIGestureVelocity(velocity), thenHoldForDuration: 0.2)
        return output.components(separatedBy: "|").last?.count ?? -1
    }

    func testHoldingSpaceMovesTheCursorSideways() {
        launch(["-text", "hello world"])
        // A slow drag: 1.5 times the finger's travel and almost no acceleration. 48 pt is 73 pt of
        // text, counted by the letters' real width at 17 pt.
        let moved = trackpadDrag(CGVector(dx: -48, dy: 0), velocity: 40)
        XCTAssertTrue((7...11).contains(moved), "48 pt left, slowly, by the letters' width: \(output)")
        XCTAssertTrue(state.contains("trackpad=false"), state)
    }

    func testAFastDragMovesTheCursorFurther() {
        let text = String(repeating: "abcdefghij", count: 12)
        launch(["-text", text])
        let slow = trackpadDrag(CGVector(dx: -96, dy: 0), velocity: 40)
        XCTAssertTrue((12...22).contains(slow), "96 pt left, slowly, is about 146 pt of letters: \(slow)")
        launch(["-text", text])
        let fast = trackpadDrag(CGVector(dx: -96, dy: 0), velocity: 1200)
        XCTAssertGreaterThan(fast, slow + 8, "the same 96 pt, fast, travels further (Apple's acceleration)")
    }

    func testHoldingSpaceMovesTheCursorDiagonally() {
        launch(["-text", "abcdefgh"])
        tap("return")
        for id in ["r1-a", "r1-s", "r1-d", "r1-f", "r1-g", "r1-h", "r1-j", "r1-k"] { tap(id) }
        XCTAssertEqual(output.lowercased(), "abcdefgh\nasdfghjk|")
        // 16 pt left and 16 pt up in one drag: one line up (half a line height is enough) and
        // about 24 pt left of where the cursor was, by the letters' width.
        _ = trackpadDrag(CGVector(dx: -16, dy: -16), velocity: 40)
        let parts = output.lowercased().components(separatedBy: "|")
        XCTAssertEqual(parts.joined(), "abcdefgh\nasdfghjk")
        XCTAssertTrue((4...7).contains(parts[0].count), "on the first line, two or three letters from its end: \(output)")
    }

    func testADriftOfTheThumbDoesNotThrowTheCursor() {
        // One line of text: up and down have nowhere to go, whatever the thumb does.
        launch(["-text", "hello world"])
        _ = trackpadDrag(CGVector(dx: 0, dy: -40), velocity: 40)
        XCTAssertEqual(output, "hello world|", "up on a single line does nothing")
        let moved = trackpadDrag(CGVector(dx: -30, dy: -14), velocity: 40)
        XCTAssertTrue((3...7).contains(moved), "left with a drift up moves left only: \(output)")
        // Past the end of the text the cursor stays at the end.
        _ = trackpadDrag(CGVector(dx: 150, dy: 6), velocity: 60)
        XCTAssertEqual(output, "hello world|")
    }

    func testAQuickSpaceAfterALetterStillTypesASpace() {
        launch()
        tap("r1-h")
        tap("space")
        tap("r1-h")
        XCTAssertEqual(output.lowercased(), "h h|")
    }

    func testHoldingDeleteRepeats() {
        launch(["-text", "abcdefghijklmnopqrstuvwxyz"])
        let delete = key("delete")
        // 0.5 s before the repeat, then a character every 0.1 s: about 17 in 2 s.
        screen(CGPoint(x: delete.midX, y: delete.midY)).press(forDuration: 2.0)
        XCTAssertLessThan(output.count, 15, output)
        XCTAssertGreaterThan(output.count, 5, "characters, not words, in the first 2.4 s: \(output)")
    }

    func testHoldingDeleteLongerRemovesWholeWords() {
        let text = String(repeating: "abcde ", count: 40)
        launch(["-text", text])
        let delete = key("delete")
        // 21 characters in the first 2.4 s, then two words every 0.35 s (Apple's timing): at
        // 2.5, 2.85, 3.2 and 3.55 s. By characters alone, 3.7 s would remove about 33.
        screen(CGPoint(x: delete.midX, y: delete.midY)).press(forDuration: 3.7)
        let left = output.replacingOccurrences(of: "|", with: "")
        let removed = text.count - left.count
        XCTAssertTrue((50...85).contains(removed), "21 characters and about eight words: \(removed)")
        XCTAssertTrue(left.hasSuffix("abcde "), "what is left ends at a whole word: \(left.suffix(12))")
        // The repeat stopped with the finger.
        sleep(1)
        XCTAssertEqual(output.replacingOccurrences(of: "|", with: "").count, left.count)
    }

    // MARK: Suggestions

    func testSuggestionsAndEmojisInMessaging() {
        launch(["-messaging"])
        XCTAssertTrue(state.contains("strip=-|Ik,Ja,Hoi") || state.contains("strip=-|I,The,I'm"), state)  // starters
        for id in ["r1-g", "r0-o", "r0-e", "r1-d"] { tap(id) }
        XCTAssertTrue(state.contains("goedemorgen") || state.contains("Goedemorgen"), state)
        XCTAssertTrue(state.contains("👍"), state)
    }

    func testCompletionsComeBeforeCorrections() {
        launch(["-text", "Tot goe"])
        XCTAssertTrue(state.contains("strip=goe|goed") || state.contains("strip=goe|goede"), state)
        XCTAssertFalse(state.contains("|hoe"), state)
    }

    func testStartersInAnEmptyNormalField() {
        launch()
        XCTAssertTrue(state.contains("strip=-|Ik,Ja,Hoi") || state.contains("strip=-|I,The,I'm"), state)
    }

    func testSearchFieldsHaveNoBar() {
        launch(["-search"])
        XCTAssertTrue(state.contains("suggestions=false"), state)
        XCTAssertEqual(frame.height, KeyboardMetrics.compactHeight, accuracy: 0.5)
    }

    // MARK: Design numbers

    func testHeightsFollowApple() {
        launch()
        XCTAssertEqual(keysTop - KeyboardMetrics.handleBand, KeyboardMetrics.sheetToKeys, accuracy: 0.5, "Apple: 50.5 pt to the keys, below the handle band")
        launch(["-compact"])
        XCTAssertEqual(frame.height, KeyboardMetrics.compactHeight, accuracy: 0.5)
        XCTAssertEqual(keysTop - KeyboardMetrics.handleBand, KeyboardMetrics.compactSheetToKeys, accuracy: 0.5, "17 pt below the handle without suggestions")
    }

    // MARK: Minimal mode

    func testHandleSwitchesToMinimalAndBack() {
        launch(["-text", "x"])
        app.buttons["handle"].tap()
        XCTAssertTrue(state.contains("minimal=true"), state)
        let marker = app.otherElements["keyboardFrame"]
        XCTAssertEqual(marker.frame.height, KeyboardMetrics.minimalHeight, accuracy: 0.5)
        // Minimal mode keeps space, period and return in their full-keyboard positions.
        let m = KeyboardLayout.minimalKeys(width: marker.frame.width)
        let top = marker.frame.height - KeyboardMetrics.bottom - KeyboardLayout.minimalHeight
        let period = m.first { $0.id == "period" }!.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + period.midX, dy: marker.frame.minY + top + period.midY)).tap()
        XCTAssertEqual(output, "x.|")
        app.buttons["handle"].tap()
        XCTAssertTrue(state.contains("minimal=false"), state)
    }

    func testMinimalBackspaceUsesTheWholeLeftArea() {
        launch(["-minimal", "-text", "abcdef"])
        let marker = app.otherElements["keyboardFrame"]
        let delete = KeyboardLayout.minimalKeys(width: marker.frame.width).first { $0.id == "delete" }!.frame
        let y = marker.frame.maxY - KeyboardMetrics.bottom - delete.height / 2
        func point(_ x: CGFloat) -> XCUICoordinate {
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + x, dy: y))
        }
        for x in [delete.minX + 2, delete.midX, delete.maxX - 2] { point(x).tap() }
        XCTAssertEqual(output, "abc|")
        XCTAssertTrue(state.contains("numbers=false"), state)
        XCTAssertTrue(state.contains("emoji=false"), state)
        point(delete.midX).press(forDuration: 0.9)
        XCTAssertEqual(output, "|")
        XCTAssertEqual(marker.frame.height, KeyboardMetrics.minimalHeight, accuracy: 0.5)
        tapKey("space", minimal: true, recording: false)
        XCTAssertEqual(output, " |")
    }

    func testMinimizingClosesEmojiPanel() {
        launch()
        tap("emoji")
        XCTAssertTrue(state.contains("emoji=true"), state)
        app.buttons["handle"].tap()
        XCTAssertTrue(state.contains("minimal=true"), state)
        XCTAssertTrue(state.contains("emoji=false"), state)
        XCTAssertEqual(app.otherElements["keyboardFrame"].frame.height, KeyboardMetrics.minimalHeight, accuracy: 0.5)
    }

    /// The handle's area: from the keyboard's top edge down to the suggestions (full) or the bar.
    private func handleArea(minimal: Bool) -> CGFloat {
        KeyboardMetrics.handleBand + KeyboardMetrics.handleClear - (minimal ? 0 : KeyboardMetrics.wordsInk)
    }

    private func atTop(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        let marker = app.otherElements["keyboardFrame"]
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + x, dy: marker.frame.minY + y))
    }

    func testHandleHitAreaIsTheBarAndItsVerticalPadding() {
        launch()
        let mid = frame.width / 2
        let area = handleArea(minimal: false)
        XCTAssertGreaterThan(area, 25, "the column reaches the padding under the bar")
        atTop(30, 8).tap()
        atTop(frame.width - 30, 8).tap()
        XCTAssertTrue(state.contains("minimal=false"), "a tap beside the bar does nothing: \(state)")
        atTop(mid, 4).tap()  // padding above the bar
        XCTAssertTrue(state.contains("minimal=true"), "padding above the bar: \(state)")
        atTop(mid, KeyboardMetrics.handleTop + 2).tap()  // the bar
        XCTAssertTrue(state.contains("minimal=false"), "the bar: \(state)")
        atTop(mid, area - 2).tap()  // padding below the bar
        XCTAssertTrue(state.contains("minimal=true"), "padding below the bar: \(state)")
    }

    func testHandleSwipesDownToMinimizeAndUpToMaximize() {
        launch()
        atTop(frame.width / 2, 8).press(forDuration: 0.05, thenDragTo: atTop(frame.width / 2, 120))
        XCTAssertTrue(state.contains("minimal=true"), "swipe down minimizes: \(state)")
        atTop(frame.width / 2, 8).press(forDuration: 0.05, thenDragTo: atTop(frame.width / 2, 120))
        XCTAssertTrue(state.contains("minimal=true"), "a second swipe down changes nothing: \(state)")
        // Up: from the handle towards the app above the keyboard.
        atTop(frame.width / 2, 12).press(forDuration: 0.05, thenDragTo: atTop(frame.width / 2, -150))
        XCTAssertTrue(state.contains("minimal=false"), "swipe up maximizes: \(state)")
    }

    func testSuggestionWordsSitCentred() {
        launch(["-messaging"])
        let word = app.buttons["suggestion-1"]
        XCTAssertTrue(word.waitForExistence(timeout: 3))
        let centre = word.frame.midY - frame.minY - KeyboardMetrics.handleBand
        XCTAssertEqual(centre, KeyboardMetrics.handleClear - KeyboardMetrics.wordsInk + KeyboardMetrics.strip / 2, accuracy: 3, "the words' letters 17 pt below the handle")
    }

    // MARK: Recording (a pretend Operator app answers: Harness/HarnessApp.swift FakeOperatorApp)

    private func waitFor(_ text: String, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if state.contains(text) { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return false
    }

    /// A key while recording or not. Minimal mode's row sits in its own short keys area.
    private func tapKey(_ id: String, minimal: Bool, recording: Bool) {
        let marker = app.otherElements["keyboardFrame"]
        let specs = minimal ? KeyboardLayout.minimalKeys(width: marker.frame.width, recording: recording)
            : KeyboardLayout.keys(width: marker.frame.width, numbers: false, recording: recording)
        let area = minimal ? KeyboardLayout.minimalHeight : KeyboardLayout.height
        let top = marker.frame.height - KeyboardMetrics.bottom - area
        let f = specs.first { $0.id == id }!.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + f.midX, dy: marker.frame.minY + top + f.midY)).tap()
    }

    /// Swipe down on return. 36 pt is past the commit (0.7 of 48) and still inside the key.
    /// A shorter drop arms the preview and then lets it go, without a newline.
    private func swipeReturn(minimal: Bool, drop: CGFloat = 36) {
        let marker = app.otherElements["keyboardFrame"]
        let specs = minimal ? KeyboardLayout.minimalKeys(width: marker.frame.width) : KeyboardLayout.keys(width: marker.frame.width, numbers: false)
        let area = minimal ? KeyboardLayout.minimalHeight : KeyboardLayout.height
        let top = marker.frame.height - KeyboardMetrics.bottom - area
        let f = specs.first { $0.id == "return" }!.frame
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + f.midX, dy: marker.frame.minY + top + f.midY - 16))
        let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: marker.frame.minX + f.midX, dy: marker.frame.minY + top + f.midY - 16 + drop))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    func testReturnTapInsertsANewlineAndSwipeDictates() {
        launch(["-fakeApp", "-text", "x"])
        tap("return")
        XCTAssertEqual(output, "x\n|")
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        XCTAssertFalse(app.buttons["strip-cancel"].exists, "recording controls sit in the bottom row, not the strip")
    }

    func testShortSwipeDoesNotDictateOrInsert() {
        launch(["-fakeApp", "-text", "x"])
        swipeReturn(minimal: false, drop: 16)
        sleep(1)
        XCTAssertTrue(state.contains("dictation=idle"), state)
        XCTAssertEqual(output, "x|", "sliding back inserts no newline")
    }

    func testStripControlsPauseResumeAndCancel() {
        launch(["-fakeApp", "-text", "x"])
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        tapKey("bar-pause", minimal: false, recording: true)
        XCTAssertTrue(waitFor("paused=true"), state)
        tapKey("bar-pause", minimal: false, recording: true)
        XCTAssertTrue(waitFor("paused=false"), state)
        tapKey("bar-cancel", minimal: false, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "x|", "Cancel inserts nothing")
    }

    func testStopInsertsTheText() {
        launch(["-fakeApp"])
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        tapKey("space", minimal: false, recording: true)
        tapKey("period", minimal: false, recording: true)
        XCTAssertTrue(state.contains("dictation=recording"), "space and period type while recording: \(state)")
        XCTAssertEqual(output, " .|")
        tapKey("bar-stop", minimal: false, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, " . Hallo daar|")
    }

    func testALivePhraseAppearsAndAnEmptyTailDoesNotRepeatIt() {
        launch(["-fakeApp", "-phrases"])
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, output != "Goedemorgen|" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(output, "Goedemorgen|", "the phrase is typed while recording")
        tapKey("bar-stop", minimal: false, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "Goedemorgen|", "an empty tail must not repeat the phrase")
    }

    func testACountedPhraseThatIsNotInTheFieldIsTypedAtTheEnd() {
        launch(["-fakeApp", "-missed"])
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, output == "|" {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(output, "|", "the counted phrase must not appear while recording")
        tapKey("bar-stop", minimal: false, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "Hallo daar|", "the whole transcript is typed when the phrase never landed")
    }

    func testWholeTranscriptArrivesWhenNoPhraseDid() {
        launch(["-fakeApp", "-spoken"])
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        tapKey("bar-stop", minimal: false, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "Hallo daar|", "the whole transcript is typed when no phrase was")
    }

    func testMinimalBarPauseAndStopAndSend() {
        launch(["-fakeApp", "-minimal"])
        XCTAssertEqual(app.otherElements["keyboardFrame"].frame.height, KeyboardMetrics.minimalHeight, accuracy: 0.5)
        swipeReturn(minimal: true)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        XCTAssertEqual(app.otherElements["keyboardFrame"].frame.height, KeyboardMetrics.minimalHeight, accuracy: 0.5, "no height change while recording")
        tapKey("bar-pause", minimal: true, recording: true)
        XCTAssertTrue(waitFor("paused=true"), state)
        tapKey("bar-pause", minimal: true, recording: true)
        XCTAssertTrue(waitFor("paused=false"), state)
        tapKey("bar-stop", minimal: true, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "Hallo daar|", "stop inserts the text and does not press return")
    }

    func testMinimalCancelAndDeleteStops() {
        launch(["-fakeApp", "-minimal", "-text", "x"])
        swipeReturn(minimal: true)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        tapKey("bar-cancel", minimal: true, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "x|", "Cancel inserts nothing")
        swipeReturn(minimal: true)
        XCTAssertTrue(waitFor("dictation=recording"), state)
        tapKey("space", minimal: true, recording: true)
        XCTAssertTrue(state.contains("dictation=recording"), state)
        tapKey("bar-stop", minimal: true, recording: true)
        XCTAssertTrue(waitFor("dictation=idle"), state)
        sleep(1)
        XCTAssertEqual(output, "x Hallo daar|", "stop inserts the text and does not press return")
    }

    func testMinimalKeysMatchTheBottomRowAndTheWaveformIsCentred() {
        let full = KeyboardLayout.keys(width: 440, numbers: false)
        let mini = KeyboardLayout.minimalKeys(width: 440)
        XCTAssertEqual(mini.map(\.id), ["delete", "space", "period", "return"])
        let left = full.first { $0.id == "numbers" }!.frame.union(full.first { $0.id == "emoji" }!.frame)
        XCTAssertEqual(mini.first { $0.id == "delete" }!.frame, CGRect(x: left.minX, y: 0, width: left.width, height: left.height))
        for id in ["space", "period", "return"] {
            let f = full.first { $0.id == id }!.frame
            XCTAssertEqual(mini.first { $0.id == id }!.frame, CGRect(x: f.minX, y: 0, width: f.width, height: f.height), id)
        }
        XCTAssertEqual(mini.first { $0.id == "space" }!.frame.midX, 220, accuracy: 0.01)
        XCTAssertEqual(full.map(\.id).filter { ["numbers", "emoji", "space", "period", "return"].contains($0) },
                       ["numbers", "emoji", "space", "period", "return"])
        let idle = KeyboardLayout.bottomRow(width: 440, y: 0, row: 0)
        let rec = KeyboardLayout.bottomRow(width: 440, y: 0, row: 0, recording: true)
        let wave = rec.first { $0.id == "space" }!.frame
        XCTAssertEqual(wave.width, idle.first { $0.id == "space" }!.frame.width, accuracy: 0.01, "the waveform stays the space bar")
        XCTAssertEqual(wave.midX, 220, accuracy: 0.01, "the waveform is centred")
        XCTAssertEqual(rec.first { $0.id == "period" }!.frame, idle.first { $0.id == "period" }!.frame, "period does not move")
        XCTAssertEqual(rec.first { $0.id == "bar-stop" }!.frame, idle.first { $0.id == "return" }!.frame, "stop stays where return was")
        XCTAssertEqual(rec.first { $0.id == "bar-cancel" }!.frame.width, KeyboardLayout.wideKey(width: 440), accuracy: 0.01, "cancel matches shift")
        XCTAssertEqual(rec.first { $0.id == "bar-pause" }!.frame.width, idle.first { $0.id == "emoji" }!.frame.width, accuracy: 0.01, "the clock stays on the emoji key")
        let ordered = ["bar-cancel", "bar-pause", "space", "period", "bar-stop"].map { id in rec.first { $0.id == id }!.frame }
        for key in ordered { XCTAssertEqual(key.height, KeyboardMetrics.keyHeight, accuracy: 0.01) }
        for index in 0..<ordered.count - 1 {
            XCTAssertEqual(ordered[index].maxX + KeyboardMetrics.gap, ordered[index + 1].minX, accuracy: 0.01, "6 pt between keys")
        }
    }

    /// Bars must fill the padded space-bar width and stay sharp above its face.
    func testRecordingWaveformFillsAvailableWidth() {
        for (arguments, dark, minimal, name) in [
            (["-dark", "-fakeApp", "-recording"], true, false, "waveform-dark"),
            (["-fakeApp", "-recording"], false, false, "waveform-light"),
            (["-dark", "-minimal", "-fakeApp", "-recording"], true, true, "waveform-minimal")
        ] {
            launch(arguments)
            XCTAssertTrue(waitFor("dictation=recording"), state)
            usleep(250_000) // The key-face morph takes 100 ms.
            assertWaveformBars(dark: dark, name: name)
            tapKey("bar-pause", minimal: minimal, recording: true)
            XCTAssertTrue(waitFor("paused=true"), state)
            assertWaveformBars(dark: dark, name: name + "-paused")
            tapKey("bar-pause", minimal: minimal, recording: true)
            XCTAssertTrue(waitFor("paused=false"), state)
            tapKey("bar-cancel", minimal: minimal, recording: true)
            XCTAssertTrue(waitFor("dictation=idle"), state)
        }
    }

    private func assertWaveformBars(dark: Bool, name: String) {
        let keyboard = app.otherElements["keyboardFrame"].frame
        let space = KeyboardLayout.bottomRow(width: keyboard.width, y: 0, row: 0, recording: true)
            .first { $0.id == "space" }!.frame
        let key = CGRect(x: keyboard.minX + space.minX,
                         y: keyboard.maxY - KeyboardMetrics.bottom - KeyboardMetrics.keyHeight,
                         width: space.width, height: space.height)
        // Capture the full screen: an element screenshot can crop to the ink's
        // accessibility bounds, hiding whether the bars respect the key's padding.
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        // XCTest may return a rotated backing image in landscape. Normalize it
        // before scanning the horizontal line through the visible bars.
        let format = UIGraphicsImageRendererFormat()
        format.scale = screenshot.image.scale
        let upright = UIGraphicsImageRenderer(size: screenshot.image.size, format: format).image { _ in
            screenshot.image.draw(in: CGRect(origin: .zero, size: screenshot.image.size))
        }
        guard let image = upright.cgImage else { return XCTFail("No waveform pixels") }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                    bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let scale = CGFloat(width) / app.frame.width
        let keyLeft = (key.minX - app.frame.minX) * scale
        let keyRight = (key.maxX - app.frame.minX) * scale
        let y = min(height - 1, max(0, Int((key.midY - app.frame.minY) * scale)))
        let left = max(0, Int(keyLeft + 10 * scale))
        let right = min(width, Int(keyRight - 10 * scale))
        var count = 0, inside = false
        var first: Int?, last: Int?
        for x in left..<right {
            let offset = (y * width + x) * 4
            let brightness = (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
            let bar = dark ? brightness < 128 : brightness > 128
            if bar && !inside { count += 1 }
            if bar {
                if first == nil { first = x }
                last = x
            }
            inside = bar
        }
        XCTAssertGreaterThan(count, 19, "Wider keys add slim foreground bars (\(name))")
        guard let first, let last else { return XCTFail("No foreground bars (\(name))") }
        XCTAssertEqual((CGFloat(first) - keyLeft) / scale, 12, accuracy: 2, "bars reach the left content inset")
        XCTAssertEqual((keyRight - CGFloat(last) - 1) / scale, 12, accuracy: 2, "bars reach the right content inset")
    }

    func testEmojiKeyTypesAndABCReturns() {
        launch(["-text", "x"])
        tap("emoji")
        XCTAssertTrue(state.contains("emoji=true"), state)
        XCTAssertEqual(app.otherElements["keyboardFrame"].frame.height, KeyboardMetrics.height, accuracy: 0.5, "the grid uses the key rows")
        app.buttons["emoji-cell-0"].tap()
        XCTAssertTrue(output.hasPrefix("x😂"), output)
        app.buttons["emoji-abc"].tap()
        XCTAssertTrue(state.contains("emoji=false"), state)
        tap("period")
        XCTAssertEqual(output, "x😂.|")
    }

    /// The keyboard's frame again, after its height changed.
    private func measure() {
        frame = app.otherElements["keyboardFrame"].frame
        keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
    }

    func testEmojiViewHasEveryEmoji() {
        launch()
        guard let count = state.components(separatedBy: "catalog=").last.flatMap({ Int($0.prefix { $0.isNumber }) }) else { return XCTFail(state) }
        XCTAssertGreaterThan(count, 1900, "all of Unicode's emoji, without skin tone variants")
        tap("emoji")
        // The last section: every flag, not a selection.
        app.buttons["emoji-category-flags"].tap()
        XCTAssertTrue(app.buttons["🇦🇩"].waitForExistence(timeout: 3), "the flags section is on screen, from its first countries")
        XCTAssertTrue(app.buttons["🇦🇺"].exists)
    }

    func testEmojiSearchFindsAndTypes() {
        launch(["-text", "x"])
        tap("emoji")
        let field = app.otherElements["emoji-search"]
        XCTAssertTrue(field.waitForExistence(timeout: 3), "the emoji view's strip is the search field")
        field.tap()
        XCTAssertTrue(state.contains("search=true"), state)
        measure()
        XCTAssertEqual(frame.height, KeyboardMetrics.height + KeyboardMetrics.searchRoom, accuracy: 0.5, "the keyboard grows by the results row")
        XCTAssertTrue(state.contains("results=😂"), "Frequently Used before anything is typed: \(state)")
        for id in ["r0-p", "r0-i", "r2-z", "r2-z", "r1-a"] { tap(id) }
        XCTAssertTrue(state.contains("query=[pizza]"), state)
        XCTAssertTrue(state.contains("results=🍕"), state)
        XCTAssertEqual(output, "x|", "the keys type the query, not into the app")
        app.buttons["emoji-result-0"].tap()
        XCTAssertEqual(output, "x🍕|")
        XCTAssertTrue(state.contains("search=true"), "the search stays open after a pick: \(state)")
        // Dutch works too, and delete edits the query.
        for _ in 0..<5 { tap("delete") }
        for id in ["r1-h", "r1-a", "r0-r", "r0-t"] { tap(id) }
        XCTAssertTrue(state.contains("query=[hart]"), state)
        XCTAssertTrue(state.contains("results=❤️"), state)
        for id in ["r0-q", "r0-q", "r0-q"] { tap(id) }
        XCTAssertTrue(app.staticTexts["emoji-no-results"].waitForExistence(timeout: 2), state)
        // The X returns to the grid; Done returns to the letters.
        app.buttons["emoji-search-close"].tap()
        XCTAssertTrue(state.contains("search=false") && state.contains("emoji=true"), state)
        measure()
        XCTAssertEqual(frame.height, KeyboardMetrics.height, accuracy: 0.5)
        field.tap()
        measure()
        let done = KeyboardLayout.keys(width: frame.width, numbers: false, search: true).first { $0.id == "done" }!.frame
        screen(CGPoint(x: done.midX, y: done.midY)).tap()
        XCTAssertTrue(state.contains("search=false") && state.contains("emoji=false"), state)
        measure()
        tap("period")
        XCTAssertEqual(output, "x🍕.|")
    }

    /// The keyboard extension has about 60 MB. Browsing every section must not hold on to memory
    /// for emoji that have scrolled away.
    func testBrowsingEveryEmojiSectionStaysLight() {
        func megabytes() -> Double {
            Double(state.components(separatedBy: "mem=").last?.prefix { $0.isNumber || $0 == "." } ?? "") ?? -1
        }
        launch(["-text", "x"])
        tap("emoji")
        app.buttons["emoji-cell-0"].tap()  // the state line, with the memory, is written again
        let before = megabytes()
        let grid = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.minY + keysTop + 90))
        for id in ["smileys", "nature", "food", "activity", "travel", "objects", "symbols", "flags"] {
            app.buttons["emoji-category-\(id)"].tap()
            for _ in 0..<6 {
                grid.press(forDuration: 0.05, thenDragTo: grid.withOffset(CGVector(dx: -300, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
            }
        }
        app.buttons["emoji-category-recent"].tap()
        app.buttons["emoji-cell-0"].tap()
        let after = megabytes()
        XCTAssertGreaterThan(before, 0, state)
        print("EMOJI-MEMORY before=\(before) after=\(after)")
        // Measured 2026-11-11: +0.9 MB. With the system's emoji font it was +100 MB.
        XCTAssertLessThan(after - before, 12, "browsing all emoji grew the keyboard by \(after - before) MB")
    }

    func testEmojiScreenshots() {
        for dark in [true, false] {
            let name = dark ? "dark" : "light"
            launch((dark ? ["-dark"] : []) + ["-text", "Hoi"])
            tap("emoji")
            capture("\(name)-emoji")
            // The section under the left edge becomes the active one in the bar.
            let grid = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.minY + keysTop + 90))
            for _ in 0..<4 {
                grid.press(forDuration: 0.05, thenDragTo: grid.withOffset(CGVector(dx: -300, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
            }
            capture("\(name)-emoji-scrolled")
            app.buttons["emoji-category-flags"].tap()
            capture("\(name)-emoji-flags")
            app.otherElements["emoji-search"].tap()
            measure()
            capture("\(name)-emoji-search")
            for id in ["r1-f", "r0-e", "r0-e", "r1-s", "r0-t"] { tap(id) }
            capture("\(name)-emoji-search-feest")
        }
    }

    private func capture(_ name: String) {
        usleep(400_000)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testOfflineMicShowsANoticeAndDoesNotRecord() {
        launch(["-fakeApp", "-offline"])
        XCTAssertTrue(waitFor("server=false", timeout: 5), "the check on appearing finds no server (red dot): \(state)")
        swipeReturn(minimal: false)
        XCTAssertTrue(waitFor("notice=No connection to the Operator server", timeout: 6), state)
        XCTAssertTrue(state.contains("dictation=idle"), state)
        XCTAssertTrue(waitFor("notice=-", timeout: 5), "the notice goes after 3 s: \(state)")
    }

    // MARK: Screenshots (attachments; ios/scripts/test-keyboard.sh exports them)

    func testScreenshots() {
        for (name, arguments) in [("dark-typing", ["-dark", "-text", "Tot goe"]), ("light", ["-text", "Hoi"]), ("dark-minimal", ["-dark", "-minimal"]),
                                  ("dark-compact", ["-dark", "-compact"]), ("dark-messaging", ["-dark", "-messaging", "-text", "haha"]),
                                  ("dark-recording", ["-dark", "-fakeApp", "-recording"]), ("dark-minimal-recording", ["-dark", "-fakeApp", "-recording", "-minimal"]),
                                  ("light-recording", ["-fakeApp", "-recording"]), ("light-minimal-recording", ["-fakeApp", "-recording", "-minimal"])] {
            launch(arguments)
            if arguments.contains("-recording") { sleep(2) }  // the timer runs, the waveform moves
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
        }
    }
}
