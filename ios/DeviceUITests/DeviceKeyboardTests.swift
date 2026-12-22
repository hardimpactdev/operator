import XCTest
import UIKit

/// The Operator keyboard in real apps on a real phone (only with the phone owner's OK: it takes over the phone for
/// a minute). Never type into the owner's own content: only empty or test fields (a Notes test typed
/// into a real shopping list once). Finds the keyboard by its accessibility marker ("operatorKeyboard"), switches to it with
/// the globe if needed, types by tapping like a finger (positions from KeyboardLayout), reads the
/// field back, and keeps screenshots. Run: ios/scripts/test-keyboard-on-phone.sh
@MainActor
final class DeviceKeyboardTests: XCTestCase {
    func testLockScreenWaveformMoves() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-recordingActivityCheck"]
        product.launch()
        defer {
            product.activate()
            if product.buttons["End recording check"].exists { product.buttons["End recording check"].tap() }
        }
        XCTAssertTrue(product.staticTexts["Recording check: recording"].waitForExistence(timeout: 5))
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
            .press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        #if targetEnvironment(simulator)
        allowLiveActivities(on: board)
        #endif
        let pause = board.buttons["Pause recording"]
        guard pause.waitForExistence(timeout: 15) else { XCTFail(board.debugDescription); return }
        let stop = board.buttons["Stop recording"]
        // Crop only the bars, excluding the timer and buttons. Count bright pixels;
        // changing their height must change the area even without SwiftUI animation.
        let region = CGRect(x: pause.frame.maxX + 8, y: pause.frame.minY,
                            width: stop.frame.minX - pause.frame.maxX - 16, height: pause.frame.height)
        XCTAssertGreaterThan(region.width, 20)
        var areas: [Int] = []
        for i in 0..<16 {
            let screenshot = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "waveform-motion-\(i)"
            attachment.lifetime = .keepAlways
            add(attachment)
            if let area = brightArea(screenshot.image, in: region) { areas.append(area) }
            Thread.sleep(forTimeInterval: 0.07)
        }
        let measurement = XCTAttachment(string: "Bright pixel areas: \(areas)")
        measurement.name = "waveform-motion-measurement"
        measurement.lifetime = .keepAlways
        add(measurement)
        XCTAssertEqual(areas.count, 16)
        XCTAssertGreaterThan((areas.max() ?? 0) - (areas.min() ?? 0), 30,
                             "Lock-screen waveform is static: bright pixel areas \(areas)")
        // Five bars in the Operator mark's proportions show the newest 500 ms: each meter
        // snapshot (one or two per second) changes them, with a 100 ms height animation, not a
        // one-second blend. Four distinct areas in sixteen screenshots is one per snapshot.
        XCTAssertGreaterThanOrEqual(Set(areas).count, 4,
                                    "Waveform must change with each meter snapshot: \(areas)")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(board.staticTexts["islandRecordingDuration"].waitForExistence(timeout: 3), board.debugDescription)
        Thread.sleep(forTimeInterval: 0.8)
        #if targetEnvironment(simulator)
        // The physical island's remote accessibility element reports an infinite
        // frame. Check its presence there and retain the screenshot for layout QA.
        XCTAssertLessThan(board.staticTexts["islandRecordingDuration"].frame.maxY, 100)
        #endif
        shot("recording-island-compact")
    }

    private func brightArea(_ image: UIImage, in region: CGRect) -> Int? {
        guard let full = image.cgImage else { return nil }
        let scale = CGFloat(full.width) / image.size.width
        let pixels = CGRect(x: region.minX * scale, y: region.minY * scale,
                            width: region.width * scale, height: region.height * scale).integral
        guard let crop = full.cropping(to: pixels) else { return nil }
        var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        guard let context = CGContext(data: &bytes, width: crop.width, height: crop.height,
                                      bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return stride(from: 0, to: bytes.count, by: 4).filter {
            bytes[$0] > 180 && bytes[$0 + 1] > 180 && bytes[$0 + 2] > 180
        }.count
    }

    /// Exercises the real WidgetKit view with a synthetic activity, never the microphone or notes.
    func testLockScreenRecordingControls() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-recordingActivityCheck", "-server.address", "", "-server.token", ""]
        product.launch()
        defer {
            product.activate()
            if product.buttons["End recording check"].exists { product.buttons["End recording check"].tap() }
        }
        XCTAssertTrue(product.staticTexts["Recording check: recording"].waitForExistence(timeout: 5))
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        let top = board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
        top.press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        #if targetEnvironment(simulator)
        allowLiveActivities(on: board)
        #endif
        let pause = board.buttons["Pause recording"]
        XCTAssertTrue(pause.waitForExistence(timeout: 15), board.debugDescription)
        XCTAssertTrue(board.buttons["Cancel recording"].exists)
        XCTAssertTrue(board.buttons["Stop recording"].exists)
        XCTAssertFalse(board.staticTexts["Operator · Recording"].exists)
        XCTAssertFalse(board.staticTexts["Operator · Paused"].exists)
        shot("lock-screen-recording")
        Thread.sleep(forTimeInterval: 0.25)
        shot("lock-screen-recording-motion")
        pause.tap()
        let resume = board.buttons["Resume recording"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        shot("lock-screen-paused")
        resume.tap()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        board.buttons["Stop recording"].tap()
        XCTAssertTrue(pause.waitForNonExistence(timeout: 5))
        product.activate()
        XCTAssertTrue(product.staticTexts["Recording check: ended"].waitForExistence(timeout: 5))
        product.terminate()
        product.launch()
        XCTAssertTrue(product.staticTexts["Recording check: recording"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        top.press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
        #if targetEnvironment(simulator)
        allowLiveActivities(on: board)
        #endif
        let cancel = board.buttons["Cancel recording"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 15))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        product.activate()
        XCTAssertTrue(product.staticTexts["Recording check: ended"].waitForExistence(timeout: 5))
    }

    #if targetEnvironment(simulator)
    func testServerAddressHasQRScanner() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", "", "-server.platform", ""]
        product.launch()
        product.buttons["connectToOperator"].tap()
        let field = product.textFields["Server address"]
        let scan = product.buttons["scanServerQR"]
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(scan.frame.midX, field.frame.midX)
        XCTAssertEqual(scan.frame.height, 44, accuracy: 0.5)
        shot("server-address-qr")
        scan.tap()
        XCTAssertTrue(product.navigationBars["Scan QR code"].waitForExistence(timeout: 5))
        XCTAssertTrue(product.staticTexts["Scan Operator QR code"].waitForExistence(timeout: 5))
        product.buttons["Cancel"].tap()
        XCTAssertTrue(scan.waitForExistence(timeout: 5))
    }

    func testPairingLinkAsksBeforeConnecting() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", "", "-server.platform", ""]
        product.launch()
        let code = String(repeating: "A", count: 48)
        product.open(URL(string: "operator://pair?server=http%3A%2F%2F127.0.0.1%3A12332&code=\(code)")!)
        let confirmation = product.alerts["Connect this iPhone?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts.containing(NSPredicate(format: "label CONTAINS '127.0.0.1:12332'")).firstMatch.exists)
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(product.buttons["connectToOperator"].waitForExistence(timeout: 3))
        shot("qr-pairing-confirmation")
    }

    func testServerSetupWithoutToken() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", "", "-server.platform", ""]
        product.launch()
        let connect = product.buttons["connectToOperator"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(product.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] 'missing token'")).firstMatch.exists)
        XCTAssertFalse(product.buttons["Record a note"].exists)
        XCTAssertEqual(connect.label, "Connect")
        XCTAssertFalse(product.staticTexts["Operator"].exists)
        connect.tap()
        XCTAssertTrue(product.staticTexts["Settings"].waitForExistence(timeout: 3))
        XCTAssertTrue(product.textFields["Server address"].waitForExistence(timeout: 3))
        XCTAssertTrue(product.buttons["Sign in"].exists)
        XCTAssertFalse(product.buttons["Sign in"].isEnabled)
        let stream = product.switches["Stream text"]
        XCTAssertTrue(stream.exists)
        let wasOn = stream.value as? String == "1"
        stream.tap()
        XCTAssertEqual(product.buttons["Longer pause"].exists, !wasOn)
        stream.tap()
        XCTAssertEqual(product.buttons["Longer pause"].exists, wasOn)
        shot("settings-overview")
        product.buttons["Done"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 3))
    }
    func testServerActionsRequireConfirmation() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "127.0.0.1:1", "-server.platform", "http://127.0.0.1:1", "-server.token", "test-only"]
        product.launch()
        openSettings(product)
        product.buttons["Test connection"].tap()
        let result = product.alerts["Connection failed"]
        XCTAssertTrue(result.waitForExistence(timeout: 5))
        result.buttons["OK"].tap()
        XCTAssertFalse(product.alerts.firstMatch.exists)
        product.buttons["Sign out"].tap()
        let signOut = product.alerts["Sign out of this server?"]
        XCTAssertTrue(signOut.waitForExistence(timeout: 3))
        signOut.buttons["Cancel"].tap()
        XCTAssertTrue(product.staticTexts["Signed in"].exists)
        product.buttons["Remove server"].tap()
        let remove = product.alerts["Remove this server?"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        remove.buttons["Cancel"].tap()
        XCTAssertTrue(product.staticTexts["Signed in"].exists)
        XCTAssertEqual(product.textFields["Server address"].value as? String, "http://127.0.0.1:1")
    }

    // scripts/test-note-setup.sh supplies a disposable local note on the simulator.
    func testScrollingOverNoteRows() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", ""]
        product.launch()
        XCTAssertTrue(product.staticTexts["Other note 0"].waitForExistence(timeout: 5))
        let bottom = product.staticTexts["Other note 29"]
        for _ in 0..<4 {
            if bottom.exists && bottom.isHittable { break }
            product.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                .press(forDuration: 0.05, thenDragTo: product.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25)))
        }
        XCTAssertTrue(bottom.waitForExistence(timeout: 3))
        XCTAssertTrue(bottom.isHittable)
        XCTAssertFalse(product.buttons["Delete"].exists)
    }

    func testSwipeDeleteOnlyAppearsWhenRevealed() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", ""]
        product.launch()
        let note = product.staticTexts["Saved on this iPhone"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertFalse(product.buttons["Delete"].exists)
        XCUIDevice.shared.press(.home)
        product.activate()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertFalse(product.buttons["Delete"].exists)
        shot("notes-closed-after-switch")
        note.swipeLeft()
        XCTAssertTrue(product.buttons["Delete"].waitForExistence(timeout: 3))
        shot("notes-delete-revealed")
        product.buttons["Delete"].tap()
        XCTAssertTrue(note.waitForNonExistence(timeout: 5))
    }

    func testSavedNotesWithoutServer() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", ""]
        product.launch()
        XCTAssertTrue(product.staticTexts["Saved on this iPhone"].waitForExistence(timeout: 5))
        XCTAssertFalse(product.buttons["connectToOperator"].exists)
        product.buttons["Record a note"].tap()
        XCTAssertTrue(product.staticTexts["Connect to an Operator server to record a note."].waitForExistence(timeout: 3))
        XCTAssertTrue(product.buttons["Connect"].exists)
        XCTAssertFalse(product.buttons["Stop dictation"].exists)
        product.buttons["Dismiss notice"].tap()
        product.buttons["Record a note"].tap()
        XCTAssertTrue(product.staticTexts["Connect to an Operator server to record a note."].waitForExistence(timeout: 3))
        product.buttons["Connect"].tap()
        XCTAssertTrue(product.textFields["Server address"].waitForExistence(timeout: 3))
    }

    func testNoteEditorUsesKeyboardControls() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "", "-server.token", ""]
        product.launch()
        let note = product.staticTexts["Saved on this iPhone"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        let editor = product.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        XCTAssertFalse(product.buttons["Record a note"].exists)
        editor.tap()
        XCTAssertFalse(product.buttons["Record a note"].exists)
        shot("note-editor-keyboard")
        editor.typeText(" edited")
        product.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(product.staticTexts["Saved on this iPhone edited"].waitForExistence(timeout: 3))
        XCTAssertTrue(product.buttons["Record a note"].exists)
        product.staticTexts["Saved on this iPhone edited"].tap()
        editor.tap()
        editor.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7))
        product.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(note.waitForExistence(timeout: 3))
    }

    func testConnectionFailureUsesBottomNotice() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-server.address", "127.0.0.1:1", "-server.token", "test-only"]
        product.launch()
        XCTAssertTrue(product.staticTexts["Saved on this iPhone"].waitForExistence(timeout: 5))
        let message = product.staticTexts["Couldn’t connect to your server. Your notes are saved on this iPhone."]
        XCTAssertTrue(message.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(message.frame.minY, product.frame.height / 2)
        XCTAssertFalse(product.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Cannot reach'")).firstMatch.exists)
        product.buttons["Dismiss notice"].tap()
        XCTAssertTrue(product.staticTexts["Saved on this iPhone"].exists)
    }
    #endif

    #if !targetEnvironment(simulator)
    /// Only uses Operator's disposable setup field. Does not record or edit notes or change permissions.
    func testKeyboardSetupOnPhone() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launch()
        openSettings(product)
        let field = product.textFields["keyboardSetupTest"]
        for _ in 0..<4 where !field.isHittable { product.swipeUp() }
        XCTAssertTrue(field.isHittable)
        field.tap()
        guard operatorKeyboard(product) != nil else { return }
        XCTAssertTrue(product.staticTexts["Confirmed when the Operator keyboard opened"].waitForExistence(timeout: 5))
        XCTAssertTrue(product.staticTexts["Confirmed by the Operator keyboard"].waitForExistence(timeout: 5))
        shot("keyboard-setup-confirmed")
        product.buttons["Done"].tap()
    }
    #endif

    private func openSettings(_ product: XCUIApplication) {
        if product.buttons["connectToOperator"].waitForExistence(timeout: 1) {
            product.buttons["connectToOperator"].tap()
        } else {
            product.buttons["Settings"].tap()
        }
    }

    /// Settings saves the transcription language across launches and can return to detection.
    func testTranscriptionLanguagePersists() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launch()
        openSettings(product)
        let language = product.buttons["transcriptionLanguage"]
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        language.tap()
        XCTAssertTrue(product.buttons["Automatic"].exists)
        XCTAssertFalse(product.buttons["Russian"].exists, "only Cohere's supported languages")
        shot("transcription-languages")
        product.buttons["Dutch"].tap()
        product.buttons["Done"].tap()
        product.terminate()
        product.launch()
        openSettings(product)
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        XCTAssertTrue(language.label.contains("Dutch") || (language.value as? String) == "Dutch")
        shot("transcription-language-saved")
        language.tap()
        product.buttons["Automatic"].tap()
        product.buttons["Done"].tap()
        product.terminate()
        product.launch()
        openSettings(product)
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        XCTAssertTrue(language.label.contains("Automatic") || (language.value as? String) == "Automatic")
        product.buttons["Done"].tap()
    }

    /// Also runs on the simulator: exercise the app side of the keyboard's notifications.
    /// Search must retain its text field through recording, pause and cancellation.
    func testSearchSurvivesVoiceNotifications() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launch()
        product.buttons["Search"].tap()
        let field = product.textFields["Search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(product.buttons["Record a note"].exists, "search uses the keyboard's microphone")
        field.typeText("voice")
        func signal(_ name: String) {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                CFNotificationName(rawValue: (ProductIdentity.signalPrefix + name) as CFString), nil, nil, true)
        }
        signal("start")
        XCTAssertTrue(product.staticTexts["Recording for the keyboard"].waitForExistence(timeout: 5))
        XCTAssertTrue(field.exists, "starting voice must keep the search field mounted")
        XCTAssertFalse(product.buttons["Record a note"].exists)
        field.typeText("x")
        XCTAssertEqual(field.value as? String, "voicex", "the field must retain focus and its query")
        XCTAssertFalse(product.staticTexts["Swipe back to your app. Operator has no way to open it."].exists)
        signal("pause")
        signal("resume")
        signal("cancel")
        XCTAssertTrue(product.staticTexts["Keyboard session on"].waitForExistence(timeout: 5))
        XCTAssertTrue(field.exists)
        XCTAssertEqual(field.value as? String, "voicex")
        product.buttons["End"].tap()
        product.buttons["Cancel search"].tap()
        XCTAssertTrue(product.buttons["Record a note"].waitForExistence(timeout: 3), "dictate returns after closing search")
    }

    /// Real extension, in Operator's search: first session, then a warm session, including
    /// pause/resume and cancel. Uses disposable search and a canceled recording; never edits a saved note.
    func testSearchKeyboardVoiceKeepsFieldAndKeyboard() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launch()
        product.buttons["Search"].tap()
        let field = product.textFields["Search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(product.buttons["Record a note"].exists)
        field.tap()
        guard operatorKeyboard(product) != nil else { return }
        func key(_ id: String, recording: Bool) -> XCUICoordinate {
            let frame = product.otherElements["operatorKeyboard"].frame
            let spec = KeyboardLayout.bottomRow(width: frame.width, y: 0, row: 0, recording: recording).first { $0.id == id }!
            return product.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                dx: frame.minX + spec.frame.midX,
                dy: frame.maxY - KeyboardMetrics.bottom - KeyboardMetrics.keyHeight + spec.frame.midY))
        }
        for cycle in 0..<2 {
            let mic = key("return", recording: false)
            let start = mic.withOffset(CGVector(dx: 0, dy: -16))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 36)))
            XCTAssertTrue(product.staticTexts["Recording for the keyboard"].waitForExistence(timeout: 5))
            XCTAssertTrue(field.exists)
            XCTAssertFalse(product.buttons["Record a note"].exists)
            XCTAssertTrue(product.otherElements["operatorKeyboard"].waitForExistence(timeout: 3))
            shot("search-voice-\(cycle)")
            key("bar-pause", recording: true).tap()
            let resume = product.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Resume,'")).firstMatch
            XCTAssertTrue(resume.waitForExistence(timeout: 3))
            key("bar-pause", recording: true).tap()
            key("bar-cancel", recording: true).tap()
            XCTAssertTrue(product.staticTexts["Keyboard session on"].waitForExistence(timeout: 3))
            XCTAssertTrue(field.exists)
            XCTAssertTrue(product.otherElements["operatorKeyboard"].exists)
        }
        product.buttons["End"].tap()
        shot("search-voice-finished")
        product.buttons["Cancel search"].tap()
        XCTAssertTrue(product.buttons["Record a note"].waitForExistence(timeout: 3))
        // Inspect the same shared waveform in the app's glass recording control.
        // Cancel this temporary recording so it leaves no note behind.
        product.buttons["Record a note"].tap()
        XCTAssertTrue(product.buttons["Cancel"].waitForExistence(timeout: 3))
        shot("note-waveform")
        product.buttons["Cancel"].tap()
        XCTAssertTrue(product.buttons["Record a note"].waitForExistence(timeout: 3))
    }

    #if targetEnvironment(simulator)
    private func allowLiveActivities(on board: XCUIApplication) {
        for label in ["Always Allow", "Allow"] {
            let button = board.buttons[label]
            if button.waitForExistence(timeout: 2) {
                button.tap()
                XCTAssertTrue(button.waitForNonExistence(timeout: 5))
            }
        }
    }
    #endif

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The Operator keyboard's frame; switches keyboards with the globe until Operator shows.
    private func operatorKeyboard(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) -> CGRect? {
        for _ in 0..<5 {
            let marker = app.otherElements["operatorKeyboard"]
            if marker.waitForExistence(timeout: 2) { return marker.frame }
            let globe = app.buttons["Next keyboard"]
            if globe.exists { globe.tap() } else { break }
        }
        XCTFail("the Operator keyboard did not show", file: file, line: line)
        return nil
    }

    private func type(_ text: String, on frame: CGRect, in app: XCUIApplication, compact: Bool) {
        let keys = KeyboardLayout.keys(width: frame.width, numbers: false)
        let keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
        for character in text.lowercased() {
            let id = character == " " ? "space" : ["r0-\(character)", "r1-\(character)", "r2-\(character)"].first { id in keys.contains { $0.id == id } }
            guard let id, let key = keys.first(where: { $0.id == id }) else { continue }
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.minX + key.frame.midX, dy: frame.minY + keysTop + key.frame.midY)).tap()
        }
    }

    func testSafariAddressBarIsCompactAndTypes() {
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.launch()
        let address = safari.textFields.firstMatch
        if !address.waitForExistence(timeout: 5) { safari.buttons["TabBarItemTitle"].firstMatch.tap() }
        address.tap()
        guard let frame = operatorKeyboard(safari) else { return }
        shot("safari-address")
        XCTAssertEqual(frame.height, KeyboardMetrics.compactHeight, accuracy: 1, "no suggestions in the address bar: compact")
        type("operator", on: frame, in: safari, compact: true)
        let value = (safari.textFields.firstMatch.value as? String) ?? ""
        XCTAssertTrue(value.lowercased().contains("operator"), "typed: \(value)")
        shot("safari-typed")
    }

    /// Between apps with the keyboard up (WhatsApp → Safari lost the top room):
    /// the Operator field, then Safari's address bar, then back; and the keyboard hidden and shown.
    func testAppSwitchesAndToggling() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-keyboardCheck"]
        product.launch()
        let field = product.textFields["Type here"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        guard operatorKeyboard(product) != nil else { return }
        sleep(1)
        shot("switch-0-operator")
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.activate()
        let address = safari.textFields.firstMatch
        if !address.waitForExistence(timeout: 5) { safari.buttons["TabBarItemTitle"].firstMatch.tap() }
        address.tap()
        guard operatorKeyboard(safari) != nil else { return }
        sleep(1)
        shot("switch-1-safari")
        product.activate()
        if !product.otherElements["operatorKeyboard"].waitForExistence(timeout: 2) { product.textFields.firstMatch.tap() }
        guard operatorKeyboard(product) != nil else { return }
        sleep(1)
        shot("switch-2-operator-again")
        // Hide and show: return ends the field (the keyboard goes), then the field again.
        let frame = product.otherElements["operatorKeyboard"].frame
        let ret = KeyboardLayout.keys(width: frame.width, numbers: false).first { $0.id == "return" }!.frame
        let keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
        product.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.minX + ret.midX, dy: frame.minY + keysTop + ret.midY)).tap()
        sleep(2)
        if product.otherElements["operatorKeyboard"].exists { product.swipeDown() ; sleep(1) }  // return kept the field: scroll it away
        product.textFields.firstMatch.tap()
        guard operatorKeyboard(product) != nil else { return }
        sleep(1)
        shot("switch-3-toggled")
        // Safari again, then back with the globe (Apple's keyboard in between).
        safari.activate()
        if !safari.otherElements["operatorKeyboard"].waitForExistence(timeout: 2) { safari.textFields.firstMatch.tap() }
        guard operatorKeyboard(safari) != nil else { return }
        sleep(1)
        shot("switch-4-safari-again")
    }

    /// End to end: every way the keyboard appears, a screenshot each; ios/
    /// design/tools/spacing.mjs then measures 17 pt above and below the handle in all of them.
    /// Only test fields: Operator's -keyboardCheck field and search, Safari's address bar, Spotlight.
    func testEndToEndSpacing() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        var n = 0
        func step(_ name: String, _ app: XCUIApplication) {
            sleep(1)  // the keyboard finishes appearing (a marker can exist while it still slides in)
            guard operatorKeyboard(app) != nil else { return }
            sleep(1)
            n += 1
            shot(String(format: "e2e-%02d-%@", n, name))
        }
        func field() -> XCUIElement { product.textFields.firstMatch }
        func hideAndShow() {
            product.buttons["hideKeyboard"].tap()
            sleep(1)
            field().tap()
        }
        func safariAddress() {
            let address = safari.textFields.firstMatch
            if !address.waitForExistence(timeout: 3) { safari.buttons["TabBarItemTitle"].firstMatch.tap() }
            address.tap()
        }
        func globeAway() {
            product.buttons["Next keyboard"].firstMatch.tap()
            sleep(1)
        }

        product.launchArguments = ["-keyboardCheck"]
        product.launch()
        XCTAssertTrue(field().waitForExistence(timeout: 5))
        field().tap()
        if product.otherElements["operatorKeyboard"].waitForExistence(timeout: 3), product.buttons["handle"].exists,
           product.otherElements["operatorKeyboard"].frame.height < 200 { product.buttons["handle"].tap() }  // start full
        step("operator-fresh", product)
        hideAndShow(); step("operator-hidden-shown", product)
        hideAndShow(); step("operator-hidden-shown-2", product)
        product.buttons["Next keyboard"].firstMatch.tap(); sleep(1)
        step("operator-globe-back", product)
        product.buttons["handle"].tap(); sleep(1)
        step("operator-minimal", product)
        hideAndShow(); step("operator-minimal-hidden-shown", product)
        product.buttons["Next keyboard"].firstMatch.tap(); sleep(1)
        step("operator-minimal-globe-back", product)
        product.buttons["handle"].tap(); sleep(1)
        step("operator-full-again", product)

        safari.activate(); safariAddress()
        step("safari", safari)
        if safari.buttons["Cancel"].exists { safari.buttons["Cancel"].tap(); sleep(1); safariAddress(); step("safari-hidden-shown", safari) }
        safari.buttons["Next keyboard"].firstMatch.tap(); sleep(1)
        step("safari-globe-back", safari)

        product.activate()
        if !product.otherElements["operatorKeyboard"].waitForExistence(timeout: 2) { field().tap() }
        step("operator-after-safari", product)
        XCUIDevice.shared.press(.home); sleep(1)
        product.activate()
        if !product.otherElements["operatorKeyboard"].waitForExistence(timeout: 2) { field().tap() }
        step("operator-from-home", product)
        safari.activate()
        if !safari.otherElements["operatorKeyboard"].waitForExistence(timeout: 2) { safariAddress() }
        step("safari-again", safari)
        let search = product.searchFields.firstMatch
        product.activate()
        if search.waitForExistence(timeout: 3) { search.tap(); step("operator-search", product) }
        // Other apps' search fields (focus only, nothing typed): WhatsApp and Bear (wrong there).
        for (id, name) in [("net.whatsapp.WhatsApp", "whatsapp"), ("net.shinyfrog.bear-iOS", "bear")] {
            let app = XCUIApplication(bundleIdentifier: id)
            app.activate()
            sleep(2)
            let field = app.searchFields.firstMatch
            guard field.waitForExistence(timeout: 4) else { continue }
            field.tap(); step(name, app)
            app.activate(); XCUIDevice.shared.press(.home); sleep(1); app.activate()
            if !app.otherElements["operatorKeyboard"].waitForExistence(timeout: 2), field.exists { field.tap() }
            step("\(name)-from-home", app)
            product.activate(); sleep(1); app.activate()
            if !app.otherElements["operatorKeyboard"].waitForExistence(timeout: 2), field.exists { field.tap() }
            step("\(name)-from-operator", app)
        }
    }

    /// WhatsApp and Bear (the guess fails there): their search fields (focus only,
    /// nothing typed), after the globe key, from the home screen; screenshots and the keyboard's probe.
    func testProbeWhatsAppAndBear() {
        var n = 0
        for (id, name) in [("net.whatsapp.WhatsApp", "whatsapp"), ("net.shinyfrog.bear-iOS", "bear")] {
            let app = XCUIApplication(bundleIdentifier: id)
            func step(_ label: String) {
                sleep(1)
                guard operatorKeyboard(app) != nil else { return }
                sleep(1)
                n += 1
                shot(String(format: "probe-%02d-%@-%@", n, name, label))
            }
            app.activate()
            sleep(2)
            let field = app.searchFields.firstMatch
            guard field.waitForExistence(timeout: 4) else { continue }
            field.tap(); step("first")
            app.buttons["Next keyboard"].firstMatch.tap(); sleep(1); step("globe-back")
            XCUIDevice.shared.press(.home); sleep(1); app.activate()
            if !app.otherElements["operatorKeyboard"].waitForExistence(timeout: 2), field.exists { field.tap() }
            step("from-home")
            if app.buttons["Cancel"].firstMatch.exists { app.buttons["Cancel"].firstMatch.tap(); sleep(1); field.tap(); step("hidden-shown") }
        }
    }

    func testOperatorSearchFieldSpacing() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launch()
        let search = product.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        guard let frame = operatorKeyboard(product) else { return }
        shot("operator-search")
        type("hoi", on: frame, in: product, compact: false)
        let value = (product.searchFields.firstMatch.value as? String) ?? ""
        XCTAssertTrue(value.lowercased().contains("hoi"), "typed: \(value)")
        shot("operator-search-typed")
    }

    /// A normal text field (the Operator app's -keyboardCheck field: never the maintainer's own data): the
    /// suggestion bar with starters, typing, and a tap in a gap.
    func testNormalFieldTypingAndGaps() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-keyboardCheck"]
        product.launch()
        let field = product.textFields["Type here"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        guard let frame = operatorKeyboard(product) else { return }
        XCTAssertEqual(frame.height, KeyboardMetrics.height, accuracy: 1, "a normal field has the suggestion bar")
        shot("normal-empty")
        type("goe", on: frame, in: product, compact: false)
        shot("normal-suggestions")
        let keys = KeyboardLayout.keys(width: frame.width, numbers: false)
        let keysTop = frame.height - KeyboardMetrics.bottom - KeyboardLayout.height
        let g = keys.first { $0.id == "r1-g" }!.frame, h = keys.first { $0.id == "r1-h" }!.frame
        product.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: frame.minX + (g.maxX + h.minX) / 2 + 1, dy: frame.minY + keysTop + g.midY)).tap()
        // Looked up again: the "Type here" placeholder goes once there is text.
        let value = (product.textFields.firstMatch.value as? String) ?? ""
        XCTAssertTrue(value.lowercased().hasSuffix("goeh"), "typed: \(value)")
    }

    /// The maintainer's recurring case: after switching from Apple's keyboard with the globe,
    /// iOS draws its sheet about 17 pt higher than our keyboard (fresh taps are right). Screenshots
    /// of a fresh tap and of the same field after Apple's keyboard and back, to measure the sheet
    /// edge in both (column x = 25 pt: fresh 612.5, keys 663). Changing our height after appearing
    /// does not re-fit the sheet (1 pt did nothing; 20 pt closed the keyboard).
    func testGlobeSwitchSpacing() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-keyboardCheck"]
        product.launch()
        let field = product.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        guard operatorKeyboard(product) != nil else { return }
        shot("globe-0-fresh")
        // To another keyboard (Apple's) and back to Operator.
        product.buttons["Next keyboard"].tap()
        sleep(1)
        shot("globe-1-other")
        XCTAssertNotNil(operatorKeyboard(product))
        sleep(1)
        shot("globe-2-back")
    }

    /// The handle switches to minimal mode while the keyboard is visible: the keyboard must stay open
    /// (a large height change once made iOS close it) and get the minimal height; and back.
    func testHandleSwitchesModesOnThePhone() {
        let product = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        product.launchArguments = ["-keyboardCheck"]
        product.launch()
        let field = product.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        guard operatorKeyboard(product) != nil else { return }
        let handle = product.buttons["handle"]
        XCTAssertTrue(handle.waitForExistence(timeout: 3), "the handle is reachable")
        handle.tap()
        sleep(1)
        guard let minimal = operatorKeyboard(product) else { return }
        shot("mode-minimal")
        XCTAssertEqual(minimal.height, KeyboardMetrics.minimalHeight, accuracy: 1, "minimal height, keyboard still open")
        product.buttons["handle"].tap()
        sleep(1)
        guard let full = operatorKeyboard(product) else { return }
        shot("mode-full")
        XCTAssertEqual(full.height, KeyboardMetrics.height, accuracy: 1, "back to full")
    }

    /// Spotlight and Safari opened fresh (the room above the handle differed
    /// between them, 16.5 pt in Spotlight and T3, none in Safari). Screenshots to measure the sheet
    /// edge against the handle; the keyboard log has the settled heights.
    func testSpotlightAndSafariFresh() {
        // Spotlight: a screenshot of whatever shows (its keyboard is not reachable for the test's
        // globe switching), measured by hand.
        XCUIDevice.shared.press(.home)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.swipeDown()
        sleep(2)
        shot("fresh-spotlight")
        XCUIDevice.shared.press(.home)
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        safari.terminate()
        safari.launch()
        let address = safari.textFields.firstMatch
        if address.waitForExistence(timeout: 5) { address.tap() }
        if operatorKeyboard(safari) != nil {
            sleep(1)
            shot("fresh-safari")
        }
    }
}
