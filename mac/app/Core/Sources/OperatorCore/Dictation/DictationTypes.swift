import Foundation

/// The dictation state (React's `View.status`; `/status` `status`).
public enum DictationPhase: String, Sendable, Codable, CaseIterable {
    case idle, ready, loading, arming, recording, transcribing

    /// A recording may start (React: `["idle", "ready", "loading"]`).
    public var isArmable: Bool { self == .idle || self == .ready || self == .loading }
    /// The microphone is opening or open.
    public var isCapturing: Bool { self == .arming || self == .recording }
    /// The status card shows Cancel.
    public var isBusy: Bool { self == .loading || isCapturing || self == .transcribing }
}

/// What the keyboard sends the coordinator. Raw values are the Rust event tap's gesture names.
public enum DictationGesture: String, Sendable, CaseIterable {
    case double, single, toggle, holdStart, holdEnd, holdCancel, submit, command
    case escape
}

/// Settings → Paragraphs and lists.
public enum DictationLayoutMode: String, Sendable, Codable, CaseIterable {
    case off, apps, everywhere
}

/// Settings → Operator server, as the coordinator needs it. The device token comes from the Keychain.
public struct DictationServerSettings: Sendable, Equatable {
    public var enabled = false
    /// The single engine endpoint supplied by the platform.
    public var address = ""
    public var token = ""
    /// The platform this Mac signed in to (its web address); empty when not signed in.
    public var platform = ""
    /// Signed in on the platform: final dictations are uploaded to its history.
    public var signedIn = false

    public init(enabled: Bool = false, address: String = "", token: String = "", platform: String = "", signedIn: Bool = false) {
        self.enabled = enabled; self.address = address; self.token = token
        self.platform = platform; self.signedIn = signedIn
    }

    /// Valid settings with a value in every field (`serverReady`).
    public var isReady: Bool {
        enabled && (try? ServerAddresses.engine(address)) != nil && !token.trimmingCharacters(in: .whitespaces).isEmpty
    }
    /// What the worker gets with `load` and `server` (`serverCommand`).
    public var command: ServerCommand {
        enabled ? ServerCommand(enabled: isReady, address: address, token: token.trimmingCharacters(in: .whitespaces)) : ServerCommand()
    }
    /// Final dictations go to the platform's transcript history.
    public var uploadsTranscripts: Bool { enabled && signedIn && !platform.isEmpty }
}

/// The settings the coordinator reads. Values that are fixed in Operator (always paste, pause
/// transcription and Cohere speech) keep their React defaults. Language and cleanup map
/// from the Settings model.
public struct DictationSettings: Sendable, Equatable {
    /// CoreAudio input UID; empty is the system default.
    public var microphone = ""
    public var recordingSounds = true
    public var screenContext = false
    public var autoPaste = true
    public var pauseTranscription = true
    /// Settings → General → Stream text: live words in the status card and on the pill.
    public var streamText = false
    /// Qwen rewrites each sentence instead of only deciding Dictionary terms.
    public var rewrite = true
    public var cleanupEnabled = true
    public var speechModel = "cohere-transcribe"
    public var abbreviateUnits = true
    public var profanityFilter = false
    public var filtersProfanity: Bool { profanityFilter && rewrite && postProcessingOn }
    /// Settings → Spoken punctuation, gated by cleanup like Abbreviate units.
    public var spokenPunctuation = true
    public var layout: DictationLayoutMode = .apps
    /// Bundle IDs that get paragraphs and lists when `layout` is `.apps`.
    public var layoutApps: [String] = ["com.apple.mail", "net.whatsapp.WhatsApp"]
    public var dictionaryEnabled = true
    /// Dictionary → Learn from corrections (opt-in).
    public var learnFromCorrections = false
    /// Pastes are watched for corrections only with both switches on.
    public var watchesCorrections: Bool { learnFromCorrections && dictionaryEnabled }
    public var voiceCommands = true
    /// Opt-in (Settings → General → Metal engine): Cohere Transcribe 2 and Gemma 4 E4B on the worker's
    /// Metal engines instead of MLX. One switch; the worker takes each engine's field on its own.
    public var cohereMetal = false
    /// `load`'s `cohereBackend`: absent for MLX, the default.
    public var cohereBackend: String? { cohereMetal ? "metal" : nil }
    /// `loadCleanup`'s `cleanupBackend`: absent for MLX, the default.
    public var cleanupBackend: String? { cohereMetal ? "metal" : nil }
    /// "qwen35-4b" or "none" (Off, or Qwen below 16 GB).
    public var postProcessing = "qwen35-4b"
    public var whisperAlternatives = false
    public var termFix = true
    /// "auto" detects; "en" transcribes in English without detection.
    public var language = "auto"
    /// Fixed language needs no detector weights.
    /// Cohere Transcribe 2 detects the spoken language natively (<|unklang|>), so no separate
    /// Whisper language detector is needed.
    public var languageDetector: String { "none" }
    public var openAI = false
    public var openAIMode: OpenAITranscriptionMode = .standard
    public var server = DictationServerSettings()
    /// The start of the shortcut hint ("Double-tap right ⌥"), for the single-tap message
    /// "Double-tap right ⌥ to start."; nil without a shortcut. From the keyboard's shortcut labels.
    public var shortcutStartHint: String?

