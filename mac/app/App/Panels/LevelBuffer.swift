import Foundation
import Synchronization

/// The microphone's latest meter frame, shared without observation. operator-native sends one every
/// 20 ms while recording (19 bands); writing them into @Observable state would re-render every
/// view that reads it. Writers push from any thread; the voice bars read it on each animation
/// frame inside their `TimelineView`.
final class LevelBuffer: Sendable {
    struct Frame: Sendable, Equatable {
        /// Broadband level, 0…1.
        var level: Float = 0
        /// Nineteen band levels, low on the left; empty before the first frame.
        var bands: [Float] = []
    }

    private let frame = Mutex(Frame())

    init() {}

    func push(level: Double, bands: [Double] = []) {
        let next = Frame(level: Float(min(1, max(0, level))), bands: bands.map { Float(min(1, max(0, $0))) })
        frame.withLock { $0 = next }
    }

    func reset() { frame.withLock { $0 = Frame() } }

    var current: Frame { frame.withLock { $0 } }
    var level: Float { frame.withLock { $0.level } }
}
