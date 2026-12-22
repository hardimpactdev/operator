import ActivityKit
import Foundation

/// Lock-screen recording. The app starts it; the widget extension draws it.
/// `started` is shifted back by the elapsed time, so the system timer stays right across a pause.
struct RecordingAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var paused: Bool
        var elapsed: TimeInterval
        /// The 19 bar heights, left to right, in eighths of a point (`RecordingLive.heightScale`):
        /// the next speech shape while the voice is heard, dots in silence. Nil while paused.
        var bars: [UInt8]? = nil
        /// Seconds the widget takes to move a bar to its new height (1.5 publish intervals).
        var heightAnimation: Double = 0.375
        /// Running clock origin, adjusted when a paused recording resumes.
        var timerOrigin: Date? = nil
    }

    var started: Date

    /// `ContentState.bars` stores heights in eighths of a point.
    static let barHeightScale = 8.0
}

/// Real loudness in 25 ms windows, measured by the recorder from the samples themselves and
/// placed by sample time (build 16). Values 0...`LoudnessWindows.scale` on a fixed dB scale:
/// `floorDB` and below draw dots (room noise), `fullDB` the full bar; there is no peak
/// normalisation, so loud and soft speech differ. Index i is the window ending at
/// origin + i x 25 ms; windows the microphone never delivered stay at the floor.
struct LoudnessWindows {
    static let scale: UInt8 = 100
    static let staleAfter: TimeInterval = 0.3
    static let window: TimeInterval = 0.025
    /// Three seconds of windows.
    static let capacity = 120
    static let floorDB: Float = -48
    static let fullDB: Float = -12

    static func value(rms: Float) -> UInt8 {
        guard rms.isFinite, rms > 0 else { return 0 }
        let db = 20 * log10(rms)
        let v = (db - floorDB) / (fullDB - floorDB)
        return UInt8((min(1, max(0, v)) * Float(LoudnessWindows.scale)).rounded())
    }

    private(set) var values = [UInt8](repeating: 0, count: capacity)
    /// End time (system uptime) of the newest window, and of the newest window heard.
    private(set) var newestEnd: TimeInterval?
    private(set) var heardEnd: TimeInterval?
    private var origin: TimeInterval?
    private var newestIndex = -1

    private func index(_ end: TimeInterval) -> Int {
        Int(((end - (origin ?? end)) / Self.window).rounded())
    }

    /// Moves the newest window to `index`, filling skipped windows with the floor.
    private mutating func advance(to target: Int) {
        guard target > newestIndex else { return }
        let steps = newestIndex < 0 ? Self.capacity : target - newestIndex
        if steps >= Self.capacity {
            values = [UInt8](repeating: 0, count: Self.capacity)
        } else {
            values.removeFirst(steps)
            values.append(contentsOf: repeatElement(0, count: steps))
        }
        newestIndex = target
    }

    mutating func add(end: TimeInterval, rms: Float) {
        if origin == nil { origin = end }
        let i = index(end)
        advance(to: i)
        let back = newestIndex - i
        guard back >= 0, back < Self.capacity else { return }
        values[Self.capacity - 1 - back] = max(values[Self.capacity - 1 - back], Self.value(rms: rms))
        newestEnd = origin! + Double(newestIndex) * Self.window
        heardEnd = max(heardEnd ?? end, end)
    }

    /// Audio older than `LoudnessWindows.staleAfter` is silence: the windows up to `now - 0.1 s`
    /// (one buffer) fall to the floor, so a stalled microphone cannot hold the bars up.
    mutating func expireStale(now: TimeInterval) {
        guard let origin, let heard = heardEnd, now - heard > LoudnessWindows.staleAfter else { return }
        advance(to: index(now - 0.1))
        newestEnd = origin + Double(newestIndex) * Self.window
    }

    mutating func clear() { values = [UInt8](repeating: 0, count: Self.capacity) }

    /// The newest `count` windows, oldest first, `back` windows before the newest.
    func newest(_ count: Int, back: Int = 0) -> [UInt8] {
        let end = values.count - back
        return Array(values[max(0, end - count)..<end])
    }

    /// 50 ms steps (the louder of each pair of 25 ms windows), aligned to the newest window,
    /// oldest first.
    func pairs(_ count: Int) -> [UInt8] {
        (0..<count).reversed().map { k in
            let end = values.count - 2 * k
            return max(values[end - 1], values[end - 2])
        }
    }
}
