import Foundation

// The joins between the coordinator's types and the stores, keyboard and Local API: plain
// conversions, so the app only wires objects together.

// MARK: JSON

extension HelperJSON {
    /// As stored in the state files: whole numbers stay integers, as JavaScript wrote them.
    public var stored: StoredJSON {
        switch self {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): value.rounded() == value && abs(value) < 9e15 ? .int(Int64(value)) : .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(\.stored))
        case .object(let values): .object(values.mapValues(\.stored))
        }
    }

    /// As the Local API sends it.
    public var control: ControlJSON {
        switch self {
        case .null: .null
        case .bool(let value): .bool(value)
        case .number(let value): value.rounded() == value && abs(value) < 9e15 ? .int(Int64(value)) : .double(value)
        case .string(let value): .string(value)
        case .array(let values): .array(values.map(\.control))
        case .object(let values): .object(values.mapValues(\.control))
        }
    }
}

// MARK: Settings → coordinator

extension DictationSettings {
    /// Below this much memory Qwen3.5 4B does not load (`largeMemoryBytes` in src/defaults.ts:
    /// Macs sold with 16 GB report 16 GiB; anything from 15 GiB counts).
    public static let largeMemoryBytes: UInt64 = 15 << 30

    /// The coordinator's settings from the stored ones. `deviceToken`: a signed-in device's token
    /// from the Keychain (Phase 2); without one, the hand-entered token. `memoryBytes`: this Mac's
    /// memory; on a smaller Mac post-processing is off.
    public init(_ settings: Settings, dictionaryEnabled: Bool, memoryBytes: UInt64, deviceToken: String? = nil) {
        self.init()
        recordingSounds = settings.recordingSounds
        microphone = settings.microphone
        screenContext = settings.screenContext
        streamText = settings.streamText
        rewrite = settings.rewrite
        cleanupEnabled = settings.cleanupEnabled
        abbreviateUnits = settings.cleanupEnabled && settings.abbreviateUnits
        profanityFilter = settings.profanityFilter
        spokenPunctuation = settings.cleanupEnabled && settings.spokenPunctuation
        layout = DictationLayoutMode(rawValue: settings.layout.rawValue) ?? .apps
        layoutApps = settings.layoutApps.map(\.id)
        self.dictionaryEnabled = dictionaryEnabled
        learnFromCorrections = settings.learnFromCorrections
        postProcessing = settings.cleanupEnabled ? settings.cleanupEngine.model(memoryBytes: memoryBytes) : "none"
        speechModel = settings.speechEngine.rawValue
        language = settings.language.rawValue
        voiceCommands = settings.voiceCommands
        cohereMetal = settings.cohereMetal
        let server = settings.server
        openAI = server.usesOpenAI
        openAIMode = server.openAIMode
        self.server = DictationServerSettings(
            enabled: server.usesOperator, address: server.address,
            token: server.account == nil ? server.token : deviceToken ?? "",
            platform: server.platform, signedIn: server.account != nil)
        let parts = Shortcut.setting(settings.shortcut).parts
        shortcutStartHint = "\(parts.start) \(parts.key)"
    }
}

// MARK: Coordinator → transcripts

extension Run {
    /// A finished dictation as the history stores it.
    public init(_ record: DictationRunRecord) {
        self.init(id: record.id, text: record.text, mode: Mode(rawValue: record.mode.rawValue), model: record.model,
                  seconds: record.seconds, duration: record.duration, language: record.language, created: record.created,
                  appId: record.appId, appName: record.appName, place: record.place,
                  delivery: record.delivery.flatMap { Delivery(rawValue: $0.rawValue) })
        cleanup = record.cleanup?.stored
        termFix = record.termFix?.stored
        route = record.route?.stored
        server = record.server?.stored
        if let review = record.review?.stored.object { extra.merge(review) { $1 } }
    }
}

// MARK: Keyboard ↔ coordinator

extension DictationGesture {
    /// The same names, except the keyboard's `cancel` (Escape) is the coordinator's `escape`.
    public init(_ gesture: KeyboardGesture) {
        switch gesture {
        case .double: self = .double
        case .single: self = .single
        case .toggle: self = .toggle
        case .holdStart: self = .holdStart
        case .holdEnd: self = .holdEnd
        case .holdCancel: self = .holdCancel
        case .cancel: self = .escape
        case .submit: self = .submit
        case .commandChord: self = .command
        }
    }
}

extension ActivationSnapshot {
    public init(_ activation: DictationActivation) {
        self.init(armable: activation.armable, voiceCommands: activation.voiceCommands, sounds: activation.sounds,
                  microphone: activation.microphone, screenContext: activation.screenContext,
                  pauseTranscription: activation.pauseTranscription, recording: activation.recording,
                  stoppable: activation.stoppable, callerSession: activation.callerSession)
    }
}

extension KeyReservation {
    /// Escape while capturing or while a command runs; Return and keypad Enter while capturing
    /// (Rust `publish_status` → `escape::reserve`); nothing for a caller session's capture.
    public init(_ status: DictationStatus) {
        self.init(status: status.status.rawValue, commandActive: status.commandActive, callerSession: status.callerSession)
    }
}