    public init() {}

    public var postProcessingOn: Bool { postProcessing != "none" }
}

/// Values that differ by product. Only Operator is built natively.
public struct DictationProduct: Sendable, Equatable {
    public var name: String
    /// Apps whose bundle ID starts with this are never a destination (Operator itself).
    public var bundleIDPrefix: String
    /// The speech model `load` and `transcribe` name, and its display name.
    public var speechModel: String
    public var speechModelName: String

    public init(name: String, bundleIDPrefix: String, speechModel: String, speechModelName: String) {
        self.name = name; self.bundleIDPrefix = bundleIDPrefix; self.speechModel = speechModel
        self.speechModelName = speechModelName
    }

    public static let standard = DictationProduct(name: "Operator", bundleIDPrefix: ProductIdentity.bundleID, speechModel: "cohere-transcribe",
                                               speechModelName: "Cohere Transcribe")
}

/// The macOS permissions the status card shows.
public struct DictationPermissions: Sendable, Equatable {
    public var microphone = false
    public var screenCapture = false
    public var accessibility = false
    public var hotkey = false
    public var secureInput = false
    public init() {}
}

/// A CoreAudio input (operator-native's `microphones` event).
public struct DictationMicrophone: Sendable, Equatable, Identifiable {
    public var uid: String
    public var name: String
    public var bluetooth: Bool
    public var id: String { uid }
    public init(uid: String, name: String, bluetooth: Bool) { self.uid = uid; self.name = name; self.bluetooth = bluetooth }
}

/// The input the last recording used (`recording` event `inputDevice`).
public struct DictationInputDevice: Sendable, Equatable {
    public var name: String
    public var bluetooth: Bool
    public var fellBack: Bool
    public init(name: String, bluetooth: Bool, fellBack: Bool) { self.name = name; self.bluetooth = bluetooth; self.fellBack = fellBack }
}

/// The speech worker's cleanup model, as its events report it.
public struct CleanupModelState: Sendable, Equatable {
    public enum State: String, Sendable { case downloading, loading, ready, error }
    public var model: String
    public var state: State
    public var percent: Double?
    public var message: String?
    public init(model: String, state: State, percent: Double? = nil, message: String? = nil) {
        self.model = model; self.state = state; self.percent = percent; self.message = message
    }
}

/// Dictations since launch by what post-processing did (counts only; `/status` shows them).
public struct CleanupCounts: Sendable, Equatable {
    public var cleaned = 0, keptOriginal = 0, timedOut = 0, unchanged = 0, alternativesOffered = 0, alternativesApplied = 0
    public init() {}
}

