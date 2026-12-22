import Foundation
import MLX

/// Port of mlx-audio 0.5.5's `DecodingTask` (greedy, temperature 0) and `Model.generate`
/// (seek loop, segment timestamps, no-speech skip) with the options Operator's worker uses:
/// temperature 0, no previous-text conditioning, initial prompt, timestamps on, default
/// thresholds. In detect mode the language comes from the first window's encoder output,
/// which then decodes that window, like the former Python worker's whisper_engine.py: one encoder pass per
/// 30-second window.

struct Transcript {
    var segments: [Segment]
    var language: String
    /// Whisper's runner-up words where it was unsure (only when asked for; see Text/Alternatives).
    var alternatives: [Alternative] = []
}

struct DecodeOutput {
    var tokens: [Int]
    var avgLogprob: Double
    var noSpeechProb: Double
    var language: String
    var alternatives: [Alternative] = []
}

final class Transcriber {
    let model: Whisper
    let tok: WhisperTokenizer
    let vocab: Int
    let noSpeechThreshold = 0.6
    let logprobThreshold = -1.0

    // Static float32 masks (0 or -inf), built once.
    private let suppressMask: MLXArray
    private let blankMask: MLXArray
    private let tsBase: MLXArray
    private let tsNoTimestamp: MLXArray
    private let tsNoText: MLXArray
    private let tsFirst: MLXArray
    private let textNegInf: MLXArray
    private let zeroMask: MLXArray
    private let languageMask: MLXArray

    init(model: Whisper, tokenizer: WhisperTokenizer) {
        self.model = model
        self.tok = tokenizer
        let v = model.dims.nVocab
        vocab = v
        let tb = tokenizer.timestampBegin
        func mask(_ build: (inout [Float]) -> Void) -> MLXArray {
            var m = [Float](repeating: 0, count: v)
            build(&m)
            return MLXArray(m)
        }
        let inf = -Float.infinity
        suppressMask = mask { m in for t in tokenizer.suppressTokens { m[t] = inf } }
        blankMask = mask { m in for t in tokenizer.encode(" ") + [tokenizer.eot] { m[t] = inf } }
        let base: (inout [Float]) -> Void = { m in m[tokenizer.noTimestamps] = inf }
        tsBase = mask(base)
        tsNoTimestamp = mask { m in base(&m); for i in tb..<v { m[i] = inf } }
        tsNoText = mask { m in base(&m); for i in 0..<tokenizer.eot { m[i] = inf } }
        // max_initial_timestamp 1.0 s / 0.02 s precision = index 50.
        let maxInitial = Int((1.0 / (30.0 / Double(model.dims.nAudioCtx))).rounded())
        tsFirst = mask { m in
            base(&m)
            for i in 0..<tb { m[i] = inf }
            for i in (tb + maxInitial + 1)..<v { m[i] = inf }
        }
        textNegInf = mask { m in for i in 0..<tb { m[i] = inf } }
        zeroMask = MLXArray.zeros([v], type: Float.self)
        languageMask = mask { m in
            for i in 0..<v where tokenizer.languageById[i] == nil { m[i] = inf }
        }
        eval(suppressMask, blankMask, tsBase, tsNoTimestamp, tsNoText, tsFirst, textNegInf, zeroMask, languageMask)
    }

    // MARK: One 30 s window

