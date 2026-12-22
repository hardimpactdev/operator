import Foundation

/// `GET /status`: the keys and nesting Tauri's React published (`src/App.tsx` `publish_status`),
/// plus `keyboard`, which the server adds from the live keyboard state. the host installer reads it
/// (`mac/scripts/install.sh`); `test-status-contract.sh` checks it. Optional values are sent
/// as `null`, never left out, except `lastScreenContext.source` and `keyboard` (absent until the
/// server adds it), as before. No transcript text.
public struct StatusSnapshot: Sendable, Equatable, Codable {
    public enum Status: String, Sendable, Codable {
        case idle, ready, loading, arming, recording, transcribing
    }
    public struct ScreenContext: Sendable, Equatable, Codable {
        public var tokens: Int
        public var promptTokens: Int
        public var reason: String
        /// Left out when unknown (JavaScript's undefined).
        public var source: String?
        public init(tokens: Int, promptTokens: Int, reason: String, source: String? = nil) {
            self.tokens = tokens; self.promptTokens = promptTokens; self.reason = reason; self.source = source
        }
    }
    /// The setting, the cleanup model's state and counts since launch; never text.
    public struct PostProcessing: Sendable, Equatable, Codable {
        /// "none" or "qwen35-4b".
        public var model: String
        /// "off", "downloading", "loading", "ready" or "error".
        public var state: String
        public var message: String? = nil
        public var cleaned: Int
        public var keptOriginal: Int
        public var timedOut: Int
        public var unchanged: Int
        public var alternativesOffered: Int
        public var alternativesApplied: Int
        public init(model: String, state: String, cleaned: Int = 0, keptOriginal: Int = 0, timedOut: Int = 0, unchanged: Int = 0, alternativesOffered: Int = 0, alternativesApplied: Int = 0, message: String? = nil) {
            self.message = message
            self.model = model; self.state = state; self.cleaned = cleaned; self.keptOriginal = keptOriginal
            self.timedOut = timedOut; self.unchanged = unchanged; self.alternativesOffered = alternativesOffered; self.alternativesApplied = alternativesApplied
        }
    }
    /// The Operator server connection, or null when "Use an Operator server" is off.
    public struct Server: Sendable, Equatable, Codable {
        /// "off", "connecting", "ready" or "unavailable".
        public var state: String
        public var name: String?
        /// Round trip of the first request after connecting, in ms.
        public var latency: Double?
        public var error: String?
        public init(state: String, name: String? = nil, latency: Double? = nil, error: String? = nil) {
            self.state = state; self.name = name; self.latency = latency; self.error = error
        }
        enum CodingKeys: String, CodingKey { case state, name, latency, error }
        public func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(state, forKey: .state)
            try c.encode(name, forKey: .name)
            try c.encode(latency, forKey: .latency)
            try c.encode(error, forKey: .error)
        }
    }

    public var status: Status
    /// A voice command runs (always false in Operator until commands move in).
    public var commandActive: Bool
    /// The last cancellation, ms since 1970.
    public var cancelledAt: Int64?
    public var model: String
    public var loaded: String?
    /// A recording waits for the model before it is transcribed.
    public var queued: Bool
    public var autoPaste: Bool
    public var pauseTranscription: Bool
    public var pausePreparedSeconds: Double
    /// The speech worker's pause-transcription counts, passed through.
    public var lastPauseTranscription: ControlJSON?
    public var microphone: Bool
    public var lastScreenContext: ScreenContext?
    public var postProcessing: PostProcessing
    public var termFix: Bool
    public var languageDetector: String
    public var language: String
    /// The last dictation's language route (worker `SpeechRoute`), passed through.
    public var lastRoute: ControlJSON?
    public var server: Server?
    public var error: String?
    /// Set by the server on every `/status` from the live keyboard state.
    public var keyboard: KeyboardStatus?

    public init(status: Status, commandActive: Bool = false, cancelledAt: Int64? = nil, model: String, loaded: String? = nil,
                queued: Bool = false, autoPaste: Bool = true, pauseTranscription: Bool = true,
                pausePreparedSeconds: Double = 0, lastPauseTranscription: ControlJSON? = nil, microphone: Bool,
                lastScreenContext: ScreenContext? = nil, postProcessing: PostProcessing, termFix: Bool = true,
                languageDetector: String = "none", language: String, lastRoute: ControlJSON? = nil, server: Server? = nil,
                error: String? = nil, keyboard: KeyboardStatus? = nil) {
        self.status = status; self.commandActive = commandActive; self.cancelledAt = cancelledAt; self.model = model
        self.loaded = loaded; self.queued = queued; self.autoPaste = autoPaste
        self.pauseTranscription = pauseTranscription; self.pausePreparedSeconds = pausePreparedSeconds
        self.lastPauseTranscription = lastPauseTranscription; self.microphone = microphone; self.lastScreenContext = lastScreenContext
        self.postProcessing = postProcessing; self.termFix = termFix; self.languageDetector = languageDetector
        self.language = language; self.lastRoute = lastRoute; self.server = server; self.error = error; self.keyboard = keyboard
    }

    // TODO: decide /status field names. Change only a raw value to rename a wire key.
    enum CodingKeys: String, CodingKey {
        case status = "status"
        case commandActive = "commandActive"
        case cancelledAt = "cancelledAt"
        case model = "model"
        case loaded = "loaded"
        case queued = "queued"
        case autoPaste = "autoPaste"
        case pauseTranscription = "pauseTranscription"
        case pausePreparedSeconds = "pausePreparedSeconds"
        case lastPauseTranscription = "lastPauseTranscription"
        case microphone = "microphone"
        case lastScreenContext = "lastScreenContext"
        case postProcessing = "postProcessing"
        case termFix = "termFix"
        case languageDetector = "languageDetector"
        case language = "language"
        case lastRoute = "lastRoute"
        case server = "server"
        case error = "error"
        case keyboard = "keyboard"
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(status, forKey: .status)
        try c.encode(commandActive, forKey: .commandActive)
        try c.encode(cancelledAt, forKey: .cancelledAt)
        try c.encode(model, forKey: .model)
        try c.encode(loaded, forKey: .loaded)
        try c.encode(queued, forKey: .queued)
        try c.encode(autoPaste, forKey: .autoPaste)
        try c.encode(pauseTranscription, forKey: .pauseTranscription)
        try c.encode(pausePreparedSeconds, forKey: .pausePreparedSeconds)
        try c.encode(lastPauseTranscription ?? .null, forKey: .lastPauseTranscription)
        try c.encode(microphone, forKey: .microphone)
        try c.encode(lastScreenContext, forKey: .lastScreenContext)
        try c.encode(postProcessing, forKey: .postProcessing)
        try c.encode(termFix, forKey: .termFix)
        try c.encode(languageDetector, forKey: .languageDetector)
        try c.encode(language, forKey: .language)
        try c.encode(lastRoute ?? .null, forKey: .lastRoute)
        try c.encode(server, forKey: .server)
        try c.encode(error, forKey: .error)
        try c.encodeIfPresent(keyboard, forKey: .keyboard)
    }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decode(Status.self, forKey: .status)
        commandActive = try c.decode(Bool.self, forKey: .commandActive)
        cancelledAt = try c.decodeIfPresent(Int64.self, forKey: .cancelledAt)
        model = try c.decode(String.self, forKey: .model)
        loaded = try c.decodeIfPresent(String.self, forKey: .loaded)
        queued = try c.decode(Bool.self, forKey: .queued)
        autoPaste = try c.decode(Bool.self, forKey: .autoPaste)
        pauseTranscription = try c.decode(Bool.self, forKey: .pauseTranscription)
        pausePreparedSeconds = try c.decode(Double.self, forKey: .pausePreparedSeconds)
        lastPauseTranscription = try c.decodeIfPresent(ControlJSON.self, forKey: .lastPauseTranscription).flatMap { $0 == .null ? nil : $0 }
        microphone = try c.decode(Bool.self, forKey: .microphone)
        lastScreenContext = try c.decodeIfPresent(ScreenContext.self, forKey: .lastScreenContext)
        postProcessing = try c.decode(PostProcessing.self, forKey: .postProcessing)
        termFix = try c.decode(Bool.self, forKey: .termFix)
        languageDetector = try c.decode(String.self, forKey: .languageDetector)
        language = try c.decode(String.self, forKey: .language)
        lastRoute = try c.decodeIfPresent(ControlJSON.self, forKey: .lastRoute).flatMap { $0 == .null ? nil : $0 }
        server = try c.decodeIfPresent(Server.self, forKey: .server)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        keyboard = try c.decodeIfPresent(KeyboardStatus.self, forKey: .keyboard)
    }

    /// The `/status` body: this snapshot with the live keyboard state.
    public func body(keyboard: KeyboardStatus) -> Data {
        var snapshot = self
        snapshot.keyboard = keyboard
        return (try? StatusSnapshot.encoder.encode(snapshot)) ?? Data("{}".utf8)
    }
    /// Before the coordinator publishes its first snapshot (Tauri: `{"status":"starting"}`).
    public static func startingBody(keyboard: KeyboardStatus) -> Data {
        struct Starting: Encodable { let status = "starting"; let keyboard: KeyboardStatus }
        return (try? encoder.encode(Starting(keyboard: keyboard))) ?? Data("{}".utf8)
    }
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

