import Foundation
import ServiceManagement

/// Settings → Open at login, through `SMAppService.mainApp` (port of login_item.rs). The app
/// itself is the login item in System Settings → General → Login Items; macOS stores the choice,
/// tied to the installed bundle's path and signature. Off by default.
public enum LoginItem {
    public enum Status: String, Sendable {
        case enabled, disabled, requiresApproval, notFound

        /// The switch: on while enabled or waiting for approval. A never-registered main app may
        /// report `notFound`; that reads as off and registering still works.
        public var isOn: Bool { self == .enabled || self == .requiresApproval }
    }

    public static var status: Status {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .notFound
        default: .disabled
        }
    }

    /// Registers or unregisters, and returns the resulting status. `requiresApproval` opens the
    /// Login Items settings so the person can allow Operator.
    @discardableResult
    public static func set(_ enabled: Bool) throws(LoginItemError) -> Status {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            throw LoginItemError(message: "Could not change Open at login: \(error.localizedDescription)")
        }
        let status = self.status
        if enabled && status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        return status
    }
}

public struct LoginItemError: Error, Sendable, Equatable {
    public var message: String
}