    /// `alternatives`: also collect Whisper's runner-up words where it was unsure (greedy only).
    /// The decoded tokens are the same either way: the runner-ups are read from the same pass.
    func decodeWindow(mel: MLXArray, language: String?, prompt: [Int], beamSize: Int = 1, alternatives: Bool = false,
                      encoded: MLXArray? = nil) -> DecodeOutput {
        let features = encoded ?? model.encoder(mel)
        var lang = language
        // Detection's cross-attention keys and values of this window: decoding reuses them.
        var cross: [KV]?
        if lang == nil {
            // detect_language: decoder on <|startoftranscript|> alone, language tokens only.
            let (logits, detected) = model.decoder(MLXArray([Int32(tok.sot)]).reshaped(1, 1), xa: features, cache: nil)
            let id = MLX.argMax(logits[0, 0] + languageMask).item(Int.self)
            lang = tok.languageById[id] ?? "en"
            cross = detected.map(\.1)
        }
        var initial: [Int] = []
        if !prompt.isEmpty {
            initial = [tok.sotPrev] + prompt.suffix(model.dims.nTextCtx / 2 - 1)
        }
        initial += [tok.sot, tok.languageToId[lang!]!, tok.transcribe]
        let sampleBegin = initial.count
        let sotIndex = initial.firstIndex(of: tok.sot)!
        let sampleLen = model.dims.nTextCtx / 2
        if beamSize > 1 {
            return beamSearch(features: features, initial: initial, sotIndex: sotIndex, sampleLen: sampleLen,
                              beamSize: beamSize, language: lang!)
        }

        var tokens = initial
        var (logits, cache) = model.decoder(MLXArray(initial.map(Int32.init)).reshaped(1, -1), xa: features, cache: nil, cross: cross)
        let noSpeech = MLX.softmax(logits[0, sotIndex], axis: -1)[tok.noSpeech]
        var last = logits[0, -1]
        var sum: Float = 0
        var sampled = 0
        var noSpeechProb = 0.0
        var steps: [Alternatives.Step] = []
        while true {
            let filtered = applyFilters(last, tokens: tokens, sampleBegin: sampleBegin)
            let next = MLX.argMax(filtered)
            let logprobs = filtered - MLX.logSumExp(filtered)
            let logprob = logprobs.max()
            // The runner-ups: the top few log-probabilities, evaluated with the step.
            var top: (MLXArray, MLXArray)?
            if alternatives {
                let ids = MLX.argPartition(-logprobs, kth: Alternatives.topK - 1)[..<Alternatives.topK]
                top = (ids, logprobs[ids])
            }
            if sampled == 0 {
                eval([next, logprob, noSpeech] + (top.map { [$0.0, $0.1] } ?? []))
                noSpeechProb = Double(noSpeech.item(Float.self))
            } else {
                eval([next, logprob] + (top.map { [$0.0, $0.1] } ?? []))
            }
            let token = next.item(Int.self)
            let chosen = logprob.item(Float.self)
            sum += chosen
            if let top {
                let ids = top.0.asArray(Int32.self), values = top.1.asArray(Float.self)
                steps.append(Alternatives.Step(position: tokens.count, token: token, logprob: chosen,
                                               top: zip(ids, values).map { (Int($0), $1) }))
            }
            tokens.append(token)
            sampled += 1
            if token == tok.eot || sampled >= sampleLen || tokens.count > model.dims.nTextCtx { break }
            (logits, cache) = model.decoder(MLXArray([Int32(token)]).reshaped(1, 1), xa: features, cache: cache)
            last = logits[0, -1]
        }
        var out = Array(tokens[sampleBegin...])
        if let eot = out.firstIndex(of: tok.eot) { out = Array(out[..<eot]) }
        let found = alternatives
            ? self.alternatives(steps, tokens: tokens, sampleBegin: sampleBegin, features: features, cache: cache) : []
        return DecodeOutput(
            tokens: out, avgLogprob: Double(sum) / Double(out.count + 1),
            noSpeechProb: noSpeechProb, language: lang!, alternatives: found)
    }

    /// Text of one token, nil for special and timestamp tokens.
    private func tokenText(_ token: Int) -> String? {
        token < tok.eot ? tok.decode([token]) : nil
    }

