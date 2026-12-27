import AppKit
import ApplicationServices

/// LaunchServices can know the frontmost app's bundle but return -1 for its PID
/// (seen for TextEdit in the build VM). Never store that sentinel as a paste target.
enum FrontmostPID {
    static func current(timeout: Float = 0.2) -> pid_t? {
        resolve(workspacePID: NSWorkspace.shared.frontmostApplication?.processIdentifier) {
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, timeout)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            var pid: pid_t = 0
            guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success else { return nil }
            return pid
        }
    }

    /// The AX query is lazy: ordinary valid NSWorkspace results need no AX access.
    static func resolve(workspacePID: pid_t?, focusedPID: () -> pid_t?) -> pid_t? {
        if let pid = workspacePID, pid > 0 { return pid }
        if let pid = focusedPID(), pid > 0 { return pid }
        return nil
    }
}
