import Darwin
import Foundation
import OperatorCore
import Testing
@testable import OperatorPlatform

/// A Resources folder with shell scripts in place of operator-native and operator-stt.
private func fakeResources() throws -> URL {
    let folder = try temporaryFolder("helpers").appendingPathComponent("Resources")
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("speech"), withIntermediateDirectories: true)
    // operator-native: echoes each request; `frame` writes one audio frame (1 sample, 7) to fd 3.
    let native = #"""
    #!/bin/sh
    echo '{"type":"online"}'
    while read -r line; do
      case "$line" in
        *'"frame"'*) printf '\001\001r\000\000\000\000\001\000\000\000\007\000' >&3 ;;
        *'"crash"'*) exit 3 ;;
      esac
      printf '{"type":"got","request":%s}\n' "$line"
    done
    """#
    // operator-stt: says where its resources are; `readAudio` reads one 13-byte frame from fd 3.
    let speech = #"""
    #!/bin/sh
    echo "{\"type\":\"online\",\"resources\":\"$OPERATOR_SPEECH_RESOURCES\",\"models\":\"$OPERATOR_MODEL_BASE_URL\",\"data\":\"$1\"}"
    echo "speech worker started" >&2
    while read -r line; do
      case "$line" in
        *'"readAudio"'*) hex=$(head -c 13 <&3 | od -An -tx1 | tr -d ' \n'); echo "{\"type\":\"audio\",\"hex\":\"$hex\"}" ;;
        *'"crash"'*) exit 3 ;;
        *) printf '{"type":"got","request":%s}\n' "$line" ;;
      esac
    done
    """#
    for (name, text) in [("operator-native", native), ("operator-stt", speech)] {
        let bundle = name == "operator-native" ? "OperatorNative" : "OperatorSTT"
        let url = folder.deletingLastPathComponent().appendingPathComponent("Helpers/\(bundle).app/Contents/MacOS/\(name)")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
    return folder
}

/// Collects a supervisor's events on the main actor.
@MainActor
final class EventLog {
    var events: [HelperEvent] = []
    private var task: Task<Void, Never>?
    init(_ stream: AsyncStream<HelperEvent>) {
        task = Task { @MainActor [weak self] in
            for await event in stream { self?.events.append(event) }
        }
    }
    func wait(timeout: Double = 5, _ predicate: ([HelperEvent]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(events) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate(events)
    }
    func count(_ type: String, _ engine: HelperEngine) -> Int { events.filter { $0.type == type && $0.engine == engine }.count }
}

extension HelperPlatformTests {
@MainActor
@Suite("Helper supervisor")
struct HelperSupervisorTests {
    func supervisor(backoff: [Double] = [0.05, 0.05, 0.05]) throws -> (HelperSupervisor, EventLog, URL) {
        let resources = try fakeResources()
        var configuration = HelperConfiguration(resources: resources, dataFolder: resources.appendingPathComponent("data"),
                                                modelBaseURL: "http://127.0.0.1:9", environment: ["OPERATOR_SPEECH_RESOURCES": "inherited"])
        configuration.backoff = backoff
        let supervisor = HelperSupervisor(configuration: configuration)
        return (supervisor, EventLog(supervisor.events), resources)
    }

    @Test func startsOnTheFirstRequestWithTheSpeechEnvironment() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { $0.contains { $0.type == "got" && $0.engine == .speech } })
        let online = try #require(log.events.first { $0.type == "online" && $0.engine == .speech })
        #expect(online["resources"]?.string == resources.appendingPathComponent("speech").path)
        #expect(online["models"]?.string == "http://127.0.0.1:9")
        #expect(online["data"]?.string == resources.appendingPathComponent("data").path)
        // stderr goes to helpers.log and out as a log event.
        #expect(await log.wait { $0.contains { $0.type == "log" && $0.message == "speech worker started" } })
        let helpersLog = try String(contentsOf: resources.appendingPathComponent("data/helpers.log"), encoding: .utf8)
        #expect(helpersLog.contains(" speech: speech worker started"))
        #expect(supervisor.isRunning(.speech))
        #expect(!supervisor.isRunning(.native))
    }

    /// Opt-in integration check against the delivery bundle, using the production resolver and launcher.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OPERATOR_TEST_STT_APP"] != nil))
    func packagedSpeechWorker() async throws {
        let app = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["OPERATOR_TEST_STT_APP"]))
        let data = try temporaryFolder("packaged-stt")
        let configuration = HelperConfiguration(resources: app.appendingPathComponent("Contents/Resources"),
            dataFolder: data, modelBaseURL: "http://127.0.0.1:9",
            environment: ["HOME": data.path, "CFFIXED_USER_HOME": data.path, "HF_ENDPOINT": "http://127.0.0.1:9"])
        let supervisor = HelperSupervisor(configuration: configuration)
        let log = EventLog(supervisor.events)
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: data) }
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { _ in log.count("online", .speech) == 2 })
        #expect(!supervisor.isRunning(.native))
        let pid = try #require(supervisor.pid(.speech))
        let ps = Process(), output = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", String(pid), "-o", "pid=,comm=,args="]
        ps.standardOutput = output
        try ps.run()
        let evidence = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        #expect(ps.terminationStatus == 0)
        #expect(evidence.contains(configuration.speechExecutable.path))
        let name = Process(), nameOutput = Pipe()
        name.executableURL = URL(fileURLWithPath: "/bin/ps")
        name.arguments = ["-p", String(pid), "-o", "ucomm="]
        name.standardOutput = nameOutput
        try name.run()
        let processName = String(decoding: nameOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        name.waitUntilExit()
        #expect(processName == "operator-stt")
        print("Packaged speech worker: \(evidence.trimmingCharacters(in: .whitespacesAndNewlines)); ucomm=\(processName)")
        try supervisor.send(.speech, line: #"{"action":"transcribe","model":"whisper-turbo","requestId":"no-model","path":"/no-recording.wav"}"#)
        #expect(await log.wait { $0.contains { $0.type == "error" && $0.requestId == "no-model" &&
            $0.message == "Load the selected model before transcribing." } })
        try supervisor.send(.speech, line: #"{"action":"unload"}"#)
        #expect(await log.wait { _ in log.count("unloaded", .speech) == 1 })
        await supervisor.shutdownGracefully()
        #expect(kill(pid, 0) == -1)
    }

    @Test func shutdownStopsBothStalledHelpersAndNeverRestartsThem() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        try supervisor.send(.native, line: #"{"action":"ping"}"#)
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { _ in log.count("got", .native) > 0 && log.count("got", .speech) > 0 })
        let pids = try HelperEngine.allCases.map { try #require(supervisor.pid($0)) }
        pids.forEach { kill($0, SIGSTOP) }
        let start = ProcessInfo.processInfo.systemUptime
        await supervisor.shutdownGracefully()
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)
        #expect(pids.allSatisfy { kill($0, 0) == -1 })
        #expect(throws: (any Error).self) { try supervisor.send(.native, line: "{}") }
        #expect(throws: (any Error).self) { try supervisor.retry(.speech) }
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.count("restarted", .native) == 0 && log.count("restarted", .speech) == 0)
    }

    @Test func theFastPathWritesToARunningNativeHelperFromAnyThread() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        // Not running yet: the fast path leaves the record to the coordinator.
        #expect(!supervisor.writeToRunningNative(line: #"{"action":"record","requestId":"early"}"#))
        try supervisor.send(.native, line: #"{"action":"ping"}"#)
        let wrote = await Task.detached { supervisor.writeToRunningNative(line: #"{"action":"record","requestId":"hotkey-1"}"#) }.value
        #expect(wrote)
        #expect(await log.wait { $0.contains { $0.type == "got" && $0["request"]?["requestId"]?.string == "hotkey-1" } })
        supervisor.restart(.native)
        #expect(!supervisor.writeToRunningNative(line: #"{"action":"ping"}"#))
    }

    @Test func audioFramesTravelFromNativeToSpeechThroughFd3() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        try supervisor.send(.native, line: #"{"action":"ping"}"#)
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        // A speech worker that starts while operator-native runs asks it to replay its audio.
        #expect(await log.wait { $0.contains { $0.type == "got" && $0.engine == .native && $0["request"]?["action"]?.string == "replayAudio" } })
        try supervisor.send(.native, line: #"{"action":"frame"}"#)
        try supervisor.send(.speech, line: #"{"action":"readAudio"}"#)
        #expect(await log.wait { $0.contains { $0.type == "audio" } })
        #expect(log.events.first { $0.type == "audio" }?["hex"]?.string == "01017200000000010000000700")
    }

    @Test func restartsAfterUnexpectedStopsThenGivesUpUntilRetry() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        for round in 1...3 {
            try supervisor.send(.speech, line: #"{"action":"crash"}"#)
            #expect(await log.wait { _ in log.count("restarted", .speech) == round })
            #expect(log.events.last { $0.type == "exited" }?.restarting == true)
        }
        try supervisor.send(.speech, line: #"{"action":"crash"}"#)
        #expect(await log.wait { $0.contains { $0.type == "workerFailed" } })
        #expect(log.events.last { $0.type == "exited" }?.restarting == false)
        #expect(log.events.last { $0.type == "workerFailed" }?.message == "The speech engine stopped 4 times within a minute. Click Retry to start it again.")
        #expect(throws: (any Error).self) { try supervisor.send(.speech, line: #"{"action":"ping"}"#) }
        try supervisor.retry(.speech)
        #expect(await log.wait { _ in log.count("restarted", .speech) == 4 })
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { $0.contains { $0.type == "got" && $0.engine == .speech } })
        let helpersLog = try String(contentsOf: resources.appendingPathComponent("data/helpers.log"), encoding: .utf8)
        #expect(helpersLog.contains("speech: stopped unexpectedly; restarting") && helpersLog.contains("speech: stopped unexpectedly; gave up"))
    }

    @Test func aDeliberateRestartIsQuietAndTheNextRequestStartsAgain() async throws {
        let (supervisor, log, resources) = try supervisor()
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { $0.contains { $0.type == "got" } })
        let first = try #require(supervisor.pid(.speech))
        supervisor.restart(.speech)
        #expect(!supervisor.isRunning(.speech))
        try await Task.sleep(for: .milliseconds(150))
        #expect(log.count("exited", .speech) == 0)
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { _ in log.count("got", .speech) == 2 })
        #expect(supervisor.pid(.speech) != first)
    }

    @Test func aRequestDuringTheBackoffStartsTheHelperAtOnce() async throws {
        let (supervisor, log, resources) = try supervisor(backoff: [2, 2, 2])
        defer { supervisor.shutdown(); try? FileManager.default.removeItem(at: resources.deletingLastPathComponent()) }
        try supervisor.send(.speech, line: #"{"action":"crash"}"#)
        #expect(await log.wait { $0.contains { $0.type == "exited" } })
        try supervisor.send(.speech, line: #"{"action":"ping"}"#)
        #expect(await log.wait { $0.contains { $0.type == "got" } })
    }
}
}
