import Foundation

// Checks the Silero pause path without the model (native/Sources/OperatorNative/PauseRule.swift):
// exact 4096-sample chunks, the running gain, thresholds and the cut position.
// Run: swiftc native/Sources/OperatorNative/PauseRule.swift scripts/test-pause-rule.swift -o /tmp/t && /tmp/t
nonisolated(unsafe) var failures = 0
func check(_ ok: Bool, _ message: @autoclosure () -> String) {
    if !ok { failures += 1; print("FAIL: \(message())") }
}

@main
enum PauseRuleTests {
    static func main() {
        let chunk = PauseSettings.chunk
        check(chunk == 4096 && PauseSettings.minSilence == 16384 && PauseSettings.margin == 5600, "settings")
        // Hard cuts only at real pauses of at least 1 s: four quiet 256 ms chunks.
        check(PauseSettings.minSilence >= PauseSettings.rate, "a pause is at least 1 s")
        var short = PauseRule()
        _ = short.update(probability: 0.9, chunkEnd: chunk)
        let shortPause = (2...4).compactMap { short.update(probability: 0.1, chunkEnd: $0 * chunk) }
        check(shortPause.isEmpty, "0.77 s of quiet is no pause")

        // Chunking: uneven blocks become exact 4096-sample chunks, in order, nothing lost; the
        // remainder waits for more samples (never padded).
        var chunker = PauseChunker()
        let pcm = (0..<20000).map { Int16(truncatingIfNeeded: $0 &* 7) }
        var chunks: [[Float]] = []
        var i = 0
        for n in [1, 160, 4095, 4097, 333, 8192, 2000, 999] where i < pcm.count {
            chunks += chunker.add(Array(pcm[i..<min(i + n, pcm.count)])); i += n
        }
        chunks += chunker.add(Array(pcm[min(i, pcm.count)...]))
        check(chunks.count == 20000 / chunk, "\(chunks.count) chunks from 20000 samples")
        check(chunks.allSatisfy { $0.count == chunk }, "every chunk has 4096 samples")
        check(chunks.joined().elementsEqual(pcm.prefix(chunks.count * chunk).map { Float($0) / 32768 }), "samples in order, as x / 32768")
        check(chunker.add([1, 2, 3]).isEmpty, "a partial chunk is held back")

        // Running gain: the peak so far (this chunk included) to -6 dBFS, at most +30 dB.
        var gain = RunningGain()
        var quiet = [Float](repeating: 0.1, count: chunk)
        gain.apply(&quiet)
        check(abs(quiet[0] - PauseSettings.targetPeak) < 1e-6, "quiet chunk raised to -6 dBFS: \(quiet[0])")
        var faint = [Float](repeating: 0.0001, count: chunk)
        var fresh = RunningGain()
        fresh.apply(&faint)
        check(abs(faint[0] - 0.0001 * PauseSettings.maxGain) < 1e-7, "gain capped at +30 dB: \(faint[0])")
        var silence = [Float](repeating: 0, count: chunk)
        var none = RunningGain()
        none.apply(&silence)
        check(silence.allSatisfy { $0 == 0 }, "digital silence stays silent")
        var loud = [Float](repeating: 0.5, count: chunk); loud[7] = 0.9
        gain.apply(&loud)
        check(gain.peak == 0.9 && abs(loud[7] - PauseSettings.targetPeak) < 1e-6, "peak follows the loudest sample so far")
        var later = [Float](repeating: 0.01, count: chunk)
        gain.apply(&later)
        check(abs(later[0] - 0.01 * PauseSettings.targetPeak / 0.9) < 1e-7, "the running peak never falls")

        // Rule: speech >= 0.5, silence < 0.35, 4 chunks (1.024 s) of silence, cut 350 ms before
        // the detecting chunk's end. Positions are chunk ends in samples.
        func run(_ probabilities: [Float]) -> [(end: Int, cut: Int)] {
            var rule = PauseRule()
            return probabilities.enumerated().compactMap { rule.update(probability: $1, chunkEnd: ($0 + 1) * chunk) }
        }
        check(run([0, 0, 0, 0, 0, 0, 0]).isEmpty, "silence alone is no pause")
        var found = run([0.9, 0.9, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1])
        check(found.count == 1 && found[0].end == 6 * chunk && found[0].cut == 6 * chunk - 5600, "pause after four quiet chunks: \(found)")
        check(run([0.9, 0.1, 0.1, 0.1]).isEmpty, "three quiet chunks are not enough")
        check(run([0.9, 0.1, 0.1, 0.1, 0.6, 0.1, 0.1, 0.1]).isEmpty, "speech resets the silence")
        found = run([0.9, 0.4, 0.1, 0.4, 0.1, 0.1])
        check(found.count == 1 && found[0].end == 6 * chunk, "0.35–0.5 neither starts nor ends a silence: \(found)")
        found = run([0.9, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1])
        check(found.count == 1, "one report per pause: \(found)")
        found = run([0.9, 0.1, 0.1, 0.1, 0.1, 0.1, 0.5, 0.2, 0.2, 0.2, 0.2])
        check(found.map(\.end) == [5 * chunk, 11 * chunk], "speech again allows the next pause: \(found)")
        check(run([0.49, 0.1, 0.1, 0.1, 0.1]).isEmpty, "0.49 is not speech")
        check(run([0.5, 0.35, 0.35, 0.35, 0.35]).isEmpty, "0.35 is not silence")

        sentenceTests()
        if failures > 0 { print("Pause rule checks: \(failures) failed"); exit(1) }
        print("Pause rule checks passed: chunking, running gain, thresholds, cut position")
    }

