import Foundation
import Testing
@testable import OperatorCore

/// Settings → About: the fixed links, the privacy detail and the privacy statement's Markdown subset.
struct AboutTextsTests {
    @Test func links_are_fixed() {
        #expect(AboutTexts.Link.source.url.absoluteString == "https://github.com/nckrtl/operator")
        #expect(AboutTexts.Link.issues.url.absoluteString == "https://github.com/nckrtl/operator/issues")
        #expect(AboutTexts.Link(rawValue: "https://evil.example") == nil)
    }

    @Test func the_privacy_detail_names_the_server() {
        var server = DictationServerSettings(enabled: true, address: " 192.0.2.7:12330", token: "t")
        #expect(AboutTexts.serverName(server, status: nil) == "192.0.2.7:12330")
        #expect(AboutTexts.serverName(server, status: ServerConnectionStatus(state: "ready", name: "gpuhost")) == "gpuhost")
        server.token = ""
        #expect(AboutTexts.serverName(server, status: nil) == nil)
        #expect(AboutTexts.privacyDetail(server: nil).hasPrefix("Speech stays on this Mac."))
        #expect(AboutTexts.privacyDetail(server: "gpuhost").contains("your Operator server (gpuhost)"))
    }

    @Test func paragraphs_lists_and_bold() throws {
        let blocks = PrivacyDocument.blocks("""
        # Privacy

        First line
        continues here.

        - **One.** Item one
        - Item two
          wraps.

        - **Alone.** A list of one.
        """)
        #expect(blocks.count == 3)
        #expect(PrivacyDocument.plain(blocks[0]) == "First line continues here.")
        #expect(PrivacyDocument.plain(blocks[1]) == "- One. Item one\n- Item two wraps.")
        guard case .list(let items) = blocks[1] else { Issue.record("not a list"); return }
        let bold = items[0].runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        #expect(bold.map { String(items[0][$0.range].characters) } == ["One."])
    }

    @Test func the_shipped_statement_stays_in_the_subset() throws {
        let mac = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: mac.appending(path: "docs/privacy.md"), encoding: .utf8)
        let blocks = PrivacyDocument.blocks(text)
        #expect(blocks.count >= 3)
        for block in blocks {
            let plain = PrivacyDocument.plain(block)
            #expect(!plain.contains("**") && !plain.contains("# "), "unrendered markup: \(plain)")
        }
    }
}
