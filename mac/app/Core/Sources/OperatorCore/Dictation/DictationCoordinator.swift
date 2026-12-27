import Foundation
import Observation

/// Coordinates dictation between the keyboard, the Local API, the two helpers and the transcript
/// store: a port of src/App.tsx's coordinator (start, run, cancel, the `worker` event handler,
/// request IDs, completion waiters, `stopAfterArm`, `waitingAudio`, up to three speech worker
/// restarts per recording, pause transcription, Stream text, layout, the paste and Return
/// handshake, `releaseAudio`, and the model load order load → loadCleanup). The
/// observable properties drive the status card and the recording overlay.
///
/// Everything runs on the main actor. Helper events arrive through `handle(_:)` (or `consume`);
/// requests leave through the injected `HelperChannel`.
@MainActor
@Observable
public final class DictationCoordinator {
    // MARK: Observable state (the status card, the panel, Settings)

    public internal(set) var status: DictationPhase = .idle
    public internal(set) var message = "Ready when you are."
    public internal(set) var error = ""
    /// The speech model the worker has loaded.
    /// The models stay loaded until the app quits.
    public internal(set) var loaded: String?
    /// 0–1 while the speech worker downloads the model (first launch).
    public internal(set) var downloadProgress: Double?
    /// Words so far while recording, when Stream text is on.
    public internal(set) var liveText = ""
    public internal(set) var pausePreparedSeconds: Double = 0
    public internal(set) var lastPauseTranscription: HelperJSON?
    /// The last dictation's language route (`/status` lastRoute).
    public internal(set) var lastRoute: HelperJSON?
    /// The matching result's screen-context evidence (counts; text only in memory).
    public internal(set) var lastScreenContext: HelperJSON?
    public internal(set) var lastNavigationContext: HelperJSON?
    public internal(set) var lastInputDevice: DictationInputDevice?
    /// The last command's outcome ("success: …").
    public internal(set) var lastNavigation: String?
    /// When the last recording was cancelled.
    public internal(set) var cancelledAt: Date?
    public internal(set) var permissions = DictationPermissions()
    public internal(set) var microphones: [DictationMicrophone] = []
    public internal(set) var defaultMicrophone = ""
    public internal(set) var workerFailed: WorkerFailure?
    public internal(set) var cleanupState: CleanupModelState?
    public internal(set) var cleanupCounts = CleanupCounts()
    @ObservationIgnored public var openAIClient: OpenAIClient?
    @ObservationIgnored public var openAIAudio = OpenAIAudio()
    public var openAINotice: String?
    public internal(set) var serverStatus: ServerConnectionStatus?
    public internal(set) var serverTest: ServerTestState?
    /// The recording overlay: its phase, words and presentation, with the latest meter level.
    /// Reading it observes only `overlayShown`, so the meter's 20 ms levels never invalidate a view
    /// or the menu-bar icon that follows the phase. Levels reach the bars through `onLevel`.
    public var overlay: OverlayState {
        var state = overlayShown
        state.level = overlayMachine.state.level
        state.bands = overlayMachine.state.bands
        return state
    }
    /// The observed part of `overlay`: changes with the phase, the words or a new presentation.
    private(set) var overlayShown = OverlayState()
    /// Each meter level while recording, on the main actor (the overlay's voice bars).
    @ObservationIgnored public var onLevel: (@MainActor (OverlayState) -> Void)?
    /// The current recording is a voice command.
    public internal(set) var commandMode = false

    /// The settings in use. Changes take effect as React's effects did (server, cleanup model,
    /// microphone, screen context).
    public var settings: DictationSettings {
        didSet { settingsChanged(from: oldValue) }
    }

    // MARK: Collaborators

    @ObservationIgnored public let product: DictationProduct
    @ObservationIgnored let channel: HelperChannel
    @ObservationIgnored let clock: DictationClock
    @ObservationIgnored let keys: PasteKeySending
    @ObservationIgnored let runs: DictationRunSink
    @ObservationIgnored let statusSink: DictationStatusSink?
    @ObservationIgnored let words: DictationWordSource
    @ObservationIgnored let uploader: DictationTranscriptUploading?
    @ObservationIgnored public weak var commandRouter: CommandRouter?

    // MARK: Coordination state (React refs)

