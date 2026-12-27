import Foundation

/// The two helper processes, by slot: `native` is operator-native (microphone, sound cues, paste
/// check, screen context), `speech` is operator-stt (Cohere Transcribe, Whisper, Qwen on MLX).
/// Both speak newline-delimited JSON on stdin/stdout (mac/AGENTS.md "Runtime and event flow").
public enum HelperEngine: String, Sendable, Codable, CaseIterable {
    case native
    case speech

    /// What the user reads when this helper is the problem.
    public var displayName: String { self == .native ? "The audio helper" : "The speech engine" }
}

// MARK: - Line framing

/// Splits a helper's output into lines. Bytes arrive in arbitrary chunks; a line is complete at
/// its newline. A line longer than `limit` is dropped whole (a broken helper must not grow memory).
public struct HelperLineFramer: Sendable {
    public static let defaultLimit = 64 << 20
    private var buffer: [UInt8] = []
    private var discarding = false
    public let limit: Int

    public init(limit: Int = HelperLineFramer.defaultLimit) { self.limit = limit }

    /// Complete lines in `bytes` (with what came before), without their newlines. Empty lines and
    /// a trailing carriage return are dropped.
    public mutating func append<Bytes: Sequence>(_ bytes: Bytes) -> [String] where Bytes.Element == UInt8 {
        var lines: [String] = []
        for byte in bytes {
            if byte == 0x0A {
                if !discarding, !buffer.isEmpty {
                    if buffer.last == 0x0D { buffer.removeLast() }
                    if !buffer.isEmpty { lines.append(String(decoding: buffer, as: UTF8.self)) }
                }
                buffer.removeAll(keepingCapacity: true)
                discarding = false
            } else if !discarding {
                buffer.append(byte)
                if buffer.count > limit { buffer.removeAll(); discarding = true }
            }
        }
        return lines
    }

    /// What is left when the stream ends (a last line without a newline).
    public mutating func finish() -> String? {
        defer { buffer.removeAll(); discarding = false }
        guard !discarding, !buffer.isEmpty else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }
}

// MARK: - Events

/// One event line from a helper, with the slot it came from. Known keys have accessors; every
/// key stays in `fields`, so nested objects pass on unchanged.
public struct HelperEvent: Sendable, Equatable {
    public var type: String
    public var engine: HelperEngine
    public var fields: [String: HelperJSON]

    public init(_ type: String, engine: HelperEngine = .native, _ fields: [String: HelperJSON] = [:]) {
        self.type = type
        self.engine = engine
        var fields = fields
        fields["type"] = nil
        fields["engine"] = nil
        self.fields = fields
    }

    /// Parses one stdout line. Throws for anything that is not a JSON object with a string `type`.
    public init(line: String, engine: HelperEngine) throws {
        guard case .object(let object) = try HelperJSON.parse(line), let type = object["type"]?.string else {
            throw HelperProtocolError("A helper event must be a JSON object with a type.")
        }
        self.init(type, engine: engine, object)
    }

    public subscript(key: String) -> HelperJSON? { fields[key] }

    public var kind: HelperEventKind { HelperEventKind(rawValue: type) ?? .unknown }
    public var requestId: String? { fields["requestId"]?.string }
    public var model: String? { fields["model"]?.string }
    public var detector: String? { fields["detector"]?.string }
    public var message: String? { fields["message"]?.string }
    public var text: String? { fields["text"]?.string }
    public var seconds: Double? { fields["seconds"]?.double }
    public var duration: Double? { fields["duration"]?.double }
    public var recorded: Bool { fields["recorded"]?.bool == true }
    public var context: String? { fields["context"]?.string }
    public var contextSource: String? { fields["contextSource"]?.string }
    public var navigationContext: HelperJSON? { nonNull("navigationContext") }
    public var screenContext: HelperJSON? { nonNull("screenContext") }
    public var endSeconds: Double? { fields["endSeconds"]?.double }
    public var cutSample: Int? { fields["cutSample"]?.int }
    public var sentenceCut: Bool { fields["sentenceCut"]?.bool == true }
    public var speechEnd: Int? { fields["speechEnd"]?.int }
    public var preparedSeconds: Double? { fields["preparedSeconds"]?.double }
    public var percent: Double? { fields["percent"]?.double }
    public var samples: Int? { fields["samples"]?.int }
    public var pauseTranscription: HelperJSON? { nonNull("pauseTranscription") }
    public var language: String? { fields["language"]?.string }
    public var restarting: Bool? { fields["restarting"]?.bool }
    public var route: HelperJSON? { nonNull("route") }
    public var cleanup: HelperJSON? { nonNull("cleanup") }
    public var server: HelperJSON? { nonNull("server") }
    public var termFix: HelperJSON? { nonNull("termFix") }
    public var prints: HelperJSON? { nonNull("prints") }
    public var state: String? { fields["state"]?.string }
    public var level: Double? { fields["level"]?.double }
    public var bands: [Double]? { fields["bands"]?.array?.compactMap(\.double) }
    public var error: String? { fields["error"]?.string }

