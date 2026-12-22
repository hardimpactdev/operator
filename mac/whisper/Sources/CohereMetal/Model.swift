import Foundation
import Metal

/// Cohere Transcribe 2.0 Full's sizes. The kernels are built for exactly these (`Model.check`).
enum Size {
    static let hop = 160, bins = 128
    /// The longest clip one pass takes, and its frames after the feature extractor and each stride-2 convolution.
    static let maxSamples = 35 * 16000
    static let maxFrames = maxSamples / hop + 1, maxT1 = (maxFrames - 1) / 2 + 1, maxT2 = (maxT1 - 1) / 2 + 1
    static let maxT = (maxT2 - 1) / 2 + 1

    static let encLayers = 48, D = 1280, F = 3840, encHeads = 8, kernel = 9
    static let decLayers = 8, DD = 1024, decF = 3072, heads = 8, kvHeads = 4, headDim = 128, vocab = 16384
    static let qkv = (heads + 2 * kvHeads) * headDim
    static let maxLength = 1024
    static let eps: Float = 2.44140625e-10
}

/// The weights and tables, read from the cached MLX `model.safetensors`
/// (mlx-community/cohere-transcribe-2.0-8bit) into one private GPU buffer. No export step, no second copy on disk.
///
/// MLX's 8-bit matrices are copied as stored, a layer's matrices one after another: `<group>.q` (uint8) and
/// `<group>.sb` (fp16 scale and bias per 64 weights). The pointwise convolutions are quantized here, as MLX does
/// when it loads them. The subsampler's matrices are fp16, vectors fp32. BatchNorm folds into the depthwise
/// convolution.
public final class Model {
    let weights: MTLBuffer
    private let offsets: [String: Int]
    public let tokenizer: Tokenizer
    let eos: Int

    func ref(_ name: String) -> Ref {
        guard let offset = offsets[name] else { fatalError("missing tensor \(name)") }
        return Ref(buffer: weights, offset: offset)
    }