    /// The runner-up words of one decoded window. Each runner-up token is fed at its position,
    /// all of them in one batch over the window's decoder cache, and continued greedily to the
    /// end of its word (at most `Alternatives.maxContinuation` more batched steps).
    private func alternatives(_ steps: [Alternatives.Step], tokens: [Int], sampleBegin: Int, features: MLXArray,
                              cache: [(KV, KV)]) -> [Alternative] {
        let cached = cache.first?.0.0.dim(1) ?? 0
        let branches = Alternatives.branches(steps, text: tokenText).filter {
            $0.position <= cached && $0.position + Alternatives.maxContinuation < model.dims.nTextCtx
        }
        guard !branches.isEmpty else { return [] }
        var histories = branches.map { Array(tokens[..<$0.position]) + [$0.token] }
        var input = branches.map(\.token)
        var done = [Bool](repeating: false, count: branches.count)
        // The token that ended each branch (where it rejoins Whisper's sequence, if it does).
        var boundary = [Int?](repeating: nil, count: branches.count)
        var extra: [KV]?
        for step in 0...Alternatives.maxContinuation {
            let (logits, kv) = model.decoder.branch(input, positions: branches.map(\.position), step: step, xa: features,
                                                    base: cache, extra: extra)
            extra = kv
            let filtered = MLX.stacked(histories.indices.map { applyFilters(logits[$0, 0], tokens: histories[$0], sampleBegin: sampleBegin) })
            let next = MLX.argMax(filtered, axis: -1)
            eval(next)
            let chosen = next.asArray(Int32.self).map(Int.init)
            for i in branches.indices where !done[i] {
                if Alternatives.endsWord(before: tokenText(chosen[i])) {
                    done[i] = true
                    boundary[i] = chosen[i]
                } else if step == Alternatives.maxContinuation {
                    done[i] = true
                } else {
                    histories[i].append(chosen[i])
                }
            }
            if !done.contains(false) { break }
            input = chosen
        }
        let options = branches.indices.compactMap { i -> (span: Range<Int>, text: String, gap: Float)? in
            let b = branches[i]
            guard done[i], let end = boundary[i],
                  let span = Alternatives.span(tokens, position: b.position, first: sampleBegin, alternative: tokenText(b.token) ?? "",
                                               boundary: end, text: tokenText) else { return nil }
            return (span, tok.decode(Array(histories[i][span.lowerBound...])), b.gap)
        }
        return Alternatives.collect(heard: { tok.decode(Array(tokens[$0])) }, options: options)
    }

    /// Beam search over the same logit filters (see BeamSearch). The encoder output is shared;
    /// each beam has its own self-attention cache, reordered after every step.
    private func beamSearch(features: MLXArray, initial: [Int], sotIndex: Int, sampleLen: Int, beamSize: Int,
                            language: String) -> DecodeOutput {
        let b = beamSize
        let vocab = self.vocab
        let xa = MLX.repeated(features, count: b, axis: 0)
        var cache: [(KV, KV)]? = nil
        var noSpeechProb = 0.0
        let sampleBegin = initial.count
        let result = BeamSearch.decode(
            initial: initial, beamSize: b, eot: tok.eot, maxSteps: sampleLen, maxLength: model.dims.nTextCtx,
            logprobs: { sequences in
                let input: MLXArray
                if cache == nil {
                    input = MLXArray(sequences.flatMap { $0.map(Int32.init) }).reshaped(b, -1)
                } else {
                    input = MLXArray(sequences.map { Int32($0.last!) }).reshaped(b, 1)
                }
                let first = cache == nil
                let (logits, newCache) = model.decoder(input, xa: xa, cache: cache)
                cache = newCache
                let last = logits[0..., -1]
                let filtered = MLX.stacked((0..<b).map { applyFilters(last[$0], tokens: sequences[$0], sampleBegin: sampleBegin) })
                let logprobs = filtered - MLX.logSumExp(filtered, axis: -1, keepDims: true)
                if first {
                    let noSpeech = MLX.softmax(logits[0, sotIndex], axis: -1)[tok.noSpeech]
                    eval(logprobs, noSpeech)
                    noSpeechProb = Double(noSpeech.item(Float.self))
                }
                let flat = logprobs.asArray(Float.self)
                return (0..<b).map { Array(flat[($0 * vocab)..<(($0 + 1) * vocab)]) }
            },
            rearrange: { sources in
                let index = MLXArray(sources.map(Int32.init))
                // Cross-attention keys and values are the same for every beam.
                cache = cache?.map { ((MLX.take($0.0.0, index, axis: 0), MLX.take($0.0.1, index, axis: 0)), $0.1) }
            })
        return DecodeOutput(tokens: result.tokens, avgLogprob: result.avgLogprob, noSpeechProb: noSpeechProb, language: language)
    }