/// `keyboard` in `/status` (Tauri `keyboard::status`): the permissions and the hot keys.
public struct KeyboardStatus: Sendable, Equatable, Codable {
    /// A Carbon hot key: registered, and the last `RegisterEventHotKey` error (0 for none).
    public struct HotKey: Sendable, Equatable, Codable {
        public var registered: Bool
        public var error: Int32
        public init(registered: Bool = false, error: Int32 = 0) { self.registered = registered; self.error = error }
    }
    public var type = "keyboardPermissions"
    public var engine = "native"
    public var accessibility: Bool
    public var inputMonitoring: Bool
    /// The event tap runs (the dictation shortcut works).
    public var hotkey: Bool
    public var secureInput: Bool
    /// Escape, while a dictation records.
    public var escapeShortcut: HotKey
    /// The recorded key-combination shortcut.
    public var shortcutHotkey: HotKey

    public init(accessibility: Bool, inputMonitoring: Bool, hotkey: Bool, secureInput: Bool,
                escapeShortcut: HotKey = HotKey(), shortcutHotkey: HotKey = HotKey()) {
        self.accessibility = accessibility; self.inputMonitoring = inputMonitoring; self.hotkey = hotkey
        self.secureInput = secureInput; self.escapeShortcut = escapeShortcut; self.shortcutHotkey = shortcutHotkey
    }
    /// Nothing known yet: every permission false.
    public static let unknown = KeyboardStatus(accessibility: false, inputMonitoring: false, hotkey: false, secureInput: false)
}
