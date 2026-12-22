import Foundation

struct AudioError: Error, CustomStringConvertible {
    let description: String
}

enum WAV {
    /// Reads a PCM16 WAV at 16 kHz, as Operator's recorder writes it, into float samples scaled
    /// by 1/32768 and averaged over channels (like soundfile's float32 read).
    /// Imported files in other formats are not supported.
    static func read(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        guard data.count >= 12, data[0..<4].elementsEqual("RIFF".utf8), data[8..<12].elementsEqual("WAVE".utf8) else {
            throw AudioError(description: "The recording is not a WAV file.")
        }
        func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
        func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
        var offset = 12
        var channels = 0, rate = 0, bits = 0, codec = 0
        while offset + 8 <= data.count {
            let kind = data[offset..<offset + 4]
            let length = u32(offset + 4)
            let body = offset + 8
            if kind.elementsEqual("fmt ".utf8), body + 16 <= data.count {
                codec = u16(body); channels = u16(body + 2); rate = u32(body + 4); bits = u16(body + 14)
                if codec == 0xFFFE, length >= 40, body + 26 <= data.count { codec = u16(body + 24) }
            } else if kind.elementsEqual("data".utf8) {
                guard codec == 1, bits == 16, rate == 16000, channels >= 1 else {
                    throw AudioError(description: "The Swift engine reads 16 kHz 16-bit PCM WAV recordings only (got codec \(codec), \(bits) bit, \(rate) Hz).")
                }
                let end = min(data.count, body + length)
                let frames = max(0, end - body) / (2 * channels)
                var out = [Float](repeating: 0, count: frames)
                data.withUnsafeBytes { raw in
                    for i in 0..<frames {
                        var sum: Float = 0
                        for c in 0..<channels {
                            let o = body + 2 * (i * channels + c)
                            let v = Int16(bitPattern: UInt16(raw[o]) | UInt16(raw[o + 1]) << 8)
                            sum += Float(v) / 32768
                        }
                        out[i] = channels == 1 ? sum : sum / Float(channels)
                    }
                }
                return out
            }
            offset = body + length + (length % 2)
        }
        throw AudioError(description: "The recording has no audio data.")
    }
}

/// Pause transcription: an optional phrase cache that splits only where operator-native's Silero
/// pause detection found a pause (PauseRule.swift) and never discards audio. No partial text
/// leaves the worker. It reads the recording's samples from memory (the session operator-native
/// streams), not from a file.
enum Pause {
    static let rate = 16000
    /// At least 4 s of unprocessed audio before the detecting chunk's end. No forced cuts.
    static let minPart = 4 * rate

    /// The cut to decode up to, or nil. `cut` and `end` are positions in the recording (the hint's
    /// `cutSample` and `endSeconds`); operator-native already placed `cut` 350 ms inside the pause.
    static func boundary(offset: Int, cut: Int, end: Int, minimum: Int = minPart) -> Int? {
        guard end - offset >= minimum, cut > offset, cut <= end else { return nil }
        return cut
    }
    /// Sentence cuts (`sentenceCut`, operator-native's SentenceRule): it already keeps
    /// its parts at least 3 s long; this only guards against a stray hint.
    static let minSentencePart = 2 * rate
}

/// What one decode returns: text, duration, dictionary words, context evidence, language.
struct Decoded {
    var text: String
    var duration: Double
    var vocabulary: [String]
    var info: ContextInfo
    var language: String
    /// Whisper's runner-up words where it was unsure (when post-processing asks for them).
    var alternatives: [Alternative] = []
}

/// Where pause transcription reads a recording's samples: `[start, end)`, with `end` nil for all
/// of it. operator-stt reads its in-memory session; tests pass arrays.
typealias SampleSource = (_ start: Int, _ end: Int?) throws -> [Int16]

/// Model cleanup of one decoded part, given the cleaned text of the parts before it
/// (PostProcessor.run with the rule-based cleanup applied first).
typealias Polish = (_ part: Decoded, _ before: String) -> PostOutcome

final class PauseCache {
    private(set) var key: [String]?
    private(set) var offset = 0
    private(set) var parts: [Decoded] = []
    /// Model cleanup of each part, when post-processing is on: done as soon as a part is decoded,
    /// so only the tail is cleaned when the recording stops.
    private(set) var polished: [PostOutcome] = []

    /// `(requestId, model, language, tuple(dictionary), context)`, compared as JSON. The request
    /// ID names the recording (its in-memory session).
    static func identity(_ request: [String: Any]) throws -> [String] {
        guard let model = request["model"] else { throw AudioError(description: "'model'") }
        let parts: [Any] = [request["requestId"] ?? NSNull(), model, request["language"] ?? "auto",
                            request["dictionary"] ?? [Any](), request["context"] ?? ""]
        return parts.map(encode)
    }

