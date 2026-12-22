import ApplicationServices
import Foundation

/// Whether ⌘V can land, and whether it did (always paste when a
/// field has focus, else leave the text on the clipboard). Fails open: only a clear answer from
/// Accessibility skips a paste or calls it failed; anything unreadable is trusted as before.
enum PasteTarget {
    /// The app answered that nothing has keyboard focus.
    case nothingFocused
    /// The focused element and what it showed before the paste.
    case readable(AXUIElement, PasteSnapshot)
    /// No focused element or text state to read (many web views and custom views).
    case unknown
}

/// What a focused text element shows that a paste changes: its length and its selection.
/// Replacing a selection with text of the same length keeps the length but moves the caret to the
/// end of the pasted text, so the selected range tells that paste apart from one that did not land.
struct PasteSnapshot: Equatable {
    /// AXNumberOfCharacters, or the length of AXValue when nothing cheaper answered.
    var length: Int?
    /// AXSelectedTextRange: the caret or selection.
    var selection: CFRange?
    /// The length came from AXValue (the last resort): read it the same way after the paste.
    var fromValue = false

    var isEmpty: Bool { length == nil && selection == nil }

    static func == (a: PasteSnapshot, b: PasteSnapshot) -> Bool {
        a.length == b.length && a.fromValue == b.fromValue
            && a.selection?.location == b.selection?.location && a.selection?.length == b.selection?.length
    }

    /// After the paste: true when a value read both times changed, false when every value read
    /// both times stayed the same, nil when none can be compared any more.
    func landed(now: PasteSnapshot) -> Bool? {
        var compared = false
        if let before = length, let after = now.length {
            if before != after { return true }
            compared = true
        }
        if let before = selection, let after = now.selection {
            if before.location != after.location || before.length != after.length { return true }
            compared = true
        }
        return compared ? false : nil
    }
}

/// Accessibility timeout for the reads before ⌘V: a hung or busy app must not hold up the paste.
let pasteReadTimeout: Float = 0.1

func pasteTarget(pid: pid_t) -> PasteTarget {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, pasteReadTimeout)
    var focused: CFTypeRef?
    var error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
    if error == .noValue {
        // Electron and Chromium apps expose no focused element until a client asks for their
        // accessibility tree; a freshly launched one answers noValue with a field in focus.
        // Only those accept AXManualAccessibility: ask again, and paste when they still cannot say.
        guard AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success else { return .nothingFocused }
        error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
        if error == .noValue { return .unknown }
    }
    guard error == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unknown }
    let element = focused as! AXUIElement
    AXUIElementSetMessagingTimeout(element, pasteReadTimeout)
    let snapshot = pasteSnapshot(element)
    return snapshot.isEmpty ? .unknown : .readable(element, snapshot)
}

/// The element's length and selection. AXNumberOfCharacters and AXSelectedTextRange are cheap where
/// the value is large (a terminal's scrollback, a long document). The whole AXValue is copied only
/// when neither answers, and after the paste only when it was used before.
func pasteSnapshot(_ element: AXUIElement, like before: PasteSnapshot? = nil) -> PasteSnapshot {
    var snapshot = PasteSnapshot()
    var value: CFTypeRef?
    if before.map({ $0.length != nil && !$0.fromValue }) ?? true,
       AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &value) == .success,
       let count = value as? Int {
        snapshot.length = count
    }
    if before.map({ $0.selection != nil }) ?? true,
       AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
       let value, CFGetTypeID(value) == AXValueGetTypeID() {
        var range = CFRange()
        if AXValueGetValue(value as! AXValue, .cfRange, &range) { snapshot.selection = range }
    }
    let wantsValue = before.map { $0.fromValue } ?? snapshot.isEmpty
    if wantsValue,
       AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
       let text = value as? String {
        snapshot.length = text.utf16.count
        snapshot.fromValue = true
    }
    return snapshot
}

/// After the paste key: checks every 25 ms for up to `PasteCheck.window` whether the focused
/// element's length or selection changed. `done(true)`: it changed; `done(false)`: readable and
/// unchanged the whole time (the paste did not land); `done(nil)`: no longer readable. A change
/// ends the check at once, so the long window only costs time when the paste did not land.
enum PasteCheck {
    static let interval = 0.025
    static let window = 1.05
    static func watch(_ element: AXUIElement, before: PasteSnapshot, done: @escaping (Bool?) -> Void) {
        watch(read: { pasteSnapshot(element, like: before) }, before: before, done: done)
    }

    static func watch(read: @escaping () -> PasteSnapshot, before: PasteSnapshot, waited: Double = 0,
                      done: @escaping (Bool?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            guard let landed = before.landed(now: read()) else { done(nil); return }
            if landed { done(true); return }
            let next = waited + interval
            if next >= window { done(false); return }
            watch(read: read, before: before, waited: next, done: done)
        }
    }
}