/// The worker's `serverStatus` event.
public struct ServerConnectionStatus: Sendable, Equatable {
    /// "off", "connecting", "ready" or "unavailable".
    public var state: String
    public var name: String?
    public var address: String?
    public var latency: Double?
    public var error: String?
    public init(state: String, name: String? = nil, address: String? = nil, latency: Double? = nil, error: String? = nil) {
        self.state = state; self.name = name; self.address = address; self.latency = latency; self.error = error
    }
}

/// Settings → Operator server → Test connection: the running test, then the worker's answer.
public struct ServerTestState: Sendable, Equatable {
    public var requestId: String
    /// The partial checks, updated in place until the final answer.
    public var progress: HelperJSON = [:]
    /// The final checks; nil while the test runs.
    public var result: HelperJSON?
}

/// A helper the supervisor gave up on; Retry starts it again.
public struct WorkerFailure: Sendable, Equatable {
    public var engine: HelperEngine
    public var message: String
}

/// What the status card's hint line shows.
public enum DictationStatusHint: Sendable, Equatable {
    /// While loading: the worker's message ("Downloading the speech model. This happens once.").
    case loading(String)
    /// While busy: "esc to cancel".
    case escapeToCancel
    /// The dictation shortcut hint.
    case shortcut
}

/// An answer to a Local API dictation request (React's `control_reply` results): the HTTP code and
/// the JSON body's other keys. Map to the Local API's `ControlReply`.
public struct DictationControlResult: Sendable, Equatable {
    public var code: Int
    public var action: String?
    public var status: String?
    public var error: String?
    public var transcribed: Bool?
    public var pasted: Bool?
    /// A caller session's ID, and its transcript once final.
    public var session: String?
    public var text: String?

    public init(code: Int, action: String? = nil, status: String? = nil, error: String? = nil, transcribed: Bool? = nil, pasted: Bool? = nil,
                session: String? = nil, text: String? = nil) {
        self.code = code; self.action = action; self.status = status; self.error = error; self.transcribed = transcribed; self.pasted = pasted
        self.session = session; self.text = text
    }

    /// The body as React sent it (`code` included).
    public var body: HelperJSON {
        var object: [String: HelperJSON] = ["code": .number(Double(code))]
        if let action { object["action"] = .string(action) }
        if let status { object["status"] = .string(status) }
        if let error { object["error"] = .string(error) }
        if let transcribed { object["transcribed"] = .bool(transcribed) }
        if let pasted { object["pasted"] = .bool(pasted) }
        if let session { object["session"] = .string(session) }
        if let text { object["text"] = .string(text) }
        return .object(object)
    }

    static func failed(_ code: Int, _ error: String) -> Self { .init(code: code, error: error, pasted: false) }
}

/// The Local API's dictation actions other than stop-and-wait.
public enum DictationControlAction: String, Sendable, CaseIterable {
    case toggle, start, stop, cancel
}

/// `/status` as React published it (`publish_status`), without `keyboard` (the server adds it).
/// Map to the Local API's `StatusSnapshot`.
public struct DictationStatus: Sendable, Equatable {
    public var status: DictationPhase
    public var commandActive: Bool
    /// ms since 1970.
    public var cancelledAt: Int64?
    public var model: String
    public var loaded: String?
    public var queued: Bool
    public var autoPaste: Bool
    public var pauseTranscription: Bool
    public var pausePreparedSeconds: Double
    public var lastPauseTranscription: HelperJSON?
    public var microphone: Bool
    /// tokens, promptTokens, reason, source (never text).
    public var lastScreenContext: HelperJSON?
    /// `postProcessingStatus`: model, state, then the counts.
    public var postProcessingModel: String
    public var postProcessingState: String
    public var cleanupMessage: String? = nil
    public var cleanupCounts: CleanupCounts
    public var termFix: Bool
    public var languageDetector: String
    public var language: String
    public var lastRoute: HelperJSON?
    /// Nil while "Use an Operator server" is off.
    public var server: ServerConnectionStatus?
    public var error: String?
    /// A caller session records: the caller owns stop and cancel, so Escape and Return stay its keys.
    public var callerSession = false
}

