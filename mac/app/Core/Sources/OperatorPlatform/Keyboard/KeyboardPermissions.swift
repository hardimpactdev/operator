import ApplicationServices
import Carbon.HIToolbox

/// Keyboard permissions. The event tap listens with Accessibility or Input Monitoring; paste and
/// Return need Accessibility.
public enum KeyboardPermissions {
    /// A healthy tap sleeps this long between permission checks. The tap's own disable event and
    /// any `status()` that finds permission gone (window focus, `GET /status`) wake it sooner.
    public static let healthyRecheck: Double = 30
    /// While permission is missing, how often to look for it again. Do not return to a 1 s poll.
    public static let missingRecheck: Double = 2

    public static var accessibility: Bool { AXIsProcessTrusted() }
    public static var inputMonitoring: Bool { CGPreflightListenEventAccess() }
    public static var canListen: Bool { accessibility || inputMonitoring }
    /// Secure Input (a password field, some terminals) can keep key events from the passive tap.
    public static var secureInput: Bool { IsSecureEventInputEnabled() }

    /// Shows the system Accessibility prompt.
    public static func requestAccessibility() {
        // The key's literal value; the imported global is not concurrency-safe in Swift 6.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }
}
