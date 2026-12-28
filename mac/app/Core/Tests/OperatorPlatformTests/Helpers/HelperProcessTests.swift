import Darwin
import Foundation
import OperatorCore
import Testing
@testable import OperatorPlatform

/// Collects values from helper threads for the test to wait on.
final class Collected<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []
    func add(_ value: Value) { lock.lock(); items.append(value); lock.unlock() }
    var all: [Value] { lock.lock(); defer { lock.unlock() }; return items }

    /// Waits until `predicate` holds for the collected values (5 s at most).
    func wait(timeout: Double = 5, _ predicate: ([Value]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(all) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate(all)
    }
}

/// Spawning tests run one at a time: a child spawned by one test while another holds a fresh
/// pipe end would make the other's pipe checks depend on timing.
@Suite(.serialized) struct HelperPlatformTests {}

func temporaryFolder(_ name: String) throws -> URL {
    let url = FileManager.default.scratchDirectory.appendingPathComponent("operator-\(name)-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

extension HelperPlatformTests {
@Suite("Helper process")
struct HelperProcessTests {
    @Test func linesStderrFd3AndExplicitEnvironment() async throws {
        setenv("OPERATOR_PARENT_ONLY", "1", 1)
        let audio = try HelperProcess.pipe()
        // A descriptor without close-on-exec must not reach the child.
        // (Far above the descriptors the shell opens for itself.)
        let null = open("/dev/null", O_RDONLY)
        let leak = fcntl(null, F_DUPFD, 200)
        close(null)
        defer { close(leak) }
        let script = """
        if [ -e /dev/fd/\(leak) ]; then echo '{"type":"leaked"}'; fi
        read request
        echo "{\\"type\\":\\"echo\\",\\"request\\":$request,\\"home\\":\\"$OPERATOR_TEST\\",\\"parent\\":\\"${OPERATOR_PARENT_ONLY:-none}\\"}"
        echo "a diagnostic line that is quite long $(printf '%0800d' 0)" >&2
        printf 'abc' >&3
        exit 7
        """
        let lines = Collected<String>(), errors = Collected<String>(), exits = Collected<Int32>()
        let process = try HelperProcess(.init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                              environment: ["OPERATOR_TEST": "scratch"], fd3: audio.write),
                                        onLine: { lines.add($0) }, onErrorLine: { errors.add($0) }, onExit: { exits.add($0) })
        close(audio.write)
        try process.write(line: #"{"action":"ping"}"#)
        #expect(await exits.wait { !$0.isEmpty })
        let event = try HelperEvent(line: try #require(lines.all.first), engine: .native)
        #expect(event.type == "echo")
        #expect(event["request"]?["action"]?.string == "ping")
        #expect(event["home"]?.string == "scratch")
        #expect(event["parent"]?.string == "none")
        #expect(!lines.all.contains { $0.contains("leaked") })
        #expect(errors.all.count == 1 && errors.all[0].count == HelperProcess.stderrLineLimit)
        #expect(AudioRelay.readExactly(audio.read, 3) == Array("abc".utf8))
        close(audio.read)
        let status = exits.all[0]
        #expect((status >> 8) & 0xff == 7)
        #expect(!process.isRunning)
        #expect(throws: (any Error).self) { try process.write(line: "{}") }
    }

    @Test func terminateIsQuiet() async throws {
        let exits = Collected<Int32>()
        let process = try HelperProcess(.init(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], environment: [:]),
                                        onLine: { _ in }, onErrorLine: { _ in }, onExit: { exits.add($0) })
        #expect(process.isRunning)
        process.terminate()
        #expect(!process.isRunning)
        try await Task.sleep(for: .milliseconds(100))
        #expect(exits.all.isEmpty)
        #expect(kill(process.pid, 0) == -1)
    }

    @Test func aMissingExecutableFailsToStart() {
        #expect(throws: (any Error).self) {
            try HelperProcess(.init(executable: URL(fileURLWithPath: "/nonexistent/operator-native"), arguments: [], environment: [:]),
                              onLine: { _ in }, onErrorLine: { _ in }, onExit: { _ in })
        }
    }
}
}

extension HelperPlatformTests {
@Suite("Audio relay")
struct AudioRelayTests {
    @Test func copiesWholeFramesToTheCurrentSpeechWorker() async throws {
        let native = try HelperProcess.pipe(), speech = try HelperProcess.pipe()
        let relay = AudioRelay()
        relay.attachSpeechWorker(speech.write)
        relay.relay(from: native.read)
        let first = AudioRelay.frame(id: "r1", offset: 0, samples: [1, -2, 300])
        let second = AudioRelay.frame(id: "r1", offset: 3, samples: Array(repeating: 7, count: 8000))
        // Written in pieces: the relay still forwards whole frames.
        let bytes = first + second
        #expect(HelperProcess.writeAll(native.write, Array(bytes[0..<5])))
        #expect(HelperProcess.writeAll(native.write, Array(bytes[5...])))
        #expect(AudioRelay.readExactly(speech.read, bytes.count) == bytes)
        close(native.write)
        close(speech.read)
    }

    @Test func aFrameThatIsTooLargeStopsTheRelay() async throws {
        let native = try HelperProcess.pipe(), speech = try HelperProcess.pipe()
        let relay = AudioRelay()
        relay.attachSpeechWorker(speech.write)
        let errors = Collected<String>()
        relay.relay(from: native.read) { errors.add($0) }
        var bad: [UInt8] = [1, 1, UInt8(ascii: "r"), 0, 0, 0, 0]
        withUnsafeBytes(of: UInt32(AudioRelay.maxFrameSamples + 1).littleEndian) { bad += $0 }
        #expect(HelperProcess.writeAll(native.write, bad))
        #expect(await errors.wait { $0.first?.contains("Bad audio frame") == true })
        close(native.write)
        relay.attachSpeechWorker(nil)
        // Nothing reached the speech worker: its pipe ends empty.
        #expect(AudioRelay.readExactly(speech.read, 1) == nil)
        close(speech.read)
    }

    @Test func aClosedSpeechWorkerIsDroppedAndAudioWaitsForTheNextOne() async throws {
        let native = try HelperProcess.pipe(), gone = try HelperProcess.pipe()
        let relay = AudioRelay()
        relay.attachSpeechWorker(gone.write)
        close(gone.read)
        relay.relay(from: native.read)
        #expect(HelperProcess.writeAll(native.write, AudioRelay.frame(id: "r", offset: 0, samples: [1])))
        let deadline = Date().addingTimeInterval(5)
        while relay.hasSpeechWorker && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!relay.hasSpeechWorker)
        let next = try HelperProcess.pipe()
        relay.attachSpeechWorker(next.write)
        let frame = AudioRelay.frame(id: "r", offset: 1, samples: [2])
        #expect(HelperProcess.writeAll(native.write, frame))
        #expect(AudioRelay.readExactly(next.read, frame.count) == frame)
        close(native.write); close(next.read)
    }
}
}

