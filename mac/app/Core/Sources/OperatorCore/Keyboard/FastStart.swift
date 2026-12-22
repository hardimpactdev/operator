/// What the coordinator publishes for the hotkey fast path (Rust `set_activation`): whether it
/// would accept a recording now, plus the settings `record` needs.
public struct ActivationSnapshot: Hashable, Sendable {
    public var armable: Bool
    public var voiceCommands: Bool
    public var sounds: Bool
    public var microphone: String
    public var screenContext: Bool
    public var pauseTranscription: Bool
    /// The microphone records: a finishing gesture plays the stop tone from the keyboard thread.
    public var recording: Bool
    /// The coordinator would stop this recording on a finishing gesture (recording, not quitting):
    /// the keyboard thread may write `stop` to operator-native itself.
    public var stoppable: Bool
    /// The recording belongs to a Local API caller session, which Return does not finish.
    public var callerSession: Bool

    public init(armable: Bool, voiceCommands: Bool, sounds: Bool = true, microphone: String = "",
                screenContext: Bool = false, pauseTranscription: Bool = false, recording: Bool = false,
                stoppable: Bool = false, callerSession: Bool = false) {
        self.armable = armable
        self.voiceCommands = voiceCommands
        self.sounds = sounds
        self.microphone = microphone
        self.screenContext = screenContext
        self.pauseTranscription = pauseTranscription
        self.recording = recording
        self.stoppable = stoppable
        self.callerSession = callerSession
    }
}

/// The `record` the keyboard thread writes to operator-native itself (`source: "hotkey"`), before the
/// main actor reacts. The coordinator adopts `requestID` or cancels it by ID.
public struct FastStartRecord: Hashable, Sendable {
    public var requestID: String
    /// Milliseconds since 1970, the clock the helper uses.
    public var gestureAt: Double
    /// A voice command (the chord), not a dictation.
    public var command: Bool
    public var sounds: Bool
    public var microphone: String
    public var screenContext: Bool
    public var pauseTranscription: Bool
}

/// The fast start decision (port of `activation.rs`). Holds the latest snapshot; a start marks it
/// busy so a second gesture before the next snapshot cannot start another recording.
public struct FastStartGate: Sendable {
    public var snapshot: ActivationSnapshot?
    var sequence: UInt64 = 0

    public init(snapshot: ActivationSnapshot? = nil) { self.snapshot = snapshot }

    /// The record for a gesture, or nil to leave the gesture to the coordinator.
    public mutating func begin(_ gesture: KeyboardGesture, at: Double) -> FastStartRecord? {
        let requestID = "hotkey-\(UInt64(max(at, 0)))-\(sequence)"
        sequence += 1
        return plan(gesture, at: at, requestID: requestID)
    }

    /// Gestures that finish a recording (DictationCoordinator.gesture). A hold cancelled by another
    /// key is left out: a voice command's hold ignores it.
    static let finishing: Set<KeyboardGesture> = [.single, .holdEnd, .toggle, .submit, .commandChord, .cancel]

    /// Whether `gesture` ends the recording now, so its stop tone may play at once. Marks the
    /// snapshot not recording, so one recording gets one tone.
    public mutating func finishes(_ gesture: KeyboardGesture) -> Bool {
        guard let current = snapshot, current.recording, current.sounds, Self.finishing.contains(gesture) else { return false }
        snapshot?.recording = false
        return true
    }

    /// Gestures the coordinator finishes a recording with (DictationCoordinator.gesture), without
    /// Escape and a cancelled hold, whose outcome the coordinator decides.
    static let stopping: Set<KeyboardGesture> = [.single, .holdEnd, .toggle, .submit, .commandChord]

    /// Whether `gesture` stops the recording, so the keyboard thread may write `stop` itself (the
    /// fast stop, under the same rules as a fast start: a published snapshot that says so). Marks
    /// the snapshot not stoppable, so one recording gets one stop.
    public mutating func stops(_ gesture: KeyboardGesture) -> Bool {
        guard let current = snapshot, current.stoppable, Self.stopping.contains(gesture) else { return false }
        if gesture == .submit && current.callerSession { return false }
        snapshot?.stoppable = false
        return true
    }

    /// Whether a press of the shortcut should wake the audio output: a recording may start or finish,
    /// with sounds on.
    public var wakesOutput: Bool { snapshot.map { $0.sounds && ($0.armable || $0.recording) } ?? false }

    mutating func plan(_ gesture: KeyboardGesture, at: Double, requestID: String) -> FastStartRecord? {
        let command: Bool
        switch gesture {
        case .double, .holdStart, .toggle: command = false
        case .commandChord: command = true
        default: return nil
        }
        guard let current = snapshot, current.armable, !command || current.voiceCommands else { return nil }
        snapshot?.armable = false
        return FastStartRecord(requestID: requestID, gestureAt: at, command: command, sounds: current.sounds,
                               microphone: current.microphone, screenContext: current.screenContext,
                               pauseTranscription: current.pauseTranscription && !command)
    }
}
