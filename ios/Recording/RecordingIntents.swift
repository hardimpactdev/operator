import AppIntents
import Foundation

/// A lock-screen control. The app is already recording in the background and hears the Darwin signal.
struct RecordingActionIntent: LiveActivityIntent {
    static var title: LocalizedStringResource = "Operator recording control"
    static var openAppWhenRun = false
    static var isDiscoverable = false
    static var authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @Parameter(title: "Action")
    var action: String

    init() { action = "stop" }

    init(action: String) { self.action = action }

    func perform() async throws -> some IntentResult {
        let name = (ProductIdentity.signalPrefix + action) as CFString
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name),
            nil, nil, true
        )
        return .result()
    }
}
