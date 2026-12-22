/// What a shortcut recording produced. The UI shows `error` under the row.
public enum RecordedShortcut: Hashable, Sendable {
    case shortcut(Shortcut)
    case error(String)
    case cancelled

    static func checked(_ shortcut: Shortcut) -> RecordedShortcut {
        if let reason = shortcut.conflict { return .error(reason) }
        return .shortcut(shortcut)
    }
}

/// The shortcut recorder's state machine, fed by the event tap while Settings records. A modifier
/// pressed and released alone gives `double:<key>` (any duration); modifiers plus a key give
/// `press:<combo>`; Escape alone cancels. While it records, gestures start nothing and the Carbon
/// combination is unregistered (`HotKeys.suspend`), so the same keys can be recorded again.
public struct ShortcutRecorder: Sendable {
    /// Modifier keys pressed since all modifiers were last up, in order.
    var seen: [ModifierKey] = []

    public init() {}

    public mutating func flags(code: Int, flags: ModifierFlags) -> RecordedShortcut? {
        if let key = ModifierKey(code: code), key.isDown(flags), !seen.contains(key) { seen.append(key) }
        if flags.any(ModifierFlags.sides.union(.generic)) || seen.isEmpty { return nil }
        let keys = seen
        seen = []
        if keys.count == 1 { return .checked(.double(keys[0])) }
        if Set(keys) == [.rightOption, .rightCommand] { return .error(ShortcutRefusal.commandChord) }
        return .error(ShortcutRefusal.severalModifiers)
    }

    public mutating func keyDown(code: Int, flags: ModifierFlags) -> RecordedShortcut? {
        let modifiers = ComboModifiers(flags: flags)
        if code == KeyCode.escape && modifiers.isEmpty { return .cancelled }
        guard let combo = KeyCombo(modifiers: modifiers, code: code) else { return .error(ShortcutRefusal.notAShortcutKey) }
        return .checked(.press(combo))
    }
}
