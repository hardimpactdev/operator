import Foundation

/// Speech evidence before language detection and decoding. Silence and microphone noise
/// return immediately; quiet speech keeps its original audio. Model failure and clips shorter
/// than one exact Silero chunk fail open, so unavailable evidence cannot discard words.
final class SpeechPresence {
    private var model: SileroPredictor?

    /// The bundled model combines eight 32 ms decisions into one probability. A single weak
    /// spike (recording cue, breath, or key noise) is not a spoken utterance. Clear speech can
    /// start immediately; weaker speech must persist across three independent full chunks.
    struct Confirmation {
        private var weakChunks = 0
        mutating func observe(_ probability: Float, independent: Bool = true) -> Bool {
            if probability >= 0.8 { return true }
            if independent {
                weakChunks = probability >= 0.5 ? weakChunks + 1 : 0
            }
            return weakChunks >= 3
        }
    }

    /// The decoder is lazy: it must not run when VAD reports no speech.
    static func decode<T>(speech: Bool?, empty: () -> T, transcribe: () throws -> T) rethrows -> T {
        if speech == false { return empty() }
        return try transcribe()
    }

    /// Direct use of the same Core ML inputs and peak gain as operator-native. Evaluate exact
    /// chunks, then an overlapping full final chunk: no repeated-sample padding, and no lost
    /// word just before stop. State starts fresh for every transcription, including live passes.
    func hasSpeech(_ audio: [Float], modelURL: URL? = nil) throws -> Bool? {
        let chunk = SileroPredictor.chunk, context = SileroPredictor.context
        guard audio.count >= chunk else { return nil }
        if model == nil {
            model = try SileroPredictor(url: modelURL ?? SileroPredictor.bundledURL)
        }
        let peak = audio.reduce(Float(0)) { max($0, abs($1)) }
        guard peak > 0 else { return false }
        let gain = min(Float(pow(10, 30.0 / 20)), Float(pow(10, -6.0 / 20)) / peak)
        let state = try SileroPredictor.State()
        var starts = Array(stride(from: 0, through: audio.count - chunk, by: chunk))
        if starts.last != audio.count - chunk { starts.append(audio.count - chunk) }
        var confirmation = Confirmation()
        for start in starts {
            let probability = try model!.probability(state: state) { buffer in
                for i in buffer.indices {
                    let sample = start + i - context
                    buffer[i] = sample < 0 ? 0 : max(-1, min(1, audio[sample] * gain))
                }
            }
            if confirmation.observe(probability, independent: start % chunk == 0) { return true }
        }
        return false
    }
}
