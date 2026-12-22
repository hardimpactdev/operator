import Foundation

/// Pause detection for "Transcribe during pauses", without Core ML (PauseVAD.swift runs the model).
/// Settings from the 2026-10-01 Silero evaluation (recommended pause cut). The probabilities
/// come from FluidAudio's `silero-vad-unified-256ms-v6.2.1`: one per 4096-sample chunk, a
/// noisy-OR of 8 Silero frames, so these thresholds do not mean what they mean upstream.
enum PauseSettings {
    static let rate = 16000
    /// Samples per probability. Feed exactly this many: FluidAudio pads shorter chunks by
    /// repeating the last sample, which flips decisions.
    static let chunk = 4096
    static let speech: Float = 0.5
    static let silence: Float = 0.35
    /// 1.024 s: four chunks below `silence` after speech.
    static let minSilence = 4 * chunk
    /// The cut keeps 350 ms of the quiet tail for the next part.
    static let margin = 5600
    /// Running peak gain: the loudest sample so far to -6 dBFS, at most +30 dB.
    static let targetPeak: Float = pow(10, -6 / 20)
    static let maxGain: Float = pow(10, 30 / 20)
}

/// Collects 16-bit samples into exact `PauseSettings.chunk`-sample float chunks (x / 32768,
/// the values the speech worker decodes). Used from one serial queue.
struct PauseChunker {
    private var pending: [Float] = []

    mutating func add(_ pcm: [Int16]) -> [[Float]] {
        pending.reserveCapacity(PauseSettings.chunk)
        var chunks: [[Float]] = []
        for v in pcm {
            pending.append(Float(v) / 32768)
            if pending.count == PauseSettings.chunk {
                chunks.append(pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        return chunks
    }
}

/// Quiet speech is otherwise missed: Silero is level-sensitive and many recordings peak below
/// -35 dBFS. Per chunk, the peak so far (this chunk included) is scaled to -6 dBFS, at most +30 dB.
struct RunningGain {
    private(set) var peak: Float = 0

    mutating func apply(_ chunk: inout [Float]) {
        for x in chunk { peak = max(peak, abs(x)) }
        let gain = peak > 0 ? min(PauseSettings.maxGain, PauseSettings.targetPeak / peak) : PauseSettings.maxGain
        for i in chunk.indices { chunk[i] = min(1, max(-1, chunk[i] * gain)) }
    }
}

/// After speech (a chunk at or above `speech`), once `minSilence` samples have passed since the
/// first chunk below `silence`, reports a pause: `end` is the detecting chunk's end and `cut` lies
/// `margin` before it, inside the pause. One report per pause; speech must come again first.
/// The speech worker checks that at least 4 s of unprocessed audio precede `end`.
struct PauseRule {
    private(set) var speech = false
    private var silenceStart: Int?

    mutating func update(probability p: Float, chunkEnd: Int) -> (end: Int, cut: Int)? {
        if p >= PauseSettings.speech {
            speech = true
            silenceStart = nil
            return nil
        }
        guard speech else { return nil }
        if p < PauseSettings.silence && silenceStart == nil { silenceStart = chunkEnd - PauseSettings.chunk }
        guard let start = silenceStart, chunkEnd - start >= PauseSettings.minSilence else { return nil }
        speech = false
        silenceStart = nil
        let cut = chunkEnd - PauseSettings.margin
        return cut > start ? (chunkEnd, cut) : nil
    }
}

/// Finds short silences between sentences while the speaker keeps talking. They never
/// cut the audio: each one makes the speech worker transcribe the open window again (live
/// transcription, whisper/…/Text/SentenceWindow.swift), so it can commit and clean finished
/// sentences during the recording. Silero cannot see these gaps: its 256 ms chunks are a noisy-OR
/// of 8 frames, so a 250–400 ms gap between sentences never yields a quiet chunk. This rule looks at 20 ms
/// frames of the recording's own samples instead (before the running gain): a frame is silent when
/// it is at most `aboveFloor` (10) dB over the noise floor (the 5th percentile of the frames so far)
/// and at least `belowPeak` (25) dB under the loudest frame so far. Both must hold, so a noisy room
/// (speech under ~20 dB over the noise) gets none, as before. After `minGap` (200 ms) of silent
/// frames, with Silero in speech and at least `minPart` (2 s) since the last one, it reports a
/// point in the middle of the silence seen so far: never inside a word.
struct SentenceSettings {
    static let frame = 320
    /// Tuned on continuous TTS dictations: sentence gaps there are 0.2–0.35 s; a refresh at
    /// most every 2 s lets the worker commit most sentences before the stop.
    var minPart = 2 * PauseSettings.rate
    var minGap = 10 * frame
    var aboveFloor: Float = 10
    var belowPeak: Float = 25

    static let standard = SentenceSettings()

    /// `OPERATOR_SENTENCE_CUT=<min part s>,<min gap ms>,<above floor dB>,<below peak dB>` (measurements),
    /// `off` disables the rule.
    static func fromEnvironment() -> SentenceSettings? {
        guard let value = ProcessInfo.processInfo.environment["OPERATOR_SENTENCE_CUT"], !value.isEmpty else { return standard }
        if value == "off" { return nil }
        let n = value.split(separator: ",").compactMap { Double($0) }
        guard n.count == 4 else { return standard }
        return SentenceSettings(minPart: Int(n[0] * Double(PauseSettings.rate)), minGap: Int(n[1] * 16),
                                aboveFloor: Float(n[2]), belowPeak: Float(n[3]))
    }
}

struct SentenceRule {
    let settings: SentenceSettings
    /// Frame levels in whole dB (0 = -120 dBFS … 120 = 0 dBFS), for the floor percentile.
    private var histogram = [Int](repeating: 0, count: 121)
    private var frames = 0
    private var peak: Float = -120
    private var energy: Float = 0
    private var filled = 0
    private var position = 0
    private var silentStart: Int?
    private var reported = false
    /// The last cut, of either rule: positions are samples in the recording.
    var lastCut = 0

    init(settings: SentenceSettings = .standard) { self.settings = settings }

    private func floor() -> Float {
        let target = max(1, frames / 20)
        var seen = 0
        for (i, n) in histogram.enumerated() {
            seen += n
            if seen >= target { return Float(i) - 120 }
        }
        return 0
    }

    /// Feeds samples in recording order (x / 32768, before any gain). `speech`: Silero is in speech
    /// (it heard speech and has not reported a pause since). Returns `(end, cut)` like PauseRule.
    mutating func add(_ samples: [Float], speech: Bool) -> (end: Int, cut: Int)? {
        var found: (end: Int, cut: Int)?
        for x in samples {
            energy += x * x
            filled += 1
            position += 1
            guard filled == SentenceSettings.frame else { continue }
            let level = max(-120, min(0, 10 * log10(energy / Float(SentenceSettings.frame) + 1e-12)))
            energy = 0
            filled = 0
            histogram[Int(level.rounded()) + 120] += 1
            frames += 1
            peak = max(peak, level)
            let start = position - SentenceSettings.frame
            guard level <= floor() + settings.aboveFloor, level <= peak - settings.belowPeak else {
                silentStart = nil
                reported = false
                continue
            }
            if silentStart == nil { silentStart = start }
            guard let gap = silentStart, !reported, position - gap >= settings.minGap, speech,
                  gap - lastCut >= settings.minPart else { continue }
            reported = true
            let cut = gap + (position - gap) / 2
            lastCut = cut
            found = (position, cut)
        }
        return found
    }
}
