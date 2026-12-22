import XCTest
import UIKit

/// Drives the system's real Live Activity views through a scripted envelope (simulator only), for
/// the video check in scripts/test-island-waveform-vm.sh. It prints the uptime of every phase and
/// the frames of the views it measures; the script records the screen and correlates the frames.
///
/// Settings come from the runner's environment (xcodebuild passes TEST_RUNNER_<name> as <name>):
/// ENVELOPE_MODE (Script, Constant, Stale), ENVELOPE_INTERVAL (seconds between snapshots; 0 keeps the production policy),
/// ENVELOPE_PHASES (for example "compact:60,lock:150,expanded:30").
@MainActor
final class RecordingEnvelopeTests: XCTestCase {
    #if targetEnvironment(simulator)
    func testEnvelopeScriptSurfaces() {
        let environment = ProcessInfo.processInfo.environment
        let mode = environment["ENVELOPE_MODE"] ?? "Script"
        let phases = (environment["ENVELOPE_PHASES"] ?? "compact:15,lock:15,expanded:10")
            .split(separator: ",").compactMap { item -> (String, Double)? in
                let parts = item.split(separator: ":")
                guard parts.count == 2, let seconds = Double(parts[1]) else { return nil }
                return (String(parts[0]), seconds)
            }
        let app = XCUIApplication(bundleIdentifier: ProductIdentity.appBundleID)
        app.launchArguments = ["-recordingActivityCheck", "-recordingEnvelope\(mode)",
                               "-server.address", "", "-server.token", ""]
        if let interval = environment["ENVELOPE_INTERVAL"] { app.launchArguments += ["-recordingLive.interval", interval] }
        // Extra app arguments, space-separated, for example "-liveActivity.rate 2".
        if let extra = environment["ENVELOPE_ARGS"], !extra.isEmpty {
            app.launchArguments += extra.split(separator: " ").map(String.init)
        }
        if environment["ENVELOPE_SECOND_ACTIVITY"] == "1" { app.launchArguments.append("-recordingCheckSecondActivity") }
        app.launch()
        defer {
            app.activate()
            if app.buttons["End recording check"].exists { app.buttons["End recording check"].tap() }
        }
        XCTAssertTrue(app.staticTexts["Recording check: recording"].waitForExistence(timeout: 20))
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        openCoverSheet(board)
        for label in ["Always Allow", "Allow"] {
            let button = board.buttons[label]
            if button.waitForExistence(timeout: 2) { button.tap(); _ = button.waitForNonExistence(timeout: 5) }
        }
        let pause = board.buttons["Pause recording"]
        guard pause.waitForExistence(timeout: 15) else { XCTFail(board.debugDescription); return }
        let stop = board.buttons["Stop recording"]
        mark("frame lock pause \(pause.frame) stop \(stop.frame)")
        XCUIDevice.shared.press(.home)
        let duration = board.staticTexts["islandRecordingDuration"]
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        mark("frame compact duration \(duration.frame)")
        capture("setup-compact")

        for (name, seconds) in phases {
            switch name {
            case "compact":
                XCUIDevice.shared.press(.home)
            case "lock":
                XCUIDevice.shared.press(.home)
                openCoverSheet(board)
                // A fresh simulator asks again on the lock screen; answer so the activity shows.
                for label in ["Always Allow", "Allow"] where board.buttons[label].waitForExistence(timeout: 1) {
                    board.buttons[label].tap()
                }
                XCTAssertTrue(pause.waitForExistence(timeout: 5))
                mark("frame lock pause \(pause.frame) stop \(stop.frame)")
            case "expanded":
                XCUIDevice.shared.press(.home)
                XCTAssertTrue(duration.waitForExistence(timeout: 5))
                duration.press(forDuration: 1)
                XCTAssertTrue(stop.waitForExistence(timeout: 5))
                mark("frame expanded pause \(pause.frame) stop \(stop.frame)")
            default:
                XCTFail("unknown phase \(name)")
            }
            mark("phase \(name) start")
            capture("\(name)-start")
            let end = Date().addingTimeInterval(seconds)
            // Keep the expanded view open; check every few seconds that it still is.
            while Date() < end {
                Thread.sleep(forTimeInterval: min(5, max(0, end.timeIntervalSinceNow)))
                if name == "expanded", !stop.exists {
                    mark("expanded collapsed; expanding again")
                    duration.press(forDuration: 1)
                }
            }
            capture("\(name)-end")
            mark("phase \(name) end")
        }

        // Cancel from the lock screen (DeviceKeyboardTests covers it only after a relaunch,
        // whose second activity the iOS 27 simulator does not always draw).
        if environment["ENVELOPE_CANCEL"] == "1" {
            XCUIDevice.shared.press(.home)
            openCoverSheet(board)
            let cancel = board.buttons["Cancel recording"]
            XCTAssertTrue(cancel.waitForExistence(timeout: 5))
            mark("control cancel tap")
            cancel.tap()
            XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "lock-screen Cancel did not end the activity")
            app.activate()
            XCTAssertTrue(app.staticTexts["Recording check: ended"].waitForExistence(timeout: 5))
            mark("control cancelled")
            return
        }
        // Controls from the expanded island, then Stop. A tap can collapse the island; the
        // Stop button only exists while it is expanded, so expand again when it is gone.
        guard environment["ENVELOPE_CONTROLS"] == "1" else { return }
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(duration.waitForExistence(timeout: 5))
        func expand() {
            if !stop.exists { duration.press(forDuration: 1); _ = stop.waitForExistence(timeout: 5) }
        }
        expand()
        XCTAssertTrue(pause.waitForExistence(timeout: 5))
        mark("control pause tap")
        pause.tap()
        let resume = board.buttons["Resume recording"]
        if !resume.waitForExistence(timeout: 3) { expand() }
        XCTAssertTrue(resume.waitForExistence(timeout: 5), "expanded island did not show Resume")
        capture("expanded-paused")
        mark("control resume tap")
        resume.tap()
        if !pause.waitForExistence(timeout: 3) { expand() }
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "expanded island did not show Pause after Resume")
        Thread.sleep(forTimeInterval: 3)
        expand()
        capture("expanded-resumed")
        mark("control stop tap")
        stop.tap()
        app.activate()
        XCTAssertTrue(app.staticTexts["Recording check: ended"].waitForExistence(timeout: 5))
        mark("control ended")
    }

    private func openCoverSheet(_ board: XCUIApplication) {
        board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.01))
            .press(forDuration: 0.1, thenDragTo: board.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8)))
    }

    private func mark(_ text: String) {
        print("ENVELOPE-MARK \(ProcessInfo.processInfo.systemUptime) \(text)")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    #endif
}