    init(gpu: GPU, folder: URL) throws {
        tokenizer = try Tokenizer(url: folder.appendingPathComponent("tokenizer.json"))
        eos = try tokenizer.id("<|endoftext|>")
        try Model.check(folder.appendingPathComponent("config.json"))
        let file = try SafeTensors(folder.appendingPathComponent("model.safetensors"))
        var upload = Upload()
        let D = Size.D, F = Size.F, DD = Size.DD

        // Tables. The mel ones are as transformers' feature extractor makes them.
        let filters = Model.melFilters()
        upload.values("mel.filters", filters)
        upload.values("mel.ranges", (0..<Size.bins).map { bin -> SIMD2<Int32> in
            let used = (0..<257).filter { filters[bin * 257 + $0] != 0 }
            return SIMD2(Int32(used.first ?? 0), Int32((used.last ?? -1) + 1))
        })
        upload.values("mel.window", (0..<400).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / 399)) })
        upload.values("mel.twiddles", (0..<256).map { k -> SIMD2<Float> in
            let angle = -2 * Double.pi * Double(k) / 512
            return SIMD2(Float(cos(angle)), Float(sin(angle)))
        })
        upload.values("enc.rope", Model.rope(positions: Size.maxT, headDim: D / Size.encHeads))
        upload.values("dec.rope", Model.rope(positions: Size.maxLength, headDim: Size.headDim))

        // Subsampler. MLX convolution weights are [out, kH, kW, in]; the kernels read [9][channels].
        let sub = "model.encoder.subsampler."
        for (name, layer) in [("conv0", 0), ("dw1", 2), ("dw2", 5)] {
            upload.values("sub.\(name).w", Model.tapsFirst(try file.floats(sub + "layers.\(layer).weight", 256 * 9), channels: 256))
            upload.values("sub.\(name).b", try file.floats(sub + "layers.\(layer).bias", 256))
        }
        for (name, layer) in [("pw1", 3), ("pw2", 6)] {
            try upload.halves("sub.\(name).w", from: sub + "layers.\(layer).weight", count: 256 * 256, in: file)
            upload.values("sub.\(name).b", try file.floats(sub + "layers.\(layer).bias", 256))
        }
        // The kernels keep [time][frequency][channel]; MLX flattens [channel][frequency]. So this 8-bit matrix is
        // unpacked here, with its columns in the kernels' order (and rounded to bf16, as MLX unpacks it).
        let linear = try file.quantized(sub + "linear", rows: D, cols: 4096)
        upload.add("sub.out.w", bytes: D * 4096 * 2) { target in
            let out = target.assumingMemoryBound(to: Float16.self)
            DispatchQueue.concurrentPerform(iterations: D) { d in
                for c in 0..<256 { for f in 0..<16 { out[d * 4096 + f * 256 + c] = Float16(Model.bf16(file.value(linear, d * 4096 + c * 16 + f))) } }
            }
        }
        upload.values("sub.out.b", try file.floats(sub + "linear.bias", D))

        for i in 0..<Size.encLayers {
            let p = "model.encoder.layers.\(i).", o = "enc.\(i).", a = p + "self_attn.", c = p + "conv."
            let ff1 = p + "feed_forward1.", ff2 = p + "feed_forward2."
            // The 8-bit matrices, in the order of `EncoderLayer`.
            try upload.quantized(o + "a", [(ff1 + "gate_proj", F, D), (ff1 + "up_proj", F, D), (ff1 + "down_proj", D, F),
                                           (a + "q_proj", D, D), (a + "k_proj", D, D), (a + "v_proj", D, D), (a + "o_proj", D, D)], in: file)
            try upload.quantized(o + "b", [(ff2 + "gate_proj", F, D), (ff2 + "up_proj", F, D), (ff2 + "down_proj", D, F)], in: file)
            for (short, ff) in [("ff1", ff1), ("ff2", ff2)] {
                upload.values(o + short + ".gu.b", try file.floats(ff + "gate_proj.bias", F) + file.floats(ff + "up_proj.bias", F))
                upload.values(o + short + ".down.b", try file.floats(ff + "down_proj.bias", D))
            }
            upload.values(o + "attn.o.b", try file.floats(a + "o_proj.bias", D))
            upload.values(o + "attn.qn", try file.floats(a + "q_norm.weight", D / Size.encHeads))
            upload.values(o + "attn.kn", try file.floats(a + "k_norm.weight", D / Size.encHeads))
            // MLX stores the pointwise convolutions unquantized and quantizes them when it loads them.
            try upload.quantizing(o + "conv.pw1", from: c + "pointwise_conv1.weight", count: 2 * D * D, in: file)
            try upload.quantizing(o + "conv.pw2", from: c + "pointwise_conv2.weight", count: D * D, in: file)
            upload.values(o + "conv.pw1.b", try file.floats(c + "pointwise_conv1.bias", 2 * D))
            // BatchNorm folded into the depthwise convolution, kept as bf16 like MLX's folded weights.
            let weight = try file.floats(c + "norm.weight", D), variance = try file.floats(c + "norm.running_var", D)
            let mean = try file.floats(c + "norm.running_mean", D), shift = try file.floats(c + "norm.bias", D)
            var dw = try file.floats(c + "depthwise_conv.weight", D * Size.kernel), dwBias = try file.floats(c + "depthwise_conv.bias", D)
            for ch in 0..<D {
                let scale = weight[ch] / (variance[ch] + 1e-5).squareRoot()
                for k in 0..<Size.kernel { dw[ch * Size.kernel + k] = Model.bf16(dw[ch * Size.kernel + k] * scale) }
                dwBias[ch] = Model.bf16((dwBias[ch] - mean[ch]) * scale + shift[ch])
            }
            upload.values(o + "conv.dw.w", Model.tapsFirst(dw, channels: D))
            upload.values(o + "conv.dw.b", dwBias)
            upload.values(o + "conv.pw2.b", try file.floats(c + "pointwise_conv2.bias", D))
            for name in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] {
                upload.values(o + name, try file.floats(p + name + ".weight", D))
            }
        }
        upload.values("enc.out_norm", try file.floats("model.encoder.out_norm.weight", D))

        // Decoder. The token embedding is also the output head.
        let dec = "model.decoder."
        try upload.quantized("dec.embed", [(dec + "embed_tokens", Size.vocab, DD)], in: file)
        for i in 0..<Size.decLayers {
            let p = dec + "layers.\(i).", o = "dec.\(i).", a = p + "self_attn.", x = p + "encoder_attn."
            try upload.quantized(o + "w", [(a + "q_proj", DD, DD), (a + "k_proj", DD / 2, DD), (a + "v_proj", DD / 2, DD), (a + "o_proj", DD, DD),
                                           (x + "q_proj", DD, DD), (x + "o_proj", DD, DD),
                                           (p + "mlp.gate_proj", Size.decF, DD), (p + "mlp.up_proj", Size.decF, DD), (p + "mlp.down_proj", DD, Size.decF)], in: file)
            for (name, source) in [("self.qn", a + "q_norm"), ("self.kn", a + "k_norm"), ("cross.qn", x + "q_norm")] {
                upload.values(o + name, try file.floats(source + ".weight", Size.headDim))
            }
            for name in ["input_layernorm", "post_attention_layernorm", "final_layernorm"] {
                upload.values(o + name, try file.floats(p + name + ".weight", DD))
            }
        }
        upload.values("dec.norm", try file.floats(dec + "norm.weight", DD))
        upload.values("dec.cross.kn", try (0..<Size.decLayers).flatMap { try file.floats(dec + "layers.\($0).encoder_attn.k_norm.weight", Size.headDim) })

        // The bridge from the encoder's width, and every layer's cross-attention key and value projections as one
        // matrix: [layers][key rows | value rows][DD].
        try upload.quantized("dec.bridge", [(dec + "proj", DD, D)], in: file)
        try upload.quantized("dec.cross", (0..<Size.decLayers).flatMap { layer in
            ["k_proj", "v_proj"].map { (dec + "layers.\(layer).encoder_attn.\($0)", DD, DD) }
        }, in: file)

        weights = try upload.run(gpu)
        offsets = upload.offsets
    }

    // MARK: upload

    /// Lays the tensors out in one buffer, then fills it through a small shared staging buffer, so loading needs
    /// little more memory than the weights themselves.
    private struct Upload {
        private(set) var offsets: [String: Int] = [:]
        private var jobs: [(offset: Int, fill: (UnsafeMutableRawPointer) -> Void)] = []
        private var size = 0
        private var largest = 0

        mutating func add(_ name: String, bytes: Int, fill: @escaping (UnsafeMutableRawPointer) -> Void) {
            offsets[name] = size
            jobs.append((size, fill))
            size += (bytes + 63) / 64 * 64
            largest = max(largest, size - jobs.last!.offset)
        }

        /// Values copied as they are: fp32 vectors and tables.
        mutating func values<T>(_ name: String, _ values: [T]) {
            add(name, bytes: values.count * MemoryLayout<T>.stride) { target in
                values.withUnsafeBytes { target.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
            }
        }

        /// A BF16 tensor as fp16 (exact inside fp16's range).
        mutating func halves(_ name: String, from source: String, count: Int, in file: SafeTensors) throws {
            let tensor = try file.tensor(source, "BF16", bytes: count * 2)
            add(name, bytes: count * 2) { target in
                let out = target.assumingMemoryBound(to: Float16.self)
                DispatchQueue.concurrentPerform(iterations: 16) { part in
                    for i in (count * part / 16)..<(count * (part + 1) / 16) { out[i] = Float16(file.bf16(tensor, i)) }
                }
            }
        }

        /// MLX 8-bit matrices one after another: the bytes as stored in `<name>.q`, their scale and bias pairs in `<name>.sb`.
        mutating func quantized(_ name: String, _ sources: [(prefix: String, rows: Int, cols: Int)], in file: SafeTensors) throws {
            let parts = try sources.map { try file.quantized($0.prefix, rows: $0.rows, cols: $0.cols) }
            add(name + ".q", bytes: parts.reduce(0) { $0 + $1.weights.count }) { target in
                var at = 0
                for part in parts {
                    (target + at).copyMemory(from: file.base + part.weights.start, byteCount: part.weights.count)
                    at += part.weights.count
                }
            }
            add(name + ".sb", bytes: parts.reduce(0) { $0 + $1.scales.count * 2 }) { target in
                var out = target.assumingMemoryBound(to: Float16.self)
                for part in parts {
                    for i in 0..<(part.scales.count / 2) {
                        out[2 * i] = Float16(file.bf16(part.scales, i))
                        out[2 * i + 1] = Float16(file.bf16(part.biases, i))
                    }
                    out += part.scales.count
                }
            }
        }

        /// A BF16 matrix quantized to 8 bits as MLX quantizes one (`affine`): `<name>.q`, and `<name>.sb` after it.
        mutating func quantizing(_ name: String, from source: String, count: Int, in file: SafeTensors) throws {
            let tensor = try file.tensor(source, "BF16", bytes: count * 2)
            add(name + ".q", bytes: count + count / 16) { target in
                let q = target.assumingMemoryBound(to: UInt8.self), sb = (target + count).assumingMemoryBound(to: Float16.self)
                DispatchQueue.concurrentPerform(iterations: 64) { stripe in
                    withUnsafeTemporaryAllocation(of: Float.self, capacity: 64) { values in
                        for group in (count / 64 * stripe / 64)..<(count / 64 * (stripe + 1) / 64) {
                            for i in 0..<64 { values[i] = file.bf16(tensor, group * 64 + i) }
                            let m = Model.affine(values.baseAddress!)
                            for i in 0..<64 { q[group * 64 + i] = UInt8(max(0, min(((values[i] - m.bias) / m.scale).rounded(), 255))) }
                            (sb[2 * group], sb[2 * group + 1]) = (Float16(Model.bf16(m.scale)), Float16(m.bias))
                        }
                    }
                }
            }
            offsets[name + ".sb"] = offsets[name + ".q"]! + count
        }

        func run(_ gpu: GPU) throws -> MTLBuffer {
            let chunk = max(64 << 20, largest)
            guard let target = gpu.device.makeBuffer(length: size, options: .storageModePrivate),
                  let staging = gpu.device.makeBuffer(length: chunk, options: .storageModeShared) else {
                throw EngineError.badModel("could not allocate \(size) bytes for the weights")
            }
            var first = 0
            while first < jobs.count {
                let start = jobs[first].offset
                var next = first + 1
                while next < jobs.count, (next + 1 < jobs.count ? jobs[next + 1].offset : size) - start <= chunk { next += 1 }
                let end = next < jobs.count ? jobs[next].offset : size
                let part = jobs[first..<next]
                DispatchQueue.concurrentPerform(iterations: part.count) { i in
                    part[first + i].fill(staging.contents() + part[first + i].offset - start)
                }
                // The pool lets go of each command buffer at once.
                let error: Error? = autoreleasepool {
                    guard let commands = gpu.queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else {
                        return EngineError.gpu("no command buffer for the weights")
                    }
                    blit.copy(from: staging, sourceOffset: 0, to: target, destinationOffset: start, size: end - start)
                    blit.endEncoding()
                    commands.commit()
                    commands.waitUntilCompleted()
                    return commands.error
                }
                if let error { throw error }
                first = next
            }
            // Metal can keep the staging buffer alive for a while. Drop its pages now.
            _ = staging.setPurgeableState(.empty)
            return target
        }
    }

    private static func check(_ url: URL) throws {
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              root["model_type"] as? String == "cohere_asr_v2" else {
            throw EngineError.badModel("no cohere_asr_v2 config.json")
        }
        let encoder = root["encoder_config"] as? [String: Any], decoder = root["decoder_config"] as? [String: Any]
        let quantization = (root["quantization"] as? [String: Any]) ?? (root["quantization_config"] as? [String: Any])
        func values(_ source: [String: Any]?, _ keys: [String]) -> [Int] { keys.map { (source?[$0] as? NSNumber)?.intValue ?? -1 } }
        guard values(encoder, ["num_hidden_layers", "hidden_size", "num_attention_heads", "intermediate_size", "conv_kernel_size"])
                == [Size.encLayers, Size.D, Size.encHeads, Size.F, Size.kernel],
              values(decoder, ["num_hidden_layers", "hidden_size", "num_attention_heads", "num_key_value_heads", "intermediate_size"])
                == [Size.decLayers, Size.DD, Size.heads, Size.kvHeads, Size.decF],
              values(quantization, ["bits", "group_size"]) == [8, 64] else {
            throw EngineError.badModel("the kernels are built for Cohere Transcribe 2.0 Full with 8-bit, group 64 weights only")
        }
    }

    // MARK: MLX's arithmetic

    /// A value rounded to bf16 (nearest, ties to even).
    private static func bf16(_ value: Float) -> Float {
        let bits = value.bitPattern
        return Float(bitPattern: (bits &+ 0x7FFF &+ (bits >> 16 & 1)) & 0xFFFF_0000)
    }

    /// The scale and bias of MLX's 8-bit affine quantization for the 64 weights at `values`, exactly as its
    /// `affine_quantize` kernel computes them: w = q * scale + bias, with the weight of larger magnitude at q = 0.
    private static func affine(_ values: UnsafePointer<Float>) -> (scale: Float, bias: Float) {
        var low = Float.infinity, high: Float = 0  // MLX starts the maximum at zero
        for i in 0..<64 { (low, high) = (min(low, values[i]), max(high, values[i])) }
        let towardLow = abs(low) > abs(high), edge = towardLow ? low : high
        let step = max((high - low) / 255, 1e-7) * (towardLow ? 1 : -1)
        let q0 = (edge / step).rounded()
        return q0 == 0 ? (step, 0) : (edge / q0, edge)
    }

    // MARK: tables

    /// Convolution weights from [channels][taps] to [taps][channels], for coalesced loads.
    private static func tapsFirst(_ weights: [Float], channels: Int) -> [Float] {
        let taps = weights.count / channels
        return (0..<weights.count).map { weights[($0 % channels) * taps + $0 / channels] }
    }

    /// (cos, sin) per position and rotary frequency: [positions][headDim / 2].
    private static func rope(positions: Int, headDim: Int) -> [SIMD2<Float>] {
        let half = headDim / 2
        let frequencies = (0..<half).map { Float(1 / pow(10000, Double(2 * $0) / Double(headDim))) }
        return (0..<positions * half).map {
            let angle = Double(Float(Double($0 / half) * Double(frequencies[$0 % half])))
            return SIMD2(Float(cos(angle)), Float(sin(angle)))
        }
    }

    /// librosa.filters.mel(sr=16000, n_fft=512, n_mels=128, norm="slaney") as [bins][257 frequencies].
    private static func melFilters() -> [Float] {
        let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = 15.0, logstep = log(6.4) / 27
        func hzToMel(_ f: Double) -> Double { f >= minLogHz ? minLogMel + log(f / minLogHz) / logstep : f / fSp }
        func melToHz(_ m: Double) -> Double { m >= minLogMel ? minLogHz * exp(logstep * (m - minLogMel)) : m * fSp }
        let bins = 257, mels = Size.bins
        let fft = (0..<bins).map { 8000.0 * Double($0) / Double(bins - 1) }
        let top = hzToMel(8000)
        let mel = (0..<(mels + 2)).map { melToHz(top * Double($0) / Double(mels + 1)) }
        var weights = [Float](repeating: 0, count: mels * bins)
        for i in 0..<mels {
            let enorm = 2 / (mel[i + 2] - mel[i])
            for j in 0..<bins {
                let lower = -(mel[i] - fft[j]) / (mel[i + 1] - mel[i])
                let upper = (mel[i + 2] - fft[j]) / (mel[i + 2] - mel[i + 1])
                weights[i * bins + j] = Float(max(0, min(lower, upper)) * enorm)
            }
        }
        return weights
    }
}