    /// Sentence cuts (SentenceRule): a cut in the middle of a short gap between
    /// sentences, only after `minPart` since the last cut, never in noise or without speech.
    static func sentenceTests() {
        let rate = PauseSettings.rate, frame = SentenceSettings.frame
        let standard = SentenceSettings.standard
        check(standard.minPart == 2 * rate && standard.minGap == 10 * frame && standard.aboveFloor == 10 && standard.belowPeak == 25,
              "sentence settings")
        var seed: UInt32 = 1
        func noise(_ amplitude: Float) -> Float {
            seed = seed &* 1664525 &+ 1013904223
            return (Float(seed >> 8) / Float(1 << 24) * 2 - 1) * amplitude
        }
        // Segments: (speech?, seconds). Speech is a 220 Hz tone at 0.3 plus the room's noise.
        func audio(_ segments: [(Bool, Double)], floor: Float = 0.0001) -> (samples: [Float], gaps: [Range<Int>]) {
            var samples: [Float] = [], gaps: [Range<Int>] = []
            for (speech, seconds) in segments {
                let n = Int(seconds * Double(rate))
                if !speech { gaps.append(samples.count..<samples.count + n) }
                for i in 0..<n { samples.append((speech ? 0.3 * sin(Float(samples.count + i) * 2 * .pi * 220 / Float(rate)) : 0) + noise(floor)) }
            }
            return (samples, gaps)
        }
        func cuts(_ samples: [Float], speech: Bool = true, rule: SentenceRule = SentenceRule()) -> [(end: Int, cut: Int)] {
            var rule = rule
            return stride(from: 0, to: samples.count, by: PauseSettings.chunk).compactMap {
                rule.add(Array(samples[$0..<min($0 + PauseSettings.chunk, samples.count)]), speech: speech)
            }
        }
        let part = Double(standard.minPart) / Double(rate), gap = Double(standard.minGap) / Double(rate)
        var clip = audio([(true, part + 0.5), (false, gap + 0.1), (true, 1)])
        var found = cuts(clip.samples)
        check(found.count == 1, "one cut at a sentence gap: \(found)")
        if let first = found.first, let silence = clip.gaps.first {
            check(silence.contains(first.cut) && first.cut - silence.lowerBound >= standard.minGap / 2 - frame,
                  "the cut lies in the middle of the silence: \(first) in \(silence)")
            check(first.end >= silence.lowerBound + standard.minGap && first.end < silence.upperBound, "found during the gap: \(first)")
        }
        clip = audio([(true, part + 0.5), (false, gap - 0.04), (true, 1)])
        check(cuts(clip.samples).isEmpty, "a gap under \(gap) s is no sentence end")
        clip = audio([(true, part - 0.5), (false, gap + 0.1), (true, 2), (false, gap + 0.1), (true, 1)])
        found = cuts(clip.samples)
        check(found.count == 1 && clip.gaps[1].contains(found[0].cut), "only after \(part) s since the start: \(found)")
        check(cuts(audio([(true, part + 0.5), (false, gap + 0.1), (true, 1)]).samples, speech: false).isEmpty, "not without Silero's speech")
        // Speech 20 dB over a noisy room: gaps are not quiet enough, so no sentence cuts (as before).
        check(cuts(audio([(true, part + 0.5), (false, gap + 0.3), (true, 1)], floor: 0.03).samples).isEmpty, "no cuts in a noisy room")
        // Faint noise instead of digital silence still counts as a gap.
        check(cuts(audio([(true, part + 0.5), (false, gap + 0.1), (true, 1)], floor: 0.003).samples).count == 1, "a quiet room's gap")
        // One cut per gap, the next only `minPart` after it; a long gap is cut once.
        clip = audio([(true, part + 0.5), (false, 1.5), (true, part - 2), (false, gap + 0.1), (true, 1.5), (false, gap + 0.1), (true, 1)])
        found = cuts(clip.samples)
        check(found.count == 2 && clip.gaps[0].contains(found[0].cut) && clip.gaps[2].contains(found[1].cut),
              "one cut per gap, then \(part) s to the next: \(found)")
        // A Silero pause moves the last cut: no sentence cut within `minPart` after it.
        var rule = SentenceRule()
        rule.lastCut = Int(part * Double(rate))
        clip = audio([(true, part + 0.5), (false, gap + 0.1), (true, 1)])
        check(cuts(clip.samples, rule: rule).isEmpty, "a pause's cut counts as the last cut")
    }
}
