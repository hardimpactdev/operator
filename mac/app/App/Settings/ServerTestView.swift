import SwiftUI
import DesignKit
import OperatorCore

/// Vault's centred pop-up layout (DESIGN.md “Pop-up windows”), hosted as a modal sheet.
/// Four fixed rows keep results in place. The footer stays outside the single hairlined group.
struct ServerTestView: View {
    @Bindable var model: AppModel
    var done: () -> Void
    var openAI: OpenAISetup?
    var retry: (() -> Void)?

    var body: some View {
        let c = model.coordinator
        let rows = openAI.map { test in
            [AppTexts.TestRow(title: RemoteProvider.openAI.name, detail: test.testResult ?? "Opening transcription session…",
                              tone: test.testResult == nil ? .working : test.passed ? .success : .failed),
             AppTexts.TestRow(title: "Setup only", detail: "Audio quality and available credit require a real transcription.", tone: .neutral)]
        } ?? AppTexts.serverTestRows(c.serverTest, settings: c.settings.server, status: c.serverStatus,
                                          lastServer: model.history.runs.first { $0.server != nil }?.server)
        let shape = RoundedRectangle(cornerRadius: Kit.Radius.row + 4, style: .continuous)
        VStack(spacing: 20) {
            VStack(spacing: 12) {
                OperatorMark(height: 34)
                Text("Test connection").font(.kitHeading)
            }
            .frame(maxWidth: .infinity)
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 {
                        Rectangle().fill(Color.kitSeparator).frame(height: 0.5).padding(.horizontal, -4)
                    }
                    KitRow(rows[index].title, detail: rows[index].detail) {
                        switch rows[index].tone {
                        case .success: KitStatusIcon(.ok, label: "Passed")
                        case .failed: KitStatusIcon(.error, label: "Failed")
                        case .neutral: KitStatusIcon(.pending, label: "Note")
                        case .working: KitStatusIcon(.working, label: "In progress")
                        }
                    }
                    .frame(minHeight: 76)
                }
            }
            .padding(4)
            .background(Color.kitSurface, in: shape)
            .overlay(shape.strokeBorder(Color.kitSeparator, lineWidth: 0.5))
            HStack(spacing: 8) {
                Button("Test again") { if let retry { retry() } else { c.testServer() } }
                    .buttonStyle(.kitSecondary)
                    .disabled(openAI == nil ? c.serverTest?.result == nil : openAI?.testResult == nil)
                Button("Done", action: done)
                    .buttonStyle(.kitPrimary)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 24)
        .padding(.top, 32)
        .padding(.bottom, 20)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .kitFrosted(state: .active)
        .kitAppearance()
        .onExitCommand(perform: done)
        .onDisappear { if let openAI { openAI.cancelTest() } else { c.cancelServerTest() } }
    }
}