    private func nonNull(_ key: String) -> HelperJSON? {
        guard let value = fields[key], !value.isNull else { return nil }
        return value
    }

    /// The event as one JSON line, with `type` and `engine`.
    public func encodedLine() throws -> String {
        var object = fields
        object["type"] = .string(type)
        object["engine"] = .string(engine.rawValue)
        return try HelperJSON.object(object).encodedLine()
    }
}

extension HelperEvent: Decodable {
    public init(from decoder: Decoder) throws {
        guard case .object(let object) = try HelperJSON(from: decoder), let type = object["type"]?.string else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A helper event needs a type."))
        }
        self.init(type, engine: object["engine"]?.string.flatMap(HelperEngine.init(rawValue:)) ?? .native, object)
    }
}

/// The event types the helpers and the helper host send (operator-native's main.swift, operator-stt's
/// Worker.swift, and the host's own `exited`, `restarted`, `workerFailed`, `log`).
public enum HelperEventKind: String, Sendable, CaseIterable {
    // Both helpers
    case online, error, log
    // operator-native
    case permissions, microphones, recording, audio, audioPause, screenContextReady, cancelled, feedback, level
    case pasteKey, pasteSkipped, pasteFailed, submitKey, copied, navigationPositioned, observedCorrection
    // operator-stt
    case progress, loaded, unloaded, result, pauseReady, streamText, serverStatus, serverTest
    case cleanupProgress, cleanupLoaded, cleanupUnloaded, cleanupError, cleanupPrepared
    // The main process (the helper host and the paste handshake)
    case exited, restarted, workerFailed, pasted, submitted
    case unknown
}

public struct HelperProtocolError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

// MARK: - Requests

private struct ActionKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
    static let action = ActionKey(stringValue: "action")
}

/// The Operator server settings as operator-stt reads them with `load` and `server`.
public struct ServerCommand: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var address: String
    public var token: String
    public init(enabled: Bool = false, address: String = "", token: String = "") {
        self.enabled = enabled; self.address = address; self.token = token
    }
}

/// What the recording overlay shows; sent to operator-native, which echoes it as a `feedback` event.
public enum FeedbackState: String, Codable, Sendable {
    case arming, recording, transcribing, loading, complete, cancelled, error, hidden
}

/// Requests to operator-native (native/Sources/OperatorNative/main.swift `handle`). Voice-command actions
/// (window placement, links, app controls) belong to the command router and are not listed.
public enum NativeRequest: Sendable, Equatable, Codable {
    case ping
    case permissions
    case checkPermissions
    case microphones
    case prepareScreenContext
    case screenPermission
    case record(Record)
    case feedback(Feedback)
    case stop
    case cancel(Cancel)
    case prepareMicrophone(Microphone)
    case releaseAudio(RequestID)
    case replayAudio
    case cancelPaste(RequestID)
    case paste(Paste)
    case pasteResult(PasteResult)
    case copy(Copy)
    /// Learn from corrections turned off: stop watching the last paste at once.
    case cancelCorrectionWatch
    case cancelNavigationWindow(Cancel)
    /// The shortcut went down: wake the audio output, so the start tone plays on time over Bluetooth.
    case warmOutput
    /// A gesture finished the recording: the stop tone now, from the keyboard thread.
    case stopTone(StopTone)

    public struct StopTone: Codable, Sendable, Equatable {
        /// When the key went, ms since 1970 (helpers.log measures the tone from it).
        public var at: Double
        public init(at: Double) { self.at = at }
    }