    /// SuppressBlank, SuppressTokens, ApplyTimestampRules in mlx-audio's order.
    private func applyFilters(_ logits: MLXArray, tokens: [Int], sampleBegin: Int) -> MLXArray {
        var l = logits
        let first = tokens.count == sampleBegin
        if first { l = l + blankMask }
        l = l + suppressMask
        let tb = tok.timestampBegin
        let seq = tokens[sampleBegin...]
        let lastWasTimestamp = seq.count >= 1 && seq.last! >= tb
        let penultimateWasTimestamp = seq.count < 2 || seq[seq.endIndex - 2] >= tb
        let m: MLXArray
        if first {
            m = tsFirst
        } else if lastWasTimestamp {
            m = penultimateWasTimestamp ? tsNoTimestamp : tsNoText
        } else {
            m = tsBase
        }
        // OpenAI's "timestamps must not decrease" rule is left out on purpose: mlx-audio's
        // port compares token positions with token ids, so it never masks anything.
        let logprobs = l - MLX.logSumExp(l)
        let timestampLogprob = MLX.logSumExp(logprobs[tb...])
        let maxText = logprobs[..<tb].max()
        return l + m + MLX.which(timestampLogprob .> maxText, textNegInf, zeroMask)
    }

    // MARK: Language detection alone

    /// Whisper's language detection without decoding any text: one encoder pass and the
    /// decoder's first step on <|startoftranscript|>. Returns every language's probability,
    /// highest first. `fit`: the encoder sees only the audio (rounded up to 0.1 s) instead of the
    /// padded 30 s window `transcribe` uses; much faster on short audio.
    func detectLanguage(_ samples: [Float], fit: Bool = false, minimumFrames: Int? = nil) -> [(language: String, probability: Double)] {
        detect(samples, fit: fit, minimumFrames: minimumFrames).probabilities
    }

    /// `detectLanguage` plus the encoder output: without `fit` it is exactly the first window's
    /// encoding in `transcribe`, which can reuse it (`firstWindow`). `minimumFrames`: pad to at
    /// least this many mel frames (100 per second) instead of the full window; longer audio keeps
    /// its own length up to 30 s (live detection pads to 10 s).
    func detect(_ samples: [Float], fit: Bool = false, minimumFrames: Int? = nil) -> (probabilities: [(language: String, probability: Double)], features: MLXArray) {
        let mel = Mel.logMel(samples, nMels: model.dims.nMels)
        let content = mel.dim(0) - Mel.nFrames
        var size = max(1, min(Mel.nFrames, content))
        var window = mel[0..<size]
        if let minimumFrames { size = min(Mel.nFrames, max(minimumFrames, (size + 9) / 10 * 10)) }
        else if fit { size = min(Mel.nFrames, max(10, (size + 9) / 10 * 10)) }
        else { size = Mel.nFrames }
        if window.dim(0) < size {
            window = MLX.padded(window, widths: [.init((0, size - window.dim(0))), .init((0, 0))])
        }
        let features = model.encoder(window.asType(.float16).expandedDimensions(axis: 0))
        let (logits, _) = model.decoder(MLXArray([Int32(tok.sot)]).reshaped(1, 1), xa: features, cache: nil)
        let probabilities = MLX.softmax((logits[0, 0] + languageMask).asType(.float32), axis: -1)
        eval(probabilities)
        let values = probabilities.asArray(Float.self)
        return (tok.languageById.map { (language: $0.value, probability: Double(values[$0.key])) }
            .sorted { $0.probability > $1.probability }, features)
    }

    // MARK: Whole recording

