import SwiftUI
import DesignKit
import OperatorCore
import OperatorPlatform

// MARK: General

struct GeneralGroup: View {
    @Bindable var model: AppModel

    var body: some View {
        let c = model.coordinator
        KitGroup("General") {
            KitRow("Open at login", detail: model.loginItemError ?? (model.loginItem == .requiresApproval
                    ? "Allow Operator in System Settings → General → Login Items." : nil)) {
                KitSwitch("Open at login", isOn: Binding(get: { model.loginItem.isOn }, set: { model.setLoginItem($0) }))
            }
            KitRow("Dictation shortcut", detail: AppTexts.shortcutDetail(model.shortcut, recording: model.recordingShortcut, error: model.shortcutError)) {
                ShortcutControl(model: model)
            }
            KitRow("Sounds", detail: "Short cues when recording starts and stops") {
                KitSwitch("Sounds", isOn: $model.settings.recordingSounds)
            }
            KitRow("Stream text", detail: "Shows a preview on the recording pill. Operator pastes the full dictation when you stop.") {
                KitSwitch("Stream text", isOn: $model.settings.streamText)
            }
            KitRow("Speech model", detail: "Cohere Transcribe 2 is the full model (~2.3 GB). Nano is smaller (~480 MB) and faster.") {
                KitPicker(selection: Binding(get: { model.settings.speechEngine }, set: {
                    guard !c.isBusy else { return }
                    model.settings.speechEngine = $0
                }), options: SpeechEngine.allCases.map { ($0, $0.name) })
                    .disabled(c.isBusy)
                    .accessibilityLabel("Speech model")
            }
            KitRow("Metal engine", detail: "Experimental. Runs Cohere Transcribe 2 and Gemma 4 E4B on Operator's own Metal engines: faster, and Gemma uses less memory. Other models stay on MLX.") {
                KitSwitch("Metal engine", isOn: $model.settings.cohereMetal)
                    .disabled(c.isBusy || (model.settings.speechEngine != .cohere && model.settings.cleanupSelection != .gemma4))
            }
            KitRow("Language", detail: "Auto-detect chooses the spoken language. English skips detection. For the smallest memory use, choose English and turn off Voice commands.") {
                KitPicker(selection: Binding(get: { model.settings.language }, set: {
                    guard !c.isBusy else { return }
                    model.settings.language = $0
                }), options: DictationLanguage.allCases.map { ($0, $0.name) })
                    .disabled(c.isBusy)
                    .accessibilityLabel("Language")
            }
            KitRow("Microphone", detail: AppTexts.microphoneHint(chosen: model.settings.microphone, microphones: c.microphones,
                                                                 defaultUID: c.defaultMicrophone, lastInput: c.lastInputDevice)) {
                KitPicker(selection: Binding(get: { model.settings.microphone }, set: { model.chooseMicrophone($0) }),
                          options: AppTexts.microphoneOptions(chosen: model.settings.microphone, chosenName: model.settings.microphoneName,
                                                              microphones: c.microphones, defaultUID: c.defaultMicrophone))
                    .disabled(c.isBusy)
            }
        }
    }
}

/// The recorded shortcut: how it starts (double-tap or hold a modifier, press or hold a
/// combination), and the keys as caps (a click records new ones).
struct ShortcutControl: View {
    @Bindable var model: AppModel

    var body: some View {
        let shortcut = model.shortcut
        let busy = model.coordinator.isBusy
        HStack(spacing: Kit.Space.s) {
            if !model.recordingShortcut {
                KitPicker(selection: Binding(get: { shortcut.mode }, set: { new in if let next = shortcut.with(mode: new) { model.choose(next) } }),
                          options: shortcut.modifierKey != nil ? [(.double, "Double-tap"), (.hold, "Hold")] : [(.press, "Press"), (.hold, "Hold")])
                    .disabled(busy)
            }
            Button {
                if model.recordingShortcut { model.cancelRecordingShortcut() } else { model.startRecordingShortcut() }
            } label: {
                if model.recordingShortcut {
                    Text("Press keys…")
                } else {
                    Text(verbatim: KeyCaps.label(shortcut.keysLabel))
                }
            }
            .buttonStyle(.kit)
            .disabled(busy)
            .accessibilityLabel("Dictation shortcut")
        }
    }
}