/// Hugging Face `tokenizer.json`: the decoder prompt and token ids to text.
public struct Tokenizer {
    let pieces: [String]
    let special: Set<Int>
    let ids: [String: Int]
    public static let languages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]

    init(url: URL) throws {
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              let model = root["model"] as? [String: Any], let vocab = model["vocab"] as? [String: Int], !vocab.isEmpty else {
            throw EngineError.badModel("tokenizer.json has no vocabulary")
        }
        var maxID = vocab.values.max() ?? 0
        var specialSet: Set<Int> = []
        var added: [(Int, String)] = []
        for item in (root["added_tokens"] as? [[String: Any]]) ?? [] {
            guard let id = item["id"] as? Int, let content = item["content"] as? String else { continue }
            maxID = max(maxID, id)
            added.append((id, content))
            if item["special"] as? Bool == true { specialSet.insert(id) }
        }
        var pieces = [String](repeating: "", count: maxID + 1)
        var ids = vocab
        for (piece, id) in vocab where id >= 0 && id < pieces.count { pieces[id] = piece }
        for (id, content) in added where id >= 0 && id < pieces.count { pieces[id] = content; ids[content] = id }
        self.pieces = pieces
        special = specialSet
        self.ids = ids
    }

    func id(_ piece: String) throws -> Int {
        guard let id = ids[piece] else { throw EngineError.badModel("the tokenizer has no \(piece)") }
        return id
    }

    /// transformers' prompt; a language outside the model's 14 (or "auto") becomes `<|unklang|>`.
    public func prompt(language: String) throws -> [Int] {
        let token = Tokenizer.languages.contains(language) ? "<|\(language)|>" : "<|unklang|>"
        return try ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|clean|>", token].map(id)
    }

    public func decode(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        for t in tokens where t >= 0 && t < pieces.count && !special.contains(t) {
            let piece = pieces[t]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"), let b = UInt8(piece.dropFirst(3).dropLast(), radix: 16) {
                bytes.append(b)
            } else {
                bytes += Array(piece.replacingOccurrences(of: "▁", with: " ").utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
