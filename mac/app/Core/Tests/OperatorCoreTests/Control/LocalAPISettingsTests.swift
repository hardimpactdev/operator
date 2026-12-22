import Testing
@testable import OperatorCore

/// Settings → Local API → Port (App.tsx `choosePort`) and the group's texts.
struct LocalAPISettingsTests {
    @Test func the_port_field_keeps_five_digits() {
        #expect(LocalAPISettings.portDraft("12a3-21") == "12321")
        #expect(LocalAPISettings.portDraft("123456789") == "12345")
        #expect(LocalAPISettings.portDraft("１２３") == "")
    }

    @Test func committing_the_port_field() {
        let change = { (draft: String, current: UInt16) in LocalAPISettings.portChange(draft: draft, current: current, defaultPort: 12321) }
        #expect(change("12321", 12321) == .unchanged)
        #expect(change("12400", 12321) == .move(12400))
        // An empty field restores the default.
        #expect(change("", 12400) == .move(12321))
        #expect(change("", 12321) == .unchanged)
        #expect(change("80", 12321) == .invalid("Choose a port from 1024 to 65535."))
        #expect(change("99999", 12321) == .invalid("Choose a port from 1024 to 65535."))
        #expect(change("1024", 12321) == .move(1024))
        #expect(change("65535", 12321) == .move(65535))
    }

    @Test func texts() {
        #expect(LocalAPISettings.portDetail(error: nil, defaultPort: 12321) == "Default 12321.")
        #expect(LocalAPISettings.portDetail(error: "Port 12400 is in use.", defaultPort: 12321) == "Port 12400 is in use.")
        #expect(LocalAPISettings.footer(product: "Operator").hasSuffix("Denied websites stay blocked until Operator quits."))
    }
}
