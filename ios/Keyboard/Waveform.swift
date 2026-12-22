import SwiftUI

/// The app and keyboard share the Mac's tapered nineteen-bar waveform.
struct Waveform: View {
    let model: KeyboardModel
    let color: Color

    var body: some View {
        VoiceWaveform(color: color) { [weak model] in
            let phase: VoiceMotion.Phase = model?.state == .recording
                ? (model?.paused == true ? .paused : .recording) : .processing
            return .init(level: model?.level ?? 0, phase: phase)
        }
    }
}
