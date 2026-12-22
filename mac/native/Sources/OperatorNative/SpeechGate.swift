import Foundation

/// Whether a buffer is speech, against the noise of the last two seconds.
///
/// The same rule as the server's `SpeechGate` (`server/engine/operator_server/openai_api.py`) and the
/// iPhone recorder's copy. The floor is the quiet tenth of that window. Until two seconds have been
/// heard, the unknown part counts as silence, so a whisper at the start still clears −60 dBFS.
/// A frame is speech at about 10 dB above the floor and at least −60 dBFS. `display` is the one
/// loudness kept beside the bars: 0 for anything that is not speech, otherwise this moment
/// against the recent voice, full around 0.06. The Mac's bars draw from it (the iPhone draws
/// `VoiceBands` for the same decision).
struct SpeechGate {
    static let minimum: Float = 0.001
    static let ratio: Float = 3
    static let window: Float = 2

    private var frames: [(rms: Float, dt: Float)] = []
    private var heard: Float = 0
    /// Loudest recent speech. It falls in about a third of a second, so syllables stay visible.
    private var peak: Float = 0

    mutating func reset() {
        frames = []
        heard = 0
        peak = 0
    }

    struct Reading {
        var speech: Bool
        var threshold: Float
        /// One loudness: the Mac meter's level (the iPhone's bars use `VoiceBands`).
        var level: Float
    }

    /// `rms` is linear (0…1) and `seconds` is this buffer's duration.
    mutating func display(rms: Float, seconds: Float) -> Float {
        read(rms: rms, seconds: seconds).level
    }

    /// Speech decision and the single loudness, from one pass over the noise window.
    mutating func read(rms: Float, seconds: Float) -> Reading {
        let decision = observe(rms: rms, seconds: seconds)
        let dt = seconds.isFinite && seconds > 0 ? seconds : 0.02
        guard decision.speech, decision.threshold > 0, rms.isFinite, rms > 0 else {
            peak += (0 - peak) * (1 - exp(-dt / 0.8))
            return Reading(speech: false, threshold: decision.threshold, level: 0)
        }
        if rms >= peak { peak = rms }
        else { peak += (rms - peak) * (1 - exp(-dt / 0.35)) }
        let loud = min(1, log2(max(rms / decision.threshold, 1)) / 5)
        let shape = min(1, rms / peak)
        let full = 0.016 + 0.040 * loud
        return Reading(speech: true, threshold: decision.threshold, level: 0.008 + (full - 0.008) * shape)
    }

    private mutating func observe(rms: Float, seconds: Float) -> (speech: Bool, threshold: Float) {
        var level = rms
        if !level.isFinite || level < 0 { level = 0 }
        if seconds.isFinite, seconds > 0 {
            frames.append((level, seconds))
            heard += seconds
            while frames.count > 1, heard - frames[0].dt >= Self.window {
                heard -= frames.removeFirst().dt
            }
        }
        let threshold = self.threshold
        return (level >= threshold, threshold)
    }

    private var threshold: Float {
        let seed = max(0, Self.window - heard)
        let total = seed + heard
        guard total > 0 else { return Self.minimum }
        let floor = percentile(0.10 * total, seed: seed)
        return max(Self.minimum, floor * Self.ratio)
    }

    private func percentile(_ mark: Float, seed: Float) -> Float {
        var items: [(Float, Float)] = seed > 0 ? [(Float(0), seed)] : []
        items.append(contentsOf: frames)
        items.sort { $0.0 < $1.0 }
        var acc: Float = 0
        for item in items {
            acc += item.1
            if acc >= mark { return item.0 }
        }
        return items[items.count - 1].0
    }
}
