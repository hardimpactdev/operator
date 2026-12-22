/// Carbon hot key IDs. One handler serves them all.
public enum HotKeyID: UInt32, CaseIterable, Sendable {
    /// Plain Escape while capturing or while command work runs.
    case escape = 1
    /// The recorded `press:`/`hold:` combination.
    case combination = 2
    /// Return (36) while recording: finish and press Return after the paste.
    case returnKey = 3
    /// Keypad Enter (76), the same as Return.
    case keypadEnter = 4

    /// The key code for the fixed hot keys; the combination has its own.
    public var keyCode: Int? {
        switch self {
        case .escape: KeyCode.escape
        case .returnKey: KeyCode.returnKey
        case .keypadEnter: KeyCode.keypadEnter
        case .combination: nil
        }
    }

    /// The gesture a press of a fixed hot key sends.
    public var pressGesture: KeyboardGesture? {
        switch self {
        case .escape: .cancel
        case .returnKey, .keypadEnter: .submit
        case .combination: nil
        }
    }
}

public enum HotKeyEventKind: Sendable { case pressed, released }

/// The registered combination and what it does: `press:` toggles, `hold:` records while held.
public struct HotKeyBinding: Hashable, Sendable {
    public var combo: KeyCombo
    public var hold: Bool

    public init(combo: KeyCombo, hold: Bool) {
        self.combo = combo
        self.hold = hold
    }

    public init?(_ shortcut: Shortcut) {
        guard let (combo, hold) = shortcut.combo else { return nil }
        self.init(combo: combo, hold: hold)
    }

    /// The gesture for a hot key event. `down` ignores key repeat: one press, one gesture.
    public func gesture(_ kind: HotKeyEventKind, down: inout Bool) -> KeyboardGesture? {
        switch kind {
        case .pressed where !down:
            down = true
            return hold ? .holdStart : .toggle
        case .released where down:
            down = false
            return hold ? .holdEnd : nil
        default:
            return nil
        }
    }
}

/// A Carbon registration error as the Settings message.
public enum HotKeyError {
    public static func message(code: Int32) -> String {
        switch code {
        case -9878: "macOS or another app already uses this shortcut"
        case -9879: "macOS does not accept this shortcut"
        default: "macOS refused this shortcut (error \(code))"
        }
    }
}

/// Which keys Operator reserves as Carbon hot keys for a dictation state, so the key never reaches
/// the focused app: Escape while arming or recording (and while command work runs), Return and
/// keypad Enter while arming or recording.
public struct KeyReservation: Hashable, Sendable {
    public var escape: Bool
    public var submit: Bool

    public init(escape: Bool, submit: Bool) {
        self.escape = escape
        self.submit = submit
    }

    /// Whether a dictation status captures keys.
    public static func captures(status: String) -> Bool { status == "arming" || status == "recording" }

    /// A caller session's capture reserves nothing: its caller owns Escape and Return.
    public init(status: String, commandActive: Bool, callerSession: Bool = false) {
        let capturing = Self.captures(status: status) && !callerSession
        self.init(escape: capturing || commandActive, submit: capturing)
    }

    public static let none = KeyReservation(escape: false, submit: false)
}
