/// What the keyboard asks the dictation coordinator to do. Raw values are the gesture names the
/// Rust event tap emitted (`App.tsx` reads them).
public enum KeyboardGesture: String, Hashable, Sendable {
    /// A double tap of the modifier shortcut: start (or finish) a dictation.
    case double
    /// A single standalone tap: only finishes a recording (or shows a hint).
    case single
    /// A `press:` combination: start, or finish when recording.
    case toggle
    /// A hold reached `holdDelay` (modifier) or a `hold:` combination went down: start.
    case holdStart
    /// The held key was released: finish.
    case holdEnd
    /// Another key or modifier arrived during a started hold: cancel that recording.
    case holdCancel
    /// Escape: cancel without paste.
    case cancel = "escape"
    /// Return or keypad Enter while recording: finish, paste, then press Return.
    case submit
    /// Right Option + right Command pressed and released together: a voice command.
    case commandChord = "command"

    /// Gestures the fast start path may turn into a `record` before the UI reacts.
    public var startsRecording: Bool { self == .double || self == .holdStart || self == .toggle }
}

public enum GestureTiming {
    /// A standalone tap is shorter than this (seconds); so is the whole command chord.
    public static let tap = 0.5
    /// Two taps closer than this (seconds, release to release) are a double tap.
    public static let doubleTap = 0.35
    /// A standalone press held this long (seconds) starts a hold.
    public static let holdDelay = 0.3
}

/// The command chord: right Option and right Command go down together and both come up within
/// `GestureTiming.tap`, with no other key or modifier in between.
struct CommandChord: Equatable {
    var option = false
    var command = false
    var started: Double?
    var blocked = false

    mutating func cancel() { blocked = true; started = nil }

    /// Returns true when the chord completes with this flags change.
    mutating func update(option: Bool, command: Bool, other: Bool, time: Double) -> Bool {
        if !self.option && !self.command { blocked = false }
        if other { cancel() }
        if option && command && !(self.option && self.command) && started == nil && !blocked { started = time }
        self.option = option
        self.command = command
        guard !option && !command else { return false }
        let triggered = !blocked && started.map { time - $0 < GestureTiming.tap } == true
        started = nil
        blocked = false
        return triggered
    }
}

/// The modifier-key gestures, fed by the event tap's flags changes and key downs. Pure: the tap
/// supplies key codes, flags and a monotonic time in seconds; a hold's timer calls `holdDue`.
///
/// The dictation shortcut and the command chord share right Option. They coexist this way:
/// the chord is tracked on every flags change, and while right Command is down (or the chord is
/// in progress) a right-Option change is "another key", never a tap. So the chord's own right-Option
/// press and release never count toward a double tap, and they also clear a tap made just before
/// the chord. A right-Command shortcut gets the same treatment from right Option. The chord fires
/// only when `commandsEnabled` is on and the shortcut does not hold a chord key; when commands are
/// off it does nothing, and right Option behaves exactly as Operator's dictation key (its keys were
/// never taps there either). Holding right Option or right Command is refused as a shortcut.
public struct GestureMachine: Sendable {
    enum Hold: Equatable {
        case none
        /// A standalone press of this generation, not yet long enough.
        case pending(UInt64)
        case started
    }

    public let shortcut: Shortcut
    public var commandsEnabled: Bool
    var down = false
    var standalone = false
    var pressed = 0.0
    var last: Double?
    var hold = Hold.none
    var generation: UInt64 = 0
    var chord = CommandChord()
    var commandOptionPressed: Double?

    public init(shortcut: Shortcut = .default, commandsEnabled: Bool = false) {
        self.shortcut = shortcut
        self.commandsEnabled = commandsEnabled
    }

    /// Another key or modifier: no tap or hold continues. A started hold is cancelled.
    public mutating func other() -> KeyboardGesture? {
        standalone = false
        last = nil
        let started = hold == .started
        hold = .none
        return started ? .holdCancel : nil
    }

    /// A key down that is not the shortcut: it cancels the chord in progress and any tap or hold.
    public mutating func keyDown() -> KeyboardGesture? {
        commandOptionPressed = nil
        chord.cancel()
        return other()
    }

    /// A flags change: the dictation gesture or the command chord.
    public mutating func flags(code: Int, flags: ModifierFlags, time: Double) -> KeyboardGesture? {
        let option = ModifierKey.rightOption.isDown(flags)
        let command = ModifierKey.rightCommand.isDown(flags)
        let chordOther = flags.any([.leftCommand, .leftOption, .shift, .control, .function])
        let key = shortcut.modifierKey
        // Right Option also finishes a command when dictation uses another shortcut or is off.
        // This path emits only a single tap, so it can never start a dictation.
        var finishCommand = false
        if commandsEnabled && key != .rightOption {
            if command || chordOther { commandOptionPressed = nil }
            if option && !chord.option && !command && !chordOther { commandOptionPressed = time }
            if !option && chord.option {
                finishCommand = commandOptionPressed.map { time - $0 < GestureTiming.tap } == true
                commandOptionPressed = nil
            }
        } else { commandOptionPressed = nil }
        // The chord's keys never count as dictation taps of the other chord key.
        let partner = switch key {
        case .rightOption: command || chord.command
        case .rightCommand: option || chord.option
        default: false
        }
        let suppress = partner || chord.started != nil
        let completed = chord.update(option: option, command: command, other: chordOther, time: time)
        let fires = completed && commandsEnabled && shortcut.allowsCommandChord
        guard let key else { return fires ? .commandChord : finishCommand ? .single : nil }
        var event: KeyboardGesture?
        if code != key.code || suppress { event = other() }
        if code == key.code {
            let gesture = trigger(down: key.isDown(flags), other: key.others(flags) || partner, time: time)
            if !suppress { event = event ?? gesture }
        }
        return fires ? .commandChord : event ?? (finishCommand ? .single : nil)
    }

    mutating func trigger(down: Bool, other: Bool, time: Double) -> KeyboardGesture? {
        let previous = self.down
        self.down = down
        let holds = if case .hold = shortcut { true } else { false }
        if down && !previous {
            pressed = time
            standalone = !other
            if holds && standalone {
                generation += 1
                hold = .pending(generation)
            }
            return nil
        }
        if !down && previous && hold == .started {
            hold = .none
            return .holdEnd
        }
        if !down { hold = .none }
        if down || !previous || !standalone || time - pressed >= GestureTiming.tap { return nil }
        // In hold mode a short tap only finishes a recording (or shows a hint).
        if holds { return .single }
        let double = last.map { time - $0 < GestureTiming.doubleTap } == true
        last = double ? nil : time
        return double ? .double : .single
    }

    /// The hold timer: starts the recording when the press of `generation` is still held alone.
    public mutating func holdDue(generation: UInt64) -> KeyboardGesture? {
        guard hold == .pending(generation), down, standalone else { return nil }
        hold = .started
        return .holdStart
    }

    /// The generation a hold timer must be scheduled for, if a standalone press is pending.
    public var pendingHold: UInt64? {
        if case .pending(let generation) = hold { generation } else { nil }
    }
}