    private static func encode(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    /// `pause_cache.key and pause_cache.key[0] == request.get("requestId")`.
    func belongs(to requestId: Any?) -> Bool {
        guard let key else { return false }
        return key[0] == PauseCache.encode(requestId ?? NSNull())
    }

    func clear() {
        key = nil
        offset = 0
        parts = []
        polished = []
    }

    private var before: String { polished.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") }

    /// Decodes the audio up to the pause at `cutSample`, found when the native audio clock was at
    /// `endSeconds`. Every part goes through the speech gate in `decode` (empty text, not kept).
    func prepare(_ request: [String: Any], read: SampleSource, decode: ([Int16]) throws -> Decoded, polish: Polish? = nil) throws {
        let key = try PauseCache.identity(request)
        if key != self.key {
            clear()
            self.key = key
        }
        guard let endSeconds = (request["endSeconds"] as? NSNumber)?.doubleValue else {
            throw AudioError(description: "'endSeconds'")
        }
        guard let cut = (request["cutSample"] as? NSNumber)?.intValue else { throw AudioError(description: "'cutSample'") }
        let minimum = request["sentenceCut"] as? Bool == true ? Pause.minSentencePart : Pause.minPart
        guard let boundary = Pause.boundary(offset: offset, cut: cut, end: Int((endSeconds * Double(Pause.rate)).rounded()),
                                            minimum: minimum) else { return }
        let samples = try read(offset, boundary)
        let result = try decode(samples)
        // An empty decode is not proof that a quiet phrase contained no speech. Leave it for
        // the final pass instead of losing it permanently.
        if !Py.strip(result.text.scalars).isEmpty {
            // Polish every part or none: a part without an outcome would leave a gap.
            if let polish, polished.count == parts.count { polished.append(polish(result, before)) }
            parts.append(result)
            offset = boundary
        }
    }

    /// The prepared phrases plus the decoded tail, or nil when nothing prepared applies. With
    /// `polish`, also each part's model cleanup (the tail's done now), or nil when a part has none.
    func finish(_ request: [String: Any], read: SampleSource, decode: ([Int16]) throws -> Decoded, polish: Polish? = nil) throws
        -> (Decoded, [String: Any], [PostOutcome]?)?
    {
        guard (try? PauseCache.identity(request)) == key, !parts.isEmpty else {
            clear()
            return nil
        }
        let tail = try read(offset, nil)
        var all = parts
        // `speechEnd` (operator-native, at stop): where Silero last heard speech. None after the last
        // cut means the tail is the pause's silence; the energy gate can pass it (breaths, clicks)
        // and Whisper then invents a sentence, so it is not decoded. Silero never scores the last
        // partial 4,096-sample chunk, and the chunk before it may hold only a word's onset: as in
        // `SentenceWindow.finish`, the tail counts as silent only when the energy of those last
        // chunks agrees (against the whole recording's noise floor). A breath earlier in a long
        // silent tail stays skipped.
        var silentTail = (request["speechEnd"] as? NSNumber).map { $0.intValue <= offset } ?? false
        if silentTail {
            let total = offset + tail.count
            let unscored = max(offset, (total / SentenceWindow.sileroChunk - 1) * SentenceWindow.sileroChunk)
            let heard = SpeechActivity.speechAfter(try read(0, nil).map { Float($0) / 32768 })
            silentTail = heard(unscored) < SentenceWindow.noSpeech
        }
        var outcomes: [PostOutcome]? = polish != nil && polished.count == parts.count ? polished : nil
        if !tail.isEmpty && !silentTail {
            let decoded = try decode(tail)
            all.append(decoded)
            if let polish, outcomes != nil, !Py.strip(decoded.text.scalars).isEmpty { outcomes!.append(polish(decoded, before)) }
        }
        // Use evidence from an actual speech decode, not the silent tail.
        let evidence = all.last(where: { !Py.strip($0.text.scalars).isEmpty }) ?? all[0]
        let text = Py.join(all.map { Py.strip($0.text.scalars) }.filter { !$0.isEmpty }, " ")
        let result = Decoded(text: String(text), duration: Double(offset + tail.count) / Double(Pause.rate),
                             vocabulary: evidence.vocabulary, info: evidence.info, language: evidence.language,
                             alternatives: all.flatMap(\.alternatives))
        let stats: [String: Any] = ["segments": parts.count, "preparedSeconds": Double(offset) / Double(Pause.rate),
                                    "remainingSeconds": Double(tail.count) / Double(Pause.rate), "silentTail": silentTail]
        clear()
        return (result, stats, outcomes)
    }
}