    /// One recording, from arming to its paste (React's `pending.current`).
    final class Job {
        let id: String
        var snapshot = DictationSettings()
        var decision: (app: DecisionApp?, appTerms: [String]?)?
        var details: [String: DictionaryDetail]?
        var remote: OpenAIRecording?
        var recognition: Task<Void, Never>?
        var deadline: (any DictationTimer)?
        var openAITranscript: String?
        var fallback: OpenAIError?
        var processingFinal = false
        var uploadAllowed = false
        var paste: Bool
        var navigate: Bool
        /// Finished with Return: Return is pressed once the paste lands (operator-native).
        var submit = false
        var navigationContext: HelperJSON?
        var resultHandled = false
        var pauseTranscription = false
        var pauseFailed = false
        /// The cleanup model for this dictation (never for commands).
        var postProcessing: String?
        var alternatives = false
        var termFix = false
        var dictionary: [String] = []
        var language: String
        let cleanupEnabled: Bool
        let abbreviateUnits: Bool
        let spokenPunctuation: Bool
        var profanityFilter = false
        /// The recording being transcribed, to send again after a speech worker restart.
        var audio: RecordedAudio?
        var restarts = 0
        /// When operator-native reported the recording: a long one is kept when cancelled.
        var recordingAt: Date?
        /// Cancelled after `keepCancelledSeconds`: transcribed into the history, not pasted.
        var keptCancelled = false
        /// A calibration take: its transcript goes to the calibration only (never routed, pasted or kept).
        var calibrate = false
        /// The take's print folder (`room-<slug>` or `app-<bundle id>`).
        var keepPrint: String?
        /// A caller session (`/dictate/start {"session"}`): never pasted, answered by this ID.
        var session: String?
        /// A finishing session's audio waits for the model.
        var queued = false
        /// The stop request the worker prepares for (`prepareTail`), to send it again only when it
        /// changes, and the newest screen context to prepare with.
        var tailRequest: SpeechRequest.Transcribe?
        var tailContext: (text: String, source: String?) = ("", nil)
        init(id: String, paste: Bool, navigate: Bool, language: String, abbreviateUnits: Bool = false,
             spokenPunctuation: Bool = false, cleanupEnabled: Bool = true) {
            self.id = id; self.paste = paste; self.navigate = navigate; self.language = language
            self.cleanupEnabled = cleanupEnabled
            self.abbreviateUnits = abbreviateUnits
            self.spokenPunctuation = spokenPunctuation
        }

        /// Whether the deterministic formatter runs (Abbreviate units or Spoken punctuation).
        var formats: Bool { (abbreviateUnits || spokenPunctuation) && !navigate && !calibrate }

        func formatted(_ text: String) -> String {
            formats ? UnitSymbols.format(text, units: abbreviateUnits, spokenPunctuation: spokenPunctuation) : text
        }
    }

    /// A finished recording, `samples` long, kept in memory by both helpers under the request ID.
    struct RecordedAudio: Equatable {
        var samples: Int
        var context: String?
        var contextSource: String?
        var speechEnd: Int?
    }

    struct Waiter {
        var timer: any DictationTimer
        var reply: (DictationControlResult) -> Void
    }

    /// The recording, or the dictation without a session until its paste (React's `pending.current`).
    @ObservationIgnored var pending: Job?
    /// Caller sessions whose recording ended, until their transcript is final.
    @ObservationIgnored var finishing: [Job] = []
    @ObservationIgnored var sessions: [String: CallerSession] = [:]
    @ObservationIgnored var sessionWaiters: [Int: (session: String, waiter: Waiter)] = [:]
    @ObservationIgnored var modelLoading = false
    @ObservationIgnored var waitingAudio: RecordedAudio?
    @ObservationIgnored var pauseInFlight: String?
    @ObservationIgnored var pauseWaiting: HelperEvent?
    @ObservationIgnored var stopAfterArm = false
    @ObservationIgnored var recordingSession = false
    @ObservationIgnored var pastePending: String?
    /// The paste operator-native may report a correction for, and the run it came from. Only the
    /// newest paste is watched.
    @ObservationIgnored var watchedPaste: (requestId: String, runId: String)?
    @ObservationIgnored var activeCommand = false
    @ObservationIgnored private var quitCompletion: (() -> Void)?
    public private(set) var isQuitting = false
    @ObservationIgnored private var waiters: [Int: Waiter] = [:]
    @ObservationIgnored var nextWaiter = 0
    @ObservationIgnored var overlayMachine = OverlayMachine()
    @ObservationIgnored private var overlayTimer: (any DictationTimer)?
    @ObservationIgnored private var serverTestTimer: (any DictationTimer)?
    @ObservationIgnored private var publishedStatus: DictationStatus?
    @ObservationIgnored private var publishedActivation: DictationActivation?
    @ObservationIgnored var newID: () -> String
    /// The calibration take in progress (`DictationCoordinator+Commands.swift`).
    @ObservationIgnored var calibration: CalibrationTake?

    public init(channel: HelperChannel, clock: DictationClock = SystemDictationClock(), keys: PasteKeySending, runs: DictationRunSink,
                words: DictationWordSource, statusSink: DictationStatusSink? = nil, uploader: DictationTranscriptUploading? = nil,
                commandRouter: CommandRouter? = nil, settings: DictationSettings = DictationSettings(), product: DictationProduct = .standard,
                makeID: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.channel = channel; self.clock = clock; self.keys = keys; self.runs = runs; self.words = words
        self.statusSink = statusSink; self.uploader = uploader; self.commandRouter = commandRouter
        self.settings = settings; self.product = product; self.newID = makeID
    }

    // MARK: Derived state

    /// The speech model the coordinator loads.
    public var selected: String { settings.speechModel }
    public var isBusy: Bool { status.isBusy }
    /// A recording waits for the model before it is transcribed (`/status` queued).
    public var isQueued: Bool { waitingAudio != nil }
    /// A recording is in progress, from arming until its result (or its paste) is handled.
    public var hasActiveRecording: Bool { pending != nil }