/// What the event tap needs to start a hotkey recording on its own (Rust `set_activation`).
public struct DictationActivation: Sendable, Equatable {
    public var armable: Bool
    public var voiceCommands: Bool
    public var sounds: Bool
    public var microphone: String
    public var screenContext: Bool
    public var pauseTranscription: Bool
    /// The microphone records (not arming): a finishing gesture may play the stop tone at once.
    public var recording = false
    /// A finishing gesture would stop this recording (recording and not quitting): the keyboard
    /// thread may write `stop` itself.
    public var stoppable = false
    /// The recording is a Local API caller session's (Return does not finish it).
    public var callerSession = false
}

/// Where a dictation's words went.
public enum DictationDelivery: String, Sendable, Codable {
    /// The paste shortcut was sent.
    case pasted
    /// Paste was not requested: only copied.
    case copied
    /// The paste was skipped or did not land; the text stayed on the clipboard.
    case notPasted = "not_pasted"
}

/// A finished dictation or command, as the transcript list stores it (`Run` in transcripts.ts).
/// Map to the Transcripts store's run type.
public struct DictationRunRecord: Sendable, Equatable {
    public enum Mode: String, Sendable { case dictation, routine }
    public var id: String
    public var mode: Mode
    public var model: String
    public var text: String
    public var seconds: Double
    public var duration: Double
    public var language: String
    /// ISO 8601 with milliseconds, UTC (JavaScript's `toISOString`).
    public var created: String
    /// `runCleanup`: model, status, seconds, stopSeconds, original, stopStatus, edits, decisions, alternatives.
    public var cleanup: HelperJSON?
    /// `[{heard, term}]`
    public var termFix: HelperJSON?
    public var route: HelperJSON?
    public var server: HelperJSON?
    public var appId: String?
    public var appName: String?
    /// A browser page title.
    public var place: String?
    public var delivery: DictationDelivery?
    public var review: HelperJSON? = nil
}

// MARK: - Seams

/// Time for the coordinator: the wall clock (run times, `cancelledAt`, Escape's 20 s) and timers
/// (the overlay's minimum processing time, completion and test timeouts).
@MainActor
public protocol DictationClock: AnyObject {
    var now: Date { get }
    /// Runs `action` on the main actor after `seconds`, unless cancelled.
    func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> any DictationTimer
}

@MainActor
public protocol DictationTimer: AnyObject {
    func cancel()
}

/// The real clock: `Date()` and main-actor tasks.
@MainActor
public final class SystemDictationClock: DictationClock {
    public init() {}
    public var now: Date { Date() }
    public func schedule(after seconds: Double, _ action: @escaping @MainActor () -> Void) -> any DictationTimer {
        TaskTimer(Task { @MainActor in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            guard !Task.isCancelled else { return }
            action()
        })
    }

    private final class TaskTimer: DictationTimer {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
        func cancel() { task.cancel() }
    }
}

/// ⌘V and Return from the trusted main app (Rust `keyboard::paste_key`, `return_key`). Map to the
/// keyboard's key sender.
@MainActor
public protocol PasteKeySending: AnyObject {
    /// Sends ⌘V; throws with a user-facing message when it could not.
    func sendPaste() throws
    /// Sends Return (a dictation finished with Return, after its paste landed).
    func sendReturn() throws
}

/// The transcript store, as the coordinator uses it. Map to the Transcripts store.
@MainActor
public protocol DictationRunSink: AnyObject {
    /// Adds a non-empty run at the top (or replaces the one with its ID).
    func save(_ run: DictationRunRecord)
    func setDelivery(_ delivery: DictationDelivery, forRun id: String)
    func recordEvidence(_ evidence: HelperJSON, forRun id: String)
    func recordingSaveFailed(_ message: String)
    func discardReview(forRun id: String)
    func beginReview(_ record: DictationRunRecord)
    func interruptReview(forRun id: String, reason: String)
    /// Keeps a correction the user made to pasted text. False when the run is missing or deleted.
    @discardableResult
    func recordObservedEdit(runId id: String, pasted: String, edited: String, app: AppRef?) async throws -> Bool
    /// The newest dictation's language (not a command's), for a detector unsure at the stop.
    var previousLanguage: String? { get }
}

