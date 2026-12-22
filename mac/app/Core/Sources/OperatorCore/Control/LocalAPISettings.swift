import Foundation

/// Settings → Local API: the Port field and the group's texts (App.tsx 1500–1510, 1757–1761).
public enum LocalAPISettings {
    public static let title = "Local API"
    public static let offDetail = "Let scripts and websites you allow start and stop dictation"
    public static let askTitle = "Ask when a website wants access"
    public static let allowedTitle = "Allowed websites"
    public static let recentTitle = "Recent websites"
    public static let inputPrompt = "http://myapp.test:8000 or *.test"
    /// Under the allowed websites while the API is on.
    public static func footer(product: String = ControlProduct.name) -> String {
        "Websites are matched by their origin. A pattern such as *.abc.test covers x.abc.test and y.x.abc.test, not abc.test itself; "
            + "a host without a scheme, such as abc.test, covers http and https on any port. Denied websites stay blocked until \(product) quits."
    }
    public static func portDetail(error: String?, defaultPort: UInt16) -> String {
        if let error, !error.isEmpty { return error }
        return "Default \(defaultPort)."
    }

    /// The Port field keeps digits only, at most five.
    public static func portDraft(_ text: String) -> String { String(text.filter(\.isASCIIDigit).prefix(5)) }

    /// What committing the Port field does.
    public enum PortChange: Equatable, Sendable {
        /// The field shows the current port again; nothing to change.
        case unchanged
        /// Move the API to this port (`LocalAPI.setPort` checks the range and binds it first).
        case move(UInt16)
        /// Not a port: the message, and the field shows the current port again.
        case invalid(String)
    }

    /// An empty field restores the default, as App.tsx's `choosePort` did.
    public static func portChange(draft: String, current: UInt16, defaultPort: UInt16) -> PortChange {
        let digits = portDraft(draft)
        guard !digits.isEmpty else { return current == defaultPort ? .unchanged : .move(defaultPort) }
        guard let port = UInt16(digits), ControlConfig.validPort(port) else { return .invalid(portRangeMessage) }
        return port == current ? .unchanged : .move(port)
    }

    /// `LocalAPI.setPort`'s message for a port out of range.
    public static let portRangeMessage = "Choose a port from 1024 to 65535."
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
