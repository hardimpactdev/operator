import Foundation
import OperatorCore

/// The menu-bar panel opens on the last recording mode, even when that recording was cancelled
/// (`activity.ts` `markActivity`).
public enum CommandActivity {
    /// The panel's view after a keyboard gesture: the mode of the recording it started, or nil
    /// when it started none (the stored choice stays).
    @MainActor
    public static func view(after coordinator: DictationCoordinator, hadRecording: Bool) -> PanelView? {
        guard !hadRecording, coordinator.hasActiveRecording else { return nil }
        return coordinator.commandMode ? .commands : .transcriptions
    }
}
