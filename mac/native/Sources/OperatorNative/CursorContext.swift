import AppKit
import ApplicationServices
import Foundation

/// Reads a small, ephemeral text window immediately before and after the focused caret/selection
/// via macOS Accessibility (`AXSelectedTextRange` + `AXStringForRange`, with a bounded `AXValue`
/// fallback). Skips secure fields, Operator itself, and terminal apps whose AX value exposes
/// non-editable scrollback buffers.
enum CursorReader {
    /// UTF-16 code units to read on each side of the caret/selection.
    static let windowUnits = 80
    /// Upper bound for falling back to copying the entire `AXValue` string.
    static let maxValueFallbackUnits = 20_000
    /// Tight timeout so reading cursor context never delays recording start or paste.
    static let readTimeout: Float = 0.05

    /// Terminal emulators expose full scrollbacks with non-editable selections (e.g. Ghostty `0+0`).
    private static let skippedBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper",
        "org.alacritty",
        "com.github.wez.wezterm",
    ]

    static func shouldSkip(bundleID: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        if bundleID == ProductIdentity.bundleID || bundleID == ProductIdentity.bundleID + ".dev"
            || bundleID == Bundle.main.bundleIdentifier {
            return true
        }
        return skippedBundleIDs.contains(bundleID)
    }

    /// Captures cursor context for `pid`'s focused text element (used at recording start).
    static func capture(pid: pid_t?) -> CursorContext? {
        guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let bundleID = app.bundleIdentifier ?? ""
        guard !shouldSkip(bundleID: bundleID) else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, readTimeout)
        var focused: CFTypeRef?
        var error = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused)
        if error == .noValue {
            if AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
                error = AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focused)
            }
        }
        guard error == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, readTimeout)
        let snapshot = pasteSnapshot(element)
        return read(element: element, snapshot: snapshot, bundleID: bundleID)
    }

    /// Reads cursor context from an already-fetched focused `AXUIElement` and `PasteSnapshot`
    /// (used right before `⌘V` inside `paste()` with zero redundant element lookups).
    static func read(element: AXUIElement, snapshot: PasteSnapshot, bundleID: String) -> CursorContext? {
        guard !shouldSkip(bundleID: bundleID) else { return nil }
        guard let selection = snapshot.selection, selection.location >= 0, selection.length >= 0 else { return nil }
        // Skip password/secure text fields.
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           subroleRef as? String == kAXSecureTextFieldSubrole {
            return nil
        }
        // Skip non-editable static elements when the app explicitly reports AXTextField/AXTextArea vs static text.
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String, role == kAXStaticTextRole {
            return nil
        }

        let start = selection.location
        let end = start + selection.length
        let total = snapshot.length

        // Fast path: ask Accessibility for only the tiny UTF-16 slice before and after the selection.
        let beforeStart = max(0, start - windowUnits)
        let beforeLen = start - beforeStart
        let beforeFast: String? = beforeLen == 0 ? "" : stringForRange(element, location: beforeStart, length: beforeLen)

        let afterFast: String?
        if let total {
            let clampedEnd = min(end, total)
            let afterLen = min(windowUnits, max(0, total - clampedEnd))
            afterFast = afterLen == 0 ? "" : stringForRange(element, location: clampedEnd, length: afterLen)
        } else {
            afterFast = stringForRange(element, location: end, length: windowUnits)
        }

        if let b = beforeFast, let a = afterFast {
            let ctx = CursorContext(before: b, after: a)
            return ctx.isEmpty ? nil : ctx
        }

        // Bounded fallback: copy AXValue only when the field is modest in size.
        if let total, total > maxValueFallbackUnits { return nil }
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let full = valueRef as? String else { return nil }
        let count = full.utf16.count
        guard count <= maxValueFallbackUnits, start <= count, end <= count else { return nil }
        let b = sliceUTF16(full, start: max(0, start - windowUnits), end: start)
        let a = sliceUTF16(full, start: end, end: min(count, end + windowUnits))
        let ctx = CursorContext(before: b, after: a)
        return ctx.isEmpty ? nil : ctx
    }

    private static func stringForRange(_ element: AXUIElement, location: Int, length: Int) -> String? {
        guard length > 0 else { return "" }
        var range = CFRange(location: location, length: length)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var out: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &out) == .success,
              let text = out as? String else { return nil }
        return text
    }

    /// Slices `string` by UTF-16 offsets, clamping cleanly to valid Unicode scalar boundaries so
    /// surrogate pairs (emoji) at the edge of the window never crash or produce invalid strings.
    static func sliceUTF16(_ string: String, start: Int, end: Int) -> String {
        let utf16 = string.utf16
        let clampedStart = max(0, min(start, utf16.count))
        let clampedEnd = max(clampedStart, min(end, utf16.count))
        let rawA = utf16.index(utf16.startIndex, offsetBy: clampedStart)
        let rawB = utf16.index(utf16.startIndex, offsetBy: clampedEnd)
        let a = rawA.samePosition(in: string.unicodeScalars)
            ?? utf16.index(after: rawA).samePosition(in: string.unicodeScalars)
            ?? string.unicodeScalars.endIndex
        let b = rawB.samePosition(in: string.unicodeScalars)
            ?? utf16.index(before: rawB).samePosition(in: string.unicodeScalars)
            ?? string.unicodeScalars.startIndex
        guard a <= b else { return "" }
        return String(string.unicodeScalars[a..<b])
    }
}