/// `/status` and the hotkey fast path's snapshot. Map to the Local API's `StatusBoard` and the
/// keyboard's `ActivationSnapshot`.
@MainActor
public protocol DictationStatusSink: AnyObject {
    func publish(_ status: DictationStatus)
    func publish(_ activation: DictationActivation)
}

/// The Dictionary words for a recording. Map to the Dictionary model (`wordsFor`, `termsIn`).
@MainActor
public protocol DictationWordSource: AnyObject {
    /// The app's words first, then the words for every app (capped, 50 in Operator); global only for nil.
    func recordingWords(appId: String?) -> [String]
    /// The words scoped to that app only.
    func appTerms(appId: String) -> [String]
    /// Notes and sounds-like variants of `words`, keyed by each word as given.
    func wordDetails(_ words: [String]) -> [String: DictionaryDetail]
}

extension DictationWordSource {
    public func wordDetails(_ words: [String]) -> [String: DictionaryDetail] { [:] }
}

/// A fixed word list, for tools and tests.
@MainActor
public final class StaticWordSource: DictationWordSource {
    public var global: [String]
    public var byApp: [String: [String]]
    public var limit: Int
    public init(global: [String] = [], byApp: [String: [String]] = [:], limit: Int = 50) {
        self.global = global; self.byApp = byApp; self.limit = limit
    }
    public func recordingWords(appId: String?) -> [String] {
        Array(((appId.flatMap { byApp[$0] } ?? []) + global).prefix(limit))
    }
    public func appTerms(appId: String) -> [String] { byApp[appId] ?? [] }
}

/// Uploads a final dictation to the signed-in platform's history (`server_transcript`).
@MainActor
public protocol DictationTranscriptUploading: AnyObject {
    func upload(_ run: DictationRunRecord, platform: String)
}

// MARK: - Voice commands

/// A command recording's transcript, for the command router.
public struct CommandTranscript: Sendable, Equatable {
    public var requestId: String
    public var text: String
    public var model: String
    public var seconds: Double
    public var duration: Double
    /// The recording-start context (app, window, pointer display).
    public var navigationContext: HelperJSON?
    /// The closest calibrated target by sound, when the worker matched prints.
    public var prints: HelperJSON?
}

/// What the router did with a command.
public enum CommandOutcome: Sendable, Equatable {
    /// Steps were attempted (or may have reached macOS): never paste. The message ends up in the
    /// status card.
    case executed(message: String)
    /// No command: the transcript is handled as dictation (pasted per the recording's preference).
    case dictation(note: String)
}

/// The seam for voice commands (Phase 3: `OperatorCommands`). The coordinator records a command when
/// `isEnabled` and the command chord starts it; after the transcription it asks `route`, then
/// pastes only for `.dictation`. Escape calls `cancel()`; `isCancelled` turns true then, and a
/// late outcome is ignored.
@MainActor
public protocol CommandRouter: AnyObject {
    var isEnabled: Bool { get }
    func route(_ command: CommandTranscript, isCancelled: @escaping @MainActor () -> Bool) async -> CommandOutcome
    func cancel()
}

public extension DictationRunSink {
    func recordEvidence(_ evidence: HelperJSON, forRun id: String) {}
    func recordingSaveFailed(_ message: String) {}
    func discardReview(forRun id: String) {}
    func beginReview(_ record: DictationRunRecord) {}
    func interruptReview(forRun id: String, reason: String) {}
    @discardableResult
    func recordObservedEdit(runId id: String, pasted: String, edited: String, app: AppRef?) async throws -> Bool { false }
}