    public struct Record: Codable, Sendable, Equatable {
        public var sounds: Bool
        public var microphone: String
        public var screenContext: Bool
        public var pauseTranscription: Bool
        public var requestId: String
        /// "hotkey" when the event tap starts it (the helper then shows arming itself).
        public var source: String?
        /// When the gesture ended, ms since 1970 (activation.log).
        public var gestureAt: Double?
        public var retainRecording: Bool?
        public init(sounds: Bool, microphone: String, screenContext: Bool, pauseTranscription: Bool, requestId: String, source: String? = nil, gestureAt: Double? = nil, retainRecording: Bool? = nil) {
            self.sounds = sounds; self.microphone = microphone; self.screenContext = screenContext
            self.pauseTranscription = pauseTranscription; self.requestId = requestId; self.source = source; self.gestureAt = gestureAt; self.retainRecording = retainRecording
        }
    }
    public struct Feedback: Codable, Sendable, Equatable {
        public var state: FeedbackState
        public init(state: FeedbackState) { self.state = state }
    }
    public struct Cancel: Codable, Sendable, Equatable {
        public var requestId: String?
        public var reason: String?
        public init(requestId: String? = nil, reason: String? = nil) { self.requestId = requestId; self.reason = reason }
    }
    public struct Microphone: Codable, Sendable, Equatable {
        public var microphone: String
        public init(microphone: String) { self.microphone = microphone }
    }
    public struct RequestID: Codable, Sendable, Equatable {
        public var requestId: String
        public init(requestId: String) { self.requestId = requestId }
    }
    public struct Paste: Codable, Sendable, Equatable {
        public var text: String
        public var requestId: String
        /// Finished with Return: operator-native asks for Return once the paste lands.
        public var submit: Bool?
        /// Spoken language of `text` (e.g. "en", "nl") for mid-sentence proper-noun checks.
        public var language: String?
        /// Dictionary words whose capitalization mid-sentence insertion must preserve.
        public var protectedWords: [String]?
        /// Learn from corrections: once the paste lands, look whether the user fixes a word in it.
        public var watchCorrections: Bool?
        public init(text: String, requestId: String, submit: Bool? = nil, language: String? = nil, protectedWords: [String]? = nil,
                    watchCorrections: Bool? = nil) {
            self.text = text; self.requestId = requestId; self.submit = submit
            self.language = language; self.protectedWords = protectedWords; self.watchCorrections = watchCorrections
        }
    }
    public struct PasteResult: Codable, Sendable, Equatable {
        public var requestId: String
        public var dispatched: Bool
        public init(requestId: String, dispatched: Bool) { self.requestId = requestId; self.dispatched = dispatched }
    }
    public struct Copy: Codable, Sendable, Equatable {
        public var text: String
        public init(text: String) { self.text = text }
    }

    public var action: String {
        switch self {
        case .ping: "ping"
        case .permissions: "permissions"
        case .checkPermissions: "checkPermissions"
        case .microphones: "microphones"
        case .prepareScreenContext: "prepareScreenContext"
        case .screenPermission: "screenPermission"
        case .record: "record"
        case .feedback: "feedback"
        case .stop: "stop"
        case .cancel: "cancel"
        case .prepareMicrophone: "prepareMicrophone"
        case .releaseAudio: "releaseAudio"
        case .replayAudio: "replayAudio"
        case .cancelPaste: "cancelPaste"
        case .paste: "paste"
        case .pasteResult: "pasteResult"
        case .copy: "copy"
        case .cancelCorrectionWatch: "cancelCorrectionWatch"
        case .cancelNavigationWindow: "cancelNavigationWindow"
        case .warmOutput: "warmOutput"
        case .stopTone: "stopTone"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ActionKey.self)
        try container.encode(action, forKey: .action)
        switch self {
        case .record(let value): try value.encode(to: encoder)
        case .feedback(let value): try value.encode(to: encoder)
        case .cancel(let value), .cancelNavigationWindow(let value): try value.encode(to: encoder)
        case .prepareMicrophone(let value): try value.encode(to: encoder)
        case .releaseAudio(let value), .cancelPaste(let value): try value.encode(to: encoder)
        case .paste(let value): try value.encode(to: encoder)
        case .pasteResult(let value): try value.encode(to: encoder)
        case .copy(let value): try value.encode(to: encoder)
        case .stopTone(let value): try value.encode(to: encoder)
        case .ping, .permissions, .checkPermissions, .microphones, .prepareScreenContext, .screenPermission, .stop, .replayAudio, .warmOutput,
             .cancelCorrectionWatch: break
        }
    }

