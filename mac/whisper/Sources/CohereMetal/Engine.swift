import Foundation
import Metal
import QuartzCore

/// Cohere Transcribe 2.0 Full on hand-written Metal kernels, loaded from the cached MLX safetensors.
/// Not thread-safe: one transcription at a time.
///
/// Kernels and encoder structure come from cohere-metal (MIT, see LICENSE-cohere-metal).
public final class Engine {
    public struct Options {
        /// Verify a previous pass's tokens in one batch before decoding one token at a time.
        public var verify = true
        /// A verified row whose top two logits are closer than this is decided by a serial step.
        public var margin: Float = 0.5
        /// The precompiled kernels (see `GPU`).
        public var metallib: URL?
        public init() {}
    }

    public struct Timing {
        public var wall = 0.0
        /// GPU time of every command buffer.
        public var gpu = 0.0
        /// From the first commit to the GPU starting, and the driver's share of it: wiring memory shows here.
        public var wait = 0.0, kernel = 0.0
        /// Serial decoder steps encoded.
        public var steps = 0
    }

    public struct Result {
        public var tokenIDs: [[Int]] = []
        public var text = ""
        public var timing = Timing()
        /// Draft tokens offered, accepted, and decided by a serial step.
        public var verified = 0, accepted = 0, guarded = 0
        /// Diagnostics: the batched top-two margin at the first draft token the engine did not accept.
        public var rejectMargin: Float?
        /// The samples of each chunk (`tokenIDs` has one list per chunk).
        public var ranges: [Range<Int>] = []
    }

    /// A row's result from the decoder batch (`VerifyOut` in Kernels.metal).
    typealias Verdict = (token: Int32, margin: Float, score: Float)

    let gpu: GPU
    public let model: Model
    let options: Options
    public var device: MTLDevice { gpu.device }
    public private(set) var loadSeconds = 0.0

    /// Rows per verification batch.
    static let verifyRows = 256
    /// The largest 8-bit matrix as fp16: the output head.
    static let unpackBytes = Size.vocab * Size.DD * 2

    let kernels: Kernels
    let encoder: [EncoderLayer]
    let decoder: [DecoderLayer]
    let multiplies: Multiplies
    let products: Products

    // Activations. The subsampler alternates between `big` and `small`. Later `big` holds unpacked weights
    // (`unpacked`), and behind them the cross-attention multiply's raw output or the verification logits (`tail`).
    let audio, mel, melStats, big, small, x, xn, h, qkv, attn, g, g2, encoded, crossKV: Ref
    let unpacked, tail: Ref
    // Decoder rows: one for a serial step, up to `verifyRows` for verification.
    let dx, dxn, dqkv, dattn, dq, dh, pairs, cache: Ref
    let tokens, state, stops, rowStates, verdicts, sizes: Ref
    private var buffers: [MTLBuffer] = []
    private var residency: MTLResidencySet?
    private var refresh: DispatchSourceTimer?

