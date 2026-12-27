import Foundation
@testable import OperatorCore

/// Records every request line; can refuse actions (as a failed `invoke("send")`).
@MainActor
final class FakeChannel: HelperChannel {
    struct Sent { var engine: HelperEngine; var command: HelperJSON }
    var sent: [Sent] = []
    var restarts: [HelperEngine] = []
    var retries: [HelperEngine] = []
    /// Actions whose send throws (the line is still recorded, as React's mock recorded the call).
    var failing: Set<String> = []

    func send(_ engine: HelperEngine, line: String) throws {
        let command = try HelperJSON.parse(line)
        sent.append(Sent(engine: engine, command: command))
        if let action = command["action"]?.string, failing.contains(action) { throw HelperChannelError("\(action) send failed") }
    }
    func restart(_ engine: HelperEngine) { restarts.append(engine) }
    func retry(_ engine: HelperEngine) throws { retries.append(engine) }

    func commands(_ action: String) -> [HelperJSON] { sent.filter { $0.command["action"]?.string == action }.map(\.command) }
    func engines(_ action: String) -> [HelperEngine] { sent.filter { $0.command["action"]?.string == action }.map(\.engine) }
}

/// A clock the test moves by hand; timers fire in order as it passes them.
@MainActor
final class ManualClock: DictationClock {
    final class Timer: DictationTimer {
        let id: Int
        var due: Date
        var action: (@MainActor () -> Void)?
        init(id: Int, due: Date, action: @escaping @MainActor () -> Void) { self.id = id; self.due = due; self.action = action }
        func cancel() { action = nil }
    }
    var now = Date(timeIntervalSince1970: 1_791_000_000)
    private var timers: [Timer] = []
    private var nextID = 0

    func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> any DictationTimer {
        nextID += 1
        let timer = Timer(id: nextID, due: now.addingTimeInterval(seconds), action: action)
        timers.append(timer)
        return timer
    }

    var pending: Int { timers.filter { $0.action != nil }.count }

    func advance(_ seconds: Double) {
        let end = now.addingTimeInterval(seconds)
        while let next = timers.filter({ $0.action != nil && $0.due <= end }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) }) {
            now = max(now, next.due)
            let action = next.action
            next.action = nil
            action?()
        }
        timers.removeAll { $0.action == nil }
        now = end
    }
}

@MainActor
final class FakeKeys: PasteKeySending {
    var pastes = 0
    var returns = 0
    var pasteFailure: String?
    func sendPaste() throws {
        pastes += 1
        if let pasteFailure { throw HelperChannelError(pasteFailure) }
    }
    func sendReturn() throws { returns += 1 }
}

@MainActor
final class FakeRuns: DictationRunSink {
    var runs: [DictationRunRecord] = []
    var evidence: [(id: String, fields: HelperJSON)] = []
    var audioSaveError: String?
    var reviewStarts: [DictationRunRecord] = []
    var interruptions: [String] = []
    var discarded: [String] = []
    func beginReview(_ record: DictationRunRecord) { reviewStarts.append(record) }
    func interruptReview(forRun id: String, reason: String) { interruptions.append(id) }
    func discardReview(forRun id: String) { discarded.append(id) }
    func recordEvidence(_ evidence: HelperJSON, forRun id: String) { self.evidence.append((id, evidence)) }
    func recordingSaveFailed(_ message: String) { audioSaveError = message }
    func save(_ run: DictationRunRecord) { runs = [run] + runs.filter { $0.id != run.id } }
    func setDelivery(_ delivery: DictationDelivery, forRun id: String) {
        if let index = runs.firstIndex(where: { $0.id == id }) { runs[index].delivery = delivery }
    }
    var observed: [(run: String, pasted: String, edited: String, app: AppRef?)] = []
    func recordObservedEdit(runId id: String, pasted: String, edited: String, app: AppRef?) async throws -> Bool {
        observed.append((id, pasted, edited, app))
        return true
    }
    var previousLanguage: String? { runs.first { $0.mode == .dictation && $0.language != "auto" }?.language }
}

@MainActor
final class FakeStatus: DictationStatusSink {
    var statuses: [DictationStatus] = []
    var activations: [DictationActivation] = []
    func publish(_ status: DictationStatus) { statuses.append(status) }
    func publish(_ activation: DictationActivation) { activations.append(activation) }
}

@MainActor
final class FakeUploader: DictationTranscriptUploading {
    var uploads: [(run: DictationRunRecord, platform: String)] = []
    func upload(_ run: DictationRunRecord, platform: String) { uploads.append((run, platform)) }
}