extension HelperPlatformTests {
@Suite("Helper log")
struct HelperLogTests {
    @Test func timestampsAreUTC() {
        #expect(HelperLog.timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00.000Z")
        #expect(HelperLog.timestamp(Date(timeIntervalSince1970: 1_791_138_735.250)) == "2026-10-04T18:32:15.250Z")
        #expect(HelperLog.timestamp(Date(timeIntervalSince1970: 951_782_400)) == "2000-02-29T00:00:00.000Z")
    }

    @Test func appendsAndRotates() throws {
        let folder = try temporaryFolder("helper-log")
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = HelperLog(directory: folder)
        log.append("speech", "first")
        log.append("native", "second")
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2 && text.contains(" speech: first") && text.contains(" native: second"))
        try Data(repeating: UInt8(ascii: "x"), count: Int(HelperLog.limit) + 1).write(to: log.url)
        log.append("speech", "after")
        #expect(try String(contentsOf: log.url, encoding: .utf8).hasSuffix(" speech: after\n"))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("helpers.log.1").path))
    }
}
}

extension HelperPlatformTests {
@Suite("Bounded helper shutdown")
struct HelperShutdownTests {
    @Test func aFullStdinCannotBlockTheCaller() throws {
        let process = try HelperProcess(.init(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], environment: [:]),
            onLine: { _ in }, onErrorLine: { _ in }, onExit: { _ in })
        defer { process.terminate() }
        let start = ProcessInfo.processInfo.systemUptime
        #expect(throws: (any Error).self) { try process.write(line: String(repeating: "x", count: 262_144)) }
        #expect(ProcessInfo.processInfo.systemUptime - start < 0.8)
    }

    @Test func stoppedHelperIsKilledWithinTheDeadline() throws {
        let process = try HelperProcess(.init(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], environment: [:]),
            onLine: { _ in }, onErrorLine: { _ in }, onExit: { _ in })
        kill(process.pid, SIGSTOP)
        let start = ProcessInfo.processInfo.systemUptime
        process.stop()
        #expect(ProcessInfo.processInfo.systemUptime - start < 0.8)
        #expect(!process.isRunning)
        #expect(kill(process.pid, 0) == -1)
    }

    @Test func descendantHoldingStdoutDoesNotDelayReaping() async throws {
        let lines = Collected<String>()
        let process = try HelperProcess(.init(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 30 & echo $!; wait"], environment: [:]),
            onLine: { lines.add($0) }, onErrorLine: { _ in }, onExit: { _ in })
        #expect(await lines.wait { !$0.isEmpty })
        let child = try #require(lines.all.first.flatMap(Int32.init))
        defer { kill(child, SIGKILL); process.terminate() }
        process.terminate()
        #expect(!process.isRunning)
        #expect(kill(process.pid, 0) == -1)
    }

    @Test func fullAudioPipeDoesNotBlockShutdown() async throws {
        let native = try HelperProcess.pipe(), speech = try HelperProcess.pipe()
        let relay = AudioRelay()
        relay.attachSpeechWorker(speech.write)
        relay.relay(from: native.read)
        let writer = Task.detached {
            HelperProcess.writeAll(native.write, AudioRelay.frame(id: "r", offset: 0, samples: Array(repeating: 1, count: 262_144)))
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = ProcessInfo.processInfo.systemUptime
        relay.stop()
        #expect(ProcessInfo.processInfo.systemUptime - start < 0.3)
        #expect(await writer.value)
        close(native.write); close(speech.read)
    }
}
}

extension FileManager {
    /// The folder for a check's temporary files: $TMPDIR, which `temporaryDirectory` ignores on macOS.
    /// A self-hosted CI job sets it to a folder that the job deletes (scripts/ci/prepare-runner.sh).
    var scratchDirectory: URL {
        ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? temporaryDirectory
    }
}
