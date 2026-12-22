import Foundation

private let commitA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
private let commitB = "0123456789abcdef0123456789abcdef01234567"
private let commitC = "fedcba9876543210fedcba9876543210fedcba98"

private func fail(_ message: String, file: StaticString = #filePath, line: UInt = #line) -> Never {
    fputs("FAIL \(file):\(line): \(message)\n", stderr)
    exit(1)
}

private func check(_ condition: @autoclosure () throws -> Bool, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) rethrows {
    if try !condition() {
        fail(message.isEmpty ? "assertion failed" : message, file: file, line: line)
    }
}

private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("operator-updater-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeTestBundle(
    at bundleURL: URL,
    commit: String?,
    bundleID: String? = "com.nckrtl.operator",
    shortVersion: String = "0.1.0",
    bundleVersion: String = "0.1.0"
) throws {
    let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    var plist: [String: Any] = [
        "CFBundleShortVersionString": shortVersion,
        "CFBundleVersion": bundleVersion,
    ]
    if let bundleID {
        plist["CFBundleIdentifier"] = bundleID
    }
    if let commit {
        plist[RunningBundle.commitPlistKey] = commit
    }
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: contentsURL.appendingPathComponent("Info.plist"), options: .atomic)
}

@main enum UpdateWatcherTests {
    static func main() async {
        do {
            try testValidAndInvalidCommitSHAs()
            testDisplayCommitFormatting()
            try testDevBuildWithoutOperatorCommitIsCleanNoOp()
            try testRejectsWrongOrMissingBundleIdentifierAtLaunch()
            try testDetectsCommitChangeOnDisk()
            try testRejectsSymlinkedBundleContentsAndInfoPlist()
            try await testWatcherPollsAndGuardsRestartAgainstDoubleClick()
            try await testWatcherIsNoOpWhenLaunchBundleIsNil()
            try await testWatcherResumesPollingWhenRelaunchThrows()
            try await testWatcherBlocksRestartDuringActiveDictation()
            print("UpdateWatcher tests: 10 passed")
        } catch {
            fail("unexpected error: \(error)")
        }
    }

    static func testValidAndInvalidCommitSHAs() throws {
        check(RunningBundle.isValidCommitSHA(commitA), "commitA should be valid")
        check(RunningBundle.isValidCommitSHA(commitB), "commitB should be valid")
        for bad in [
            "",
            "abc1234",
            "abc1234-dirty",
            String(repeating: "a", count: 39),
            String(repeating: "a", count: 41),
            String(repeating: "A", count: 40),
            "g" + String(repeating: "a", count: 39),
            " " + String(repeating: "a", count: 39),
            String(repeating: "a", count: 39) + "\n",
            commitA + "-dirty",
        ] {
            check(!RunningBundle.isValidCommitSHA(bad), "expected invalid commit SHA: \(bad)")
        }
    }

    static func testDisplayCommitFormatting() {
        check(RunningBundle.displayCommit(commitB) == "0123456", "full 40-char SHA should display as 7 chars")
        check(RunningBundle.displayCommit(commitB + "-dirty") == "0123456-dirty", "40-char dirty SHA should preserve -dirty")
        check(RunningBundle.displayCommit("786eca0") == "786eca0", "short dev SHA should stay intact")
        check(RunningBundle.displayCommit("786eca0-dirty") == "786eca0-dirty", "short dirty dev SHA should preserve -dirty")
        check(RunningBundle.displayCommit("unknown") == "unknown", "unknown commit should stay intact")
    }

