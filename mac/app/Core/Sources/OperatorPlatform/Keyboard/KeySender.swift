import CoreGraphics
import OperatorCore

public struct KeySendError: Error, Equatable, Sendable {
    public var message: String
}

/// ⌘V and Return, posted from the app process (it holds Accessibility, not the helpers).
public enum KeySender {
    /// ⌘V for the paste. On failure the transcript stays on the clipboard.
    public static func paste() throws(KeySendError) {
        guard KeyboardPermissions.accessibility else {
            throw KeySendError(message: "Enable Operator in System Settings → Privacy & Security → Accessibility to paste.")
        }
        try post(events(code: KeyCode.v, flags: .maskCommand, failure: "Unable to create paste key"))
    }

    /// Return, for a dictation finished with Return ("submit"): sent after the paste landed.
    public static func pressReturn() throws(KeySendError) {
        guard KeyboardPermissions.accessibility else {
            throw KeySendError(message: "Accessibility is needed to press Return.")
        }
        try post(events(code: KeyCode.returnKey, flags: [], failure: "Unable to create the Return key"))
    }

    /// Key down and key up with exactly `flags` (none for Return, so a held modifier cannot turn
    /// it into another shortcut).
    static func events(code: Int, flags: CGEventFlags, failure: String) throws(KeySendError) -> [CGEvent] {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw KeySendError(message: "Unable to create keyboard event source")
        }
        var events: [CGEvent] = []
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down) else {
                throw KeySendError(message: failure)
            }
            event.flags = flags
            events.append(event)
        }
        return events
    }

    private static func post(_ events: [CGEvent]) {
        for event in events { event.post(tap: .cghidEventTap) }
    }
}