extension NativeRequest.Record {
    /// The `record` the keyboard thread writes itself for a fast start.
    public init(_ record: FastStartRecord) {
        self.init(sounds: record.sounds, microphone: record.microphone, screenContext: record.screenContext,
                  pauseTranscription: record.pauseTranscription, requestId: record.requestID, source: "hotkey",
                  gestureAt: record.gestureAt, retainRecording: !record.command)
    }
}

// MARK: Coordinator → Local API

extension ControlReply {
    public init(_ result: DictationControlResult) {
        var fields: [String: ControlJSON] = [:]
        if let action = result.action { fields["action"] = .string(action) }
        if let status = result.status { fields["status"] = .string(status) }
        if let error = result.error { fields["error"] = .string(error) }
        if let transcribed = result.transcribed { fields["transcribed"] = .bool(transcribed) }
        if let pasted = result.pasted { fields["pasted"] = .bool(pasted) }
        if let session = result.session { fields["session"] = .string(session) }
        if let text = result.text { fields["text"] = .string(text) }
        self.init(code: result.code, fields)
    }
}

extension StatusSnapshot {
    /// `/status` from the coordinator's snapshot; the server adds `keyboard`.
    public init(_ status: DictationStatus) {
        let screen = status.lastScreenContext.flatMap { context -> ScreenContext? in
            guard context.object != nil else { return nil }
            return ScreenContext(tokens: context["tokens"]?.int ?? 0, promptTokens: context["promptTokens"]?.int ?? 0,
                                 reason: context["reason"]?.string ?? "", source: context["source"]?.string)
        }
        let counts = status.cleanupCounts
        self.init(
            status: Status(rawValue: status.status.rawValue) ?? .idle, commandActive: status.commandActive,
            cancelledAt: status.cancelledAt, model: status.model, loaded: status.loaded,
            queued: status.queued, autoPaste: status.autoPaste, pauseTranscription: status.pauseTranscription,
            pausePreparedSeconds: status.pausePreparedSeconds, lastPauseTranscription: status.lastPauseTranscription?.control,
            microphone: status.microphone, lastScreenContext: screen,
            postProcessing: PostProcessing(model: status.postProcessingModel, state: status.postProcessingState,
                                           cleaned: counts.cleaned, keptOriginal: counts.keptOriginal, timedOut: counts.timedOut,
                                           unchanged: counts.unchanged, alternativesOffered: counts.alternativesOffered,
                                           alternativesApplied: counts.alternativesApplied, message: status.cleanupMessage),
            termFix: status.termFix, languageDetector: status.languageDetector, language: status.language,
            lastRoute: status.lastRoute?.control,
            server: status.server.map { Server(state: $0.state, name: $0.name, latency: $0.latency, error: $0.error) },
            error: status.error)
    }
}

// MARK: Status fan-out

/// The coordinator's status sink as closures: `/status`'s board, the reserved keys, and the fast
/// path's snapshot. Each closure runs on the main actor.
@MainActor
public final class DictationStatusRelay: DictationStatusSink {
    private let onStatus: @MainActor (DictationStatus) -> Void
    private let onActivation: @MainActor (DictationActivation) -> Void

    public init(status: @escaping @MainActor (DictationStatus) -> Void, activation: @escaping @MainActor (DictationActivation) -> Void) {
        onStatus = status
        onActivation = activation
    }

    public func publish(_ status: DictationStatus) { onStatus(status) }
    public func publish(_ activation: DictationActivation) { onActivation(activation) }
}

/// The Local API's view of the coordinator: the latest `/status` from a board, and the dictation
/// routes answered by the coordinator on the main actor. The request's expiry is checked here.
public final class CoordinatorControlHandler: ControlHandler {
    public let board: StatusBoard
    private let coordinator: @MainActor () -> DictationCoordinator?

    /// `coordinator`: read on the main actor for each request (nil while Operator starts: 503).
    public init(board: StatusBoard = StatusBoard(), coordinator: @escaping @MainActor () -> DictationCoordinator?) {
        self.board = board
        self.coordinator = coordinator
    }

    public func statusSnapshot() -> StatusSnapshot? { board.current }

    public func handleDictation(_ request: DictationRequest) async -> ControlReply {
        if request.isExpired { return .expired }
        if let session = request.session, request.action == .stop || request.action == .wait {
            guard let coordinator = await MainActor.run(body: { coordinator() }) else { return ControlReply(code: 503, ["error": "Operator is starting"]) }
            if request.action == .wait { return ControlReply(await coordinator.waitSession(session)) }
            return ControlReply(await coordinator.stopSession(session))
        }
        let action: DictationControlAction? = switch request.action {
        case .toggle: .toggle
        case .start: .start
        case .stop: .stop
        case .cancel: .cancel
        // A wait always carries a session (parseOptions), so it never gets here.
        case .stopAndWait, .wait: nil
        }
        if let action {
            return await MainActor.run {
                guard let coordinator = coordinator() else { return ControlReply(code: 503, ["error": "Operator is starting"]) }
                // Handled after the deadline (the main actor was busy): refuse, as React did.
                if request.isExpired { return .expired }
                if let session = request.session {
                    return ControlReply(action == .cancel ? coordinator.cancelSession(session) : coordinator.startSession(session))
                }
                return ControlReply(coordinator.control(action, paste: request.paste))
            }
        }
        guard let coordinator = await MainActor.run(body: { coordinator() }) else { return ControlReply(code: 503, ["error": "Operator is starting"]) }
        return ControlReply(await coordinator.stopAndWait())
    }
}
