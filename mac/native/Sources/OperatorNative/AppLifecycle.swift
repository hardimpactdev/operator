import AppKit
import ApplicationServices

// Application lifecycle commands never launch an app and never escalate quit
// to force-quit. Save/confirmation dialogs remain under the user's control.
func manageNavigationApp(bundleID: String, operation: String, requestID: String) {
    guard ["close_window", "quit_app", "kill_app"].contains(operation),
          !bundleID.hasPrefix(ProductIdentity.bundleID) else { return }
    navigationPlacementID = requestID
    func finish(_ status: String, _ code: String, _ message: String) {
        guard navigationPlacementID == requestID else { return }
        navigationPlacementID = nil
        emit("navigationPositioned", ["requestId":requestID,"status":status,"code":code,"message":message])
    }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
    guard running.count <= 1 else { finish("failed", "ambiguous_app", "Several matching app processes are running."); return }
    guard let target = running.first else { finish("success", "already_stopped", "App is not running."); return }
    let name = target.localizedName ?? bundleID
    if operation != "close_window" {
        let accepted = operation == "kill_app" ? target.forceTerminate() : target.terminate()
        if !accepted && !target.isTerminated {
            finish("failed", "termination_declined", "\(name) did not accept the shutdown request."); return
        }
        func verify(_ attempt: Int) {
            guard navigationPlacementID == requestID else { return }
            if target.isTerminated {
                finish("success", "app_terminated", operation == "kill_app" ? "Force-quit \(name)." : "Quit \(name).")
            } else if attempt < 35 {
                DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { verify(attempt+1) }
            } else {
                finish("partial", "termination_pending", "\(name) is still running. Complete any app confirmation yourself.")
            }
        }
        verify(0)
        return
    }
    guard AXIsProcessTrusted() else { finish("failed", "accessibility_unavailable", "Closing windows requires Accessibility permission."); return }
    let application = AXUIElementCreateApplication(target.processIdentifier)
    AXUIElementSetMessagingTimeout(application, 0.15)
    func element(_ parent: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    guard let window = element(application, kAXFocusedWindowAttribute as CFString) ?? element(application, kAXMainWindowAttribute as CFString) else {
        finish("failed", "window_unavailable", "No focused or main window could be identified for \(name)."); return
    }
    guard let close = element(window, kAXCloseButtonAttribute as CFString) else {
        finish("failed", "close_unavailable", "\(name)'s window has no accessible close button."); return
    }
    // Raise any save dialog that the normal close action may produce.
    target.activate(options: [])
    guard AXUIElementPerformAction(close, kAXPressAction as CFString) == .success else {
        finish("failed", "close_rejected", "\(name) did not accept the window close action."); return
    }
    func verify(_ attempt: Int) {
        guard navigationPlacementID == requestID else { return }
        if target.isTerminated { finish("success", "window_closed", "Closed \(name)'s window."); return }
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
        if result == .success, let windows = value as? [AXUIElement], !windows.contains(where: { CFEqual($0, window) }) {
            finish("success", "window_closed", "Closed \(name)'s window."); return
        }
        if attempt < 30 {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.1) { verify(attempt+1) }
        } else {
            finish("partial", "close_pending", "\(name)'s window is still open. Complete any save dialog yourself.")
        }
    }
    verify(0)
}
