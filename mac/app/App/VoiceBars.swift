import SwiftUI

/// The Mac driver for the shared voice bars (ios/Shared/VoiceMotion.swift and VoiceBarPath.swift;
/// iOS drives them with a CADisplayLink in VoiceWaveform.swift). Nineteen bars, taller in the
/// middle. Still while idle: the resting silhouette. Recording: they follow `level`, read on each
/// frame. Processing: stationary dots with a brightness sweep.
struct VoiceBars: View {
    enum Phase: Equatable { case idle, recording, processing }

    var phase: Phase
    /// The microphone's broadband level, 0…1, read on every frame while recording.
    var level: @MainActor () -> Float = { 0 }
    @State private var driver = VoiceBarsDriver()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 60, paused: phase == .idle)) { context in
            let bars = phase == .idle ? VoiceBarsDriver.resting
                : driver.step(now: context.date.timeIntervalSinceReferenceDate, level: level(),
                              phase: phase == .recording ? .recording : .processing)
            VoiceBarsShape(bars: bars)
        }
        .accessibilityHidden(true)
    }
}

/// Holds the motion between frames.
@MainActor final class VoiceBarsDriver {
    private var motion = VoiceMotion()

    func step(now: TimeInterval, level: Float, phase: VoiceMotion.Phase) -> [VoiceMotion.Bar] {
        motion.step(now: now, bands: [], level: level, phase: phase)
    }

    /// The still silhouette for a resting card: the bars' own taper and gains at a moderate level
    /// (the Tauri app's `restingScale`: 2.5 + taper × gain × 16). Found by letting the motion
    /// settle on a steady level, so the shape comes from VoiceMotion itself.
    static let resting: [VoiceMotion.Bar] = {
        var motion = VoiceMotion()
        // energy = (level - 0.008)^0.55 × 140 = 16
        let level = Float(0.008 + pow(16.0 / 140, 1 / 0.55))
        var bars: [VoiceMotion.Bar] = []
        for frame in 0..<400 {
            bars = motion.step(now: Double(frame) / 60, bands: [], level: level, phase: .recording)
        }
        return bars.map { VoiceMotion.Bar(height: $0.height, opacity: 1) }
    }()
}

/// All nineteen bars across the frame, scaled from VoiceMotion's 29.5 pt height. Each bar has its
/// own opacity, for the processing sweep.
private struct VoiceBarsShape: View {
    let bars: [VoiceMotion.Bar]

    var body: some View {
        Canvas { context, size in
            let count = bars.count
            for (index, bar) in bars.enumerated() {
                let rect = VoiceBarPath.rect(index: index, count: count, height: bar.height, size: size)
                let path = Path(roundedRect: rect, cornerRadius: rect.width / 2, style: .continuous)
                context.fill(path, with: .style(.foreground.opacity(bar.opacity)))
            }
        }
    }
}
