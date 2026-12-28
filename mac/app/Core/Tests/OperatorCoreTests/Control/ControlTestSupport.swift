import Foundation
import Synchronization
import Testing
@testable import OperatorCore

/// A prompt that answers `answer` after `delay` (nothing when `delay` is past the timeout) and
/// records what it was asked. Never shows anything.
final class FakeApprovalPrompt: ApprovalPrompting {
    let answer: ApprovalAnswer
    let delay: Duration
    private let asked = Mutex<[ApprovalAsk]>([])
    private let cancels = Mutex(0)
    init(_ answer: ApprovalAnswer, delay: Duration = .zero) { self.answer = answer; self.delay = delay }

    func ask(_ ask: ApprovalAsk, timeout: Duration) async -> ApprovalAnswer {
        asked.withLock { $0.append(ask) }
        try? await Task.sleep(for: min(delay, timeout + .milliseconds(50)))
        return delay > timeout ? .none : answer
    }
    func cancel() { cancels.withLock { $0 += 1 } }
    var asks: [ApprovalAsk] { asked.withLock { $0 } }
    var count: Int { asked.withLock { $0.count } }
    var cancelled: Int { cancels.withLock { $0 } }
}

final class ControlCounter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

/// A gate whose prompt answers `answer` after `delay`, counting saves.
func controlGate(_ answer: ApprovalAnswer, delay: Duration = .zero) -> (OriginGate, FakeApprovalPrompt, ControlCounter) {
    let prompt = FakeApprovalPrompt(answer, delay: delay)
    let saved = ControlCounter()
    return (OriginGate(prompter: prompt, saver: { saved.increment() }), prompt, saved)
}

/// A request as a browser or script sends it to the default port.
func controlRequest(_ method: String, _ path: String, _ headers: [(String, String)] = [], body: String = "", port: UInt16 = ControlConfig.defaultPort) -> HTTPRequest {
    HTTPRequest(method: method, target: path, headers: [HTTPHeader("Host", "127.0.0.1:\(port)")] + headers.map { HTTPHeader($0.0, $0.1) }, body: Data(body.utf8))
}

func controlTemporaryDirectory(_ name: String) -> URL {
    FileManager.default.scratchDirectory.appending(path: "operator-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
}

/// The fixture folder `Tests/Fixtures/status`.
func statusFixture(_ name: String) throws -> Data {
    let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/status/\(name).json")
    return try Data(contentsOf: url)
}

extension FileManager {
    /// The folder for a check's temporary files: $TMPDIR, which `temporaryDirectory` ignores on macOS.
    /// A self-hosted CI job sets it to a folder that the job deletes (scripts/ci/prepare-runner.sh).
    var scratchDirectory: URL {
        ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? temporaryDirectory
    }
}
