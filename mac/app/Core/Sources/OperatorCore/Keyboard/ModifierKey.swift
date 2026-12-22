/// CGEventFlags as plain bits: the device-dependent bit of each side, then the generic masks.
/// OperatorCore imports no CoreGraphics; the event tap passes `CGEventFlags.rawValue` through.
public struct ModifierFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    public static let leftControl = ModifierFlags(rawValue: 0x01)
    public static let leftShift = ModifierFlags(rawValue: 0x02)
    public static let rightShift = ModifierFlags(rawValue: 0x04)
    public static let leftCommand = ModifierFlags(rawValue: 0x08)
    public static let rightCommand = ModifierFlags(rawValue: 0x10)
    public static let leftOption = ModifierFlags(rawValue: 0x20)
    public static let rightOption = ModifierFlags(rawValue: 0x40)
    public static let rightControl = ModifierFlags(rawValue: 0x2000)
    public static let shift = ModifierFlags(rawValue: 0x20000)
    public static let control = ModifierFlags(rawValue: 0x40000)
    public static let option = ModifierFlags(rawValue: 0x80000)
    public static let command = ModifierFlags(rawValue: 0x100000)
    public static let function = ModifierFlags(rawValue: 0x800000)

    /// Every device-dependent side bit.
    public static let sides: ModifierFlags = [.leftControl, .rightControl, .leftShift, .rightShift,
                                              .leftOption, .rightOption, .leftCommand, .rightCommand]
    /// The generic masks (fn has only its mask).
    public static let generic: ModifierFlags = [.shift, .control, .option, .command, .function]

    func any(_ other: ModifierFlags) -> Bool { !intersection(other).isEmpty }
}

/// Key codes Operator handles itself (ANSI positions).
public enum KeyCode {
    public static let escape = 53
    public static let returnKey = 36
    public static let keypadEnter = 76
    public static let v = 9
}

/// A modifier key that can be the dictation shortcut alone (Settings → General). Sides are told
/// apart by their device bits.
public enum ModifierKey: String, CaseIterable, Hashable, Sendable {
    case leftControl, rightControl, leftShift, rightShift, leftOption, rightOption, leftCommand, rightCommand
    /// Fn, or the Globe key.
    case fn

    /// The macOS key code.
    public var code: Int {
        switch self {
        case .leftControl: 59
        case .rightControl: 62
        case .leftShift: 56
        case .rightShift: 60
        case .leftOption: 58
        case .rightOption: 61
        case .leftCommand: 55
        case .rightCommand: 54
        case .fn: 63
        }
    }

    public init?(code: Int) {
        guard let key = Self.allCases.first(where: { $0.code == code }) else { return nil }
        self = key
    }

    /// The name in `double:<name>` and `hold:<name>`.
    public var name: String { rawValue }

    public init?(name: String) { self.init(rawValue: name) }

    /// The label as macOS writes it: "right ⌥".
    public var label: String {
        switch self {
        case .leftControl: "left ⌃"
        case .rightControl: "right ⌃"
        case .leftShift: "left ⇧"
        case .rightShift: "right ⇧"
        case .leftOption: "left ⌥"
        case .rightOption: "right ⌥"
        case .leftCommand: "left ⌘"
        case .rightCommand: "right ⌘"
        case .fn: "fn"
        }
    }

    /// This key's device bit (fn has only its mask), the generic mask of its kind, and the other
    /// side's device bit.
    var bits: (own: ModifierFlags, kind: ModifierFlags, other: ModifierFlags) {
        switch self {
        case .leftControl: (.leftControl, .control, .rightControl)
        case .rightControl: (.rightControl, .control, .leftControl)
        case .leftShift: (.leftShift, .shift, .rightShift)
        case .rightShift: (.rightShift, .shift, .leftShift)
        case .leftOption: (.leftOption, .option, .rightOption)
        case .rightOption: (.rightOption, .option, .leftOption)
        case .leftCommand: (.leftCommand, .command, .rightCommand)
        case .rightCommand: (.rightCommand, .command, .leftCommand)
        case .fn: (.function, .function, [])
        }
    }

    /// The flags of this key alone down: its device bit plus its generic mask.
    public var flags: ModifierFlags { bits.own.union(bits.kind) }

    /// Whether the key is down after a flags change. Without device bits (some virtual keyboards)
    /// the generic mask counts unless the other side's bit is set.
    public func isDown(_ flags: ModifierFlags) -> Bool {
        let (own, kind, other) = bits
        return flags.any(own) || (flags.any(kind) && !flags.any(other))
    }

    /// Any other modifier held: the press is not a standalone tap or hold.
    func others(_ flags: ModifierFlags) -> Bool {
        let (own, kind, _) = bits
        return flags.any(ModifierFlags.sides.subtracting(own).union(ModifierFlags.generic.subtracting(kind)))
    }
}
