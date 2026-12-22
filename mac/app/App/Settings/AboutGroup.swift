import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

// MARK: About

/// Settings → About (port of `src/About.tsx`): version and build, the fixed links, the privacy
/// statement (`docs/privacy.md`) and the third-party notices (`scripts/notices.py`), both bundled.
struct AboutGroup: View {
    @Bindable var model: AppModel
    @State private var privacyOpen = AboutGroup.startsOpen("privacy")
    @State private var noticesOpen = AboutGroup.startsOpen("notices")

    var body: some View {
        let c = model.coordinator
        KitGroup("About") {
            KitRow("Operator", detail: BuildInfo.current.line) {
                if let update = model.updater.availableUpdate {
                    HStack(spacing: Kit.Space.s) {
                        if model.isDictationActive {
                            Text("Finish dictation to restart")
                                .font(.kitDetail)
                                .foregroundStyle(.secondary)
                        }
                        Button(model.updater.restarting ? "Restarting…" : "Update ready — Restart") {
                            model.restartForUpdate()
                        }
                        .buttonStyle(.kit)
                        .disabled(model.updater.restarting || model.isDictationActive)
                        .help(update.helpText)
                    }
                } else {
                    EmptyView()
                }
            }
            KitRow("Source code", detail: AboutTexts.sourceDetail) {
                HStack(spacing: Kit.Space.s) {
                    Button("Open") { open(.source) }.buttonStyle(.kit)
                    Button("Report a problem") { open(.issues) }.buttonStyle(.kit)
                }
            }
            KitDisclosure("Privacy", detail: c.settings.openAI ? OpenAIKeyView.notice : AboutTexts.privacyDetail(server: AboutTexts.serverName(c.settings.server, status: c.serverStatus)),
                          isExpanded: $privacyOpen) {
                PrivacyText(blocks: BundledText.privacy)
            }
            KitDisclosure("Third-party notices", detail: AboutTexts.noticesDetail, isExpanded: $noticesOpen) {
                ReadOnlyText(label: "Third-party notices", text: BundledText.notices, lines: 18, mono: true, showsLabel: false)
            }
        }
    }

    private func open(_ link: AboutTexts.Link) { NSWorkspace.shared.open(link.url) }

    private static func startsOpen(_ name: String) -> Bool {
        #if DEBUG
        MacDemo.expands(name)
        #else
        false
        #endif
    }
}

/// The privacy statement as paragraphs and bulleted lists, bold where the file has `**bold**`.
struct PrivacyText: View {
    let blocks: [PrivacyDocument.Block]

    var body: some View {
        VStack(alignment: .leading, spacing: Kit.Space.m) {
            ForEach(blocks.indices, id: \.self) { index in
                switch blocks[index] {
                case .paragraph(let text):
                    Text(text)
                case .list(let items):
                    VStack(alignment: .leading, spacing: Kit.Space.s) {
                        ForEach(items.indices, id: \.self) { item in
                            HStack(alignment: .firstTextBaseline, spacing: Kit.Space.s) {
                                Text(verbatim: "•").foregroundStyle(.secondary)
                                Text(items[item])
                            }
                        }
                    }
                }
            }
        }
        .font(.kitLabel)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
}

/// Texts bundled as resources (project.yml): read once, on first use.
@MainActor
enum BundledText {
    static let privacy: [PrivacyDocument.Block] = PrivacyDocument.blocks(read("privacy", "md") ?? "")
    static let notices: String = read("third-party-notices", "txt") ?? AboutTexts.noticesMissing

    private static func read(_ name: String, _ ext: String) -> String? {
        Bundle.main.url(forResource: name, withExtension: ext).flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }
}