    public init(folder: URL, options: Options = Options()) throws {
        let started = CACurrentMediaTime()
        self.options = options
        gpu = try GPU(metallib: options.metallib)
        let model = try Model(gpu: gpu, folder: folder)
        self.model = model
        kernels = try Kernels(gpu)
        multiplies = try Multiplies(gpu)
        products = try Products(gpu)
        encoder = (0..<Size.encLayers).map { i in EncoderLayer { model.ref("enc.\(i)." + $0) } }
        decoder = (0..<Size.decLayers).map { i in DecoderLayer { model.ref("dec.\(i)." + $0) } }

        let device = gpu.device
        var made = [model.weights]
        func make(_ bytes: Int, shared: Bool = false) throws -> Ref {
            guard let buffer = device.makeBuffer(length: bytes, options: shared ? .storageModeShared : .storageModePrivate) else {
                throw EngineError.gpu("could not allocate \(bytes) bytes")
            }
            made.append(buffer)
            return Ref(buffer: buffer, offset: 0)
        }
        let T = Size.maxT, D = Size.D, DD = Size.DD, V = Engine.verifyRows
        let crossBytes = Size.decLayers * T * 2 * DD * 2
        func aligned(_ n: Int) -> Int { (n + 255) & ~255 }
        audio = try make(Size.maxSamples * 4, shared: true)
        melStats = try make(Size.bins * 8)
        let decScratchBytes = aligned(V * DD * 4) + aligned(V * DD * 2) + aligned(V * Size.qkv * 2)
            + aligned(V * DD * 2) + aligned(V * DD * 2) + aligned(V * Size.decF * 2)
        let bigHead = Engine.unpackBytes + max(crossBytes, V * Size.vocab * 4)
        big = try make(max(Size.maxT1 * 64 * 256 * 2, aligned(bigHead) + decScratchBytes))
        small = try make(max(Size.maxT2 * 32 * 256 * 2, crossBytes))
        unpacked = big
        tail = big + Engine.unpackBytes
        // Full scratch aliasing (non-overlapping lifetimes across subsampler, encoder, and decoder):
        // - `mel`, encoder scratch (`x`..`g2`), and `crossKV` share `small` (13.69 MiB).
        // - Decoder scratch (`dx`..`dh`, 5.00 MiB) lives in the unused 6.72 MiB tail of `big`.
        mel = small
        let xOff = 0
        let xnOff = aligned(xOff + T * D * 4)
        let workOff = aligned(xnOff + T * D * 2)
        let work2Off = aligned(workOff + (T + 32) * 3 * D * 2)
        x = small + xOff
        xn = small + xnOff
        h = small + workOff
        qkv = small + workOff
        attn = small + work2Off
        g = small + workOff
        g2 = small + work2Off
        crossKV = small  // written after `x` and `xn` are dead
        encoded = try make(T * D * 2, shared: true)  // `encodeFrames` reads it
        var dOff = aligned(bigHead)
        dx = big + dOff; dOff += aligned(V * DD * 4)
        dxn = big + dOff; dOff += aligned(V * DD * 2)
        dqkv = big + dOff; dOff += aligned(V * Size.qkv * 2)
        dattn = big + dOff; dOff += aligned(V * DD * 2)
        dq = big + dOff; dOff += aligned(V * DD * 2)
        dh = big + dOff
        pairs = try make(Size.vocab / 4)
        cache = try make(Size.decLayers * Size.kvHeads * Size.maxLength * 2 * Size.headDim * 2)
        tokens = try make(Size.maxLength * 4 * 16, shared: true)  // up to 16 candidates in one command buffer
        state = try make(16, shared: true)
        rowStates = try make(64 * 16, shared: true)
        verdicts = try make(Size.maxLength * MemoryLayout<Verdict>.stride, shared: true)
        sizes = try make(Products.Slot.allCases.count * 12, shared: true)
        stops = try make((Size.maxLength / 8 + 1) * 4, shared: true)  // a slot per batch of eight serial steps
        buffers = made

        try startResidency()
        // One pass, so the first real one finds every kernel and buffer used before.
        _ = try transcribe((0..<16000).map { Float(sin(Double($0) * 0.05)) * 0.1 }, language: "en")
        loadSeconds = CACurrentMediaTime() - started
    }

    deinit {
        refresh?.cancel()
        residency?.endResidency()
    }

    /// Bytes in every GPU buffer the engine holds.
    public var allocatedBytes: Int { buffers.reduce(0) { $0 + $1.allocatedSize } }