    /// The status card's title.
    public var statusTitle: String {
        switch status {
        case .recording: commandMode ? "Listening for a command" : "Listening"
        case .arming: "Opening microphone"
        case .loading: "Getting ready"
        case .transcribing: commandMode ? "Working on it" : "Writing"
        case .idle, .ready: "Ready"
        }
    }

    /// The status card's hint line.
    public var statusHint: DictationStatusHint {
        if status == .loading { return .loading(message) }
        if isBusy { return .escapeToCancel }
        return .shortcut
    }

    /// The status card shows a progress bar (determinate with `downloadProgress`) instead of voice bars.
    public var showsProgress: Bool { status == .loading }

    // MARK: Lifecycle

    /// Stop accepting work. Short recordings and commands follow Cancel; a long recording or
    /// an already running transcription finishes into history before the helpers may stop.
    /// No forced paste or Return is introduced by quitting.
    public func prepareToQuit(_ completion: @escaping () -> Void) {
        guard !isQuitting else { return }
        isQuitting = true
        quitCompletion = completion
        if status.isCapturing || pending?.navigate == true || activeCommand {
            cancel(reason: "quit")
        }
        if let job = pending { job.paste = false; job.submit = false }
        // A session whose recording never reached the speech worker cannot finish.
        for job in finishing where job.audio == nil { endSession(job, .failed("Operator is quitting")) }
        if let id = pastePending {
            send(.cancelPaste(.init(requestId: id)))
            runs.setDelivery(.notPasted, forRun: id)
            pastePending = nil
            finishWaiters(.failed(409, "Operator is quitting; the transcript is in history"))
        }
        stateChanged()
    }

    /// The window's first appearance: ping operator-native and load the models (React's mount effect).
    public func launch() {
        send(NativeRequest.ping)
        load()
        stateChanged()
    }

    /// The main window gained focus: refresh the permissions and the microphone list.
    public func refreshPermissions() {
        send(.checkPermissions)
        send(.microphones)
    }

    /// The keyboard's permission state (Rust `keyboardPermissions` / `keyboard_status`).
    public func updateKeyboardPermissions(accessibility: Bool, hotkey: Bool, secureInput: Bool) {
        permissions.accessibility = accessibility
        permissions.hotkey = hotkey
        permissions.secureInput = secureInput
        stateChanged()
    }

    /// "Allow microphone".
    public func requestMicrophonePermission() { send(.permissions) }
    /// Settings → Screen context → screen recording permission.
    public func requestScreenPermission() { send(.screenPermission) }
    /// Copies text to the clipboard through operator-native (it answers `copied`).
    public func copy(_ text: String) { send(.copy(.init(text: text))) }

    /// Consumes a helper event stream until it ends.
    public func consume(_ events: AsyncStream<HelperEvent>) async {
        for await event in events { handle(event) }
    }

    // MARK: Requests to the helpers

    /// Sends a request; on failure ends the recording as React's `send` did.
    @discardableResult
    func send(_ request: NativeRequest) -> Bool { send(.native, line: Self.line(request)) }
    @discardableResult
    func send(_ request: SpeechRequest) -> Bool { send(.speech, line: Self.line(request)) }

    /// Optional work: a failure changes nothing (React's `invoke("send").catch(() => {})`).
    @discardableResult
    func trySend(_ request: SpeechRequest) -> Bool {
        do { try channel.send(.speech, line: Self.line(request)); return true } catch { return false }
    }

    @discardableResult
    func trySend(_ request: NativeRequest) -> Bool {
        do { try channel.send(.native, line: Self.line(request)); return true } catch { return false }
    }

    private static func line<Request: Encodable>(_ request: Request) -> String {
        // The request types always encode.
        (try? HelperLine.encode(request)) ?? "{}"
    }

    private func send(_ engine: HelperEngine, line: String) -> Bool {
        do {
            try channel.send(engine, line: line)
            return true
        } catch {
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            endPendingSession(.failed(text))
            pending = nil
            waitingAudio = nil
            if engine != .native && status.isCapturing {
                send(.cancel(.init(reason: "could not reach the \(engine == .speech ? "speech engine" : "helper")")))
            }
            finishWaiters(.failed(500, text))
            if recordingSession {
                recordingSession = false
                // Avoid retrying a failed native helper just to show its error overlay.
                if engine != .native { send(.feedback(.init(state: .error))) }
            }
            self.error = text
            status = loaded == selected ? .ready : .idle
            return false
        }
    }

    // MARK: Models

    /// Loads the required speech models, then the cleanup model.
    @discardableResult
    func load(reloadCleanup: Bool = true) -> Bool {
        guard !modelLoading else { return true }
        modelLoading = true
        // A worker restart during a recording or transcription reloads without changing the state.
        if status.isArmable {
            status = .loading
            message = "Preparing \(product.speechModelName)…"
            error = ""
        }
        loaded = nil
        downloadProgress = nil
        guard send(.load(.init(model: selected, detector: settings.languageDetector, server: settings.server.command, voiceCommands: settings.voiceCommands,
                               cohereBackend: settings.cohereBackend))) else {
            modelLoading = false
            return false
        }
        // A (re)started speech worker has no cleanup model yet.
        if reloadCleanup && settings.postProcessingOn { loadCleanup(settings.postProcessing) }
        return true
    }