    static func testDevBuildWithoutOperatorCommitIsCleanNoOp() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: nil)
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil)

        try writeTestBundle(at: appURL, commit: "786eca0")
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil)

        try writeTestBundle(at: appURL, commit: "786eca0-dirty")
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil)

        try writeTestBundle(at: appURL, commit: "not-a-sha")
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil)
    }

    static func testRejectsWrongOrMissingBundleIdentifierAtLaunch() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, bundleID: "com.example.other")
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil, "foreign bundle ID must be rejected at launch")

        try writeTestBundle(at: appURL, commit: commitA, bundleID: nil)
        check(RunningBundle.detectAtLaunch(bundleURL: appURL) == nil, "missing bundle ID must be rejected at launch")
    }

    static func testDetectsCommitChangeOnDisk() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")

        guard let running = RunningBundle.detectAtLaunch(bundleURL: appURL) else {
            fail("expected RunningBundle.detectAtLaunch to succeed")
        }
        check(running.runningCommit == commitA)
        check(running.runningBundleIdentifier == "com.nckrtl.operator")
        check(running.checkForUpdate() == nil)

        // Same commit returns no update.
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")
        check(running.checkForUpdate() == nil)

        // New valid commit on disk triggers update.
        try writeTestBundle(at: appURL, commit: commitB, shortVersion: "0.1.1")
        guard let update = running.checkForUpdate() else {
            fail("expected update to be detected")
        }
        check(update.newCommit == commitB)
        check(update.shortCommit == "0123456")
        check(update.newShortVersion == "0.1.1")
        check(update.helpText == "Update ready (v0.1.1 · 0123456) — Click to restart")

        // Foreign bundle identifier is ignored.
        try writeTestBundle(at: appURL, commit: commitB, bundleID: "com.example.other", shortVersion: "0.1.1")
        check(running.checkForUpdate() == nil)

        // Missing bundle identifier is ignored.
        try writeTestBundle(at: appURL, commit: commitB, bundleID: nil, shortVersion: "0.1.1")
        check(running.checkForUpdate() == nil)
    }

    static func testRejectsSymlinkedBundleContentsAndInfoPlist() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let realApp = dir.appendingPathComponent("Real.app", isDirectory: true)
        try writeTestBundle(at: realApp, commit: commitB, shortVersion: "0.2.0")

        // 1. Symlinked .app bundle must be rejected.
        let symlinkApp = dir.appendingPathComponent("Link.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realApp)
        check(RunningBundle.readBundleInfo(at: symlinkApp) == nil)
        check(RunningBundle.detectAtLaunch(bundleURL: symlinkApp) == nil)

        // 2. Symlinked Contents/ directory must be rejected.
        let symlinkContentsApp = dir.appendingPathComponent("LinkContents.app", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkContentsApp, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkContentsApp.appendingPathComponent("Contents"),
            withDestinationURL: realApp.appendingPathComponent("Contents")
        )
        check(RunningBundle.readBundleInfo(at: symlinkContentsApp) == nil)

        // 3. Symlinked Info.plist must be rejected both at launch and during update checks.
        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")
        guard let running = RunningBundle.detectAtLaunch(bundleURL: appURL) else {
            fail("expected valid RunningBundle before plist symlink swap")
        }

        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.removeItem(at: plistURL)
        try FileManager.default.createSymbolicLink(
            at: plistURL,
            withDestinationURL: realApp.appendingPathComponent("Contents/Info.plist")
        )
        check(RunningBundle.readBundleInfo(at: appURL) == nil)
        check(running.checkForUpdate() == nil)
    }

    @MainActor
    static func testWatcherPollsAndGuardsRestartAgainstDoubleClick() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")
        guard let running = RunningBundle.detectAtLaunch(bundleURL: appURL) else {
            fail("expected RunningBundle")
        }

        var relaunchedURLs: [URL] = []
        var terminatedCount = 0
        let watcher = UpdateWatcher(
            runningBundle: running,
            pollInterval: .seconds(60),
            relaunchHandler: { url, _ in relaunchedURLs.append(url) },
            terminateHandler: { terminatedCount += 1 }
        )

        check(watcher.isWatchingSupported)
        await watcher.checkNow()
        check(watcher.availableUpdate == nil)
        try check(!watcher.restart())

        try writeTestBundle(at: appURL, commit: commitB, shortVersion: "0.1.2")
        await watcher.checkNow()
        check(watcher.availableUpdate?.newCommit == commitB)

        // First restart invokes relaunch + terminate; second click is ignored.
        try check(watcher.restart())
        try check(!watcher.restart())
        check(watcher.restarting)
        check(relaunchedURLs == [running.installURL])
        check(terminatedCount == 1)
    }

    @MainActor
    static func testWatcherIsNoOpWhenLaunchBundleIsNil() async throws {
        var called = false
        let watcher = UpdateWatcher(
            runningBundle: nil,
            relaunchHandler: { _, _ in called = true },
            terminateHandler: { called = true }
        )
        check(!watcher.isWatchingSupported)
        watcher.start()
        await watcher.checkNow()
        check(watcher.availableUpdate == nil)
        try check(!watcher.restart())
        check(!called)
    }

    @MainActor
    static func testWatcherResumesPollingWhenRelaunchThrows() async throws {
        struct TransientLaunchError: Error {}
        @MainActor final class State {
            var shouldFail = true
            var terminatedCount = 0
        }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")
        guard let running = RunningBundle.detectAtLaunch(bundleURL: appURL) else {
            fail("expected RunningBundle")
        }

        let state = State()
        let watcher = UpdateWatcher(
            runningBundle: running,
            pollInterval: .milliseconds(20),
            relaunchHandler: { _, _ in
                if state.shouldFail { throw TransientLaunchError() }
            },
            terminateHandler: { state.terminatedCount += 1 }
        )
        defer { watcher.stop() }

        watcher.start()
        try writeTestBundle(at: appURL, commit: commitB, shortVersion: "0.1.2")
        for _ in 0..<50 where watcher.availableUpdate == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(watcher.availableUpdate?.newCommit == commitB)

        // Transient failure resets restarting, does not terminate, and resumes polling.
        var threwExpected = false
        do {
            _ = try watcher.restart()
        } catch is TransientLaunchError {
            threwExpected = true
        }
        check(threwExpected, "expected TransientLaunchError")
        check(!watcher.restarting)
        check(state.terminatedCount == 0)

        // Subsequent on-disk update is still detected by the resumed polling task.
        try writeTestBundle(at: appURL, commit: commitC, shortVersion: "0.1.3")
        for _ in 0..<50 where watcher.availableUpdate?.newCommit != commitC {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(watcher.availableUpdate?.newCommit == commitC)

        // Retry succeeds once transient failure clears.
        state.shouldFail = false
        try check(watcher.restart())
        check(state.terminatedCount == 1)
    }

    @MainActor
    static func testWatcherBlocksRestartDuringActiveDictation() async throws {
        @MainActor final class DictationState {
            var active = true
            var relaunchCount = 0
            var terminateCount = 0
        }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appURL = dir.appendingPathComponent("Operator.app", isDirectory: true)
        try writeTestBundle(at: appURL, commit: commitA, shortVersion: "0.1.0")
        guard let running = RunningBundle.detectAtLaunch(bundleURL: appURL) else {
            fail("expected RunningBundle")
        }

        let state = DictationState()
        let watcher = UpdateWatcher(
            runningBundle: running,
            pollInterval: .milliseconds(20),
            isRestartAllowed: { !state.active },
            relaunchHandler: { _, _ in state.relaunchCount += 1 },
            terminateHandler: { state.terminateCount += 1 }
        )
        defer { watcher.stop() }

        watcher.start()
        try writeTestBundle(at: appURL, commit: commitB, shortVersion: "0.1.2")
        for _ in 0..<50 where watcher.availableUpdate == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(watcher.availableUpdate?.newCommit == commitB)
        check(!watcher.canRestartNow)

        // Active recording/dictation blocks restart cleanly without terminating or stopping polling.
        try check(!watcher.restart())
        check(!watcher.restarting)
        check(state.relaunchCount == 0)
        check(state.terminateCount == 0)

        // Polling keeps running while deferred: a newer commit on disk is still picked up.
        try writeTestBundle(at: appURL, commit: commitC, shortVersion: "0.1.3")
        for _ in 0..<50 where watcher.availableUpdate?.newCommit != commitC {
            try await Task.sleep(for: .milliseconds(10))
        }
        check(watcher.availableUpdate?.newCommit == commitC)

        // Once dictation finishes and Operator returns to idle, restart proceeds.
        state.active = false
        check(watcher.canRestartNow)
        try check(watcher.restart())
        check(watcher.restarting)
        check(state.relaunchCount == 1)
        check(state.terminateCount == 1)
    }
}
