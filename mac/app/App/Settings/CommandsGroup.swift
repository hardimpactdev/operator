import SwiftUI
import DesignKit

struct CommandsGroup: View {
    @Bindable var model: AppModel

    var body: some View {
        KitGroup("Commands", footer: "Press right ⌥ + right ⌘ together, then say what to do. A single right ⌥ tap finishes. If no command matches, Operator uses the words as dictation.") {
            KitRow("Voice commands", detail: "Open apps, arrange windows and run saved commands. Calibrated commands use Whisper for voice matching.") {
                KitSwitch("Voice commands", isOn: $model.settings.voiceCommands).disabled(model.coordinator.isBusy)
            }
            if model.settings.voiceCommands {
                KitRow("Command shortcut") { KitKeyCap("Right ⌥ + Right ⌘") }
                KitRow("Triggers", detail: "Your names for apps, rooms and links.") {
                    Button("Open") { model.show(.triggers) }.buttonStyle(.kit)
                }
            }
        }
    }
}
