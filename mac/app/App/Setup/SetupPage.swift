import Darwin
import Foundation
import SwiftUI
import DesignKit
import OperatorCore

/// First-run setup (port of `src/Onboarding.tsx` and its effects in App.tsx): this Mac, the two
/// permissions, the speech models (required) and the cleanup model (it downloads after them), then
/// one practice dictation. It never blocks dictation; Start using Operator or Skip for now closes it.
struct SetupPage: View {
    @Bindable var model: AppModel

    var body: some View {
        let c = model.coordinator
        let system = MacSystem.current(memoryBytes: model.memoryBytes)
        let speech = SetupModelState(c)
        let practised = SetupTexts.practised(model.history.runs, since: model.setupSince)
        let ready = SetupTexts.ready(system: system, microphone: c.permissions.microphone, hotkey: c.permissions.hotkey,
                                     speechLoaded: speech.loaded)
        GroupsPage(title: Page.setup.pageTitle) {
            // In the bar, so it is there without scrolling.
            KitToolbarGroup {
                KitToolbarButton(ready ? "Start using Operator" : "Skip for now") { model.finishSetup() }
            }
        } content: {
            Text(SetupTexts.lead)
                .font(.kitLabel)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Kit.rowInset)
            KitGroup("This Mac") {
                KitRow("Chip and memory", detail: SetupTexts.mac(system)) {
                    KitStatusIcon(system.supported ? .ok : .error, label: system.supported ? "Supported" : "Not supported")
                }
                KitRow("Microphone", detail: SetupTexts.microphone(allowed: c.permissions.microphone)) {
                    if c.permissions.microphone {
                        KitStatusIcon(.ok, label: "Allowed")
                    } else {
                        permissionButtons(pane: .microphone) { c.requestMicrophonePermission() }
                    }
                }
                KitRow("Keyboard", detail: SetupTexts.keyboard(hotkey: c.permissions.hotkey, accessibility: c.permissions.accessibility)) {
                    if SetupTexts.keyboardAllowed(hotkey: c.permissions.hotkey, accessibility: c.permissions.accessibility) {
                        KitStatusIcon(.ok, label: "Allowed")
                    } else {
                        permissionButtons(pane: .accessibility) { model.requestKeyboardPermission() }
                    }
                }
            }
            KitGroup("Models") {
                KitRow("Speech models", detail: SetupTexts.speech(speech, sizes: .bundled, language: model.settings.language, voiceCommands: model.settings.voiceCommands)) { speechControl(speech) }
                let cleanup = SetupTexts.cleanup(on: c.settings.postProcessingOn, state: c.cleanupState, speechLoaded: speech.loaded)
                KitRow("Cleanup model", detail: SetupTexts.cleanup(cleanup, state: c.cleanupState, sizes: .bundled, enabled: model.settings.cleanupEnabled)) { cleanupControl(cleanup) }
            }
            KitGroup("Try it") {
                KitRow("Dictate once", detail: SetupTexts.practice(done: practised, shortcut: model.shortcut)) {
                    if practised { KitStatusIcon(.ok, label: "Done") }
                }
            }
        }
    }

    /// Open Settings at the privacy pane, then Allow (the system prompt).
    private func permissionButtons(pane: AppModel.PrivacyPane, allow: @escaping () -> Void) -> some View {
        HStack(spacing: Kit.Space.s) {
            Button("Open Settings") { model.openPrivacySettings(pane) }.buttonStyle(.kit)
            Button("Allow", action: allow).buttonStyle(.kit)
        }
    }

    @ViewBuilder private func speechControl(_ speech: SetupModelState) -> some View {
        if speech.loaded {
            KitStatusIcon(.ok, label: "Ready")
        } else if speech.failed {
            Button("Retry") { model.coordinator.retryModel() }.buttonStyle(.kit).accessibilityLabel("Retry download")
        } else {
            KitProgressBar(value: speech.progress, label: "Preparing the speech models").frame(width: Self.barWidth)
        }
    }

    @ViewBuilder private func cleanupControl(_ row: SetupTexts.Cleanup) -> some View {
        switch row {
        case .ready: KitStatusIcon(.ok, label: "Ready")
        case .failed: Button("Retry") { model.coordinator.retryCleanup() }.buttonStyle(.kit).accessibilityLabel("Retry cleanup model download")
        case .downloading(let percent): KitProgressBar(value: percent.map { $0 / 100 }, label: "Downloading the cleanup model").frame(width: Self.barWidth)
        case .loading: KitProgressBar(label: "Loading the cleanup model").frame(width: Self.barWidth)
        case .off, .waiting: EmptyView()
        }
    }

    private static let barWidth: CGFloat = 96
}

extension MacSystem {
    /// This Mac from sysctl (`system.rs` `system_info`). `memoryBytes`: the model's, which the demo sets.
    static func current(memoryBytes: UInt64) -> MacSystem {
        MacSystem(appleSilicon: sysctl("hw.optional.arm64") == 1, translated: sysctl("sysctl.proc_translated") == 1,
                  memoryBytes: memoryBytes)
    }

    /// An integer sysctl of 4 or 8 bytes; nil when it does not exist (Intel Macs have no `hw.optional.arm64`).
    private static func sysctl(_ name: String) -> UInt64? {
        var value: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return size == 4 ? UInt64(UInt32(truncatingIfNeeded: value)) : value
    }
}

extension ModelSizes {
    /// The sizes in the bundled model list (`Resources/speech/models.json`), else the pinned ones.
    static let bundled: ModelSizes = {
        guard let url = Bundle.main.url(forResource: "models", withExtension: "json", subdirectory: "speech"),
              let data = try? Data(contentsOf: url), let sizes = ModelSizes(modelList: data) else { return .pinned }
        return sizes
    }()
}
