import Foundation

/// The Mac's tapered nineteen-bar silhouette and microphone-driven motion.
/// Delayed meter samples and per-bar attack/release keep the bars moving
/// independently without drawing the frequency spectrum across the button.
struct VoiceMotion {
    enum Phase { case recording, processing, paused }
    struct Bar {
        var height: Double
        var opacity: Double
    }

    static let count = 19
    static let width = 2.5
    static let gap = 2.5
    static let maxHeight = 29.5
    static let totalWidth = Double(count) * width + Double(count - 1) * gap
    /// Each bar's meter tap, in 40 ms samples; the Live Activity staggers its bars by the same taps.
    static let delays = [2, 0, 3, 1, 4, 0, 2, 1, 3, 0, 2, 4, 1, 0, 3, 1, 4, 0, 2]
    private static let gains = [0.7, 1, 0.52, 0.9, 0.62, 1, 0.48, 0.86, 0.64, 1, 0.55, 0.92, 0.46, 1, 0.68, 0.88, 0.54, 1, 0.72]

    private var levels = [Double](repeating: 0, count: count)
    private var samples = [Double](repeating: 0, count: 5)
    private var sampledAt: TimeInterval?
    private var previous: TimeInterval?
    private var started: TimeInterval?
    private var phase: Phase?

    mutating func step(now: TimeInterval, bands: [Float], level: Float, phase: Phase) -> [Bar] {
        if self.phase != phase {
            self.phase = phase
            levels = [Double](repeating: 0, count: Self.count)
            samples = [Double](repeating: 0, count: 5)
            sampledAt = nil
            previous = now
            started = now
        }
        let dt = max(0, min(0.1, now - (previous ?? now)))
        previous = now
        // Both meters publish the broadband loudness. The keyboard's 19 bands
        // have the same peak, so it can recover that level from the shared data.
        if sampledAt == nil || now - sampledAt! >= 0.04 - 0.000001 {
            let sample = level > 0 ? level : (bands.filter(\.isFinite).max() ?? 0)
            samples.insert(sample.isFinite ? max(0, Double(sample)) : 0, at: 0)
            samples.removeLast()
            sampledAt = now
        }
        let sweep = (now - (started ?? now)).truncatingRemainder(dividingBy: 1.1) / 1.1 * 28 - 5
        return (0..<Self.count).map { i in
            let target = samples[0] * 0.3 + samples[Self.delays[i]] * 0.7
            let rates = target > levels[i] ? [42.0, 19, 32, 24] : [9.0, 18, 12, 23]
            let rate = rates[i % 4]
            levels[i] += (target - levels[i]) * (1 - exp(-dt * rate))
            let energy = min(27, pow(max(0, levels[i] - 0.008), 0.55) * 140)
            let profile = 0.12 + 0.88 * pow(sin(Double(i) * .pi / 18), 1.3)
            return Bar(height: phase == .recording ? Self.width + profile * Self.gains[i] * energy : Self.width,
                       opacity: phase == .processing
                           ? 0.2 + 0.72 * exp(-pow((Double(i) - sweep) / 2.1, 2) / 2)
                           : 0.92)
        }
    }
}