    /// Keeps every buffer wired through an `MTLResidencySet` on the command queue. The driver drops a standing
    /// request after about 3 s of idle and then wires the weights again before the next pass
    /// (whisper/patches/RESIDENCY.md), so a timer renews the request every second.
    private func startResidency() throws {
        let descriptor = MTLResidencySetDescriptor()
        descriptor.label = "cohere-metal"
        descriptor.initialCapacity = buffers.count
        let set = try gpu.device.makeResidencySet(descriptor: descriptor)
        for buffer in buffers { set.addAllocation(buffer) }
        set.commit()
        set.requestResidency()
        gpu.queue.addResidencySet(set)
        residency = set
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "cohere-metal.residency", qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: 1.0)
        timer.setEventHandler { [weak set] in set?.requestResidency() }
        timer.resume()
        refresh = timer
    }

    // MARK: transcription

    /// Transcribes 16 kHz mono samples. `draft`: a previous pass's token ids per chunk.
    /// `interrupted` is asked before every chunk, after the encoder and between batches of serial steps. Once it
    /// answers true the pass stops, waits for the GPU and returns nil. The next pass starts clean.
    public func transcribe(_ audio: [Float], language: String, draft: [[Int]] = [], interrupted: () -> Bool = { false }) throws -> Result? {
        let started = CACurrentMediaTime()
        var result = Result()
        var texts: [String] = []
        result.ranges = Engine.chunks(audio)
        for (index, range) in result.ranges.enumerated() {
            guard !interrupted(), let ids = try transcribe(audio[range], language: language, draft: index < draft.count ? draft[index] : [],
                                                          interrupted: interrupted, into: &result) else { return nil }
            result.tokenIDs.append(ids)
            let text = model.tokenizer.decode(ids).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
        }
        result.text = texts.joined(separator: " ")
        result.timing.wall = CACurrentMediaTime() - started
        return result
    }

    /// The encoder's 80 ms frames for the first 35 s of the samples: `count` rows of 1280 values.
    public func encodeFrames(_ audio: [Float]) throws -> (count: Int, values: [Float]) {
        let samples = audio.prefix(Size.maxSamples)
        guard samples.count >= 2 * Size.hop else { return (0, []) }
        samples.withUnsafeBytes { self.audio.pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let pass = Pass(gpu.queue)
        let count = encodeEncoder(pass, samples: samples.count)
        pass.commit()
        try pass.wait()
        let frames = UnsafeBufferPointer(start: encoded.pointer.assumingMemoryBound(to: Float16.self), count: count * Size.D)
        return (count, frames.map(Float.init))
    }

    static func inVocabulary(_ ids: [Int]) -> Bool { ids.allSatisfy { (0..<Size.vocab).contains($0) } }

    /// Each candidate's summed log-probability as the continuation of `prefix` (the prompt and the tokens before
    /// it) for the first 35 s of the samples, by teacher forcing: the Dictionary's acoustic check.
    /// A candidate the decoder cannot take scores -infinity: an empty one, one with a token outside the
    /// vocabulary, and one that ends past the decoder's 1,024 positions. So does every candidate when the audio is
    /// too short or the prefix is empty or has such a token.
    public func scoreCandidates(_ audio: [Float], prefix: [Int], candidates: [[Int]]) throws -> [Float] {
        let samples = audio.prefix(Size.maxSamples)
        let usable = candidates.map { !$0.isEmpty && Engine.inVocabulary($0) && prefix.count + $0.count <= Size.maxLength }
        guard samples.count >= 2 * Size.hop, !prefix.isEmpty, Engine.inVocabulary(prefix), usable.contains(true) else {
            return candidates.map { _ in -.infinity }
        }
        samples.withUnsafeBytes { self.audio.pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        let pass = Pass(gpu.queue)
        let keys = encodeEncoder(pass, samples: samples.count)
        let token = tokens.pointer.assumingMemoryBound(to: Int32.self)
        let verdict = verdicts.pointer.assumingMemoryBound(to: Verdict.self)
        var scores: [Float] = []
        let prefixSlots = prefix.count > 1 ? (prefix.count - 2) / Engine.verifyRows + 1 : 0
        let candSlots = zip(candidates, usable).reduce(0) { $0 + ($1.1 ? ($1.0.count - 1) / Engine.verifyRows + 1 : 0) }
        let totalVerdicts = zip(candidates, usable).reduce(0) { $0 + ($1.1 ? $1.0.count : 0) }
        if candidates.count <= 16 && prefixSlots + candSlots <= 64 && totalVerdicts <= Size.maxLength {
            // Compute the shared prefix KV cache once (without the LM head) and score all candidates in one CB.
            var slot = 0, vBase = 0
            for (i, id) in prefix.enumerated() { token[i] = Int32(id) }
            if prefix.count > 1 {
                encodeRows(pass, from: 0, count: prefix.count - 1, keys: keys, headFrom: prefix.count, needScore: false,
                           tokBuf: tokens, stateSlot: slot)
                slot += prefixSlots
            }
            var ranges: [Range<Int>?] = []
            for (cIdx, (candidate, ok)) in zip(candidates, usable).enumerated() {
                guard ok else { ranges.append(nil); continue }
                let tokOff = cIdx * Size.maxLength
                let tBuf = tokens + tokOff * 4
                let known = prefix + candidate
                for (i, id) in known.enumerated() { token[tokOff + i] = Int32(id) }
                encodeRows(pass, from: prefix.count - 1, count: candidate.count, keys: keys, headFrom: prefix.count - 1,
                           needScore: true, tokBuf: tBuf, stateSlot: slot, verdictBase: vBase)
                slot += (candidate.count - 1) / Engine.verifyRows + 1
                ranges.append(vBase..<(vBase + candidate.count))
                vBase += candidate.count
            }
            pass.commit()
            try pass.wait()
            for r in ranges {
                scores.append(r.map { $0.reduce(0) { $0 + verdict[$1].score } } ?? -.infinity)
            }
        } else {
            for (candidate, usable) in zip(candidates, usable) {
                if usable {
                    let known = prefix + candidate
                    for (i, id) in known.enumerated() { token[i] = Int32(id) }
                    encodeRows(pass, from: 0, count: known.count - 1, keys: keys, headFrom: 0, needScore: true)
                }
                pass.commit()
                try pass.wait()
                scores.append(usable ? (prefix.count - 1..<prefix.count + candidate.count - 1).reduce(0) { $0 + verdict[$1].score } : -.infinity)
            }
        }
        return scores
    }

    /// transformers' _split_audio_chunks_energy, as `CohereTranscriber.chunks`.
    static func chunks(_ audio: [Float]) -> [Range<Int>] {
        let rate = 16000, size = 35 * rate, context = 5 * rate, window = 1600, count = audio.count
        guard count > 30 * rate else { return [0..<count] }
        var result: [Range<Int>] = []
        var start = 0
        while start < count {
            if start + size >= count { result.append(start..<count); break }
            let from = start + size - context, to = start + size
            var split = (from + to) / 2
            var lowest = Float.infinity
            var i = 0
            while i < to - from - window {
                var sum: Float = 0
                for j in (from + i)..<(from + i + window) { sum += audio[j] * audio[j] }
                let e = (sum / Float(window)).squareRoot()
                if e < lowest { lowest = e; split = from + i }
                i += window
            }
            split = max(start + 1, min(split, count))
            result.append(start..<split)
            start = split
        }
        return result
    }

    /// One chunk: the encoder, then the decoder over the prompt and the draft in one batch, then serial steps from
    /// the first token the batch does not settle. A draft only saves steps: the tokens are the same without one.
    private func transcribe(_ samples: ArraySlice<Float>, language: String, draft: [Int], interrupted: () -> Bool,
                            into result: inout Result) throws -> [Int]? {
        guard samples.count >= 2 * Size.hop else { return [] }
        let prompt = try model.tokenizer.prompt(language: language), P = prompt.count
        // As the MLX engine: at most 12 tokens per second of audio plus room for short clips.
        let limit = min(Size.maxLength - P - 2, 24 + samples.count * 12 / 16000)
        let candidate = options.verify && draft.count >= 4 && Engine.inVocabulary(draft) ? Array(draft.prefix(limit)) : []
        let token = tokens.pointer.assumingMemoryBound(to: Int32.self)
        for (i, id) in (prompt + candidate).enumerated() { token[i] = Int32(id) }
        samples.withUnsafeBytes { audio.pointer.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }

        let pass = Pass(gpu.queue)
        let keys = encodeEncoder(pass, samples: samples.count)
        encodeRows(pass, from: 0, count: P + candidate.count, keys: keys, headFrom: P - 1, needScore: false)
        pass.commit()
        try pass.wait()
        guard !interrupted() else { return nil }
        let verdict = verdicts.pointer.assumingMemoryBound(to: Verdict.self)
        result.verified += candidate.count
        var last = P - 1  // the last position with a token
        while true {
            // The batch settles a row with a clear margin. A serial step decides a close call.
            var next = verdict[last].token
            if verdict[last].margin < options.margin {
                result.guarded += 1
                guard try decode(pass, from: last, steps: 1, keys: keys, interrupted: interrupted, timing: &result.timing) != nil else { return nil }
                next = token[last + 1]
            }
            let offered = last + 1 - P < candidate.count ? Int32(candidate[last + 1 - P]) : -1
            token[last + 1] = next
            last += 1
            if next == offered, Int(next) != model.eos {
                result.accepted += 1
                continue
            }
            if offered >= 0, result.rejectMargin == nil { result.rejectMargin = verdict[last - 1].margin }
            if Int(next) != model.eos, last - P + 1 < limit {
                guard let end = try decode(pass, from: last, steps: limit - (last - P + 1), keys: keys, interrupted: interrupted,
                                           timing: &result.timing) else { return nil }
                last = end
            }
            break
        }
        let first = pass.committed[0]
        result.timing.gpu += pass.committed.reduce(0) { $0 + $1.gpuEndTime - $1.gpuStartTime }
        if result.tokenIDs.isEmpty {
            result.timing.wait = first.gpuStartTime - pass.firstCommit
            result.timing.kernel = first.kernelEndTime - first.kernelStartTime
        }
        let ids = last >= P ? (P...last).map { Int(token[$0]) } : []
        return Array(ids.prefix { $0 != model.eos }.prefix(limit))
    }

    /// Serial greedy steps from the token at `position`, at most `steps`. Returns the last position with a token,
    /// or nil when interrupted. The GPU keeps the position and stops at the end of the text, so the steps are
    /// queued ahead of it, in batches of eight with at most two in flight.
    ///
    /// The CPU never reads memory a running command buffer can write. Each batch ends by copying the stop flag
    /// to its own slot of `stops`; the CPU reads a slot after that batch has completed, and the GPU's state only
    /// after every batch has. An interruption submits no more and waits for what is queued.
    private func decode(_ pass: Pass, from position: Int, steps: Int, keys: Int, interrupted: () -> Bool, timing: inout Timing) throws -> Int? {
        let st = state.pointer.assumingMemoryBound(to: Int32.self), stopped = stops.pointer.assumingMemoryBound(to: Int32.self)
        (st[0], st[1], st[2], st[3]) = (Int32(position), 0, Int32(Size.maxLength), Int32(model.eos))
        products.arm(sizes)
        pass.run(kernels.embed, [model.ref("dec.embed.q"), model.ref("dec.embed.sb"), tokens, dx, state], Int32(1), groups: (1, 1, 1), threads: 256)
        // The first batch shares its command buffer with what is already encoded.
        let first = pass.commits
        var encoded = 0, batch = 0
        while encoded < steps {
            if interrupted() {
                pass.commit()
                try pass.wait()
                return nil
            }
            for _ in 0..<min(8, steps - encoded) { encodeStep(pass, keys: keys) }
            encoded += min(8, steps - encoded)
            pass.run(kernels.snapshot, [state, stops], Int32(batch), groups: (1, 1, 1), threads: 1)
            pass.commit()
            // Metal gave no command buffer: nothing was committed. The wait below throws.
            if pass.failed { break }
            // Two batches stay in flight. The one before them has completed: did it reach the end of the text?
            if batch >= 2 {
                pass.wait(forCommit: first + batch - 2)
                if stopped[batch - 2] != 0 { break }
            }
            batch += 1
        }
        try pass.wait()
        timing.steps += encoded
        return Int(st[0]) + (st[1] != 0 ? 1 : 0)
    }
}