    var cleanupLoadID: String?

    func loadCleanup(_ model: String, rewrite: Bool? = nil) {
        if model == "none" {
            cleanupState = nil
            send(.unloadCleanup)
            return
        }
        if cleanupState?.model != model || cleanupState?.state == .error { cleanupState = CleanupModelState(model: model, state: .loading) }
        // Qwen's Dictionary decisions read the dictation's earlier sentences, or Qwen rewrites each sentence.
        send(.loadCleanup(.init(model: model, decisionContext: true, rewrite: rewrite ?? settings.rewrite, requestId: cleanupLoadID,
                               profanityFilter: settings.filtersProfanity ? true : nil, cleanupBackend: settings.cleanupBackend)))
    }

    /// Set up → the speech model's Retry.
    public func retryModel() {
        error = ""
        load()
        stateChanged()
    }

    /// Set up → the cleanup model's Retry.
    public func retryCleanup() {
        loadCleanup(settings.postProcessing)
        stateChanged()
    }

    /// The notice's Retry after the supervisor gave up on a helper.
    public func retryWorker() {
        guard let failed = workerFailed else { return }
        workerFailed = nil
        error = ""
        do { try channel.retry(failed.engine) } catch {
            workerFailed = failed
            self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        stateChanged()
    }

    // MARK: Recording

    /// Starts a recording. `hotkeyRequest`: the event tap already sent `record` with this ID (the
    /// fast path); it is adopted, or cancelled when a recording cannot start.
    func start(fromHotkey: Bool = false, paste: Bool? = nil, allowNavigation: Bool = false, hotkeyRequest: String? = nil, session: String? = nil) {
        guard status.isArmable else {
            if let hotkeyRequest { send(.cancel(.init(requestId: hotkeyRequest))) }
            return
        }
        let navigate = fromHotkey && allowNavigation && commandRouter?.isEnabled == true
        let job = Job(id: hotkeyRequest ?? newID(), paste: fromHotkey && (paste ?? settings.autoPaste), navigate: navigate, language: settings.language, abbreviateUnits: settings.abbreviateUnits, spokenPunctuation: settings.spokenPunctuation, cleanupEnabled: settings.cleanupEnabled)
        job.profanityFilter = !navigate && settings.filtersProfanity
        job.snapshot = settings
        job.uploadAllowed = settings.server.uploadsTranscripts
        if settings.openAI && !navigate {
            job.remote = openAIAudio.start(job.id)
            openAINotice = nil
        }
        job.session = session
        job.pauseTranscription = settings.pauseTranscription && !navigate && job.remote == nil
        if !navigate && settings.postProcessingOn {
            job.postProcessing = settings.postProcessing
            job.alternatives = settings.whisperAlternatives
        }
        job.termFix = !navigate && settings.postProcessingOn && settings.termFix
        // Global words until the recording event names the app.
        job.dictionary = settings.dictionaryEnabled ? words.recordingWords(appId: nil) : []
        let needsModel = loaded != selected && !modelLoading
        recordingSession = true
        if hotkeyRequest == nil { send(.feedback(.init(state: .arming))) }
        pending = job
        commandMode = navigate
        pauseInFlight = nil
        pauseWaiting = nil
        stopAfterArm = false
        status = .arming
        error = ""
        message = "Opening microphone…"
        pausePreparedSeconds = 0
        // The model loads while the microphone records. A load that cannot be sent ends this
        // recording (send's failure path cancels the capture).
        if job.remote == nil && needsModel && !load() { return }
        if hotkeyRequest != nil {
            if job.remote != nil { send(.replayAudio) }
            return
        }
        send(.record(.init(sounds: settings.recordingSounds, microphone: settings.microphone, screenContext: settings.screenContext,
                           pauseTranscription: job.pauseTranscription || job.remote != nil, requestId: job.id, retainRecording: !job.navigate && !job.calibrate)))
    }

    /// `stopSent`: the keyboard thread's fast stop already wrote `stop` to operator-native.
    func stopRecording(stopSent: Bool = false) {
        if status == .arming {
            stopAfterArm = true
        } else if status == .recording {
            status = .transcribing
            message = "Finishing recording…"
            if !stopSent { send(.stop) }
            if let job = pending, job.session != nil { detach(job) }
        }
    }

    /// A keyboard gesture (`requestId`: the fast path's recording, when the event tap started one;
    /// `stopSent`: the fast stop path already wrote `stop` to operator-native).
    public func gesture(_ gesture: DictationGesture, requestId: String? = nil, stopSent: Bool = false) {
        defer { stateChanged() }
        guard !isQuitting else {
            if let requestId { send(.cancel(.init(requestId: requestId))) }
            return
        }
        switch gesture {
        case .escape:
            cancelFromEscape()
        case .holdCancel:
            // Another key while holding the shortcut: drop the recording.
            if status.isCapturing && pending?.navigate != true { cancel(reason: "another key during the hold") }
        case .submit:
            // Return finishes a dictation and sends it (Return after the paste).
            guard status.isCapturing, let job = pending, job.session == nil else { return }
            if !job.navigate { job.submit = true }
            stopRecording(stopSent: stopSent)
        default:
            if status.isCapturing && [.single, .command, .holdEnd, .toggle].contains(gesture) {
                if let requestId { send(.cancel(.init(requestId: requestId))) }
                stopRecording(stopSent: stopSent)
            } else if gesture == .command, let router = commandRouter {
                if router.isEnabled { start(fromHotkey: true, allowNavigation: true, hotkeyRequest: requestId) }
                else { message = "Enable voice commands in Settings to use this shortcut." }
            } else if gesture == .double || gesture == .holdStart || gesture == .toggle {
                start(fromHotkey: true, hotkeyRequest: requestId)
            } else if gesture == .single && (status == .ready || status == .idle) {
                if let hint = settings.shortcutStartHint { message = "\(hint) to start." }
            } else if let requestId {
                send(.cancel(.init(requestId: requestId)))
            }
        }
    }

    /// The Local API's dictation routes other than `/dictate-stop` (React's `remoteControl`).
    public func control(_ action: DictationControlAction, paste: Bool? = nil) -> DictationControlResult {
        defer { stateChanged() }
        guard !isQuitting else { return .failed(503, "Operator is quitting") }
        let current = status
        // Annotator closes its comment panel with this; it never pastes.
        if action == .cancel {
            guard pending != nil else { return .init(code: 200, action: "unchanged", status: current.rawValue) }
            cancel(reason: "api")
            return .init(code: 202, action: "cancel", status: status.rawValue)
        }
        let active = current.isCapturing
        if action == .stop || (action == .toggle && active) {
            stopRecording()
            return .init(code: 202, action: "stop", status: status.rawValue)
        }
        if active { return .init(code: 200, action: "unchanged", status: current.rawValue) }
        guard current.isArmable else { return .init(code: 409, status: current.rawValue, error: "\(ProductIdentity.localAPIProductName) is busy") }
        start(fromHotkey: true, paste: paste)
        return .init(code: 202, action: "start", status: status.rawValue)
    }

    /// `/dictate-stop`: stop (or join the transcription), force paste, and answer once the paste was
    /// dispatched (200), or with 409/422/500, or 504 after 119 s.
    public func stopAndWait(_ reply: @escaping (DictationControlResult) -> Void) {
        defer { stateChanged() }
        guard !isQuitting else { reply(.failed(503, "Operator is quitting")); return }
        if activeCommand || pending?.navigate == true {
            reply(.failed(409, "A voice command is executing; no dictation paste is pending"))
            return
        }
        guard status.isCapturing || status == .transcribing else {
            reply(.failed(409, "No dictation is active"))
            return
        }
        if let job = pending { job.paste = true; job.navigate = false }
        nextWaiter += 1
        let id = nextWaiter
        let timer = clock.schedule(after: DictationRules.completionTimeout) { [weak self] in
            guard let self, let waiter = self.waiters.removeValue(forKey: id) else { return }
            waiter.reply(.failed(504, "Timed out waiting for transcription and paste"))
        }
        waiters[id] = Waiter(timer: timer, reply: reply)
        stopRecording()
    }

    /// `/dictate-stop` as an async call.
    public func stopAndWait() async -> DictationControlResult {
        await withCheckedContinuation { continuation in stopAndWait { continuation.resume(returning: $0) } }
    }

    func finishWaiters(_ result: DictationControlResult) {
        // Every path that ends a recording without a result (error, cancel) ends a calibration take too.
        endCalibration(error: result.error ?? "Recording ended")
        let current = waiters
        waiters.removeAll()
        for (_, waiter) in current.sorted(by: { $0.key < $1.key }) {
            waiter.timer.cancel()
            waiter.reply(result)
        }
    }

    /// The transcription: now when the model is loaded, else once it is (`waitingAudio`).
    func run(_ audio: RecordedAudio, paste: Bool) {
        guard loaded == selected else {
            waitingAudio = audio
            status = .transcribing
            message = "Preparing model for transcription…"
            // A load that failed during the recording (which went on) is tried again now.
            if !modelLoading { load() }
            return
        }
        waitingAudio = nil
        let job: Job
        if let pending { job = pending } else {
            job = Job(id: newID(), paste: paste, navigate: false, language: settings.language, abbreviateUnits: settings.abbreviateUnits, spokenPunctuation: settings.spokenPunctuation, cleanupEnabled: settings.cleanupEnabled)
            job.profanityFilter = settings.filtersProfanity
            pending = job
        }
        job.paste = paste
        job.audio = audio
        status = .transcribing
        error = ""
        message = "Transcribing with \(product.speechModelName)…"
        transcribe(job, audio)
    }

    func transcribe(_ job: Job, _ audio: RecordedAudio) {
        send(.transcribe(stopRequest(job, samples: audio.samples, context: audio.context ?? "", contextSource: audio.contextSource,
                                     speechEnd: audio.speechEnd)))
    }

    /// The stop's request. `prepareTail` sends the same request without audio, so the worker
    /// prepares with exactly the settings the stop will have.
    func stopRequest(_ job: Job, samples: Int, context: String, contextSource: String?, speechEnd: Int?) -> SpeechRequest.Transcribe {
        let decision = job.decision ?? DictationRules.decisionApp(job.navigationContext, settings: settings, product: product, words: words)
        return .init(
            model: job.openAITranscript == nil ? selected : job.snapshot.openAIMode.model, samples: samples, language: job.language, requestId: job.id,
            context: context, contextSource: contextSource,
            pauseTranscription: job.pauseTranscription,
            postProcessing: job.postProcessing,
            cleanupEnabled: job.navigate ? nil : job.cleanupEnabled,
            alternatives: job.postProcessing != nil && job.alternatives ? true : nil,
            termFix: job.termFix ? true : nil,
            // Commands are also matched by sound against calibrated targets.
            matchPrints: job.navigate && settings.voiceCommands ? true : nil,
            layout: job.postProcessing != nil && DictationRules.wantsLayout(job.navigationContext, settings: job.snapshot, product: product) ? true : nil,
            app: decision.app, appTerms: decision.appTerms,
            // The language when Whisper is unsure at the stop.
            previousLanguage: runs.previousLanguage,
            // Where Silero last heard speech: the worker skips a silent tail after the last pause.
            speechEnd: job.pauseTranscription ? speechEnd : nil,
            keepPrint: job.calibrate ? job.keepPrint : nil,
            dictionary: job.dictionary, dictionaryDetails: dictionaryDetails(job), openAITranscript: job.openAITranscript)
    }

    /// Tail preparation: the worker gets the stop's request while the user is still talking, and
    /// in each short silence does what the stop would do then. It uses that work only when the
    /// stop's request has the same settings, so the request is sent again whenever it changes (the
    /// recording's app and its words, the screen context). Dictations on this Mac with live
    /// transcription only; a stop the worker was not told about is handled as before.
    func prepareTail(_ job: Job, context: String, contextSource: String?) {
        job.tailContext = (context, contextSource)
        guard job.pauseTranscription, !job.navigate, !job.calibrate, job.remote == nil, job.openAITranscript == nil,
              status == .recording, pending === job, loaded != nil, loaded == selected else { return }
        let request = stopRequest(job, samples: 0, context: context, contextSource: contextSource, speechEnd: nil)
        guard request != job.tailRequest else { return }
        if trySend(.prepareTail(request)) { job.tailRequest = request }
    }

    /// The notes and sounds-like variants of the job's words; only Qwen reads them, so none without
    /// post-processing.
    func dictionaryDetails(_ job: Job) -> [String: DictionaryDetail]? {
        guard job.postProcessing != nil, !job.navigate else { return nil }
        let details = job.details ?? words.wordDetails(job.dictionary)
        return details.isEmpty ? nil : details
    }

    /// Post-processing: the worker prefills this dictation's reference line (Dictionary words,
    /// then screen terms once the context is ready) while the user is still talking.
    func prepareCleanup(_ job: Job, context: String) {
        guard let model = job.postProcessing, !job.navigate, loaded != nil, loaded == selected else { return }
        let layout = DictationRules.wantsLayout(job.navigationContext, settings: job.snapshot, product: product)
        trySend(.prepareCleanup(.init(requestId: job.id, postProcessing: model, language: job.language,
                                      dictionary: job.dictionary, context: context, layout: layout ? true : nil)))
    }

    /// The worker routes this recording: Whisper detects the language once it heard enough speech.
    func prepareSpeech(_ job: Job) {
        let allowed = job.snapshot.server.isReady && job.snapshot.server == settings.server && !job.snapshot.openAI
        trySend(.prepareSpeech(.init(requestId: job.id, language: job.language, allowServer: allowed ? true : nil)))
    }

    /// A pause or sentence hint: decode the open window up to its cut. One request at a time.
    func sendPause(_ job: Job, _ hint: HelperEvent) {
        pauseInFlight = job.id
        let decision = job.decision ?? DictationRules.decisionApp(job.navigationContext, settings: settings, product: product, words: words)
        let sent = trySend(.preparePause(.init(
            model: loaded, requestId: job.id, endSeconds: hint.endSeconds, cutSample: hint.cutSample, language: job.language,
            dictionary: job.dictionary, context: hint.context ?? "", contextSource: hint.contextSource,
            postProcessing: job.postProcessing,
            cleanupEnabled: job.navigate ? nil : job.cleanupEnabled,
            alternatives: job.postProcessing != nil && job.alternatives ? true : nil,
            termFix: job.termFix ? true : nil,
            app: decision.app, appTerms: decision.appTerms,
            sentenceCut: hint.sentenceCut ? true : nil,
            stream: settings.streamText ? true : nil,
            layout: job.postProcessing != nil && DictationRules.wantsLayout(job.navigationContext, settings: job.snapshot, product: product) ? true : nil,
            dictionaryDetails: dictionaryDetails(job))))
        if !sent {
            if pending === job { job.pauseFailed = true }
            if pending !== job && pauseInFlight == job.id { pauseInFlight = nil }
        }
    }

    func cancelFromEscape() {
        // Native and local events may both arrive; clearing pending in cancel() makes the second harmless.
        guard let job = pending, job.session == nil, status.isCapturing || (job.navigate && status == .transcribing) else { return }
        cancel(reason: "escape")
    }

    /// Frees a recording's samples in operator-native, which tells the speech worker to free its copy.
    func releaseAudio(_ requestId: String?) {
        if let requestId { send(.releaseAudio(.init(requestId: requestId))) }
    }

    /// The status card's Cancel.
    public func cancel() {
        cancel(reason: "cancel")
        stateChanged()
    }

    /// `reason`: what cancelled, for helpers.log (operator-native notes it with the recording's end).
    func cancel(reason: String) {
        // Once cancellation keeps a long dictation, every Cancel entry point must let it finish.
        if pending?.keptCancelled == true && status == .transcribing { return }
        if pending != nil { cancelledAt = clock.now }
        // Escape is Operator's while it records, in every app: one press must not throw minutes of
        // speech away. A dictation recording for 20 s or more is transcribed into the history
        // instead, never pasted.
        if let keep = pending, !keep.navigate, keep.session == nil, status == .recording, let started = keep.recordingAt,
           clock.now.timeIntervalSince(started) >= DictationRules.keepCancelledSeconds {
            keep.paste = false
            keep.submit = false
            keep.keptCancelled = true
            finishWaiters(.failed(409, "Dictation cancelled; the transcript goes to the history"))
            stopRecording()
            message = "Cancelled: transcribing into the history, not pasting."
            return
        }
        endPendingSession(.cancelled)
        if let job = pending, job.pauseTranscription || job.postProcessing != nil { trySend(.discardPauses(.init(requestId: job.id))) }
        // During a recording operator-native's cancel frees it; afterwards this does.
        if !status.isCapturing { releaseAudio(pending?.id) }
        pauseInFlight = nil
        pauseWaiting = nil
        commandRouter?.cancel()
        activeCommand = false
        let commandOnly = pending?.navigate == true && status == .transcribing
        if let paste = pastePending {
            send(.cancelPaste(.init(requestId: paste)))
            pastePending = nil
        }
        if commandRouter != nil { send(.cancelNavigationWindow(.init())) }
        finishWaiters(.failed(409, "Dictation cancelled"))
        let current = status
        if recordingSession {
            recordingSession = false
            send(.feedback(.init(state: .cancelled)))
        }
        pending = nil
        waitingAudio = nil
        stopAfterArm = false
        if commandOnly {
            status = loaded != nil ? .ready : .idle
            message = "Command cancelled"
            return
        }
        if current.isCapturing {
            send(.cancel(.init(reason: reason)))
            status = loaded != nil ? .ready : modelLoading ? .loading : .idle
            return
        }
        modelLoading = false
        status = .idle
        loaded = nil
        message = "Cancelled. Ready when you are."
        channel.restart(.speech)
    }

    // MARK: Settings

    private func settingsChanged(from old: DictationSettings) {
        if old.watchesCorrections && !settings.watchesCorrections {
            watchedPaste = nil
            trySend(.cancelCorrectionWatch)
        }
        if settings.screenContext && !old.screenContext { send(.prepareScreenContext) }
        if settings.microphone != old.microphone { send(.prepareMicrophone(.init(microphone: settings.microphone))) }
        if settings.openAI != old.openAI || settings.server != old.server {
            for job in finishing + [pending].compactMap({ $0 }) {
                job.uploadAllowed = false
                if !settings.openAI, job.remote != nil, !job.processingFinal {
                    failOpenAI(job, .changed)
                }
            }
            // A test of another address or token no longer applies.
            if settings.server.address != old.server.address || settings.server.token != old.server.token || !settings.server.enabled { cancelServerTest() }
            if !settings.server.isReady { serverStatus = nil }
            if settings.server.command != old.server.command { send(.server(.init(server: settings.server.command))) }
        }
        if settings.languageDetector != old.languageDetector || settings.voiceCommands != old.voiceCommands || settings.speechModel != old.speechModel
            || settings.cohereMetal != old.cohereMetal, loaded != nil || modelLoading {
            load(reloadCleanup: false)
        }
        if settings.postProcessing != old.postProcessing {
            cleanupLoadID = UUID().uuidString
            if !settings.postProcessingOn {
                cleanupState = nil
                if modelLoading || loaded != nil { loadCleanup("none") }
            } else if modelLoading || loaded != nil {
                loadCleanup(settings.postProcessing)
            }
        } else if settings.rewrite != old.rewrite || settings.filtersProfanity != old.filtersProfanity, loaded != nil, settings.postProcessingOn {
            if settings.filtersProfanity != old.filtersProfanity { cleanupLoadID = UUID().uuidString }
            loadCleanup(settings.postProcessing, rewrite: settings.rewrite)
        } else if settings.cleanupBackend != old.cleanupBackend, loaded != nil || modelLoading, settings.postProcessingOn {
            // The Metal engine switch: the worker loads the cleanup model again on the other engine and answers
            // which one runs. The speech model is loading again at this point (the same switch).
            cleanupLoadID = UUID().uuidString
            loadCleanup(settings.postProcessing)
        }
        stateChanged()
    }

    /// Settings → Operator server → Test connection: the worker tests the saved endpoint beside the
    /// dictation's connection and answers `serverTest`.
    public func testServer() {
        cancelServerTest()
        guard settings.server.isReady, !settings.openAI else { return }
        let requestId = "server-test-\(UUID().uuidString)"
        serverTest = ServerTestState(requestId: requestId)
        send(.serverTest(.init(requestId: requestId)))
        serverTestTimer?.cancel()
        serverTestTimer = clock.schedule(after: DictationRules.serverTestTimeout) { [weak self] in
            guard let self, self.serverTest?.requestId == requestId, self.serverTest?.result == nil else { return }
            self.send(.cancelServerTest(.init(requestId: requestId)))
            self.serverTest?.result = ["error": "The speech worker did not answer."]
            self.stateChanged()
        }
        stateChanged()
    }

    /// Done, Escape, dismissal and a new run all invalidate the old request before cancelling it.
    public func cancelServerTest() {
        let requestId = serverTest?.requestId
        serverTest = nil
        serverTestTimer?.cancel()
        serverTestTimer = nil
        if let requestId { send(.cancelServerTest(.init(requestId: requestId))) }
    }

    // MARK: Status, overlay

    /// Called after every change: `/status` and the fast path's snapshot.
    func stateChanged() {
        publish()
        if isQuitting, pending == nil, pastePending == nil, finishing.isEmpty, let completion = quitCompletion {
            quitCompletion = nil
            completion()
        }
    }

    /// The `/status` snapshot (React's `publish_status`).
    public var statusSnapshot: DictationStatus {
        let setting = settings.postProcessing
        let state = setting == "none" ? "off" : cleanupState?.model == setting ? cleanupState!.state.rawValue : "loading"
        var screen: HelperJSON?
        if let context = lastScreenContext?.object {
            var counts: [String: HelperJSON] = [:]
            for key in ["tokens", "promptTokens", "reason", "source"] { if let value = context[key] { counts[key] = value } }
            screen = .object(counts)
        }
        let server = settings.openAI
            ? ServerConnectionStatus(state: "configured", name: RemoteProvider.openAI.name, error: openAINotice)
            : settings.server.enabled
            ? ServerConnectionStatus(state: serverStatus?.state ?? "connecting", name: serverStatus?.name, latency: serverStatus?.latency, error: serverStatus?.error)
            : nil
        return DictationStatus(
            status: status, commandActive: activeCommand || (pending?.navigate == true && status == .transcribing),
            cancelledAt: cancelledAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) },
            model: selected, loaded: loaded, queued: waitingAudio != nil, autoPaste: settings.autoPaste,
            pauseTranscription: settings.pauseTranscription, pausePreparedSeconds: pausePreparedSeconds,
            lastPauseTranscription: lastPauseTranscription, microphone: permissions.microphone, lastScreenContext: screen,
            postProcessingModel: setting, postProcessingState: state, cleanupMessage: cleanupState?.message, cleanupCounts: cleanupCounts, termFix: settings.postProcessingOn && settings.termFix,
            languageDetector: settings.languageDetector, language: settings.language, lastRoute: lastRoute,
            server: server, error: error.isEmpty ? nil : error, callerSession: pending?.session != nil && status.isCapturing)
    }

    /// What the event tap needs to start a hotkey recording on its own.
    public var activation: DictationActivation {
        DictationActivation(armable: status.isArmable, voiceCommands: commandRouter?.isEnabled == true, sounds: settings.recordingSounds,
                            microphone: settings.microphone, screenContext: settings.screenContext, pauseTranscription: settings.pauseTranscription,
                            recording: status == .recording, stoppable: status == .recording && !isQuitting,
                            callerSession: pending?.session != nil)
    }

    private func publish() {
        guard let statusSink else { return }
        let snapshot = statusSnapshot
        if snapshot != publishedStatus { publishedStatus = snapshot; statusSink.publish(snapshot) }
        let activation = activation
        if activation != publishedActivation { publishedActivation = activation; statusSink.publish(activation) }
    }

    /// operator-native's `feedback` phases drive the overlay; `complete` keeps processing visible for
    /// at least 250 ms.
    func overlayFeedback(_ phase: String) {
        apply(overlayMachine.feedback(phase, now: clock.now.timeIntervalSince1970))
    }

    func apply(_ update: OverlayMachine.Update) {
        switch update {
        case .none: return
        case .changed:
            if overlayShown != overlayMachine.state { overlayShown = overlayMachine.state }
        case .level:
            onLevel?(overlayMachine.state)
        case .hideLater(let delay, let generation):
            overlayTimer?.cancel()
            overlayTimer = clock.schedule(after: delay) { [weak self] in
                guard let self else { return }
                self.apply(self.overlayMachine.hide(generation: generation, now: self.clock.now.timeIntervalSince1970))
            }
        }
    }
}
