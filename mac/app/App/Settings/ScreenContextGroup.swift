import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

// MARK: Screen context

/// Settings → Screen context (App.tsx 1717–1726): the switch (the coordinator sends it to
/// operator-native with each recording and prepares OCR when it turns on), the Screen Recording
/// permission, and the last dictation's context. Review evidence also retains relevant context locally.
struct ScreenContextGroup: View {
    @Bindable var model: AppModel
    @State private var previewOpen = ScreenContextGroup.startsOpen

    var body: some View {
        let c = model.coordinator
        let on = model.settings.screenContext
        let report = c.screenContextReport
        KitGroup("Screen context", footer: ScreenContextTexts.footer(on: on, report: report)) {
            KitRow(ScreenContextTexts.title, detail: ScreenContextTexts.detail) {
                KitSwitch(ScreenContextTexts.title, isOn: $model.settings.screenContext).disabled(c.isBusy)
            }
            if on {
                let allowed = c.permissions.screenCapture
                KitRow(ScreenContextTexts.permissionTitle, detail: ScreenContextTexts.permissionDetail(allowed: allowed)) {
                    HStack(spacing: Kit.Space.s) {
                        if allowed {
                            KitStatusIcon(.ok, label: "Allowed")
                        } else {
                            // operator-native asks macOS, or opens System Settings when it asked before.
                            Button("Allow") { c.requestScreenPermission() }.buttonStyle(.kit).disabled(c.isBusy)
                        }
                        Button("Open Settings", action: openScreenRecordingSettings).buttonStyle(.kit)
                    }
                }
                if let report, report.hasPreview {
                    KitDisclosure(ScreenContextTexts.previewTitle, detail: report.sourceDetail, isExpanded: $previewOpen) {
                        ReadOnlyText(label: ScreenContextTexts.capturedLabel, text: report.capturedField, lines: 5)
                        ReadOnlyText(label: ScreenContextTexts.wordsLabel, text: report.wordsField, lines: 2)
                        ReadOnlyText(label: ScreenContextTexts.promptLabel, text: report.prompt, lines: 3)
                        Text(ScreenContextTexts.previewNote).font(.kitDetail).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private static var startsOpen: Bool {
        #if DEBUG
        MacDemo.expands("context")
        #else
        false
        #endif
    }
}
