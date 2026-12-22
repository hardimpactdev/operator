import AppKit
import ApplicationServices

// The app and window in front when recording starts. Transcripts show the app
// and browser page; commands use the app ID and pointer display for "this app"
// and window placement; the controls trial checks the window is still the same.
private let recordingBrowsers = Set(["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser", "company.thebrowser.Browser"])
private var recordingWindow: AXUIElement?
private var recordingPID: pid_t?
private var recordingAppID = ""

private func focusedWindow(_ pid: pid_t) -> AXUIElement? {
    let ax = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(ax, 0.05)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &value) == .success,
          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func captureRecordingContext(pid: pid_t?) -> [String: Any] {
    recordingWindow = nil; recordingPID = pid; recordingAppID = ""
    guard let pid, let app = NSRunningApplication(processIdentifier: pid) else { return [:] }
    recordingWindow = focusedWindow(pid)
    recordingAppID = app.bundleIdentifier ?? ""
    var title: CFTypeRef?
    if let window = recordingWindow { AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) }
    var context: [String: Any] = ["appId": recordingAppID, "appName": app.localizedName ?? "", "pageTitle": title as? String ?? "", "browser": recordingBrowsers.contains(recordingAppID)]
    // Dictionary decisions describe the app with what macOS says about it (whisper Text/TermDecision.swift).
    if let url = app.bundleURL, let category = Bundle(url: url)?.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String {
        context["appCategory"] = category
    }
    if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }),
       let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
        context["pointerDisplayId"] = id.stringValue
    }
    return context
}

// A current-window control request must retain the window captured with the audio.
func recordedControlWindowMatches(bundleID: String) -> Bool {
    guard recordingAppID == bundleID, let pid = recordingPID,
          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
          let original = recordingWindow, let focused = focusedWindow(pid) else { return false }
    return CFEqual(original, focused)
}
