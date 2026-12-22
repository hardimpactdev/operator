import XCTest

/// The notes record button shows the note as recording at the tap, before the microphone and the
/// server are ready (2026-11-11). The server address points at a closed loopback port, so nothing
/// answers; the recording must start anyway. Grant the microphone before the run
/// (`xcrun simctl privacy <udid> grant microphone com.nckrtl.operator.ios`).
#if targetEnvironment(simulator)
final class NoteRecordStartTests: XCTestCase {
    func testNoteRecordsAtTapWithoutServer() {
        let app = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        app.launchArguments = ["-server.address", "http://127.0.0.1:9", "-server.token", "test", "-server.platform", ""]
        app.launch()
        defer { app.terminate() }
        let record = app.buttons["Record a note"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        for round in 1...3 {
            record.tap()
            // XCUITest's own query takes a few hundred ms; the note must be there on the first look.
            XCTAssertTrue(app.staticTexts["Listening…"].waitForExistence(timeout: 1), "round \(round): no recording note")
            XCTAssertTrue(app.buttons["Stop"].exists, "round \(round): no stop control")
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = "recording-\(round)"
            attachment.lifetime = .keepAlways
            add(attachment)
            sleep(1)
            app.buttons["Stop"].tap()
            XCTAssertTrue(record.waitForExistence(timeout: 15), "round \(round): record button did not come back")
            sleep(1)
        }
    }
}
#endif