    public init(from decoder: Decoder) throws {
        let action = try decoder.container(keyedBy: ActionKey.self).decode(String.self, forKey: .action)
        switch action {
        case "ping": self = .ping
        case "permissions": self = .permissions
        case "checkPermissions": self = .checkPermissions
        case "microphones": self = .microphones
        case "prepareScreenContext": self = .prepareScreenContext
        case "screenPermission": self = .screenPermission
        case "record": self = .record(try Record(from: decoder))
        case "feedback": self = .feedback(try Feedback(from: decoder))
        case "stop": self = .stop
        case "cancel": self = .cancel(try Cancel(from: decoder))
        case "prepareMicrophone": self = .prepareMicrophone(try Microphone(from: decoder))
        case "releaseAudio": self = .releaseAudio(try RequestID(from: decoder))
        case "replayAudio": self = .replayAudio
        case "cancelPaste": self = .cancelPaste(try RequestID(from: decoder))
        case "paste": self = .paste(try Paste(from: decoder))
        case "pasteResult": self = .pasteResult(try PasteResult(from: decoder))
        case "copy": self = .copy(try Copy(from: decoder))
        case "cancelCorrectionWatch": self = .cancelCorrectionWatch
        case "cancelNavigationWindow": self = .cancelNavigationWindow(try Cancel(from: decoder))
        case "warmOutput": self = .warmOutput
        case "stopTone": self = .stopTone(try StopTone(from: decoder))
        default: throw HelperProtocolError("Unknown native action: \(action)")
        }
    }
}

/// The app being dictated into, for Qwen's Dictionary decisions (whisper Text/TermDecision.swift).
public struct DecisionApp: Codable, Sendable, Equatable {
    public var name: String
    public var id: String
    public var category: String
    public var title: String
    public init(name: String, id: String, category: String, title: String) {
        self.name = name; self.id = id; self.category = category; self.title = title
    }
}

/// Requests to operator-stt (whisper/Sources/OperatorWhisper/Worker.swift `handle`).
public enum SpeechRequest: Sendable, Equatable, Codable {
    case ping
    case load(Load)
    case unload
    case loadCleanup(LoadCleanup)
    case unloadCleanup
    case prepareCleanup(PrepareCleanup)
    case prepareSpeech(PrepareSpeech)
    case discardPauses(RequestID)
    case transcribe(Transcribe)
    /// The stop request without its audio, sent while recording: the worker prepares the stop in
    /// the silence before it (tail preparation) and uses that work only for a stop with the same settings.
    case prepareTail(Transcribe)
    case preparePause(PreparePause)
    case server(Server)
    case serverTest(RequestID)
    case cancelServerTest(RequestID)

