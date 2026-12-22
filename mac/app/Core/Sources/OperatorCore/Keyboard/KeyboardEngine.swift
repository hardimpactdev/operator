/// One event from the passive event tap, as plain values.
public enum KeyEvent: Hashable, Sendable {
    case keyDown(code: Int, flags: ModifierFlags)
    case flagsChanged(code: Int, flags: ModifierFlags)
}

/// What the engine made of one event.
public struct KeyboardOutput: Hashable, Sendable {
    /// In order; Escape during a started hold gives `cancel` then `holdCancel`.
    public var gestures: [KeyboardGesture]
    /// The recorder finished: send `shortcut-recorded` and unsuspend the hot key.
    public var recorded: RecordedShortcut?
    /// Schedule `holdDue(generation:)` after `GestureTiming.holdDelay`.
    public var holdTimer: UInt64?

    public init(gestures: [KeyboardGesture] = [], recorded: RecordedShortcut? = nil, holdTimer: UInt64? = nil) {
        self.gestures = gestures
        self.recorded = recorded
        self.holdTimer = holdTimer
    }
}

/// The event tap's whole decision, without CoreGraphics: the recorder when Settings records,
/// otherwise Escape, Return and the gesture machine. The tap holds it behind a lock.
public struct KeyboardEngine: Sendable {
    public private(set) var machine: GestureMachine
    public private(set) var recorder: ShortcutRecorder?
    /// Escape is a registered Carbon hot key now: the tap does not send it a second time.
    public var escapeRegistered = false
    /// Return and keypad Enter are registered for "submit": they are no "other key".
    public var submitRegistered = false

    public init(shortcut: Shortcut = .default, commandsEnabled: Bool = false) {
        machine = GestureMachine(shortcut: shortcut, commandsEnabled: commandsEnabled)
    }

    public var shortcut: Shortcut { machine.shortcut }

    /// Settings changed the shortcut: start over with it.
    public mutating func set(shortcut: Shortcut) {
        guard shortcut != machine.shortcut else { return }
        machine = GestureMachine(shortcut: shortcut, commandsEnabled: machine.commandsEnabled)
    }

    public var commandsEnabled: Bool {
        get { machine.commandsEnabled }
        set { machine.commandsEnabled = newValue }
    }

    public var isRecordingShortcut: Bool { recorder != nil }

    /// Starts or stops recording a shortcut.
    public mutating func recordShortcut(_ active: Bool) {
        recorder = active ? ShortcutRecorder() : nil
        machine = GestureMachine(shortcut: machine.shortcut, commandsEnabled: machine.commandsEnabled)
    }

    /// Forgets presses in progress (the tap was disabled and may have missed events).
    public mutating func reset() {
        machine = GestureMachine(shortcut: machine.shortcut, commandsEnabled: machine.commandsEnabled)
    }

    public mutating func handle(_ event: KeyEvent, at time: Double) -> KeyboardOutput {
        if var recorder {
            // The recorder is listening: the keys start nothing.
            let result = switch event {
            case .keyDown(let code, let flags): recorder.keyDown(code: code, flags: flags)
            case .flagsChanged(let code, let flags): recorder.flags(code: code, flags: flags)
            }
            self.recorder = result == nil ? recorder : nil
            machine = GestureMachine(shortcut: machine.shortcut, commandsEnabled: machine.commandsEnabled)
            return KeyboardOutput(recorded: result)
        }
        switch event {
        case .keyDown(let code, _):
            var output = KeyboardOutput()
            if code == KeyCode.escape && !escapeRegistered { output.gestures.append(.cancel) }
            // Return while it finishes a dictation ("submit") is no other key: it must not cancel
            // a held shortcut. It still cancels a chord in progress.
            let submit = (code == KeyCode.returnKey || code == KeyCode.keypadEnter) && submitRegistered
            if submit {
                machine.chord.cancel()
            } else if let cancelled = machine.keyDown() {
                output.gestures.append(cancelled)
            }
            return output
        case .flagsChanged(let code, let flags):
            let gesture = machine.flags(code: code, flags: flags, time: time)
            return KeyboardOutput(gestures: gesture.map { [$0] } ?? [], holdTimer: machine.pendingHold)
        }
    }

    /// The hold timer of `generation` fired.
    public mutating func holdDue(generation: UInt64) -> KeyboardGesture? {
        machine.holdDue(generation: generation)
    }
}
