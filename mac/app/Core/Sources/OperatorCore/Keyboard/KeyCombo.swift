/// The generic modifiers of a key combination; sides are not told apart.
public struct ComboModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let control = ComboModifiers(rawValue: 1)
    public static let option = ComboModifiers(rawValue: 2)
    public static let shift = ComboModifiers(rawValue: 4)
    public static let command = ComboModifiers(rawValue: 8)

    /// Names and symbols in the order macOS shows them (⌃⌥⇧⌘), which is also the stored order.
    static let ordered: [(ComboModifiers, name: String, symbol: String)] = [
        (.control, "control", "⌃"), (.option, "option", "⌥"), (.shift, "shift", "⇧"), (.command, "command", "⌘"),
    ]

    /// The generic modifiers held in an event's flags (fn is ignored: Carbon cannot use it).
    public init(flags: ModifierFlags) {
        var result: ComboModifiers = []
        if flags.any([.control, .leftControl, .rightControl]) { result.insert(.control) }
        if flags.any([.option, .leftOption, .rightOption]) { result.insert(.option) }
        if flags.any([.shift, .leftShift, .rightShift]) { result.insert(.shift) }
        if flags.any([.command, .leftCommand, .rightCommand]) { result.insert(.command) }
        self = result
    }

    /// Carbon's modifier mask: cmdKey 0x100, shiftKey 0x200, optionKey 0x800, controlKey 0x1000.
    public var carbon: UInt32 {
        var mask: UInt32 = 0
        if contains(.command) { mask |= 0x100 }
        if contains(.shift) { mask |= 0x200 }
        if contains(.option) { mask |= 0x800 }
        if contains(.control) { mask |= 0x1000 }
        return mask
    }

    public var symbols: String { Self.ordered.filter { contains($0.0) }.map(\.symbol).joined() }
}

/// A key combination for `press:` and `hold:`: generic modifiers plus one key code. Registered
/// as a Carbon hot key (ID 2), so the keystroke never reaches the focused app.
public struct KeyCombo: Hashable, Sendable {
    public var modifiers: ComboModifiers
    public var code: UInt16

    /// Key codes of F1–F20, which may be a shortcut without a modifier.
    public static let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107,
                                                113, 106, 64, 79, 80, 90]

    /// Any key except the modifiers themselves and Caps Lock (54–63).
    public init?(modifiers: ComboModifiers, code: Int) {
        guard modifiers.rawValue < 16, (0..<128).contains(code), !(54...63).contains(code) else { return nil }
        self.modifiers = modifiers
        self.code = UInt16(code)
    }

    /// `control+option+key49`: modifiers in any order, each once, then `key<code>`.
    public init?(parsing text: String) {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), last.hasPrefix("key") else { return nil }
        let digits = String(last.dropFirst(3))
        guard let code = Int(digits), String(code) == digits else { return nil }
        var modifiers: ComboModifiers = []
        for part in parts {
            guard let (bit, _, _) = ComboModifiers.ordered.first(where: { $0.name == part }),
                  !modifiers.contains(bit) else { return nil }
            modifiers.insert(bit)
        }
        self.init(modifiers: modifiers, code: code)
    }

    /// The stored form, modifiers in ⌃⌥⇧⌘ order.
    public var name: String {
        (ComboModifiers.ordered.filter { modifiers.contains($0.0) }.map(\.name) + ["key\(code)"]).joined(separator: "+")
    }

    public var isFunctionKey: Bool { Self.functionKeys.contains(code) }

    /// The keys as macOS writes them (US layout): "⌃⌥Space", "F5".
    public var label: String { modifiers.symbols + KeyLabels.name(code: Int(code)) }

    /// Why this combination cannot be the shortcut; nil when it can.
    public var conflict: String? {
        if isFunctionKey { return nil }
        switch (modifiers, code) {
        case ([], _): return ShortcutRefusal.needsModifier
        case (.shift, _): return ShortcutRefusal.shiftAlone
        // Operator's paste sends ⌘V (key code 9); a hot key would swallow it.
        case (.command, 9): return ShortcutRefusal.pastes
        // ⌘A, ⌘Z, ⌘X, ⌘C, ⌘Q, ⌘W (by key position) and ⌘Tab.
        case (.command, 0), (.command, 6), (.command, 7), (.command, 8), (.command, 12), (.command, 13),
             (.command, 48): return ShortcutRefusal.everyApp
        // Since macOS 15 RegisterEventHotKey refuses ⌥ or ⌥⇧ without ⌃ or ⌘ (they type characters).
        case (.option, _), ([.option, .shift], _): return ShortcutRefusal.optionOnly
        default: return nil
        }
    }
}

/// Key labels by macOS key code (ANSI positions; other layouts show the US key).
public enum KeyLabels {
    static let names: [Int: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 10: "§", 11: "B", 12: "Q",
        13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=",
        25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        36: "Return", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M",
        47: ".", 48: "Tab", 49: "Space", 50: "`", 51: "Delete", 53: "Esc", 65: "Keypad .", 67: "Keypad *",
        69: "Keypad +", 71: "Clear", 75: "Keypad /", 76: "Enter", 78: "Keypad -", 81: "Keypad =", 82: "Keypad 0",
        83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3", 86: "Keypad 4", 87: "Keypad 5", 88: "Keypad 6",
        89: "Keypad 7", 91: "Keypad 8", 92: "Keypad 9", 114: "Help", 115: "Home", 116: "Page Up", 117: "⌦",
        119: "End", 121: "Page Down", 123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19",
        90: "F20",
    ]

    /// "Space", "F5", or "Key 93" for a code without a US label.
    public static func name(code: Int) -> String { names[code] ?? "Key \(code)" }
}