    public struct Load: Codable, Sendable, Equatable {
        public var model: String
        /// "whisper" for Auto-detect, "none" for a fixed language. Voice commands may still need Whisper.
        public var detector: String
        public var server: ServerCommand
        /// Absent in older clients: commands were enabled by default.
        public var voiceCommands: Bool?
        /// "metal": Cohere Transcribe 2 on the worker's Metal engine (opt-in). Absent: MLX.
        public var cohereBackend: String?
        public init(model: String, detector: String, server: ServerCommand, voiceCommands: Bool? = nil, cohereBackend: String? = nil) {
            self.model = model; self.detector = detector; self.server = server; self.voiceCommands = voiceCommands
            self.cohereBackend = cohereBackend
        }
    }
    public struct LoadCleanup: Codable, Sendable, Equatable {
        public var model: String
        public var decisionContext: Bool
        public var rewrite: Bool
        public var requestId: String?
        public var profanityFilter: Bool?
        /// "metal": Gemma 4 E4B on the worker's Metal engine (opt-in). Absent: MLX. Independent of `load`'s `cohereBackend`.
        public var cleanupBackend: String?
        public init(model: String, decisionContext: Bool, rewrite: Bool, requestId: String? = nil, profanityFilter: Bool? = nil,
                    cleanupBackend: String? = nil) {
            self.model = model; self.decisionContext = decisionContext; self.rewrite = rewrite
            self.requestId = requestId; self.profanityFilter = profanityFilter; self.cleanupBackend = cleanupBackend
        }
    }
    public struct PrepareCleanup: Codable, Sendable, Equatable {
        public var requestId: String
        public var postProcessing: String
        public var language: String
        public var dictionary: [String]
        public var layout: Bool?
        public var context: String
        public init(requestId: String, postProcessing: String, language: String, dictionary: [String], context: String, layout: Bool? = nil) {
            self.layout = layout
            self.requestId = requestId; self.postProcessing = postProcessing; self.language = language; self.dictionary = dictionary; self.context = context
        }
    }
    public struct PrepareSpeech: Codable, Sendable, Equatable {
        public var requestId: String
        public var language: String
        public var allowServer: Bool?
        public init(requestId: String, language: String, allowServer: Bool? = nil) {
            self.requestId = requestId; self.language = language; self.allowServer = allowServer
        }
    }
    public struct RequestID: Codable, Sendable, Equatable {
        public var requestId: String
        public init(requestId: String) { self.requestId = requestId }
    }
    public struct Server: Codable, Sendable, Equatable {
        public var server: ServerCommand
        public init(server: ServerCommand) { self.server = server }
    }
    /// The stop: transcribe the in-memory recording named by `requestId` (`samples` long).
    public struct Transcribe: Codable, Sendable, Equatable {
        /// Already recognized. Only deterministic rules and local cleanup remain.
        public var openAITranscript: String?
        public var model: String
        public var samples: Int
        public var language: String
        public var requestId: String
        public var context: String
        public var contextSource: String?
        public var pauseTranscription: Bool?
        /// False bypasses rule-based cleanup too; omitted retains older callers' behavior.
        public var cleanupEnabled: Bool?
        public var postProcessing: String?
        public var alternatives: Bool?
        public var termFix: Bool?
        /// Commands: also match the audio against calibrated targets.
        public var matchPrints: Bool?
        /// A calibration take: the worker stores its print in `command-prints/v2/<this folder>`.
        public var keepPrint: String?
        public var layout: Bool?
        public var app: DecisionApp?
        public var appTerms: [String]?
        public var previousLanguage: String?
        public var speechEnd: Int?
        public var dictionary: [String]
        /// Notes and sounds-like variants of `dictionary` words (Text/TermNotes.swift in the worker).
        public var dictionaryDetails: [String: DictionaryDetail]?
        public init(model: String, samples: Int, language: String, requestId: String, context: String, contextSource: String? = nil,
                    pauseTranscription: Bool? = nil, postProcessing: String? = nil, cleanupEnabled: Bool? = nil, alternatives: Bool? = nil, termFix: Bool? = nil,
                    matchPrints: Bool? = nil, layout: Bool? = nil, app: DecisionApp? = nil, appTerms: [String]? = nil,
                    previousLanguage: String? = nil, speechEnd: Int? = nil, keepPrint: String? = nil, dictionary: [String],
                    dictionaryDetails: [String: DictionaryDetail]? = nil, openAITranscript: String? = nil) {
            self.openAITranscript = openAITranscript
            self.dictionaryDetails = dictionaryDetails
            self.keepPrint = keepPrint
            self.model = model; self.samples = samples; self.language = language; self.requestId = requestId; self.context = context
            self.contextSource = contextSource; self.pauseTranscription = pauseTranscription; self.postProcessing = postProcessing; self.cleanupEnabled = cleanupEnabled
            self.alternatives = alternatives; self.termFix = termFix; self.matchPrints = matchPrints; self.layout = layout
            self.app = app; self.appTerms = appTerms; self.previousLanguage = previousLanguage; self.speechEnd = speechEnd; self.dictionary = dictionary
        }
    }
    /// A pause or sentence hint during the recording: decode up to `cutSample` (live transcription).
    public struct PreparePause: Codable, Sendable, Equatable {
        public var model: String?
        public var requestId: String
        public var endSeconds: Double?
        public var cutSample: Int?
        public var language: String
        public var dictionary: [String]
        public var context: String
        public var contextSource: String?
        /// False bypasses rule-based cleanup too; omitted retains older callers' behavior.
        public var cleanupEnabled: Bool?
        public var postProcessing: String?
        public var alternatives: Bool?
        public var termFix: Bool?
        public var app: DecisionApp?
        public var appTerms: [String]?
        public var sentenceCut: Bool?
        /// Stream text: the worker also sends `streamText` with the words so far.
        public var stream: Bool?
        public var layout: Bool?
        public var dictionaryDetails: [String: DictionaryDetail]?
        public init(model: String?, requestId: String, endSeconds: Double?, cutSample: Int?, language: String, dictionary: [String], context: String,
                    contextSource: String? = nil, postProcessing: String? = nil, cleanupEnabled: Bool? = nil, alternatives: Bool? = nil, termFix: Bool? = nil,
                    app: DecisionApp? = nil, appTerms: [String]? = nil, sentenceCut: Bool? = nil, stream: Bool? = nil, layout: Bool? = nil,
                    dictionaryDetails: [String: DictionaryDetail]? = nil) {
            self.dictionaryDetails = dictionaryDetails
            self.model = model; self.requestId = requestId; self.endSeconds = endSeconds; self.cutSample = cutSample; self.language = language
            self.dictionary = dictionary; self.context = context; self.contextSource = contextSource; self.postProcessing = postProcessing; self.cleanupEnabled = cleanupEnabled
            self.alternatives = alternatives; self.termFix = termFix; self.app = app; self.appTerms = appTerms; self.sentenceCut = sentenceCut
            self.stream = stream; self.layout = layout
        }
    }

