import SwiftUI
import UIKit

/// A single vector path for the recording bars. It stays in SwiftUI's foreground
/// above glass and key faces, without a Canvas or a backing surface per bar.
struct VoiceWaveform: View {
    struct Sample {
        var level: Float
        var phase: VoiceMotion.Phase
    }

    var color: Color
    var sample: @MainActor () -> Sample
    @StateObject private var animation = VoiceWaveformAnimation()

    var body: some View {
        GeometryReader { proxy in
            if animation.phase == .processing {
                let count = VoiceBarPath.count(in: proxy.size)
                let opacities = animation.bars.map(\.opacity)
                ForEach(0..<count, id: \.self) { i in
                    let rect = VoiceBarPath.rect(index: i, count: count, height: VoiceMotion.width, size: proxy.size)
                    Capsule()
                        .fill(color.opacity(VoiceBarPath.sample(opacities, index: i, count: count)))
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            } else {
                VoiceBarPath(heights: animation.bars.map(\.height))
                    .fill(color.opacity(0.92))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .transaction { $0.animation = nil }
        .onAppear { animation.start(sample: sample) }
        .onDisappear { animation.stop() }
    }
}

@MainActor private final class VoiceWaveformAnimation: ObservableObject {
    @Published private(set) var bars = [VoiceMotion.Bar](repeating: .init(height: 2.5, opacity: 0.92), count: VoiceMotion.count)
    private(set) var phase: VoiceMotion.Phase = .recording
    private var sample: (() -> VoiceWaveform.Sample)?
    private var motion = VoiceMotion()
    private var link: CADisplayLink?

    deinit { link?.invalidate() }

    func start(sample: @escaping () -> VoiceWaveform.Sample) {
        stop()
        self.sample = sample
        motion = VoiceMotion()
        let link = CADisplayLink(target: DisplayTarget(animation: self), selector: #selector(DisplayTarget.frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        sample = nil
    }

    fileprivate func frame(_ link: CADisplayLink) {
        guard let sample = sample?() else { return }
        let next = motion.step(now: link.timestamp, bands: [], level: sample.level, phase: sample.phase)
        let changedPhase = phase != sample.phase
        phase = sample.phase
        if changedPhase || zip(next, bars).contains(where: { abs($0.height - $1.height) > 0.015 || abs($0.opacity - $1.opacity) > 0.002 }) {
            bars = next
        }
    }
}

@MainActor private final class DisplayTarget: NSObject {
    weak var animation: VoiceWaveformAnimation?
    init(animation: VoiceWaveformAnimation) { self.animation = animation }
    @objc func frame(_ link: CADisplayLink) { animation?.frame(link) }
}