    /// `firstWindow`: the first window's encoder output when it is already known (`detect` on the
    /// same samples).
    func transcribe(_ samples: [Float], language: String?, initialPrompt: String?, beamSize: Int = 1, alternatives: Bool = false,
                    firstWindow: MLXArray? = nil) -> Transcript {
        let mel = Mel.logMel(samples, nMels: model.dims.nMels)
        let contentFrames = mel.dim(0) - Mel.nFrames
        let inputStride = Mel.nFrames / model.dims.nAudioCtx  // 2
        let timePrecision = Double(inputStride * Mel.hop) / Double(Mel.sampleRate)  // 0.02
        var lang = language
        var seek = 0
        var allTokens: [Int] = []
        if let p = initialPrompt {
            allTokens = tok.encode(" " + Py.strip(p))
        }
        var promptResetSince = 0
        var segments: [Segment] = []
        var found: [Alternative] = []
        let tb = tok.timestampBegin

        while seek < contentFrames {
            let timeOffset = Double(seek * Mel.hop) / Double(Mel.sampleRate)
            let segmentSize = min(Mel.nFrames, contentFrames - seek)
            let segmentDuration = Double(segmentSize * Mel.hop) / Double(Mel.sampleRate)
            var melSegment = mel[seek..<(seek + segmentSize)]
            if segmentSize < Mel.nFrames {
                melSegment = MLX.padded(melSegment, widths: [.init((0, Mel.nFrames - segmentSize)), .init((0, 0))])
            }
            melSegment = melSegment.asType(.float16).expandedDimensions(axis: 0)
            let result = decodeWindow(mel: melSegment, language: lang, prompt: Array(allTokens[promptResetSince...]), beamSize: beamSize,
                                      alternatives: alternatives && beamSize == 1, encoded: seek == 0 ? firstWindow : nil)
            lang = result.language
            let tokens = result.tokens

            if result.noSpeechProb > noSpeechThreshold && !(result.avgLogprob > logprobThreshold) {
                seek += segmentSize
                continue
            }

            func segment(start: Double, end: Double, _ t: [Int]) -> Segment {
                Segment(start: start, end: end, text: tok.decode(t.filter { $0 < tok.eot }), tokens: t,
                        avgLogprob: result.avgLogprob, noSpeechProb: result.noSpeechProb)
            }
            var current: [Segment] = []
            let isTs = tokens.map { $0 >= tb }
            let singleTimestampEnding = isTs.count >= 2 && !isTs[isTs.count - 2] && isTs[isTs.count - 1]
            var consecutive: [Int] = []
            if tokens.count >= 2 {
                for i in 0..<(tokens.count - 1) where isTs[i] && isTs[i + 1] { consecutive.append(i + 1) }
            }
            if !consecutive.isEmpty {
                var slices = consecutive
                if singleTimestampEnding { slices.append(tokens.count) }
                var lastSlice = 0
                for currentSlice in slices {
                    let sliced = Array(tokens[lastSlice..<currentSlice])
                    let startPos = sliced.first! - tb
                    let endPos = sliced.last! - tb
                    current.append(segment(start: timeOffset + Double(startPos) * timePrecision,
                                           end: timeOffset + Double(endPos) * timePrecision, sliced))
                    lastSlice = currentSlice
                }
                // A window that ends on <|0.00|><|0.00|> would not move the seek: decoding the same
                // window again gives the same tokens (temperature 0), so the worker would loop
                // forever. Such a window moves on by its whole length instead.
                let advance = (tokens[lastSlice - 1] - tb) * inputStride
                if singleTimestampEnding || advance <= 0 {
                    seek += segmentSize
                } else {
                    seek += advance
                }
            } else {
                var duration = segmentDuration
                let timestamps = tokens.filter { $0 >= tb }
                if let lastTs = timestamps.last, lastTs != tb {
                    duration = Double(lastTs - tb) * timePrecision
                }
                current.append(segment(start: timeOffset, end: timeOffset + duration, tokens))
                seek += segmentSize
            }
            for i in current.indices where current[i].start == current[i].end
                || Py.strip(current[i].text).isEmpty
            {
                current[i].text = ""
                current[i].tokens = []
            }
            segments += current
            found += result.alternatives
            allTokens += current.flatMap { $0.tokens }
            promptResetSince = allTokens.count  // condition_on_previous_text = False
        }
        return Transcript(segments: segments, language: lang ?? language ?? "en", alternatives: found)
    }
}