/// A command router whose answer the test decides (no commands are implemented yet).
@MainActor
final class FakeRouter: CommandRouter {
    var isEnabled = true
    var outcome: CommandOutcome = .dictation(note: "dictation: No command matched; handled as dictation")
    var routed: [CommandTranscript] = []
    var cancels = 0
    /// Holds the answer until `release()`.
    var gate: CheckedContinuation<Void, Never>?
    var holds = false
    func route(_ command: CommandTranscript, isCancelled: @escaping @MainActor () -> Bool) async -> CommandOutcome {
        routed.append(command)
        if holds { await withCheckedContinuation { gate = $0 } }
        return outcome
    }
    func cancel() { cancels += 1 }
    func release() { gate?.resume(); gate = nil }
}

/// The coordinator with fakes, and the helpers the React tests used (`emit`, `control`,
/// `commands`, `loaded`, `audio`, `releases`).
@MainActor
final class Harness {
    let channel = FakeChannel()
    let clock = ManualClock()
    let keys = FakeKeys()
    let runs = FakeRuns()
    let status = FakeStatus()
    let words = StaticWordSource()
    let uploader = FakeUploader()
    let router = FakeRouter()
    let coordinator: DictationCoordinator
    var replies: [String: DictationControlResult] = [:]
    private var ids = 0

    init(settings: DictationSettings = DictationSettings(), router: Bool = false, launch: Bool = true) {
        var counter = 0
        coordinator = DictationCoordinator(channel: channel, clock: clock, keys: keys, runs: runs, words: words, statusSink: status,
                                           uploader: uploader, settings: settings, makeID: { counter += 1; return "r\(counter)" })
        if router { coordinator.commandRouter = self.router }
        if launch { coordinator.launch() }
    }

    var c: DictationCoordinator { coordinator }

    func emit(_ type: String, _ fields: [String: HelperJSON] = [:], _ engine: HelperEngine = .native) {
        coordinator.handle(HelperEvent(type, engine: engine, fields))
    }
    func gesture(_ gesture: DictationGesture, requestId: String? = nil) { coordinator.gesture(gesture, requestId: requestId) }

    /// A Local API request; `stopAndWait` answers later, into `replies[id]`. As in React's tests,
    /// `paste` is false unless given.
    @discardableResult
    func control(_ action: String, id: String? = nil, paste: Bool = false) -> DictationControlResult? {
        if action == "stopAndWait" {
            let key = id ?? action
            coordinator.stopAndWait { [weak self] in self?.replies[key] = $0 }
            return replies[key]
        }
        let result = coordinator.control(DictationControlAction(rawValue: action)!, paste: paste)
        replies[id ?? action] = result
        return result
    }

    // Cohere Transcribe writes, Whisper Turbo detects the language.
    func loaded() { emit("loaded", ["model": "cohere-transcribe", "detector": .string(c.settings.languageDetector), "voiceCommands": .bool(c.settings.voiceCommands), "seconds": 3], .speech) }
    /// A finished recording: 16,000 samples kept in memory under the recording's request ID.
    func audio(_ extra: [String: HelperJSON] = [:]) {
        emit("audio", ["samples": 16000, "recorded": true, "duration": 1].merging(extra) { $1 })
    }
    func result(_ requestId: String, _ text: String, _ extra: [String: HelperJSON] = [:]) {
        emit("result", ["requestId": .string(requestId), "model": "cohere-transcribe", "text": .string(text)].merging(extra) { $1 }, .speech)
    }
    func commands(_ action: String) -> [HelperJSON] { channel.commands(action) }
    func releases() -> [String] { commands("releaseAudio").compactMap { $0["requestId"]?.string } }
    func feedback() -> [String] { commands("feedback").compactMap { $0["state"]?.string } }
    var recordID: String { commands("record").last?["requestId"]?.string ?? "" }
    var transcribeID: String { commands("transcribe").last?["requestId"]?.string ?? "" }
    func reply(_ id: String) -> Int? { replies[id]?.code }

    /// A recording with pause transcription on and the model loaded (`pauseRecording`).
    func pauseRecording() -> String {
        coordinator.settings.pauseTranscription = true
        loaded(); control("start"); emit("recording")
        return recordID
    }
    func pause(_ requestId: String, _ extra: [String: HelperJSON] = [:]) {
        emit("audioPause", ["requestId": .string(requestId), "endSeconds": 6, "cutSample": 90400].merging(extra) { $1 })
    }

    /// Lets main-actor tasks (the command router) run.
    func settle() async { for _ in 0..<20 { await Task.yield() } }
}
