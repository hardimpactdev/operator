import Darwin
import Foundation
import MLX

struct WorkerError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Newline-delimited JSON on the original stdout. Everything else that writes to fd 1 (MLX,
/// system libraries) lands on stderr.
final class ProtocolOutput {
    private let handle: FileHandle
    /// The cleanup model downloads on its own thread; one line at a time.
    private let lock = NSLock()

    init() {
        let fd = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    func emit(_ type: String, _ fields: [String: Any] = [:]) {
        var object = fields
        object["type"] = type
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: could not encode \(type)\n".utf8))
            return
        }
        lock.lock()
        // Never throws: once Operator is gone the pipe is closed, and FileHandle.write(_:) would abort.
        try? handle.write(contentsOf: data + Data("\n".utf8))
        lock.unlock()
    }
}

/// The executable's own folder: `mlx.metallib` must sit next to it (MLX looks there first).
func executableDirectory() -> URL {
    var size = UInt32(PATH_MAX)
    var buffer = [CChar](repeating: 0, count: Int(size))
    while _NSGetExecutablePath(&buffer, &size) != 0 {
        buffer = [CChar](repeating: 0, count: Int(size))
    }
    let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
}

/// The request loop: one request at a time (actions and events as the former Python worker's
/// runner.py had them, plus `runtime: "swift"`).
final class Worker {
    static let modelKey = "whisper-turbo"
    /// MLX keeps freed buffers for reuse up to this size; the cache is emptied after every
    /// request anyway.
    static let cacheLimit = 1 << 30

    let out = ProtocolOutput()
    let data: URL
    private var selected: String?
    private var transcriber: Transcriber?
    private var commandEncoder: AudioEncoder?
    private let speechResidency = SpeechResidency()
    private var languageDetector = LanguageDetection.none
    private var voiceCommands = true
    /// Cohere Transcribe, the app's speech model (both products since 2026-10-03). Whisper Turbo
    /// loads beside it for Auto-detect or voice-command matching.
    static let cohereKey = SpeechRouting.cohere
    private var cohere: (any CohereSpeech)?
    /// The engine `load` asked for (Settings, or OPERATOR_COHERE_BACKEND), and why MLX runs instead when it does.
    private var cohereBackend = CohereBackend.requested(nil)
    private var cohereLoaded: (asked: CohereBackend, fallback: String?)?
    private let speechPresence = SpeechPresence()
    /// Each dictation's route (its language), decided once, and the detections of dictations not
    /// yet routed (work queue only, the last 8 each), and the request being handled's route.
    private var routes: [(id: String, route: SpeechRoute)] = []
    private var tries: [(id: String, attempts: [DetectAttempt])] = []
    private var activeRoute: SpeechRoute?
    /// The stop's Whisper detection on the whole recording: its sample count and encoder output,
    /// which Whisper's transcription reuses for its first window.
    private var detectedWindow: (count: Int, features: MLXArray)?
    /// Recordings to detect the language of while they grow: request ID → samples at the last
    /// check, the speech the last detection heard, and whether one is queued or running (watch
    /// queue only).
    private let watchQueue = DispatchQueue(label: "operator-stt.watch")
    private var watched: [String: (count: Int, tried: Double?, busy: Bool, triedAt: Int?)] = [:]
    /// Live transcription with Cohere Transcribe (Text/SentenceWindow.swift): the open window and
    /// the committed sentences of the dictation being recorded.
    private let window: SentenceWindow = {
        let window = SentenceWindow()
        // `OPERATOR_WINDOW_ROLL=<s>` (measurements only): when a long window starts again.
        if let seconds = ProcessInfo.processInfo.environment["OPERATOR_WINDOW_ROLL"].flatMap(Double.init) {
            window.rollAfter = Int(seconds * Double(SentenceWindow.rate))
        }
        // `OPERATOR_LOCATE_END=off` (measurements only): no sentence ends looked for in the audio.
        window.locate = ProcessInfo.processInfo.environment["OPERATOR_LOCATE_END"] != "off"
        window.overlap = ProcessInfo.processInfo.environment["OPERATOR_WINDOW_OVERLAP"] == "1"
        // `OPERATOR_PAUSE_CUT=1` (measurements only): a Silero pause without a known sentence end is a full cut again.
        window.pauseCuts = ProcessInfo.processInfo.environment["OPERATOR_PAUSE_CUT"] == "1"
        return window
    }()
    /// The dictation's edits (Text/EditMap.swift), when the cleanup model answers with edits.
    private var dictationEdits = DictationEdits()
    private var edits: (id: String, map: EditMapping)? { dictationEdits.current }

    /// The request's dictation's edits. A tail pass (`runningTail`) never starts or replaces them.
    private func editMapping(_ request: [String: Any]) -> EditMapping {
        dictationEdits.mapping(for: request["requestId"] as? String ?? "", disposable: runningTail) {
            let vocabulary = try? textResources().0
            return EditMapping(isCommon: { word in
                vocabulary.map { $0.isCommonWord(word, language: "en") || $0.isCommonWord(word, language: "nl") } ?? false
            }, isVeryCommon: { word in
                vocabulary.map { $0.isVeryCommonWord(word, language: "en") || $0.isVeryCommonWord(word, language: "nl") } ?? false
            })
        }
    }

    /// `OPERATOR_LIVE_WINDOW=off` (measurements only): Cohere's pause parts as before 2026-10-02,
    /// cut at sentence gaps too.
    static let liveWindow = ProcessInfo.processInfo.environment["OPERATOR_LIVE_WINDOW"] != "off"
    /// `OPERATOR_CONTEXT_SENTENCES=<n>` (measurements only): the cleanup model reads only the last n
    /// cleaned sentences as context, not all since the last hard cut (CleanupPrompt keeps 60 words).
    static let contextSentences = ProcessInfo.processInfo.environment["OPERATOR_CONTEXT_SENTENCES"].flatMap(Int.init) ?? Int.max
    /// Dictations whose `transcribe` (the stop) has been read: their pending refreshes are skipped
    /// and a running one commits nothing more (the reader thread writes, the work queue reads).
    private let stopLock = NSLock()
    private var stopped: [String] = []
    /// When each stop's line arrived (uptime ns): the stop log shows how long it waited for work
    /// already running, such as a self pass's server call.
    private var stopReceived: [String: UInt64] = [:]
    /// When the work queue last did real work (uptime), and how long idle makes a recording start
    /// warm the models first (`OPERATOR_WARM_AFTER=<s>` or `off` for measurements). The maintainer's first
    /// dictation after a long break was slower (0.48 s against 0.16 s warm, Cohere, M4 Max).
    private var lastWork = ProcessInfo.processInfo.systemUptime
    static let warmAfter: TimeInterval? = {
        let value = ProcessInfo.processInfo.environment["OPERATOR_WARM_AFTER"]
        return value == "off" ? nil : value.flatMap(Double.init) ?? 120
    }()
    private func stopArrived(_ id: String) -> Bool { stopLock.lock(); defer { stopLock.unlock() }; return stopped.contains(id) }
    /// Passes the worker runs itself (Text/SentenceWindow.swift, `SelfPass`): the dictation whose
    /// window is open (its last sentence hint's request, where its newest pass ended, the last
    /// check, whether a self pass is queued or running), and how many work items are queued or
    /// running. A self pass starts only when that is 0, so it never delays a request (selfLock).
    private let selfLock = NSLock()
    private var selfState: (id: String, request: [String: Any], end: Int, checked: Int, running: Bool, prepared: Bool)?
    private var pendingWork = 0
    static let selfPassSpeech: Double? = {
        let value = ProcessInfo.processInfo.environment["OPERATOR_SELF_PASS"]
        return value == "off" ? nil : value.flatMap(Double.init) ?? SelfPass.standardSpeech
    }()

    /// Tail preparation (Text/SentenceWindow.swift, `TailPrep`). The app sends each dictation's stop
    /// request without its audio when the recording starts, and again when it changes
    /// (`prepareTail`): a tail pass is that request with a cut. `tailRunning`: the dictation whose
    /// tail pass is queued or running, and whether the speaker went on since (`resumed`). A tail
    /// pass is not pending work, so it never postpones a self pass, and it ends when pending work,
    /// the stop or new speech arrives (selfLock). `tailWatch` (watch queue): each recording's frame
    /// levels and the frame count at its last tail pass.
    private var tailRequests = TailRequests()
    private var tailRunning: (id: String, resumed: Bool)?
    private var tailWatch: [String: (levels: [Double], prepared: Int)] = [:]
    /// Counts cleanup model loads and unloads: a cleanup result belongs to the model that made it.
    private var cleanerGeneration = 0
    /// Work queue: a tail pass's request is being handled. It builds nothing that outlives it: no
    /// edit mapping, no cleanup failure.
    private var runningTail = false

    private func workWaiting() -> Bool { selfLock.lock(); defer { selfLock.unlock() }; return pendingWork > 0 }

    /// Whether the running tail pass must end: the stop, other work or new speech arrived.
    private func tailEnded(_ id: String) -> Bool {
        if stopArrived(id) { return true }
        selfLock.lock(); defer { selfLock.unlock() }
        return pendingWork > 0 || tailRunning?.resumed == true
    }

    /// Work queue: whether the tail pass scheduled with `token` may still start. Not after a
    /// cancel (`discardPauses`), the stop, or a newer request for the dictation.
    private func tailValid(_ id: String, token: Int) -> Bool {
        selfLock.lock(); defer { selfLock.unlock() }
        return tailRequests.valid(id, token: token)
    }

    /// Watch queue: has the recording been silent long enough after new speech? Then run a tail
    /// pass on the work queue, when nothing else waits or runs there.
    private func considerTailPrep(_ id: String, _ count: Int) {
        guard TailPrep.enabled else { return }
        selfLock.lock()
        let stored = tailRequests.request(id)
        let running = tailRunning
        let busy = running != nil || pendingWork > 0
        selfLock.unlock()
        guard let stored, !stopArrived(id) else { tailWatch[id] = nil; return }
        var watch = tailWatch[id] ?? ([], 0)
        let have = watch.levels.count * SpeechActivity.frame
        let frames = (count - have) / SpeechActivity.frame
        if frames > 0, let new = sessions.samples(id, from: have, to: have + frames * SpeechActivity.frame, timeout: 0),
           new.count == frames * SpeechActivity.frame {
            watch.levels += SpeechActivity.levels(new.map { Float($0) / 32768 })
        }
        defer { tailWatch[id] = watch }
        guard !watch.levels.isEmpty else { return }
        let threshold = TailPrep.threshold(watch.levels)
        if running?.id == id, running?.resumed == false,
           TailPrep.resumed(levels: watch.levels, threshold: threshold, prepared: watch.prepared) {
            // The speaker went on: the running tail pass prepares a stop that will not come.
            selfLock.lock(); if tailRunning?.id == id { tailRunning?.resumed = true }; selfLock.unlock()
        }
        guard !busy, TailPrep.due(levels: watch.levels, threshold: threshold, prepared: watch.prepared, silence: TailPrep.silence) != nil else { return }
        let cut = watch.levels.count * SpeechActivity.frame
        selfLock.lock()
        // The request may have gone or changed while the silence was measured.
        guard tailRunning == nil, pendingWork == 0, tailRequests.valid(id, token: stored.token) else { selfLock.unlock(); return }
        tailRunning = (id, false)
        selfLock.unlock()
        watch.prepared = watch.levels.count
        work.async {
            self.tailPass(id, request: stored.request, token: stored.token, cut: cut)
            self.selfLock.lock(); self.tailRunning = nil; self.selfLock.unlock()
        }
    }

    /// Work queue: the tail pass. A failure only loses the preparation. Work that ran since it
    /// was scheduled may have cancelled the dictation: then it does not start.
    private func tailPass(_ id: String, request: [String: Any], token: Int, cut: Int) {
        guard tailValid(id, token: token), !tailEnded(id), !finishedDictations.contains(id) else { return }
        var pass = request
        pass["action"] = "preparePause"
        pass["cutSample"] = cut
        pass["endSeconds"] = Double(cut) / 16000
        pass["sentenceCut"] = true
        pass["tailPass"] = true
        runningTail = true
        defer { runningTail = false; dictationEdits.endDisposable() }
        do {
            try handle(pass)
        } catch is SentenceWindow.BoundaryStopped {
            // Its audio is gone (the recording was released): nothing to prepare.
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: tail pass: \(error)\n".utf8))
        }
    }

    /// The settings digest of a tail pass or the stop (`TailPrep.settings`).
    private func tailSettings(_ request: [String: Any], spoken: String, id: String) -> String {
        TailPrep.settings(request, spoken: spoken, detected: detectedLanguages[id],
                          cleaner: [cleanerGeneration, Cleaner.editsDefault ? 1 : 0, Cleaner.profanityFilterDefault ? 1 : 0, Worker.contextSentences])
    }

    /// Runs `block` on the work queue, counted as pending work while it waits and runs.
    private func enqueue(_ block: @escaping () -> Void) {
        selfLock.lock(); pendingWork += 1; selfLock.unlock()
        work.async {
            block()
            self.selfLock.lock(); self.pendingWork -= 1; self.selfLock.unlock()
        }
    }

    /// Watch queue: is a self pass due for this recording at `count` samples? Then run it on the
    /// work queue, when nothing else waits or runs there.
    private func considerSelfPass(_ id: String, _ count: Int) {
        guard let speech = Worker.selfPassSpeech else { return }
        selfLock.lock()
        guard var state = selfState, state.id == id, !state.running, pendingWork == 0 else { selfLock.unlock(); return }
        let end = state.end, checked = state.checked
        selfLock.unlock()
        guard !stopArrived(id) else { return }
        var samples: [Int16] = []
        guard let workKind = SelfPass.work(count: count, end: end, checked: checked, speech: speech,
                                           prepared: state.prepared, heard: {
            samples = sessions.samples(id, to: count, timeout: 0) ?? []
            guard samples.count == count else { return 0 }
            return SpeechActivity.speechSeconds(samples.map { Float($0) / 32768 }, after: end)
        }) else {
            if count - checked >= SelfPass.step { selfLock.lock(); if selfState?.id == id { selfState?.checked = count }; selfLock.unlock() }
            return
        }
        let cut = SelfPass.cut(Array(samples.suffix(SelfPass.look)), count: count)
        selfLock.lock()
        guard let current = selfState, current.id == id, current.end == end, !current.running, pendingWork == 0 else { selfLock.unlock(); return }
        state = current
        state.checked = count
        state.running = true
        state.prepared = true
        selfState = state
        pendingWork += 1
        selfLock.unlock()
        work.async {
            self.selfPass(id, request: state.request, cut: cut, end: count, kind: workKind)
            self.selfLock.lock()
            self.pendingWork -= 1
            if self.selfState?.id == id { self.selfState?.running = false }
            self.selfLock.unlock()
        }
    }

    /// Work queue: the self pass, through the same path as a sentence hint (no `pauseReady`: React
    /// did not ask for it). A failure clears the window as a failed hint does.
    private func selfPass(_ id: String, request: [String: Any], cut: Int, end: Int, kind: SelfPass.Work) {
        guard !stopArrived(id), route(id) != nil, window.belongs(to: id) else { return }
        if kind == .draft {
            guard !server.mayUseServer, let route = route(id), cut > window.start,
                  let samples = sessions.samples(id, from: window.start, to: cut, timeout: 0) else { return }
            // Use the ordinary speech gate. A cancelled attempt leaves no
            // memo entry, and the next pass still reads all its own audio.
            _ = try? window.recognize(samples, from: window.start) { audio in
                try self.transcribe(path: nil, language: route.language, dictionary: nil, context: nil,
                    samples: audio, cleanup: false, liveWindow: self.window,
                    boundaryStop: { self.stopArrived(id) }).text
            }
            return
        }
        var pass = request
        pass["cutSample"] = cut
        pass["endSeconds"] = Double(end) / 16000
        pass["sentenceCut"] = true
        pass["selfPass"] = true
        do {
            try handle(pass)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: self pass: \(error)\n".utf8))
            window.clear()
            selfLock.lock(); if selfState?.id == id { selfState = nil }; selfLock.unlock()
        }
    }
    private var vocabulary: Vocabulary?
    private var rules: CleanupRules?
    private let pauseCache = PauseCache()
    /// Recordings streamed from operator-native on fd 3, by request ID.
    let sessions = SessionAudio()
    /// How long a transcription waits for its recording's last samples to arrive.
    static let audioTimeout: TimeInterval = 10

    /// Requests run here, one at a time, in order; so does loading a downloaded cleanup model.
    /// All MLX work happens on this queue.
    let work = DispatchQueue(label: "operator-stt.work", autoreleaseFrequency: .workItem)
    /// Post-processing (Settings): the loaded cleanup model, the one asked for, and a download in
    /// progress with its cancel flag.
    private var cleaner: (any LocalCleaner)? { didSet { cleanerGeneration += 1 } }
    /// The engine `loadCleanup` asked for (Settings, or OPERATOR_CLEANUP_BACKEND), and for the loaded cleaner
    /// what was asked and why MLX runs instead when it does.
    private var cleanupBackend = CleanupBackend.requested(nil)
    private var cleanupLoaded: (asked: CleanupBackend, fallback: String?)?
    private var cleanupDiagnostics = CleanupDiagnosticJournal()
    /// The `loadCleanup` whose events the app shows (Text/ActiveRequest.swift).
    private let cleanupRequest = ActiveRequest()
    private var cleanupLoadID: String? {
        get { cleanupRequest.id }
        set { cleanupRequest.id = newValue }
    }
    private func emitCleanup(_ event: String, _ fields: [String: Any]) {
        var fields = fields
        if let cleanupLoadID { fields["requestId"] = cleanupLoadID }
        out.emit(event, fields)
    }
    private var cleanupWanted: String? {
        didSet { wantedLock.lock(); wantedForDownload = cleanupWanted; wantedLock.unlock() }
    }
    private var cleanupDownload: (key: String, cancelled: Flag)?
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    // MARK: Operator server (Server/ServerClient.swift)

    /// Settings → Operator server: Operator's model calls on another machine, this Mac as fallback.
    lazy var server: ServerClient = ServerClient(sessions: sessions)
    /// Which side ran each model call of a dictation (the last 8 dictations), for its result.
    struct ServerUse {
        var server = 0
        var local = 0
        /// The first call that fell back to this Mac, and why.
        var fallback: String?
    }
    private var serverUse: [(id: String, use: ServerUse)] = []
    /// The dictation whose request runs now (work queue), for `noteServer`.
    private var currentDictation: String?
    /// The downloaded speech models' folders.
    private var speechDirs: [String: URL] = [:]
    /// Stored command prints for both Cohere models. Matching checks the encoder width.
    private var printCache: [String: [CommandPrints.Print]]?
    /// Qwen's tokenizer for the chosen cleanup model: the server's decisions need no weights here.
    private var cleanupPrompt: (key: String, prompt: PromptTokens)?
    /// Operator Dev's layout (Text/Layout.swift): the dictation it belongs to and its state.
    private var layout: (id: String, state: LayoutState)?

    /// Work queue: one model call ran on the server (`true`) or on this Mac.
    private func noteServer(_ remote: Bool, _ failure: String?) {
        guard let id = currentDictation else { return }
        var use = serverUse.last { $0.id == id }?.use ?? ServerUse()
        if remote { use.server += 1 } else { use.local += 1 }
        if let failure, use.fallback == nil {
            use.fallback = failure
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: server: fell back to this Mac: \(failure)\n".utf8))
        }
        serverUse = Array((serverUse.filter { $0.id != id } + [(id, use)]).suffix(8))
    }

    /// Work queue: `call` on the server when it is configured; nil (run it on this Mac) when it is
    /// not, or the call failed.
    private func remote<T>(_ what: String, _ call: () -> Result<T, ServerClient.Failure>) -> T? {
        guard server.mayUseServer else { return nil }
        switch call() {
        case .success(let value):
            noteServer(true, nil)
            return value
        case .failure(let failure):
            noteServer(false, "\(what): \(failure)")
            ReviewTrace.record("remoteFallback", kind: "routing", status: "failed", ["operation": what,
                "reason": "Remote call failed; local fallback follows", "location": "server"])
            return nil
        }
    }

    /// `server` (and `load`'s `server` field): Settings → Operator server.
    /// `{enabled, address: "host:port", token}`. The local models stay loaded either way, for an
    /// instant fallback; they unload only when the app quits.
    private func configureServer(_ value: Any?) {
        let fields = value as? [String: Any] ?? [:]
        let address = ServerClient.address(fields["address"])
        let token = (fields["token"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let config = fields["enabled"] as? Bool == true && address != nil && !token.isEmpty
            ? ServerClient.Config(address: address!, token: token) : nil
        server.configure(config)
    }

    /// Initializes only the model requested by the residency plan.
    private func loadLocalSpeech(_ key: String, fullWhisper: Bool) throws {
        defer { refreshWiredBudget() }
        guard let dir = speechDirs[key] else { throw WorkerError("The speech model is not downloaded.") }
        try checkMetallib()
        if key == SpeechRouting.whisper {
            if fullWhisper {
                if transcriber == nil {
                    transcriber = try withError { Transcriber(model: try Whisper.load(directory: dir, reusing: commandEncoder),
                                                              tokenizer: try WhisperTokenizer(directory: dir)) }
                    commandEncoder = nil
                }
            } else if let full = transcriber {
                commandEncoder = full.model.encoder
                transcriber = nil
            } else if commandEncoder == nil {
                commandEncoder = try withError { try Whisper.loadEncoder(directory: dir) }
            }
        } else {
            // One engine's weights at a time: let go of the loaded one first.
            cohere = nil
            cohereLoaded = nil
            Memory.clearCache()
            var fallback: String?
            if cohereBackend == .metal {
                do { cohere = try MetalCohere(key: key, directory: dir) } catch {
                    fallback = "\(error)"
                    try? FileHandle.standardError.write(contentsOf: Data("operator-stt: Cohere on Metal is not available, using MLX: \(error)\n".utf8))
                }
            }
            if cohere == nil { cohere = try withError { try CohereTranscriber(directory: dir) } }
            cohereLoaded = (cohereBackend, fallback)
        }
    }

    /// `loaded`'s fields about the Cohere engine: which one runs, and why not Metal when that was asked.
    private var cohereStatus: [String: Any] {
        guard let cohereLoaded else { return [:] }
        return ["cohereBackend": (cohere is MetalCohere ? CohereBackend.metal : .mlx).rawValue, "cohereFallback": cohereLoaded.fallback as Any? ?? NSNull()]
    }

    private func unloadLocalSpeech(_ key: String) {
        defer { refreshWiredBudget() }
        if key == SpeechRouting.whisper { transcriber = nil; commandEncoder = nil }
        else { cohere = nil; cohereLoaded = nil }
        Memory.clearCache()
    }

    /// Cohere Transcribe on this Mac.
    private func localCohere() throws -> any CohereSpeech {
        guard let cohere else { throw WorkerError("Load the selected model before transcribing.") }
        return cohere
    }

    /// The local Cleaner for `key`, when it is loaded.
    private func localCleaner(_ key: String) -> (any LocalCleaner)? {
        cleaner?.choice.key == key ? cleaner : nil
    }

    init(data: URL) {
        self.data = data
        Memory.cacheLimit = Worker.cacheLimit
        sessions.grew = { [weak self] id, count in
            self?.server.grew(id)
            self?.watchQueue.async {
                self?.check(id, count)
                self?.considerSelfPass(id, count)
                self?.considerTailPrep(id, count)
            }
        }
        sessions.dropped = { [weak self] id in self?.server.dropped(id) }
        server.onStatus = { [weak self] status in
            guard let self else { return }
            out.emit("serverStatus", status)
        }
    }

    // MARK: Resources

    private func resourceDirectory() throws -> URL { try speechResourceDirectory() }

    private func textResources() throws -> (Vocabulary, CleanupRules) {
        if let vocabulary, let rules { return (vocabulary, rules) }
        let dir = try resourceDirectory()
        let v = try Vocabulary(vendor: dir.appendingPathComponent("vendor"))
        let r = try CleanupRules(contentsOf: dir.appendingPathComponent("cleanup_rules.json"))
        vocabulary = v
        rules = r
        return (v, r)
    }

    /// Downloads the pinned model when it is not cached, with `progress` events.
    func download(_ repo: ModelRepo, message: String = "Downloading the speech model. This happens once.") throws -> URL {
        var last = -1.0
        let downloader = ModelDownloader(repo: repo, data: data, sources: repo.sources, progress: { [out] bytes, total in
            let percent = total > 0 ? (Double(bytes) * 1000 / Double(total)).rounded(.down) / 10 : 100
            guard percent != last else { return }
            last = percent
            out.emit("progress", ["message": message, "bytes": bytes, "totalBytes": total, "percent": percent])
        }, log: { try? FileHandle.standardError.write(contentsOf: Data("operator-stt: download: \($0)\n".utf8)) })
        return try downloader.run()
    }

    // MARK: Load

    func unload() {
        speechResidency.clear(unload: unloadLocalSpeech)
        forgetRoutes()
        selected = nil
        Memory.clearCache()
    }

    /// Cohere remains resident when Language or Voice commands changes. Whisper is required
    /// for Auto-detect, or its encoder alone for calibrated voice commands.
    func load(_ key: Any?, detector: Any? = nil, voiceCommands: Bool = true, cohereBackend: Any? = nil) throws {
        guard let key = key as? String, SpeechRouting.models.contains(key) else {
            throw WorkerError("Unknown model: \(key.map { "\($0)" } ?? "None")")
        }
        let detector = LanguageDetection.selected(detector)
        let backend = CohereBackend.requested(cohereBackend)
        if key == selected && detector == languageDetector && voiceCommands == self.voiceCommands && backend == self.cohereBackend { return }
        selected = nil
        languageDetector = detector
        self.voiceCommands = voiceCommands
        self.cohereBackend = backend
        forgetRoutes()
        let needsPrints = voiceCommands && (printCache.map { !$0.isEmpty } ?? CommandPrints.hasStoredPrints(data))
        out.emit("progress", ["message": "Loading the speech model…"])
        try configureSpeech(key, needsPrints: needsPrints)
        selected = key
    }

    private func configureSpeech(_ key: String, needsPrints: Bool) throws {
        let manifest = try ModelManifest.standard()
        let full = key == SpeechRouting.whisper || languageDetector == LanguageDetection.whisper
        let retained = speechResidency.models.contains(SpeechRouting.whisper)
        try speechResidency.configure(model: key, detector: languageDetector, voiceCommands: voiceCommands, needsPrints: needsPrints, prepare: { [self] k in
            guard let repo = manifest.model(k) else { throw WorkerError("The model list has no \(k).") }
            let message = k == key ? "Downloading the speech model. This happens once."
                : "Downloading Whisper Turbo for language detection or voice matching. This happens once."
            if let cached = repo.completeSnapshot(data: data) {
                speechDirs[k] = cached
            } else {
                speechDirs[k] = try download(repo, message: message)
                out.emit("progress", ["message": "Loading the speech model…"])
            }
        }, load: { try loadLocalSpeech($0, fullWhisper: full) }, unload: unloadLocalSpeech)
        // A resident Cohere model changes engine when Settings asks for the other one. It is not resident while it
        // changes: a load that fails leaves no engine, and the next `load` tries again.
        if SpeechRouting.isCohere(key), cohere == nil || cohereLoaded?.asked != cohereBackend {
            try speechResidency.reload(key) { try loadLocalSpeech($0, fullWhisper: full) }
        }
        if retained && speechResidency.models.contains(SpeechRouting.whisper) {
            try loadLocalSpeech(SpeechRouting.whisper, fullWhisper: full)
        }
    }

    private func checkMetallib() throws {
        let metallib = executableDirectory().appendingPathComponent("mlx.metallib")
        guard FileManager.default.fileExists(atPath: metallib.path) else {
            throw WorkerError("The speech engine is missing mlx.metallib next to operator-stt. Rebuild it with scripts/build-whisper.sh.")
        }
    }

    // MARK: Language routing (Text/SpeechRoute.swift)

    private func forgetRoutes() {
        routes = []
        tries = []
        watchQueue.async { self.watched.removeAll() }
        detectedWindow = nil
    }

    private func route(_ id: String) -> SpeechRoute? { routes.last { $0.id == id }?.route }

    private func attempts(_ id: String) -> [DetectAttempt] { tries.last { $0.id == id }?.attempts ?? [] }

    /// A routing line on stderr ("operator-stt: route <id>: …").
    private func logRoute(_ id: String, _ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data("operator-stt: route \(id): \(text)\n".utf8))
    }

    private static func describe(_ a: DetectAttempt) -> String {
        "\(a.detector) heard \(a.language ?? "-") \(String(format: "%.3f", a.probability)) (raw \(a.raw ?? "-") \(String(format: "%.3f", a.rawProbability)), in-list \(String(format: "%.3f", a.mass))) at \(String(format: "%.1f", a.speechSeconds)) s of speech in \(String(format: "%.3f", a.detectSeconds)) s"
    }

    private func remember(_ id: String, _ route: SpeechRoute) {
        routes = Array((routes.filter { $0.id != id } + [(id, route)]).suffix(8))
        tries.removeAll { $0.id == id }
        watchQueue.async { self.watched[id] = nil }
        let detail = route.attempts.last.map { " (\(Worker.describe($0)), try \(route.attempts.count))" } ?? ""
        logRoute(id, "\(route.model) \(route.language) [\(route.source)]\(detail)")
    }

    /// Records an unsure detection; the next one may decide.
    private func keep(_ id: String, _ attempts: [DetectAttempt]) {
        tries = Array((tries.filter { $0.id != id } + [(id, attempts)]).suffix(8))
        guard let last = attempts.last else { return }
        logRoute(id, "unsure [\(last.source)] (\(Worker.describe(last)))")
    }

    /// At a recording start after `warmAfter` without work: tiny throwaway passes through the loaded
    /// models (Whisper's detection, Cohere, one cleanup-model step), so the
    /// recording's first real work (from 1 s of speech) and its stop do not pay for the wake-up.
    private func warmUp(language: String) {
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastWork = ProcessInfo.processInfo.systemUptime }
        guard let after = Worker.warmAfter, now - lastWork > after, !server.isReady else { return }
        let silence = [Float](repeating: 0, count: 8000)
        speechResidency.warm(language: language, detect: { [self] in
            if let transcriber { _ = transcriber.detect(silence, minimumFrames: Int(SpeechRouting.whisperWindow * 100)) }
        }, transcribe: { [self] in
            if let cohere { _ = try? cohere.transcribe(silence, language: "en", draft: [], interrupted: { false }) }
        })
        cleaner?.warm()
        Memory.clearCache()
        let seconds = ProcessInfo.processInfo.systemUptime - now
        try? FileHandle.standardError.write(contentsOf: Data("operator-stt: warm-up after \(Int(now - lastWork)) s idle: \(String(format: "%.3f", seconds)) s\n".utf8))
    }

    /// `prepareSpeech` (React sends it when a recording starts): a set language routes at once;
    /// Detect watches the recording and detects at each live step.
    private func prepareSpeech(_ request: [String: Any]) throws {
        guard let selected, let id = request["requestId"] as? String, route(id) == nil,
              !finishedDictations.contains(id) else { return }
        let language = request["language"] as? String ?? "auto"
        if let fixed = SpeechRouting.fixed(language, model: selected) {
            remember(id, fixed)
            return
        }
        if language != "auto" { return }
        guard languageDetector == LanguageDetection.whisper else {
            throw WorkerError("Load Auto-detect before detecting a language.")
        }
        let count = sessions.count(id) ?? 0
        watchQueue.async {
            self.watched[id] = (-SpeechRouting.checkStep, nil, false, nil)
            self.check(id, count)
        }
    }

    /// Watch queue: has the recording reached a live step it has not tried? Then detect on the
    /// work queue; one detection at a time per recording.
    private func check(_ id: String, _ count: Int) {
        guard var state = watched[id], !state.busy, count - state.count >= SpeechRouting.checkStep,
              let samples = sessions.samples(id, to: count, timeout: 0), samples.count == count else { return }
        state.count = count
        let audio = samples.map { Float($0) / 32768 }
        let speech = SpeechActivity.speechSeconds(audio)
        let recent = state.triedAt.map { SpeechActivity.speechSeconds(audio, after: $0) } ?? 0
        if SpeechRouting.due(speech: speech, tried: state.tried, audio: Double(count) / 16000,
                             triedAudio: state.triedAt.map { Double($0) / 16000 }, recentSpeech: recent) {
            state.busy = true
            state.triedAt = count
            enqueue { self.detectLive(id, count, speech: speech) }
        }
        watched[id] = state
    }

    /// Work queue: language detection on the recording so far (it keeps recording).
    private func detectLive(_ id: String, _ count: Int, speech: Double) {
        var heard: Double?
        defer {
            // Watch for the next step, unless the route is decided or no step is left.
            watchQueue.async {
                guard var state = self.watched[id] else { return }
                state.busy = false
                if let heard { state.tried = max(state.tried ?? 0, heard) }
                self.watched[id] = (state.tried ?? 0) >= SpeechRouting.liveLimit
                    || Double(state.triedAt ?? 0) / 16000 >= SpeechRouting.liveLimit ? nil : state
            }
        }
        guard languageDetector == LanguageDetection.whisper, let selected, route(id) == nil, !finishedDictations.contains(id),
              let samples = sessions.samples(id, to: count, timeout: 0), samples.count == count else { return }
        defer { Memory.clearCache() }
        currentDictation = id
        defer { currentDictation = nil }
        let attempt = detect(samples.map { Float($0) / 32768 }, source: "live", speech: speech).attempt
        heard = attempt.speechSeconds
        let all = attempts(id) + [attempt]
        if let decided = SpeechRouting.decide(all, model: selected, final: false) {
            remember(id, decided)
        } else {
            keep(id, all)
        }
    }

    /// One detection by Whisper on the first 30 s of `audio`, restricted to the speech model's
    /// languages. It pads to `padTo` seconds; with 30 its encoder output is the first window
    /// Whisper's transcription can reuse (returned), else nil.
    private func detect(_ audio: [Float], source: String, speech: Double? = nil,
                        padTo: Double = SpeechRouting.whisperWindow) -> (attempt: DetectAttempt, features: MLXArray?) {
        let window = audio.count > 30 * 16000 ? Array(audio[..<(30 * 16000)]) : audio
        let heard = speech ?? SpeechActivity.speechSeconds(window)
        let allowed = SpeechRouting.languages(selected ?? SpeechRouting.whisper)
        let started = DispatchTime.now().uptimeNanoseconds
        func attempt(_ probabilities: [(language: String, probability: Double)]) -> DetectAttempt {
            SpeechRouting.attempt(probabilities, allowed: allowed, source: source, speechSeconds: heard, audioSeconds: Double(window.count) / 16000,
                                  detectSeconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9, detector: LanguageDetection.whisper)
        }
        // Whisper as the speech model reuses the stop's encoding (measurements only): always local.
        if !(padTo >= 30 && selected == SpeechRouting.whisper),
           let probabilities = remote("detect", { server.detect(window, minimumFrames: Int(padTo * 100)) }) {
            return (attempt(probabilities), nil)
        }
        guard let transcriber else { return (attempt([]), nil) }
        let (probabilities, features) = transcriber.detect(window, minimumFrames: Int(padTo * 100))
        return (attempt(probabilities), padTo >= 30 ? features : nil)
    }

    /// The dictation's route for a pause part or the stop: the one already decided, else the
    /// set language's, else detection on `audio` (the recording up to the pause cut, or all of
    /// it). `wait`: a pause part whose route is still open (not decoded now; a later part or the
    /// stop takes its audio). A pause detects only with `pauseGain` more speech than the last try;
    /// the stop always detects and decides. With Whisper as both, Whisper's transcription reuses
    /// the stop detection's encoding of a recording up to 30 s.
    private func decideRoute(_ request: [String: Any], audio: () throws -> [Int16]?, source: String) throws -> (route: SpeechRoute?, wait: Bool) {
        guard let selected else { throw WorkerError("Load the selected model before transcribing.") }
        let id = request["requestId"] as? String ?? ""
        if let known = route(id) { return (known, false) }
        let language = (request["language"] as? String) ?? "auto"
        if let fixed = SpeechRouting.fixed(language, model: selected) {
            remember(id, fixed)
            return (fixed, false)
        }
        if language != "auto" {
            throw WorkerError(SpeechRouting.isCohere(selected)
                ? "Cohere Transcribe does not support this language. Choose one of its 14 languages in Settings."
                : "Whisper does not support the language \(Py.repr(language)).")
        }
        guard languageDetector == LanguageDetection.whisper else {
            throw WorkerError("Load Auto-detect before detecting a language.")
        }
        let final = source == "stop"
        let samples: [Float]
        if let recorded = try audio() {
            samples = recorded.map { Float($0) / 32768 }
        } else if let path = request["path"] as? String {
            samples = try WAV.read(URL(fileURLWithPath: path))
        } else {
            samples = []
        }
        let previous = attempts(id)
        // Silence: nothing to detect, and nothing to transcribe (the result has no text).
        guard !samples.isEmpty, SpeechActivity.hasSpeech(samples),
              (try? speechPresence.hasSpeech(samples)) != false else {
            return final ? (SpeechRoute(model: selected, language: "auto", source: source, detector: LanguageDetection.whisper, attempts: previous), false) : (nil, true)
        }
        let window = samples.count > 30 * 16000 ? Array(samples[..<(30 * 16000)]) : samples
        let speech = SpeechActivity.speechSeconds(window)
        if !final, let last = previous.last, speech < last.speechSeconds + SpeechRouting.pauseGain { return (nil, true) }
        let detected = detect(window, source: source, speech: speech,
                              padTo: final ? SpeechRouting.stopWindow(model: selected) : SpeechRouting.whisperWindow)
        let all = previous + [detected.attempt]
        if !final {
            watchQueue.async {
                guard var state = self.watched[id] else { return }
                state.tried = max(state.tried ?? 0, speech)
                self.watched[id] = state
            }
        }
        guard var decided = SpeechRouting.decide(all, model: selected, final: final, previous: request["previousLanguage"] as? String) else {
            keep(id, all)
            return (nil, true)
        }
        if decided.detector == nil { decided.detector = LanguageDetection.whisper }
        if final, let features = detected.features, selected == SpeechRouting.whisper, samples.count <= 30 * 16000 {
            detectedWindow = (samples.count, features)
        }
        remember(id, decided)
        return (decided, false)
    }

    // MARK: Post-processing model

    /// `loadCleanup`: loads the chosen cleanup model, downloading it first (on its own thread, so
    /// dictation keeps working) when it is not cached. Events: `cleanupProgress`, `cleanupLoaded`,
    /// `cleanupError`. A newer `loadCleanup` or `unloadCleanup` wins over a running download.
    func loadCleanup(_ key: Any?, backend: Any? = nil) throws {
        guard let choice = try Cleaner.choice(key) else { throw WorkerError("Unknown cleanup model: \(key.map { "\($0)" } ?? "None")") }
        cleanupWanted = choice.key
        cleanupBackend = CleanupBackend.requested(backend)
        // A loaded model changes engine when Settings asks for the other one: it is unloaded first and
        // loaded again, so a load that fails leaves no cleaner and the next `loadCleanup` tries again.
        if loadedCleanupKey == choice.key, cleanupLoaded?.asked == cleanupBackend {
            emitCleanup("cleanupLoaded", ["model": choice.key, "seconds": 0].merging(cleanupStatus) { $1 })
            return
        }
        unloadCleaner()
        if let dir = choice.repo.completeSnapshot(data: data) {
            try loadCleaner(choice, dir)
            return
        }
        if cleanupDownload?.key == choice.key { return }
        cleanupDownload?.cancelled.set()
        let cancelled = Flag()
        cleanupDownload = (choice.key, cancelled)
        let message = "Downloading \(choice.name). This happens once."
        var last = -1.0
        // A newer `loadCleanup` for the same model reuses this download (above): progress follows the active request.
        let downloader = ModelDownloader(repo: choice.repo, data: data, sources: choice.repo.sources, progress: { [out, cleanupRequest] bytes, total in
            let percent = total > 0 ? (Double(bytes) * 1000 / Double(total)).rounded(.down) / 10 : 100
            guard !cancelled.isSet, percent != last else { return }
            last = percent
            out.emit("cleanupProgress", cleanupRequest.tagged(["model": choice.key, "message": message, "bytes": bytes, "totalBytes": total, "percent": percent]))
        }, log: { try? FileHandle.standardError.write(contentsOf: Data("operator-stt: download: \($0)\n".utf8)) })
        downloader.cancelled = { cancelled.isSet || self.cleanupWantedSnapshot() != choice.key }
        Thread.detachNewThread { [self] in
            let result: Result<URL, Error> = Result { try downloader.run() }
            work.async { [self] in
                guard !cancelled.isSet else { return }
                if cleanupDownload?.key == choice.key { cleanupDownload = nil }
                guard cleanupWanted == choice.key, loadedCleanupKey == nil else { return }
                do {
                    try loadCleaner(choice, try result.get())
                } catch {
                    let text = (error as? ModelDownloader.Failure)?.message(choice.repo.noun) ?? "\(error)"
                    try? FileHandle.standardError.write(contentsOf: Data("operator-stt: cleanup model: \(text)\n".utf8))
                    cleanupWanted = nil
                    emitCleanup("cleanupError", ["model": choice.key, "message": text])
                }
            }
        }
    }

    /// Read from the download thread.
    private let wantedLock = NSLock()
    private var wantedForDownload: String?
    private func cleanupWantedSnapshot() -> String? { wantedLock.lock(); defer { wantedLock.unlock() }; return wantedForDownload }

    private func loadCleaner(_ choice: Cleaner.Choice, _ dir: URL) throws {
        defer { refreshWiredBudget() }
        emitCleanup("cleanupProgress", ["model": choice.key, "message": "Loading \(choice.name)…"])
        let started = DispatchTime.now().uptimeNanoseconds
        if cleanupPrompt?.key != choice.key { cleanupPrompt = (choice.key, try PromptTokens(directory: dir, profanityFilter: Cleaner.profanityFilterDefault)) }
        // One engine's weights at a time: `unloadCleaner` let go of the loaded one before this.
        var loaded: (any LocalCleaner)?
        var fallback: String?
        if cleanupBackend == .metal {
            do { loaded = try MetalCleaner(choice: choice, directory: dir, prompt: cleanupPrompt?.prompt) } catch {
                fallback = "\(error)"
                try? FileHandle.standardError.write(contentsOf: Data("operator-stt: \(choice.name) on Metal is not available, using MLX: \(error)\n".utf8))
            }
        }
        if loaded == nil {
            loaded = try withError { try Cleaner(choice: choice, directory: dir, prompt: cleanupPrompt?.prompt) }
        }
        guard let loaded else { throw WorkerError("The cleanup model did not load.") }
        if Worker.cleanupBaseline { loaded.speculative = false }
        cleaner = loaded
        cleanupLoaded = (cleanupBackend, fallback)
        let speculative = loaded.speculative
        Memory.clearCache()
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
        emitCleanup("cleanupLoaded", ["model": choice.key, "seconds": seconds, "speculative": speculative,
                                   "activeMemory": Memory.activeMemory, "peakMemory": Memory.peakMemory].merging(cleanupStatus) { $1 })
    }

    /// `cleanupLoaded`'s fields about the cleanup engine: which one runs, and why not Metal when that was asked.
    private var cleanupStatus: [String: Any] {
        guard let cleanupLoaded else { return [:] }
        return ["cleanupBackend": (cleaner is MetalCleaner ? CleanupBackend.metal : .mlx).rawValue,
                "cleanupFallback": cleanupLoaded.fallback as Any? ?? NSNull()]
    }

    private func unloadCleaner() {
        defer { refreshWiredBudget() }
        preparedFor = nil
        dictationEdits.clear()
        layout = nil
        pauseCache.clear()
        window.clear()
        cleanupPrompt = nil
        // The engine record goes first: nothing describes a cleaner that is being replaced.
        cleanupLoaded = nil
        guard cleaner != nil else { return }
        cleaner = nil
        Memory.clearCache()
    }

    /// The loaded cleanup model's key.
    private var loadedCleanupKey: String? { cleaner?.choice.key }

    /// The loaded cleanup model, when it is `key`.
    private func cleanupModel(_ key: String) -> CleanupModel? {
        // Decisions or the rewrite on the Operator server (the edit-list prompt is a measurement: local only).
        if server.mayUseServer, !Cleaner.editsDefault || Cleaner.decisionsDefault, let cleanupPrompt, cleanupPrompt.key == key {
            return ServerCleaner(prompt: cleanupPrompt.prompt, client: server, local: { [self] in localCleaner(key) },
                                 record: { [self] in noteServer($0, $1) })
        }
        if let cleaner, cleaner.choice.key == key { return cleaner }
        return nil
    }

    /// The post-processor for this request, or nil when it asks for none. `unavailable` when it
    /// asks for a model that is not loaded (still downloading, or failed).
    /// One cleanup call: the rewrite, or with a model that answers with edits (the default), the
    /// edits within the dictation's mapping.
    /// An MLX error in the model (a Metal allocation that fails, say) keeps the transcript instead
    /// of ending the worker, which would lose the dictation.
    private func clean(_ processor: PostProcessor, _ text: String, language: String, before: String = "",
                       alternatives: [Alternative] = [], request: [String: Any]) -> PostOutcome {
        let started = ProcessInfo.processInfo.systemUptime
        do {
            var outcome = try withError {
                if processor.model.answersWithEdits {
                    return processor.runEdits(text, language: language, before: before, mapping: editMapping(request))
                }
                return processor.run(text, language: language, before: before, alternatives: alternatives)
            }
            outcome.diagnostic?.request = request["requestId"] as? String ?? ""
            outcome.diagnostic?.model = Cleaner.requested(request["postProcessing"]) ?? ""
            // A call a tail pass ended early is no failure of the dictation's cleanup.
            if !(runningTail && outcome.status == .timeout) {
                cleanupDiagnostics.record(outcome.diagnostic, request: request["requestId"] as? String ?? "")
            }
            ReviewTrace.record("postProcessing", kind: "deterministic", status: outcome.status.rawValue,
                               ["input": text, "output": outcome.text, "before": before, "reason": outcome.reason])
            return outcome
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: cleanup model failed\n".utf8))
            ReviewTrace.record("postProcessing", kind: "deterministic", status: "failed", ["input": text, "reason": "Model execution failed"])
            // The cached reference line may hold the failed arrays.
            cleaner?.endDictation()
            let kept = processor.model.filtersProfanity ? ProfanityFilter.clean(text, language: language, terms: processor.terms) : text
            var outcome = PostOutcome(text: kept, status: .skipped, reason: "error", seconds: ProcessInfo.processInfo.systemUptime - started)
            outcome.diagnostic = CleanupDiagnostic(request: request["requestId"] as? String ?? "",
                model: Cleaner.requested(request["postProcessing"]) ?? "", operation: "cleanup", category: "generationFailure",
                reason: "error", source: text, input: kept, attempted: nil, kept: kept, corrections: [], seconds: outcome.seconds)
            cleanupDiagnostics.record(outcome.diagnostic, request: request["requestId"] as? String ?? "")
            return outcome
        }
    }

    private func postProcessor(_ request: [String: Any], terms: [String], timeout: TimeInterval = PostProcessor.timeout) -> (PostProcessor?, String?) {
        guard let key = Cleaner.requested(request["postProcessing"]), key != "none", !key.isEmpty else { return (nil, nil) }
        guard let model = cleanupModel(key), let (_, rules) = try? textResources() else { return (nil, key) }
        // Edits and decisions use the Dictionary alone; screen words only reach the rewrite prompt.
        let processor = PostProcessor(model: model, rules: rules, terms: terms, dictionary: dictionaryWords(request), timeout: timeout)
        // The term fix proposes; the model decides (Text/TermDecision.swift).
        processor.termFix = termFixWords(request)
        processor.app = DecisionApp(request)
        processor.notes = TermNotes.parse(request["dictionaryDetails"], dictionary: dictionaryWords(request))
        let mapping = editMapping(request)
        processor.common = (mapping.isCommon, mapping.isVeryCommon)
        return (processor, key)
    }

    /// Qwen selection is independent of the speech model and its detected language.
    /// Every caller uses the same request fields, including recording-time preparation.
    /// What the cleanup reference of a request is built from. The selection is a pure function of
    /// these, so the dictation's `prepareCleanup`, every pause and the stop share one result.
    private struct CleanupReferenceKey: Equatable {
        var requestId: String?
        var tokenizer: ObjectIdentifier
        var context: Scalars
        var dictionary: [String]
        var language: String
    }
    private var cleanupReferenceMemo: (key: CleanupReferenceKey, value: (terms: [String], info: ContextInfo))?

    private func cleanupReference(_ request: [String: Any]) -> (terms: [String], info: ContextInfo) {
        guard request["cleanupEnabled"] as? Bool != false,
              let key = Cleaner.requested(request["postProcessing"]), key != "none",
              let prompt = cleanupPrompt.flatMap({ $0.key == key ? $0.prompt : nil })
                ?? cleaner.flatMap({ $0.choice.key == key ? $0.prompt : nil }),
              let vocabulary = try? textResources().0 else {
            return ([], ContextInfo(tokens: 0, promptTokens: 0, reason: "cleanup_unavailable", text: "", prompt: ""))
        }
        if Cleaner.editsDefault {
            return (CleanupPrompt.referenceTerms(dictionaryWords(request), limit: CleanupPrompt.maxDictionaryTerms),
                    ContextInfo(tokens: 0, promptTokens: 0, reason: "rewrite_disabled", text: "", prompt: ""))
        }
        let memo = CleanupReferenceKey(requestId: request["requestId"] as? String, tokenizer: ObjectIdentifier(prompt.tokenizer),
                                       context: Vocabulary.pythonStr(request["context"]), dictionary: dictionaryWords(request),
                                       language: request["language"] as? String ?? "auto")
        if let known = cleanupReferenceMemo, known.key == memo { return known.value }
        let value = vocabulary.cleanupDetails(context: request["context"], dictionary: memo.dictionary,
                                              tokenizer: prompt.tokenizer, language: memo.language)
        cleanupReferenceMemo = (memo, value)
        return value
    }

    private func cleanupTerms(_ request: [String: Any]) -> [String] {
        cleanupReference(request).terms
    }

    /// `OPERATOR_CLEANUP_BASELINE=1` (measurements only): post-processing as before 2026-10-01's
    /// speed work, one-token steps and no prefill during the recording.
    static let cleanupBaseline = ProcessInfo.processInfo.environment["OPERATOR_CLEANUP_BASELINE"] == "1"

    /// The dictation whose reference line the cleaner holds from `prepareCleanup`, and recent
    /// finished dictations (a late `prepareCleanup` for one of them is ignored).
    private var preparedFor: String?
    private var finishedDictations: [String] = []
    /// Resolved text language per dictation when the speech route uses native `"auto"` detection,
    /// so short fragments inherit the dictation's language for post-processing and guards.
    private var detectedLanguages = DictationLanguages()

    private func resolveLanguage(_ requested: String, text: String, id: String) -> String {
        detectedLanguages.resolve(requested, text: text, id: id)
    }

    /// The layout pass, when it applies: Operator Dev's Paragraphs and lists (`layout` with the
    /// request) with Sentence rewrite; on the Operator server when it is on, else (or when a call
    /// fails) on this Mac.
    private func layoutPass(_ request: [String: Any]) -> LayoutPass? {
        guard request["layout"] as? Bool == true, !Cleaner.editsDefault, let key = Cleaner.requested(request["postProcessing"]) else { return nil }
        let prompt = cleanupPrompt?.key == key ? cleanupPrompt!.prompt : cleaner?.choice.key == key ? cleaner!.prompt : nil
        guard let prompt else { return nil }
        return LayoutPass(prompt: prompt, client: server.mayUseServer ? server : nil, local: { [self] in localCleaner(key) },
                          record: { [self] in noteServer($0, $1) })
    }

    /// Work queue: lays out the sentences that are new since the dictation's last call (all of
    /// them again when the earlier ones changed). Nil when the layout pass does not apply.
    private func layOut(_ request: [String: Any], _ id: String, _ sentences: [String]) -> LayoutState? {
        guard let pass = layoutPass(request) else { return nil }
        var state = layout?.id == id ? layout!.state : LayoutState()
        if state.sentences != Array(sentences.prefix(state.sentences.count)) { state = LayoutState() }
        state.language = detectedLanguages[id] ?? route(id)?.language
        let new = sentences.dropFirst(state.sentences.count).filter { !$0.isEmpty }
        if !new.isEmpty { pass.lay(&state, new: Sentences.join(Array(new))) }
        state.sentences = sentences
        layout = (id, state)
        return state
    }

    /// `prepareCleanup` (React sends it when a dictation starts recording, and again when its
    /// screen context arrives): prefills the dictation's "Reference:" line while the user is
    /// still talking, so neither its pause parts nor the stop pay for it. Fields as `transcribe`
    /// has them (requestId, postProcessing, language, dictionary, context). The stop reuses the
    /// prefill only when its reference line is the same; otherwise it prefills as before.
    /// Harmless without a matching loaded cleanup model.
    private func prepareCleanup(_ request: [String: Any]) throws {
        guard !Worker.cleanupBaseline, let id = request["requestId"] as? String, !finishedDictations.contains(id),
              let key = Cleaner.requested(request["postProcessing"]) else { return }
        // The rewrite on the Operator server: its prefix there; otherwise the local cleaner's.
        let remote = server.isReady && !Cleaner.editsDefault ? cleanupModel(key) as? ServerCleaner : nil
        let local = remote == nil ? cleaner.flatMap { $0.choice.key == key ? $0 : nil } : nil
        guard remote != nil || local != nil else { return }
        // Claim ownership even when preparation is skipped, so Cancel clears the old prefix.
        if local != nil { preparedFor = id }
        if request["layout"] as? Bool == true { local?.prepareLayout() }
        let started = DispatchTime.now().uptimeNanoseconds
        let terms = cleanupTerms(request)
        // Prefill only the `Reference:` line; any `Language:` line is sent with each sentence's
        // part (`ProfanityFilter.splitReference`), so `"auto"` and code-switching still reuse this cache.
        let reference = CleanupPrompt.reference(terms)
        let prefilled: Bool
        if let remote {
            remote.prepare(reference)
            prefilled = true
        } else {
            prefilled = local!.prepare(reference)
        }
        out.emit("cleanupPrepared", ["requestId": id, "terms": terms.count, "prefilled": prefilled,
                                     "seconds": Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9])
    }

    /// Keep only the exact-reference prefix after success; errors and cancellation invalidate it.
    /// All sentence, edit and layout state still ends with the recording.
    private func finishDictation(_ id: Any?, ownsCache: Bool = true, succeeded: Bool = false) {
        if let id = id as? String {
            cleanupDiagnostics.discard(id)
            detectedLanguages[id] = nil
        }
        if ownsCache {
            if !succeeded { cleaner?.endDictation() }
            preparedFor = nil
        }
        dictationEdits.end(id as? String)
        if let layout, layout.id == id as? String { self.layout = nil }
        if let id = id as? String {
            selfLock.lock()
            if selfState?.id == id { selfState = nil }
            tailRequests.end(id)
            selfLock.unlock()
        }
        guard let id = id as? String, !finishedDictations.contains(id) else { return }
        finishedDictations = Array((finishedDictations + [id]).suffix(8))
        watchQueue.async { self.watched[id] = nil; self.tailWatch[id] = nil }
    }

    // MARK: Transcribe

    /// The recording's samples: its in-memory session (`samples` = its length in samples, the
    /// session is the request ID) or, for imported files, `path`.
    func recording(_ request: [String: Any]) throws -> [Int16]? {
        guard let count = request["samples"] else { return nil }
        guard let n = (count as? NSNumber)?.intValue, n >= 0 else { throw WorkerError("'samples' must be a sample count.") }
        // No samples means no frames, so no session: an empty recording, as before.
        if n == 0 { return [] }
        guard let id = request["requestId"] as? String,
              let samples = sessions.samples(id, to: n, timeout: Worker.audioTimeout), samples.count == n else {
            throw WorkerError("The recording did not reach the speech engine.")
        }
        // Explicit microphone-validation runs only. The normal app keeps audio in memory.
        if let directory = ProcessInfo.processInfo.environment["OPERATOR_TEST_CAPTURE"], !directory.isEmpty {
            let folder = URL(fileURLWithPath: directory, isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.path) {
                let path = folder.appendingPathComponent(UUID().uuidString + ".wav")
                let pcm = Array(samples.prefix(6 * 16000))
                var data = Data("RIFF".utf8)
                func u16(_ n: UInt16) { var value = n.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
                func u32(_ n: UInt32) { var value = n.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
                u32(UInt32(36 + pcm.count * 2)); data.append(Data("WAVEfmt ".utf8))
                u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
                data.append(Data("data".utf8)); u32(UInt32(pcm.count * 2))
                for sample in pcm { u16(UInt16(bitPattern: sample)) }
                try data.write(to: path, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
                try? FileHandle.standardError.write(contentsOf: Data("operator-stt: test audio \(id): \(path.lastPathComponent)\n".utf8))
            }
        }
        return samples
    }

    /// Command matching cannot load a private Whisper copy outside the residency policy.
    private func printEncoder() throws -> AudioEncoder {
        guard voiceCommands, let selected else { throw WorkerError("Load voice commands before calibrating.") }
        if let encoder = transcriber?.model.encoder ?? commandEncoder { return encoder }
        try configureSpeech(selected, needsPrints: true)
        guard let commandEncoder else { throw WorkerError("Whisper command encoder unavailable.") }
        return commandEncoder
    }

    /// A calibration take (`keepPrint`: its target folder) is stored as a print; a command recording
    /// (`matchPrints`) is compared with the stored prints. Failures are logged, never the request's.
    private func commandPrints(_ request: [String: Any], samples: [Int16], id: String) -> [String: Any] {
        let keep = request["keepPrint"] as? String
        let wantsMatch = request["matchPrints"] as? Bool == true
        guard voiceCommands, keep != nil || wantsMatch, !samples.isEmpty else { return [:] }
        let started = DispatchTime.now().uptimeNanoseconds
        do {
            if printCache == nil { printCache = CommandPrints.all(data) }
            if keep == nil && printCache!.isEmpty { return [:] }
            let audio = samples.map { Float($0) / 32768 }
            let print: CommandPrints.Print?
            if let cohere {
                print = CommandPrints.fingerprint(audio, cohere: cohere)
            } else {
                print = CommandPrints.fingerprint(audio, encoder: try printEncoder())
            }
            guard let print else { return [:] }
            if let keep {
                try CommandPrints.save(print, data: data, folder: keep, id: id)
                printCache![keep, default: []].append(print)
                return [:]
            }
            guard let match = CommandPrints.match(print, printCache!) else { return [:] }
            var fields: [String: Any] = ["target": match.target, "distance": Double(match.distance),
                                         "seconds": Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9]
            if let runnerUp = match.runnerUp { fields["runnerUp"] = Double(runnerUp) }
            return ["prints": fields]
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: command prints: \(error)\n".utf8))
            return [:]
        }
    }

    /// The whole recording, or pause-transcription samples.
    /// `alternatives`: also collect Whisper's runner-up words where it was unsure (post-processing).
    func transcribe(path: Any?, language: String, dictionary: Any?, context: Any?, samples: [Int16]? = nil, cleanup: Bool = true,
                    beamSize: Int = 1, alternatives: Bool = false, liveWindow: SentenceWindow? = nil, boundaryStop: (() -> Bool)? = nil) throws -> Decoded {
        if boundaryStop?() == true { throw SentenceWindow.BoundaryStopped() }
        guard selected != nil else { throw WorkerError("Load the selected model before transcribing.") }
        let audio: [Float]
        if let samples {
            audio = samples.map { Float($0) / 32768 }
        } else {
            guard let path = path as? String else { throw WorkerError("'path'") }
            audio = try WAV.read(URL(fileURLWithPath: path))
        }
        if audio.isEmpty { throw WorkerError("The recording is empty.") }
        let duration = Double(audio.count) / 16000
        // The cheap energy gate runs first; Silero then distinguishes voice from noise.
        // Neither local nor remote decoding is invoked without speech evidence.
        let speech: Bool? = SpeechActivity.hasSpeech(audio) ? (try? speechPresence.hasSpeech(audio)) : false
        return try SpeechPresence.decode(speech: speech, empty: {
            ReviewTrace.record("recognition", status: "skipped", ["reason": "No speech detected", "sampleCount": audio.count])
            out.emit("log", ["message": "Skipped speech decoding: no speech detected."])
            return Decoded(text: "", duration: duration, vocabulary: [], info: ContextInfo(tokens: 0, promptTokens: 0, reason: "silent_audio"), language: language)
        }, transcribe: {
            let (vocabularyLists, rules) = try textResources()
            // Cohere Transcribe 2 detects language natively ("auto" -> <|unklang|>); other models require a resolved language.
            guard language != "auto" || SpeechRouting.isCohere(selected) else { throw WorkerError("No language was chosen for this dictation.") }
            if SpeechRouting.isCohere(selected) {
                return try transcribeCohere(audio, duration: duration, language: language, dictionary: dictionary, context: context,
                                            cleanup: cleanup, liveWindow: liveWindow, boundaryStop: boundaryStop)
            }
            guard let transcriber else { throw WorkerError("Load the selected model before transcribing.") }
            // Whisper's detection at the stop already encoded this recording's first window.
            let firstWindow = detectedWindow.flatMap { $0.count == audio.count ? $0.features : nil }
            if language != "auto" && (!WhisperLanguages.all.contains(language) || transcriber.tok.languageToId[language] == nil) {
                throw WorkerError("Whisper does not support the language \(Py.repr(language)).")
            }
            let budget = transcriber.model.dims.nTextCtx / 2 - 1
            let (prompt, vocabulary, info) = try vocabularyLists.promptDetails(
                context: context, words: dictionary, tokenizer: transcriber.tok, budget: budget, language: language)
            if !vocabulary.isEmpty {
                out.emit("log", ["message": "Dictionary: \(vocabulary.count) vocabulary hints applied to Whisper."])
            }
            // "auto" detects the language from the first window's encoding and reuses it.
            let result = try withError {
                transcriber.transcribe(audio, language: language == "auto" ? nil : language, initialPrompt: prompt.isEmpty ? nil : prompt,
                                      beamSize: beamSize, alternatives: alternatives, firstWindow: firstWindow)
            }
            ReviewTrace.record("recognition", ["model": Worker.modelKey, "location": "local", "revision": speechDirs[Worker.modelKey]?.lastPathComponent as Any? ?? NSNull(),
                "output": result.segments.map(\.text).joined(), "prompt": prompt, "sampleCount": audio.count,
                "outputMeaning": "concatenated decoder segments before WhisperOutput rules"])
            var text = WhisperOutput.transcriptionText(result.segments, duration: duration)
            let detected = result.language.isEmpty ? language : result.language
            if cleanup { text = Cleanup.cleanTranscript(text, language: detected, rules: rules) }
            return Decoded(text: Py.strip(text), duration: duration, vocabulary: vocabulary, info: info, language: detected,
                           alternatives: result.alternatives)
        })
    }

    /// The Dictionary words for the term fix's proposals (Text/TermFix.swift, Text/TermDecision.swift)
    /// when the request asks for it: every word React sends (the app sends all stored ones, up to 300).
    private func termFixWords(_ request: [String: Any]) -> [String]? {
        guard request["termFix"] as? Bool == true else { return nil }
        return dictionaryWords(request)
    }

    /// The request's Dictionary words (at most 300), without screen-context words.
    private func dictionaryWords(_ request: [String: Any]) -> [String] {
        (try? Vocabulary.normalizeWords(request["dictionary"] ?? [Any](), limit: 300))?.map { String($0) } ?? []
    }

    /// Cohere Transcribe: the route's language (Cohere cannot detect one), no prompt (the Dictionary reaches it only through the term fix), the same loop backstop as
    /// Whisper's output.
    private func transcribeCohere(_ audio: [Float], duration: Double, language: String, dictionary: Any?,
                                  context: Any?, cleanup: Bool, liveWindow: SentenceWindow? = nil, boundaryStop: (() -> Bool)? = nil) throws -> Decoded {
        let (_, rules) = try textResources()
        let chosen = String(language.split(separator: "-").first ?? "")
        guard chosen == "auto" || CohereTranscriber.languages.contains(chosen) else {
            throw WorkerError("Cohere Transcribe does not support this language. Choose one of its 14 languages in Settings.")
        }
        let callID = UUID().uuidString
        var completed = false
        defer {
            if !completed { ReviewTrace.record("recognition", status: "failed", ["callID": callID,
                "model": Worker.cohereKey, "sampleCount": audio.count, "reason": "Decode failed or boundary check interrupted"]) }
        }
        // The Operator server first, when Settings has one; this Mac when it fails.
        let decoded: String
        var location = "local"
        // A local pass: its engine, and how much of the previous pass's draft it offered and kept.
        var local: [String: Any] = [:]
        if let reply = remote("transcribe", { server.transcribe(audio, language: chosen) }) {
            decoded = reply.text
            location = "server"
        } else {
            guard let result = try withError({ try localCohere().transcribe(audio, language: chosen,
                    draft: liveWindow?.previousTokens ?? [], interrupted: boundaryStop ?? { false }) }) else {
                throw SentenceWindow.BoundaryStopped()
            }
            liveWindow?.previousTokens = result.tokenIDs
            decoded = result.text
            local = ["engine": cohereStatus["cohereBackend"] ?? NSNull(), "draftTokens": result.verified, "draftAccepted": result.accepted]
        }
        completed = true
        ReviewTrace.record("recognition", kind: location == "local" ? "assembly" : "service", ["callID": callID, "model": Worker.cohereKey, "location": location,
            "revision": location == "local" ? (speechDirs[Worker.cohereKey]?.lastPathComponent as Any? ?? NSNull()) : NSNull(),
            "output": decoded, "language": chosen, "sampleCount": audio.count,
            "outputMeaning": location == "local" ? "Cohere response after internal chunk trim and joining; raw chunks are separate" : "Exact server response; server trims decoder text; untrimmed remote output unavailable",
            "purpose": boundaryStop == nil ? "transcription" : "boundary check",
            "audioRange": "unavailable; live windows may overlap"].merging(local) { $1 })
        var text = WhisperOutput.collapseLoops(decoded)
        let resolved = TextLanguage.resolve(chosen, text: text)
        if cleanup { text = Cleanup.cleanTranscript(text, language: resolved, rules: rules) }
        ReviewTrace.record("speechRules", kind: "deterministic", ["input": decoded, "output": Py.strip(text),
            "rules": cleanup ? "collapseLoops, filler rules, trim" : "collapseLoops, trim"])
        let evidence = ContextInfo(tokens: 0, promptTokens: 0, reason: "unavailable")
        // No Dictionary words reached the model (`vocabulary` lists those in Whisper's prompt).
        return Decoded(text: Py.strip(text), duration: duration, vocabulary: [], info: evidence, language: resolved)
    }


    // MARK: Requests

    func run() {
        sessions.listen()
        out.emit("online")
        while let raw = readLine(strippingNewline: true) {
            // Apply routing and cancellation in input order, even while
            // model loading or inference occupies the work queue.
            let message = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
            let action = message?["action"] as? String
            if action == "server" || action == "load" {
                if let config = message?["server"] { configureServer(config) }
                if action == "server" { continue }
            }
            if action == "prepareSpeech", message?["allowServer"] as? Bool == true,
               let id = message?["requestId"] as? String { server.authorize(id) }
            if action == "cancelServerTest", let id = message?["requestId"] as? String {
                server.cancelTest(id: id)
                continue
            }
            if action == "transcribe", let id = message?["requestId"] as? String {
                stopLock.lock()
                stopped = Array((stopped + [id]).suffix(8))
                stopReceived = stopReceived.filter { stopped.contains($0.key) }
                stopReceived[id] = DispatchTime.now().uptimeNanoseconds
                stopLock.unlock()
            }
            enqueue { self.handleLine(raw) }
        }
        // stdin closed: finish the queued requests; `cleanupDownload` belongs to the work queue.
        work.sync { cleanupDownload?.cancelled.set() }
    }

    private func handleLine(_ raw: String) {
        var request: [String: Any] = [:]
        do {
            guard let object = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
                throw WorkerError("A request must be a JSON object.")
            }
            request = object
            try handle(request)
        } catch {
            if retainedPauseBuffers {
                Memory.clearCache(); retainedPauseBuffers = false; refreshWiredBudget()
            }
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: \(error)\n".utf8))
            let action = request["action"] as? String
            // Only a failed dictation request ends the dictation's state: a failed `loadCleanup`
            // or a bad line during a recording must not drop its pause parts or prefilled reference.
            if action == "transcribe" || action == "preparePause" {
                pauseCache.clear()
                window.clear()
                finishDictation(action == "transcribe" ? request["requestId"] : nil)
            }
            if action == "loadCleanup" {
                emitCleanup("cleanupError", ["message": "\(error)", "model": request["model"] ?? NSNull()])
                return
            }
            out.emit(action == "preparePause" ? "pauseReady" : "error", ["message": "\(error)", "requestId": request["requestId"] ?? NSNull()])
        }
    }

    private let wiredBudget = WiredBudget()
    private func refreshWiredBudget() {
        wiredBudget.update(needed: commandEncoder != nil || transcriber != nil || cohere != nil || cleaner != nil)
    }

    // Reuse allocator buffers only across a completed pause and its already queued stop.
    private var retainedPauseBuffers = false
    private func hasPendingStop(_ id: String) -> Bool {
        stopLock.lock(); defer { stopLock.unlock() }
        return stopReceived[id] != nil
    }
    private func handle(_ request: [String: Any]) throws {
        let action = request["action"] as? String
        let id = request["requestId"] as? String ?? ""
        var completed = false
        defer {
            let cached = Memory.cacheMemory
            // A tail pass hands its buffers to the stop it prepares for, queued or not yet.
            let tail = request["tailPass"] as? Bool == true
            let keep = action == "preparePause" && !id.isEmpty && cached <= Self.cacheLimit
                && (tail || (completed && hasPendingStop(id)))
            let release = !keep && (retainedPauseBuffers || action == "preparePause" || action == "transcribe")
            if release { Memory.clearCache() }
            retainedPauseBuffers = keep
            if action == "transcribe" {
                stopLock.lock(); stopReceived.removeValue(forKey: id); stopLock.unlock()
            }
            refreshWiredBudget()
        }
        try handleRequest(request)
        completed = true
    }
    private func handleRequest(_ request: [String: Any]) throws {
        server.select(request["requestId"] as? String)
        defer { server.select(nil) }
        guard let action = request["action"] as? String else { throw WorkerError("'action'") }
        let started = DispatchTime.now().uptimeNanoseconds
        func seconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9 }
        switch action {
        case "ping":
            out.emit("online")
            return
        case "discardPauses":
            // A cancelled dictation: its pause parts and its prepared reference line.
            var paused = pauseCache.belongs(to: request["requestId"])
            if paused { pauseCache.clear() }
            if window.belongs(to: request["requestId"]) {
                window.clear()
                paused = true
            }
            finishDictation(request["requestId"], ownsCache: paused || preparedFor == request["requestId"] as? String)
            return
        case "prepareCleanup":
            // Only saves time at the stop. An `error` event with the recording's request ID would
            // cancel the recording in the app, so a failure is logged and the stop prefills as before.
            defer { Memory.clearCache() }
            do {
                try withError { try prepareCleanup(request) }
            } catch {
                try? FileHandle.standardError.write(contentsOf: Data("operator-stt: prepareCleanup: \(error)\n".utf8))
                cleaner?.endDictation()
                preparedFor = nil
            }
            return
        case "prepareSpeech":
            if server.mayUseServer { server.nudge() }
            warmUp(language: request["language"] as? String ?? "auto")
            try prepareSpeech(request)
            return
        case "loadCleanup":
            // Operator Dev: Qwen also reads the dictation's earlier sentences, or rewrites each sentence
            // (Settings → Sentence rewrite). The fixed prefix changes with either, so a loaded
            // cleaner is rebuilt.
            cleanupLoadID = request["requestId"] as? String
            let context = DecisionPrompt.useContext(request["decisionContext"] as? Bool == true)
            let rewrite = Cleaner.useRewrite(request["rewrite"] as? Bool == true)
            let filter = Cleaner.useProfanityFilter(request["profanityFilter"] as? Bool == true && !Cleaner.editsDefault)
            if context || rewrite || filter { unloadCleaner() }
            try loadCleanup(request["model"], backend: request["cleanupBackend"])
            return
        case "server":
            configureServer(request["server"])
            return
        case "cancelServerTest":
            server.cancelTest(id: request["requestId"] as? String ?? "")
            return
        case "serverTest":
            let requestId = request["requestId"] as? String ?? ""
            server.test(id: requestId) { [out] fields in out.emit("serverTest", fields.merging(["requestId": requestId]) { $1 }) }
            return
        case "unloadCleanup":
            cleanupWanted = nil
            cleanupDownload?.cancelled.set()
            cleanupDownload = nil
            unloadCleaner()
            out.emit("cleanupUnloaded", ["activeMemory": Memory.activeMemory, "cacheMemory": Memory.cacheMemory])
            return
        case "unload":
            pauseCache.clear()
            window.clear()
            unload()
            out.emit("unloaded")
            return
        case "load":
            guard request["model"] != nil else { throw WorkerError("'model'") }
            try load(request["model"], detector: request["detector"], voiceCommands: request["voiceCommands"] as? Bool ?? true,
                     cohereBackend: request["cohereBackend"])
            let resident = speechResidency.models
            out.emit("loaded", ["model": selected ?? NSNull(), "seconds": seconds(), "runtime": "swift", "detector": languageDetector,
                                "resident": resident, "voiceCommands": voiceCommands, "activeMemory": Memory.activeMemory]
                .merging(cohereStatus) { $1 })
            return
        case "prepareTail":
            // The dictation's stop request, for tail passes: nothing to transcribe yet and no answer.
            // Off (`OPERATOR_TAIL_PREP=off`): nothing is kept.
            guard TailPrep.enabled, let id = request["requestId"] as? String, !finishedDictations.contains(id), !stopArrived(id) else { return }
            let live = Set(sessions.snapshot().map(\.id))
            selfLock.lock()
            tailRequests.store(id, request, live: live, limit: SessionAudio.limit)
            selfLock.unlock()
            return
        case "transcribe", "preparePause":
            break
        default:
            throw WorkerError("Unknown action")
        }
        // A finished transcription frees its recording (operator-native frees its copy on release).
        defer { if action == "transcribe", request["samples"] != nil, let id = request["requestId"] as? String { sessions.drop(id) } }
        defer { lastWork = ProcessInfo.processInfo.systemUptime }
        guard let model = request["model"] else { throw WorkerError("'model'") }
        let external = action == "transcribe" ? request["openAITranscript"] as? String : nil
        if external != nil {
            // A text-only pass neither loads a recognizer nor needs an audio replay.
            guard let name = model as? String, ["gpt-transcribe", "gpt-live-transcribe"].contains(name) else { throw WorkerError("Unexpected transcription model.") }
            server.select(nil)
        } else if selected == nil || model as? String != selected {
            throw WorkerError("Load the selected model before transcribing.")
        }
        // The request wrapper releases buffers, or hands them to an already queued stop.
        guard let language = (request["language"] ?? "auto") as? String else {
            throw WorkerError("Whisper does not support the language None.")
        }
        // Optional beam search (absent or 1 = greedy).
        var beamSize = 1
        if let value = request["beamSize"], !(value is NSNull) {
            guard let n = (value as? NSNumber)?.intValue, (1...16).contains(n), CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID() else {
                throw WorkerError("beamSize must be a whole number from 1 to 16.")
            }
            beamSize = n
        }
        // Pause transcription reads the recording's in-memory session while it grows.
        let id = request["requestId"] as? String ?? ""
        currentDictation = id
        // A command has no cleanupEnabled field. The app also rejects command stage events.
        if request["cleanupEnabled"] != nil {
            ReviewTrace.sink = { [out] evidence in
                out.emit("reviewStage", ["requestId": id, "evidence": evidence])
            }
            let keys = ["action", "model", "language", "cleanupEnabled", "postProcessing", "dictionary", "dictionaryDetails",
                        "context", "contextSource", "termFix", "layout", "app", "appTerms", "pauseTranscription", "cutSample", "endSeconds", "selfPass",
                        "tailPass"]
            var settings = request.filter { keys.contains($0.key) }
            settings["rewrite"] = !Cleaner.editsDefault
            settings["profanityFilter"] = Cleaner.profanityFilterDefault
            ReviewTrace.record("request", kind: "settings", settings)
        }
        defer { currentDictation = nil; ReviewTrace.sink = nil }
        let tailPass = action == "preparePause" && request["tailPass"] as? Bool == true
        let live: SampleSource = { [sessions] start, end in
            if tailPass {
                // Disposable: never waits for audio. A released recording ends the pass.
                guard let end, let samples = sessions.available(id, from: start, to: end) else { throw SentenceWindow.BoundaryStopped() }
                return samples
            }
            guard let end, let samples = sessions.samples(id, from: start, to: end, timeout: 2) else {
                throw WorkerError("The recording is not in the speech engine.")
            }
            return samples
        }
        var recorded: [Int16]?
        var printFields: [String: Any] = [:]
        if action == "transcribe", external == nil {
            recorded = try recording(request)
            if let recorded { printFields = commandPrints(request, samples: recorded, id: id) }
        }
        // One language for the whole dictation, decided before its first part.
        defer { activeRoute = nil; detectedWindow = nil }
        // A tail pass never decides the dictation's language: without one yet, it waits for a
        // hint or the stop to decide it, as without tail passes.
        // Nor does it build anything for a window it may not use (another recording's).
        if tailPass, route(id) == nil || !(SpeechRouting.isCohere(selected) && Worker.liveWindow) || server.mayUseServer || server.isReady
            || !window.accepts(tail: request) { return }
        if action == "preparePause" {
            let cut = (request["cutSample"] as? NSNumber)?.intValue ?? 0
            let (decided, wait) = try decideRoute(request, audio: { try live(0, cut) }, source: "pause")
            if wait {
                // No language yet: this part waits for a later part or the stop (one language per dictation).
                out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(), "routePending": true,
                                        "preparedSeconds": Double(pauseCache.offset) / 16000, "segments": pauseCache.parts.count])
                return
            }
            activeRoute = decided
        } else if external == nil {
            activeRoute = try decideRoute(request, audio: { recorded }, source: "stop").route
        }
        let spoken = activeRoute?.language ?? language
        // Whisper's alternatives for post-processing (Settings: Use Whisper's alternatives): only
        // when this request's cleanup model is loaded.
        var alternatives = (request["alternatives"] as? Bool ?? false) && beamSize == 1 && postProcessor(request, terms: []).0 != nil
        // Whisper's alternatives exist with Whisper only.
        if selected != Worker.modelKey { alternatives = false }
        func decode(_ samples: [Int16], liveWindow: SentenceWindow? = nil, boundaryStop: (() -> Bool)? = nil) throws -> Decoded {
            try transcribe(path: request["path"], language: spoken, dictionary: request["dictionary"] ?? [Any](),
                           context: request["context"] ?? "", samples: samples, cleanup: false, beamSize: beamSize,
                           alternatives: alternatives, liveWindow: liveWindow, boundaryStop: boundaryStop)
        }
        // Post-processing: each pause part is cleaned as soon as it is decoded.
        var rules = try textResources().1
        if request["cleanupEnabled"] as? Bool == false { rules.enabled = false }
        // The model's limit (none since 2026-10-02: PostProcessor.timeout).
        let limit = action == "preparePause" ? PostProcessor.timeout : PostProcessor.stopTimeout
        // Selection does not depend on a decoded part. Compute it once for all of this
        // request's sentences and its Settings report, keeping Stop's CPU cost bounded.
        let cleanupSelection = cleanupReference(request)
        let polish: Polish? = { [self] part, before in
            let (processor, _) = postProcessor(request, terms: cleanupSelection.terms, timeout: limit)
            guard let processor else { return PostOutcome(text: part.text, status: .skipped, reason: "unavailable", seconds: 0) }
            let resolved = resolveLanguage(part.language, text: part.text, id: id)
            let text = Py.strip(Cleanup.cleanTranscript(part.text, language: resolved, rules: rules))
            ReviewTrace.record("fillerRules", kind: "deterministic", ["input": part.text, "output": text])
            return clean(processor, String(text), language: resolved, before: before, alternatives: part.alternatives, request: request)
        }
        let polishing = postProcessor(request, terms: []).0 != nil
        // Cohere: live transcription in a window (Text/SentenceWindow.swift). Whisper keeps pause
        // parts at Silero's pauses only (a refresh would decode a whole 30 s window each time).
        let windowed = SpeechRouting.isCohere(selected) && Worker.liveWindow
        let sentenceCut = request["sentenceCut"] as? Bool == true
        var evidence: Decoded?
        let raw: SentenceWindow.Transcribe = { samples in
            let decoded = try decode(samples, liveWindow: self.window)
            if !decoded.text.isEmpty || evidence == nil { evidence = decoded }
            return decoded.text
        }
        let settle: SentenceWindow.Settle = { [self] raw, context, stop in
            // The term fix only proposes; the model decides (Text/TermDecision.swift).
            var sentence = SentenceWindow.Sentence(raw: raw, text: Py.strip(raw))
            guard polishing else { return sentence }
            let terms = cleanupSelection.terms
            let (processor, _) = postProcessor(request, terms: terms, timeout: stop ? PostProcessor.stopTimeout : PostProcessor.timeout)
            let resolved = resolveLanguage(spoken, text: sentence.text, id: id)
            let text = Py.strip(Cleanup.cleanTranscript(sentence.text, language: resolved, rules: rules))
            ReviewTrace.record("fillerRules", kind: "deterministic", ["input": sentence.text, "output": text])
            sentence.outcome = processor.map { clean($0, text, language: resolved, before: context.suffix(Worker.contextSentences).joined(separator: " "),
                                                    request: request) }
                ?? PostOutcome(text: text, status: .skipped, reason: "unavailable", seconds: 0)
            return sentence
        }
        // Edits: whether the model has seen a sentence (the stop sends it alone, not with unseen ones).
        // A tail pass asks with its own mapping, so it resolves each sentence's language as the stop does.
        let seen: (String) -> Bool = { [self] raw in
            guard polishing else { return false }
            return dictationEdits.seen(raw, id: request["requestId"] as? String ?? "", disposable: runningTail,
                                       resolve: { self.resolveLanguage(spoken, text: $0, id: id) },
                                       clean: { Cleanup.cleanTranscript($0, language: $1, rules: rules) })
        }
        if tailPass {
            // Disposable: ends for the stop, other work and new speech, and answers nothing. On
            // this Mac only: a server call cannot be ended, and the stop would wait for it.
            guard windowed, !tailEnded(id), !server.mayUseServer, !server.isReady else { return }
            let cut = (request["cutSample"] as? NSNumber)?.intValue ?? 0
            let ended = { self.tailEnded(id) }
            CleanupInterrupt.check = ended
            defer { CleanupInterrupt.check = nil }
            // With edits, a cleanup call adds to the dictation's edits: only the stop may make it.
            let ahead = polishing && !Cleaner.editsDefault && cleaner != nil
            // "auto": a cleanup call can settle the dictation's language. The stop must find it as it was.
            let detected = detectedLanguages[id]
            defer { detectedLanguages[id] = detected }
            var speechAfter: ((Int) -> Double)?
            try window.prepareTail(request, cut: cut, settings: tailSettings(request, spoken: spoken, id: id), read: live, transcribe: { samples in
                try decode(samples, liveWindow: self.window, boundaryStop: ended).text
            }, settle: ahead ? settle : nil, seen: seen, heard: { from in
                if speechAfter == nil, let all = try? live(0, cut) { speechAfter = SpeechActivity.speechAfter(all.map { Float($0) / 32768 }) }
                return speechAfter?(from) ?? .infinity
            }, interrupted: ended)
            return
        }
        if action == "preparePause", windowed {
            let id = request["requestId"] as? String ?? ""
            // After the stop, a pass would only delay it: the stop transcribes the open window anyway.
            if !stopArrived(id) {
                let cut = (request["cutSample"] as? NSNumber)?.intValue ?? 0
                let end = Int((((request["endSeconds"] as? NSNumber)?.doubleValue ?? 0) * 16000).rounded())
                let own = request["selfPass"] as? Bool == true
                try window.update(request, cut: cut, end: end, hard: !sentenceCut, read: live, transcribe: raw, settle: settle,
                                  own: own, interrupted: { self.stopArrived(id) }, boundaryTranscribe: { samples in
                    let decoded = try decode(samples, boundaryStop: { self.stopArrived(id) })
                    if !decoded.text.isEmpty || evidence == nil { evidence = decoded }
                    return decoded.text
                })
                // The layout pass reads the newly finished sentences while the user still talks.
                if !stopArrived(id) { _ = layOut(request, id, window.committed.map(\.final)) }
                // The self-pass trigger counts speech after this pass (a hint's request is the one it reuses).
                selfLock.lock()
                if own {
                    if selfState?.id == id { selfState?.end = window.passEnd; selfState?.prepared = false }
                } else {
                    var request = request
                    for field in ["cutSample", "endSeconds", "sentenceCut"] { request[field] = nil }
                    let same = selfState?.id == id
                    selfState = (id, request, window.passEnd, same ? selfState!.checked : 0, same ? selfState!.running : false, server.mayUseServer)
                }
                selfLock.unlock()
                // Operator Dev's Stream text setting asks for the words so far. The paste at the
                // stop is still the one full transcript.
                if request["stream"] as? Bool == true {
                    let text = window.preview
                    if !text.isEmpty {
                        out.emit("streamText", ["requestId": request["requestId"] ?? NSNull(), "text": text])
                    }
                }
            }
            if request["selfPass"] as? Bool == true { return }
            out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(), "preparedSeconds": Double(window.start) / 16000,
                                    "segments": window.committed.count])
            return
        }
        // Sentence gaps never cut Whisper's audio; with OPERATOR_LIVE_WINDOW=off
        // Cohere's parts are cut there as before (measurements).
        if action == "preparePause", sentenceCut, Worker.liveWindow {
            out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(),
                                    "preparedSeconds": Double(pauseCache.offset) / 16000, "segments": pauseCache.parts.count])
            return
        }
        if action == "preparePause" {
            try pauseCache.prepare(request, read: live, decode: { try decode($0) }, polish: polishing ? polish : nil)
            out.emit("pauseReady", ["requestId": request["requestId"] ?? NSNull(),
                                    "preparedSeconds": Double(pauseCache.offset) / 16000, "segments": pauseCache.parts.count])
            return
        }
        var pauseStats: [String: Any] = ["segments": 0, "preparedSeconds": 0]
        var prepared: (Decoded, [String: Any], [PostOutcome]?)?
        // Parts already cleaned while recording; the rest is cleaned now, at the stop.
        var polishedEarlier = pauseCache.polished.count
        var succeeded = false
        defer { finishDictation(request["requestId"], succeeded: succeeded) }
        if (request["pauseTranscription"] as? Bool) == true, let recorded {
            do {
                prepared = try pauseCache.finish(request, read: { start, _ in Array(recorded[min(start, recorded.count)...]) }, decode: { try decode($0) },
                                                 polish: polishing ? polish : nil)
            } catch {
                ReviewTrace.record("pauseFallback", kind: "routing", status: "failed", ["reason": "Pause preparation failed; retained attempts are not final output"])
                // The complete recording remains the source of truth on failure.
                try? FileHandle.standardError.write(contentsOf: Data("operator-stt: pause transcription failed: \(error)\n".utf8))
            }
        }
        pauseCache.clear()
        var recognition: String?
        var recognitionSource = "unavailable"
        var result: Decoded
        var outcomes: [PostOutcome]?
        var joined = false
        if windowed, (request["pauseTranscription"] as? Bool) == true, let recorded {
            do {
                let (sentences, before, stats) = try window.finish(
                    request, read: { start, _ in Array(recorded[min(start, recorded.count)...]) }, transcribe: raw, settle: settle, seen: seen,
                    tailSettings: TailPrep.enabled ? tailSettings(request, spoken: spoken, id: id) : nil)
                recognition = Sentences.join(sentences.map(\.raw))
                recognitionSource = "live sentences after loop suppression and stitching; exact model calls are in stage evidence"
                let joinedText = Sentences.join(sentences.map(\.text))
                let finalLanguage = resolveLanguage(spoken, text: joinedText, id: id)
                let base = evidence ?? Decoded(text: "", duration: 0, vocabulary: [], info: ContextInfo(tokens: 0, promptTokens: 0, reason: "silent_audio"),
                                               language: finalLanguage)
                let decoded = Decoded(text: Py.strip(Cleanup.cleanTranscript(joinedText, language: finalLanguage, rules: rules)),
                                      duration: Double(recorded.count) / 16000, vocabulary: [], info: base.info, language: finalLanguage)
                prepared = (decoded, stats, polishing ? sentences.map { $0.outcome ?? PostOutcome(text: $0.text, status: .skipped, reason: "unavailable", seconds: 0) } : nil)
                polishedEarlier = before
                joined = true
            } catch {
                ReviewTrace.record("liveFallback", kind: "routing", status: "failed", ["reason": "Live window failed; fallback follows"])
                try? FileHandle.standardError.write(contentsOf: Data("operator-stt: live transcription failed: \(error)\n".utf8))
            }
            window.clear()
        }
        if let transcript = external {
            let language = resolveLanguage(language, text: transcript, id: id)
            let clean = Py.strip(Cleanup.cleanTranscript(transcript, language: language, rules: rules))
            result = Decoded(text: clean, duration: Double(request["samples"] as? Int ?? 0) / 16000, vocabulary: [],
                             info: ContextInfo(tokens: 0, promptTokens: 0, reason: "openai"), language: language)
            recognition = transcript
            recognitionSource = "OpenAI GPT Transcribe"
            ReviewTrace.record("recognition", kind: "call", ["model": model, "output": transcript])
        } else if let (decoded, stats, polished) = prepared {
            result = decoded
            let finalLanguage = resolveLanguage(decoded.language, text: decoded.text, id: id)
            result.language = finalLanguage
            result.text = Py.strip(Cleanup.cleanTranscript(decoded.text, language: finalLanguage, rules: rules))
            pauseStats = stats
            outcomes = polished
        } else {
            result = try transcribe(path: request["path"], language: spoken, dictionary: request["dictionary"] ?? [Any](),
                                    context: request["context"] ?? "", samples: recorded, cleanup: request["cleanupEnabled"] as? Bool ?? true,
                                    beamSize: beamSize, alternatives: alternatives)
        }
        if recognition == nil {
            recognition = result.text
            recognitionSource = "speech text after deterministic rules; exact model calls are in stage evidence"
        }
        ReviewTrace.record("recognitionAssembly", kind: "deterministic", ["output": recognition ?? "", "source": recognitionSource,
            "path": joined ? "live-window" : prepared == nil ? "whole-recording" : "pause-parts"])
        // Post-processing: one call for a dictation without prepared parts; with parts, only the
        // tail was cleaned now. The transcript without model cleanup stays as `original`.
        var cleanup: [String: Any]?
        let (processor, postKey) = postProcessor(request, terms: cleanupSelection.terms, timeout: limit)
        if postKey == nil {
            ReviewTrace.record("cleanup", kind: "call", status: "skipped", ["reason": "Cleanup disabled"])
        }
        if let postKey {
            var parts = outcomes
            var earlier = outcomes == nil ? 0 : polishedEarlier
            if parts == nil, let processor, !result.text.isEmpty {
                parts = [clean(processor, result.text, language: result.language, alternatives: result.alternatives, request: request)]
                earlier = 0
            }
            // Edits: global edits found later apply to text cleaned before them.
            var mapping: EditMapping?
            if let edits, edits.id == request["requestId"] as? String, parts != nil {
                mapping = edits.map
                parts = parts!.map { PostProcessor.rerender($0, mapping: edits.map) }
            }
            if let parts {
                cleanup = PostProcessor.finish(&result.text, parts: parts, earlier: earlier, joined: joined)
                cleanup!["model"] = postKey
                if let mapping {
                    cleanup!["editCalls"] = mapping.calls
                    cleanup!["editReuses"] = mapping.reused
                    cleanup!["editSkips"] = mapping.skipped
                }
                // Operator Dev's layout: the sentences after the last pass, then the laid-out text when it keeps the words.
                let layoutStarted = ProcessInfo.processInfo.systemUptime
                if let id = request["requestId"] as? String, let state = layOut(request, id, parts.map(\.text)) {
                    let laid = state.text
                    cleanup!["layout"] = ["calls": state.calls, "seconds": state.seconds, "rejected": state.rejected,
                                          "stopSeconds": ProcessInfo.processInfo.systemUptime - layoutStarted]
                    if laid != result.text, Layout.sameWords(input: result.text, output: laid, language: result.language) {
                        if cleanup!["original"] == nil { cleanup!["original"] = result.text }
                        if ["cleaned", "unchanged"].contains(cleanup!["status"] as? String ?? "") {
                            cleanup!["status"] = PostOutcome.Status.cleaned.rawValue
                        }
                        result.text = laid
                    }
                    if ["cleaned", "unchanged"].contains(cleanup!["status"] as? String ?? "") {
                        if state.rejected > 0 { cleanup!["status"] = PostOutcome.Status.kept.rawValue }
                    }
                    self.layout = nil
                }
            } else {
                cleanup = ["model": postKey, "status": result.text.isEmpty ? "skipped" : "unavailable"]
                ReviewTrace.record("cleanup", kind: "call", status: result.text.isEmpty ? "skipped" : "unavailable", ["model": postKey])
            }
        }
        // Also covers an unavailable model: never restore words removed mechanically.
        if Cleaner.profanityFilterDefault, postKey != nil {
            let filterLang = resolveLanguage(result.language, text: result.text, id: id)
            let filtered = ProfanityFilter.clean(result.text, language: filterLang, terms: dictionaryWords(request) + cleanupSelection.terms)
            if filtered != result.text {
                if cleanup?["original"] == nil { cleanup?["original"] = result.text }
                result.text = filtered
            }
        }
        if var summary = cleanup {
            cleanupDiagnostics.annotate(&summary, request: id)
            cleanup = summary
        }
        // Settings reports the Qwen reference, never Whisper's smaller speech prompt.
        var info = (result.info.reason == "silent_audio" ? result.info : cleanupSelection.info).json
        info["source"] = request["contextSource"] ?? "Not provided"
        let captured = request["context"] ?? ""
        info["capturedText"] = String(Array((captured as? String ?? String(Vocabulary.pythonStr(captured))).unicodeScalars.prefix(8000)))
        var routeFields: [String: Any] = [:]
        // The language the speech model used, and how it was chosen.
        if let activeRoute { routeFields = ["route": activeRoute.json] }
        // Settings → Operator server: which side ran this dictation's model calls.
        if server.mayUseServer || serverUse.contains(where: { $0.id == id }) {
            let use = serverUse.last { $0.id == id }?.use ?? ServerUse()
            var fields: [String: Any] = ["calls": use.server, "localCalls": use.local]
            if let name = server.name { fields["name"] = name }
            if let fallback = use.fallback { fields["fallback"] = fallback }
            routeFields["server"] = fields
        }
        // One line per dictation: where the time after the stop went (a stop is
        // sometimes slow with the Operator server).
        var workerStopSeconds: Double?
        if action == "transcribe", request["selfPass"] == nil {
            stopLock.lock(); let received = stopReceived.removeValue(forKey: id); stopLock.unlock()
            let waited = received.map { started > $0 ? Double(started - $0) / 1e9 : 0 } ?? 0
            if let received { workerStopSeconds = Double(DispatchTime.now().uptimeNanoseconds - received) / 1e9 }
            let transcribe = pauseStats["stopTranscribeSeconds"] as? Double ?? 0
            let rewrite = (cleanup?["stopSeconds"] as? Double ?? 0) + ((cleanup?["layout"] as? [String: Any])?["stopSeconds"] as? Double ?? 0)
            let use = serverUse.last { $0.id == id }?.use
            let line = String(format: "stop %@: %.2f s after the stop: waited %.2f s for running work, transcribe %.2f s, cleanup %.2f s, other %.2f s (%@)\n",
                              id, waited + seconds(), waited, transcribe, rewrite, max(0, seconds() - transcribe - rewrite),
                              use.map { "server \($0.server), local \($0.local)" } ?? "local")
            try? FileHandle.standardError.write(contentsOf: Data(("operator-stt: " + line).utf8))
        }
        succeeded = true
        out.emit("result", [
            "model": model, "text": result.text, "duration": result.duration, "seconds": seconds(),
            "requestId": request["requestId"] ?? NSNull(), "vocabulary": result.vocabulary, "screenContext": info,
            "pauseTranscription": pauseStats, "language": result.language, "runtime": "swift",
            "recognition": recognition as Any? ?? NSNull(), "recognitionSource": recognitionSource,
            "workerStopSeconds": workerStopSeconds as Any? ?? NSNull(),
        ].merging(cleanup.map { ["cleanup": $0] } ?? [:]) { $1 }.merging(routeFields) { $1 }.merging(printFields) { $1 })
    }
}
