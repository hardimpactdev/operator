import XCTest

/// Run only on the disposable simulator made by scripts/test-vm.sh.
#if targetEnvironment(simulator)
final class RenameScreensTests: XCTestCase {
    private func app(returnCheck: Bool = false) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        app.launchArguments = ["-server.address", "", "-server.token", "", "-server.platform", ""]
        if returnCheck { app.launchArguments.append("-keyboardReturnCheck") }
        app.launch()
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func checkReturnPrompt(_ app: XCUIApplication, captureName: String) {
        XCUIDevice.shared.system.open(URL(string: "operator://dictate?host=net.shinyfrog.bear-iOS")!)
        let alert = app.alerts["Return to your app"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Recording has started. Switch back to the app where you tapped the microphone, then stop recording on the Operator keyboard."].exists)
        capture(captureName)
        alert.buttons["OK"].tap()
        XCTAssertFalse(alert.exists)
    }

    func testReturnPromptOverSetupAndSettings() {
        let app = app(returnCheck: true)
        defer { app.terminate() }
        let connect = app.buttons["connectToOperator"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        checkReturnPrompt(app, captureName: "handoff-setup")
        connect.tap()
        XCTAssertTrue(app.textFields["Server address"].waitForExistence(timeout: 5))
        checkReturnPrompt(app, captureName: "handoff-settings")
        XCTAssertTrue(app.textFields["Server address"].exists)
    }

    func testReturnPromptOverNotesAndEditor() {
        let app = app(returnCheck: true)
        defer { app.terminate() }
        let note = app.staticTexts["Saved on this iPhone"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        checkReturnPrompt(app, captureName: "handoff-notes")
        note.tap()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5))
        checkReturnPrompt(app, captureName: "handoff-editor")
        XCTAssertTrue(app.textViews.firstMatch.exists)
    }

    func testOnboardingAndSettings() {
        let app = app()
        let connect = app.buttons["connectToOperator"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        capture("onboarding")
        connect.tap()
        XCTAssertTrue(app.textFields["Server address"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Theme"].exists)
        XCTAssertFalse(app.buttons["Custom accent"].exists)
        capture("settings")
        app.buttons["transcriptionLanguage"].tap()
        XCTAssertTrue(app.buttons["Dutch"].waitForExistence(timeout: 5))
        capture("languages")
        app.buttons["Automatic"].tap()
        app.buttons["Done"].tap()
        connect.tap()
        app.buttons["scanServerQR"].tap()
        XCTAssertTrue(app.staticTexts["Scan Operator QR code"].waitForExistence(timeout: 5))
        capture("qr-scanner")
        app.buttons["Cancel"].tap()
        app.buttons["Done"].tap()
        let code = String(repeating: "A", count: 48)
        app.open(URL(string: "operator://pair?server=http%3A%2F%2F127.0.0.1%3A12332&code=\(code)")!)
        XCTAssertTrue(app.alerts["Connect this iPhone?"].waitForExistence(timeout: 5))
        capture("pairing")
        app.alerts.buttons["Cancel"].tap()
        app.terminate()
    }

    func testDictionaryAndKeyboardSetup() {
        let app = app()
        if app.buttons["connectToOperator"].waitForExistence(timeout: 1) {
            app.buttons["connectToOperator"].tap()
        } else {
            app.buttons["Settings"].tap()
        }
        let dictionary = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Dictionary")).firstMatch
        XCTAssertTrue(dictionary.waitForExistence(timeout: 5))
        dictionary.tap()
        XCTAssertTrue(app.textFields["Add a word"].waitForExistence(timeout: 5))
        capture("dictionary")
        app.navigationBars.buttons.firstMatch.tap()
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Add the Operator keyboard"].waitForExistence(timeout: 5))
        capture("keyboard-setup")
        app.terminate()
    }

    func testRecordingActivitySnapshot() { recordingActivitySnapshot(timerOnly: false) }

    func testRecordingTimerWithoutMeterUpdates() { recordingActivitySnapshot(timerOnly: true) }

    private func recordingActivitySnapshot(timerOnly: Bool) {
        let app = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        app.launchArguments = ["-recordingActivityCheck", "-server.address", "", "-server.token", ""]
        if timerOnly { app.launchArguments.append("-recordingTimerOnly") }
        app.launch()
        defer {
            app.activate()
            if app.buttons["End recording check"].exists { app.buttons["End recording check"].tap() }
            app.terminate()
        }
        XCTAssertTrue(app.staticTexts["Recording check: recording"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.01))
            .press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8)))
        for label in ["Always Allow", "Allow"] {
            let button = board.buttons[label]
            if button.waitForExistence(timeout: 2) {
                button.tap()
                XCTAssertTrue(button.waitForNonExistence(timeout: 5))
            }
        }
        let pause = board.buttons["Pause recording"]
        guard pause.waitForExistence(timeout: 15) else { XCTFail("Live Activity did not render"); return }
        capture("live-activity-recording")
        if timerOnly {
            // Crop the clock/control only: no meter updates, no status-bar clock in the comparison.
            let first = pause.screenshot().pngRepresentation
            Thread.sleep(forTimeInterval: 2.2)
            let next = pause.screenshot().pngRepresentation
            XCTAssertNotEqual(first, next, "native timer must advance with fixed ActivityKit content")
            capture("timer-only-running")
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(board.staticTexts["islandRecordingDuration"].waitForExistence(timeout: 3))
            capture("timer-only-compact-long-duration")
            board.staticTexts["islandRecordingDuration"].press(forDuration: 1)
            XCTAssertTrue(board.buttons["Stop recording"].waitForExistence(timeout: 5))
            capture("timer-only-expanded")
            XCUIDevice.shared.press(.home)
            board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.01))
                .press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8)))
            XCTAssertTrue(pause.waitForExistence(timeout: 5))
        }
        pause.tap()
        let resume = board.buttons["Resume recording"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        capture("live-activity-paused")
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        board.buttons["Stop recording"].tap()
        XCTAssertTrue(pause.waitForNonExistence(timeout: 5))
        app.activate()
        XCTAssertTrue(app.staticTexts["Recording check: ended"].waitForExistence(timeout: 5))
    }

    func testSavedNotesAndEditor() {
        let app = app()
        let note = app.staticTexts["Saved on this iPhone"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        capture("notes")
        note.tap()
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 5))
        capture("note-editor")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Record a note"].tap()
        XCTAssertTrue(app.staticTexts["Connect to an Operator server to record a note."].waitForExistence(timeout: 5))
        capture("connect-notice")
        app.terminate()
    }

    func testDayHeaderFollowsNotes() {
        let app = app()
        let title = app.staticTexts["Notes"]
        let today = app.staticTexts["Today"]
        XCTAssertTrue(today.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(today.frame.minX, title.frame.maxX)
        capture("notes-today-header")

        let olderDate = ISO8601DateFormatter().date(from: "2026-10-01T12:00:00Z")!
        let olderTitle = olderDate.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let older = app.staticTexts[olderTitle]
        let list = app.scrollViews.firstMatch
        XCTAssertTrue(list.exists)
        for _ in 0..<14 {
            if older.exists { break }
            list.swipeUp()
        }
        XCTAssertTrue(older.exists)
        XCTAssertGreaterThan(older.frame.minX, title.frame.maxX)
        capture("notes-older-header")
        app.terminate()
    }
}
#endif
