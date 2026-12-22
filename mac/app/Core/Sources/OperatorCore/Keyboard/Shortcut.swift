/// Why a shortcut cannot be used, as shown under the Settings row (the UI adds the final period).
public enum ShortcutRefusal {
    public static let needsModifier = "Add a modifier such as ⌃, ⌥ or ⌘"
    public static let shiftAlone = "Shift alone would block typing. Add ⌃, ⌥ or ⌘"
    public static let pastes = "Operator pastes with ⌘V"
    public static let everyApp = "Every app uses this shortcut"
    public static let optionOnly = "macOS does not accept ⌥ or ⌥⇧ alone. Add ⌃ or ⌘"
    public static let holdRightOption = "Holding right ⌥ would block the command chord"
    public static let holdRightCommand = "Holding right ⌘ would block the command chord"
    public static let commandChord = "Right ⌥ + right ⌘ is the command chord"
    public static let severalModifiers = "Use one modifier alone, or add a key"
    public static let notAShortcutKey = "This key cannot be a shortcut"
}

/// The dictation shortcut, stored in settings.json:
/// `double:<key>` (a double tap starts, a single tap finishes); `hold:<key>` (holding starts
/// after `GestureTiming.holdDelay`, release finishes); `press:<combo>` (toggles); `hold:<combo>`
/// (records while held). Combos: `control+option+shift+command+key<code>`.
public enum Shortcut: Hashable, Sendable {
    case double(ModifierKey)
    case hold(ModifierKey)
    case press(KeyCombo)
    case holdCombo(KeyCombo)

    /// Operator: double-tap right Option.
    public static let `default` = Shortcut.double(.rightOption)

    /// Names stored before shortcuts were recordable.
    static let legacy: [String: Shortcut] = [
        "rightOption": .double(.rightOption), "leftOption": .double(.leftOption),
        "rightCommand": .double(.rightCommand), "fn": .double(.fn), "holdRightOption": .hold(.rightOption),
        "holdLeftOption": .hold(.leftOption), "holdFn": .hold(.fn),
    ]

    /// Parses a stored value, including the legacy names. Nil for anything malformed.
    public init?(parsing name: String) {
        if let legacy = Self.legacy[name] { self = legacy; return }
        guard let colon = name.firstIndex(of: ":") else { return nil }
        let mode = name[..<colon], rest = String(name[name.index(after: colon)...])
        switch mode {
        case "double":
            guard let key = ModifierKey(name: rest) else { return nil }
            self = .double(key)
        case "hold":
            if let key = ModifierKey(name: rest) { self = .hold(key) }
            else if let combo = KeyCombo(parsing: rest) { self = .holdCombo(combo) }
            else { return nil }
        case "press":
            guard let combo = KeyCombo(parsing: rest) else { return nil }
            self = .press(combo)
        default:
            return nil
        }
    }

    /// The stored form (canonical: modifiers in ⌃⌥⇧⌘ order).
    public var name: String {
        switch self {
        case .double(let key): "double:\(key.name)"
        case .hold(let key): "hold:\(key.name)"
        case .press(let combo): "press:\(combo.name)"
        case .holdCombo(let combo): "hold:\(combo.name)"
        }
    }

    /// Dictation stays enabled. Missing, disabled or invalid settings use double-tap right Option.
    public static func setting(_ stored: String?) -> Shortcut {
        guard let stored else { return .default }
        guard let shortcut = Shortcut(parsing: stored), shortcut.conflict == nil else { return .default }
        return shortcut
    }

    /// The modifier key the event tap watches; combinations go through Carbon instead.
    public var modifierKey: ModifierKey? {
        switch self {
        case .double(let key), .hold(let key): key
        default: nil
        }
    }

    /// The combination Carbon registers, with whether it records while held.
    public var combo: (combo: KeyCombo, hold: Bool)? {
        switch self {
        case .press(let combo): (combo, false)
        case .holdCombo(let combo): (combo, true)
        default: nil
        }
    }

    /// The command chord (right Option + right Command) collides with holding either key: the hold
    /// would start recording before the chord completes. A legacy stored value can still hold one;
    /// the gesture machine then keeps the chord off.
    public var allowsCommandChord: Bool {
        self != .hold(.rightOption) && self != .hold(.rightCommand)
    }

    /// Why this shortcut cannot be used; nil when it can. The chord collisions are refused whether
    /// or not voice commands are on, so a recorded shortcut stays valid when the switch changes.
    public var conflict: String? {
        switch self {
        case .hold(.rightOption): ShortcutRefusal.holdRightOption
        case .hold(.rightCommand): ShortcutRefusal.holdRightCommand
        case .press(let combo), .holdCombo(let combo): combo.conflict
        default: nil
        }
    }

    // MARK: Labels (US layout)

    public enum Mode: String, Sendable { case double, hold, press }

    public var mode: Mode {
        switch self {
        case .double: .double
        case .hold, .holdCombo: .hold
        case .press: .press
        }
    }

    /// The keys as macOS writes them: "right ⌥", "⌃⌥Space", "F5".
    public var keysLabel: String {
        switch self {
        case .double(let key), .hold(let key): key.label
        case .press(let combo), .holdCombo(let combo): combo.label
        }
    }

    /// How to start and finish, for hints: "Double-tap" + "right ⌥", then "Tap once more to finish."
    public var parts: (start: String, key: String, finish: String) {
        switch mode {
        case .hold: ("Hold", keysLabel, "Release it to finish.")
        case .press: ("Press", keysLabel, "Press it again to finish.")
        case .double: ("Double-tap", keysLabel, "Tap once more to finish.")
        }
    }

    /// The same keys with another way to start: double-tap or hold a modifier, press or hold a
    /// combination. Nil when the keys cannot start that way (a combination cannot be double-tapped,
    /// a modifier cannot be pressed).
    public func with(mode: Mode) -> Shortcut? {
        switch (self, mode) {
        case (.double(let key), .double), (.hold(let key), .double): .double(key)
        case (.double(let key), .hold), (.hold(let key), .hold): .hold(key)
        case (.press(let combo), .press), (.holdCombo(let combo), .press): .press(combo)
        case (.press(let combo), .hold), (.holdCombo(let combo), .hold): .holdCombo(combo)
        default: nil
        }
    }

    /// What a recording becomes: a shortcut held to talk stays held to talk when other keys are
    /// recorded, unless holding those keys is refused.
    public func recorded(keepingModeOf current: Shortcut) -> Shortcut {
        guard current.mode == .hold, let held = with(mode: .hold), held.conflict == nil else { return self }
        return held
    }
}