    public var action: String {
        switch self {
        case .ping: "ping"
        case .load: "load"
        case .unload: "unload"
        case .loadCleanup: "loadCleanup"
        case .unloadCleanup: "unloadCleanup"
        case .prepareCleanup: "prepareCleanup"
        case .prepareSpeech: "prepareSpeech"
        case .discardPauses: "discardPauses"
        case .transcribe: "transcribe"
        case .prepareTail: "prepareTail"
        case .preparePause: "preparePause"
        case .server: "server"
        case .serverTest: "serverTest"
        case .cancelServerTest: "cancelServerTest"
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: ActionKey.self)
        try container.encode(action, forKey: .action)
        switch self {
        case .load(let value): try value.encode(to: encoder)
        case .loadCleanup(let value): try value.encode(to: encoder)
        case .prepareCleanup(let value): try value.encode(to: encoder)
        case .prepareSpeech(let value): try value.encode(to: encoder)
        case .discardPauses(let value), .serverTest(let value), .cancelServerTest(let value): try value.encode(to: encoder)
        case .transcribe(let value), .prepareTail(let value): try value.encode(to: encoder)
        case .preparePause(let value): try value.encode(to: encoder)
        case .server(let value): try value.encode(to: encoder)
        case .ping, .unload, .unloadCleanup: break
        }
    }

    public init(from decoder: Decoder) throws {
        let action = try decoder.container(keyedBy: ActionKey.self).decode(String.self, forKey: .action)
        switch action {
        case "ping": self = .ping
        case "load": self = .load(try Load(from: decoder))
        case "unload": self = .unload
        case "loadCleanup": self = .loadCleanup(try LoadCleanup(from: decoder))
        case "unloadCleanup": self = .unloadCleanup
        case "prepareCleanup": self = .prepareCleanup(try PrepareCleanup(from: decoder))
        case "prepareSpeech": self = .prepareSpeech(try PrepareSpeech(from: decoder))
        case "discardPauses": self = .discardPauses(try RequestID(from: decoder))
        case "transcribe": self = .transcribe(try Transcribe(from: decoder))
        case "prepareTail": self = .prepareTail(try Transcribe(from: decoder))
        case "preparePause": self = .preparePause(try PreparePause(from: decoder))
        case "server": self = .server(try Server(from: decoder))
        case "cancelServerTest": self = .cancelServerTest(try RequestID(from: decoder))
        case "serverTest": self = .serverTest(try RequestID(from: decoder))
        default: throw HelperProtocolError("Unknown speech action: \(action)")
        }
    }
}

/// Encodes a request as one protocol line (JSON, no newline).
public enum HelperLine {
    public static func encode<Request: Encodable>(_ request: Request) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return String(decoding: try encoder.encode(request), as: UTF8.self)
    }
}

// MARK: - Channel

/// How the coordinator reaches the helpers. The platform's helper host implements it (spawn on
/// demand, supervision, the fd-3 audio relay); tests use a fake. Events come back through the
/// host's event stream into `DictationCoordinator.handle(_:)`.
@MainActor
public protocol HelperChannel: AnyObject {
    /// Writes one request line to `engine`, starting the helper first when it is not running.
    /// Throws when it cannot start (also after the supervisor gave up) or the write fails.
    func send(_ engine: HelperEngine, line: String) throws
    /// Stops a helper on purpose, without an `exited` event; the next request starts it again.
    func restart(_ engine: HelperEngine)
    /// After the supervisor gave up: forget the earlier stops and start the helper (`restarted`).
    func retry(_ engine: HelperEngine) throws
}

public struct HelperChannelError: Error, CustomStringConvertible, LocalizedError, Sendable {
    public let description: String
    public init(_ description: String) { self.description = description }
    public var errorDescription: String? { description }
}
