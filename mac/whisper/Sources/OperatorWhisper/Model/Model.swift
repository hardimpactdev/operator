import Foundation
import MLX
import MLXNN

/// Whisper, laid out like mlx-audio's Python `whisper.py` (module names and op order), so
/// results match the Python worker token for token. Attention stays unfused: MLX's fused
/// kernel is faster but changed the text of a 38-second recording in the Python worker.

struct Dimensions {
    var nMels = 128, nAudioCtx = 1500, nAudioState = 1280, nAudioHead = 20, nAudioLayer = 32
    var nVocab = 51866, nTextCtx = 448, nTextState = 1280, nTextHead = 20, nTextLayer = 4

    init(configURL: URL) throws {
        guard let c = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: configURL.path])
        }
        func int(_ hf: String, _ mlx: String, _ d: Int) -> Int { (c[hf] as? Int) ?? (c[mlx] as? Int) ?? d }
        nMels = int("num_mel_bins", "n_mels", 128)
        nAudioCtx = int("max_source_positions", "n_audio_ctx", 1500)
        nAudioState = int("d_model", "n_audio_state", 1280)
        nAudioHead = int("encoder_attention_heads", "n_audio_head", 20)
        nAudioLayer = int("encoder_layers", "n_audio_layer", 32)
        nVocab = int("vocab_size", "n_vocab", 51866)
        nTextCtx = int("max_target_positions", "n_text_ctx", 448)
        nTextState = int("d_model", "n_text_state", 1280)
        nTextHead = int("decoder_attention_heads", "n_text_head", 20)
        nTextLayer = int("decoder_layers", "n_text_layer", 4)
    }
}

/// Holds arrays that must not be treated as module parameters.
final class Constant { let value: MLXArray; init(_ v: MLXArray) { value = v } }

typealias KV = (MLXArray, MLXArray)

final class MultiHeadAttention: Module {
    let nHead: Int
    @ModuleInfo var query: Linear
    @ModuleInfo var key: Linear
    @ModuleInfo var value: Linear
    @ModuleInfo var out: Linear

    init(_ nState: Int, _ nHead: Int) {
        self.nHead = nHead
        _query.wrappedValue = Linear(nState, nState)
        _key.wrappedValue = Linear(nState, nState, bias: false)
        _value.wrappedValue = Linear(nState, nState)
        _out.wrappedValue = Linear(nState, nState)
    }

    /// Self-attention when `xa` is nil (cache grows), cross-attention otherwise (cache reused).
    func callAsFunction(_ x: MLXArray, xa: MLXArray? = nil, mask: MLXArray? = nil, causal: Bool = false, cache: KV? = nil) -> (MLXArray, KV) {
        let q = query(x)
        var k: MLXArray, v: MLXArray
        if xa == nil {
            k = key(x); v = value(x)
            if let cache {
                k = MLX.concatenated([cache.0, k], axis: 1)
                v = MLX.concatenated([cache.1, v], axis: 1)
            }
        } else if let cache {
            (k, v) = cache
        } else {
            k = key(xa!); v = value(xa!)
        }
        return (out(attention(q, k, v, mask: mask, causal: causal)), (k, v))
    }

    /// Attention of one query per row over keys and values with their own batch size (1 is
    /// broadcast) and an additive mask of shape [rows, 1, 1, keys]. For Whisper's alternatives.
    func attend(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, mask: MLXArray) -> MLXArray {
        let (b, nState) = (q.dim(0), q.dim(2))
        let scale = pow(Double(nState / nHead), -0.25)
        let qh = q.reshaped(b, 1, nHead, -1).transposed(0, 2, 1, 3) * scale
        let kh = k.reshaped(k.dim(0), k.dim(1), nHead, -1).transposed(0, 2, 3, 1) * scale
        let vh = v.reshaped(v.dim(0), v.dim(1), nHead, -1).transposed(0, 2, 1, 3)
        let w = MLX.softmax(MLX.matmul(qh, kh) + mask, axis: -1, precise: true)
        return out(MLX.matmul(w, vh).transposed(0, 2, 1, 3).reshaped(b, 1, nState))
    }

    private func attention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, mask: MLXArray?, causal: Bool) -> MLXArray {
        let (b, nCtx, nState) = (q.dim(0), q.dim(1), q.dim(2))
        let headDim = nState / nHead
        let scale = pow(Double(headDim), -0.25)
        let qh = q.reshaped(b, nCtx, nHead, -1).transposed(0, 2, 1, 3) * scale
        let kh = k.reshaped(b, k.dim(1), nHead, -1).transposed(0, 2, 3, 1) * scale
        let vh = v.reshaped(b, v.dim(1), nHead, -1).transposed(0, 2, 1, 3)
        var qk = MLX.matmul(qh, kh)
        if let mask { qk = qk + mask[..<nCtx, ..<nCtx] }
        let w = MLX.softmax(qk, axis: -1, precise: true)
        return MLX.matmul(w, vh).transposed(0, 2, 1, 3).reshaped(b, nCtx, nState)
    }
}

final class EncoderBlock: Module {
    @ModuleInfo var attn: MultiHeadAttention
    @ModuleInfo(key: "attn_ln") var attnLn: LayerNorm
    @ModuleInfo var mlp1: Linear
    @ModuleInfo var mlp2: Linear
    @ModuleInfo(key: "mlp_ln") var mlpLn: LayerNorm

    init(_ nState: Int, _ nHead: Int) {
        _attn.wrappedValue = MultiHeadAttention(nState, nHead)
        _attnLn.wrappedValue = LayerNorm(dimensions: nState)
        _mlp1.wrappedValue = Linear(nState, nState * 4)
        _mlp2.wrappedValue = Linear(nState * 4, nState)
        _mlpLn.wrappedValue = LayerNorm(dimensions: nState)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var x = x + attn(attnLn(x)).0
        x = x + mlp2(gelu(mlp1(mlpLn(x))))
        return x
    }
}

final class DecoderBlock: Module {
    @ModuleInfo var attn: MultiHeadAttention
    @ModuleInfo(key: "attn_ln") var attnLn: LayerNorm
    @ModuleInfo(key: "cross_attn") var crossAttn: MultiHeadAttention
    @ModuleInfo(key: "cross_attn_ln") var crossAttnLn: LayerNorm
    @ModuleInfo var mlp1: Linear
    @ModuleInfo var mlp2: Linear
    @ModuleInfo(key: "mlp_ln") var mlpLn: LayerNorm

    init(_ nState: Int, _ nHead: Int) {
        _attn.wrappedValue = MultiHeadAttention(nState, nHead)
        _attnLn.wrappedValue = LayerNorm(dimensions: nState)
        _crossAttn.wrappedValue = MultiHeadAttention(nState, nHead)
        _crossAttnLn.wrappedValue = LayerNorm(dimensions: nState)
        _mlp1.wrappedValue = Linear(nState, nState * 4)
        _mlp2.wrappedValue = Linear(nState * 4, nState)
        _mlpLn.wrappedValue = LayerNorm(dimensions: nState)
    }

    func callAsFunction(_ x: MLXArray, xa: MLXArray, mask: MLXArray?, cache: (KV?, KV?)) -> (MLXArray, (KV, KV)) {
        let (y, kv) = attn(attnLn(x), mask: mask, causal: true, cache: cache.0)
        var x = x + y
        let (y2, crossKV) = crossAttn(crossAttnLn(x), xa: xa, cache: cache.1)
        x = x + y2
        x = x + mlp2(gelu(mlp1(mlpLn(x))))
        return (x, (kv, crossKV))
    }
}

final class AudioEncoder: Module {
    let nMels: Int
    @ModuleInfo var conv1: Conv1d
    @ModuleInfo var conv2: Conv1d
    @ModuleInfo var blocks: [EncoderBlock]
    @ModuleInfo(key: "ln_post") var lnPost: LayerNorm
    let positional: Constant

    init(_ d: Dimensions) {
        nMels = d.nMels
        _conv1.wrappedValue = Conv1d(inputChannels: d.nMels, outputChannels: d.nAudioState, kernelSize: 3, padding: 1)
        _conv2.wrappedValue = Conv1d(inputChannels: d.nAudioState, outputChannels: d.nAudioState, kernelSize: 3, stride: 2, padding: 1)
        _blocks.wrappedValue = (0..<d.nAudioLayer).map { _ in EncoderBlock(d.nAudioState, d.nAudioHead) }
        _lnPost.wrappedValue = LayerNorm(dimensions: d.nAudioState)
        // sinusoids(n_ctx, n_state).astype(float16), as mlx-audio computes it.
        let half = d.nAudioState / 2
        let increment = log(10000.0) / Double(half - 1)
        let inv = MLX.exp(-increment * MLXArray(0..<half).asType(.float32))
        let scaled = MLXArray(0..<d.nAudioCtx).asType(.float32).expandedDimensions(axis: 1) * inv.expandedDimensions(axis: 0)
        let pos = MLX.concatenated([MLX.sin(scaled), MLX.cos(scaled)], axis: 1).asType(.float16)
        eval(pos)
        positional = Constant(pos)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var x = gelu(conv1(x))
        x = gelu(conv2(x))
        // A window shorter than 30 s (language detection only) takes the first positions.
        x = x + positional.value[..<x.dim(1)]
        for block in blocks { x = block(x) }
        return lnPost(x)
    }
}

final class TextDecoder: Module {
    @ModuleInfo(key: "token_embedding") var tokenEmbedding: Embedding
    @ParameterInfo(key: "positional_embedding") var positionalEmbedding: MLXArray
    @ModuleInfo var blocks: [DecoderBlock]
    @ModuleInfo var ln: LayerNorm
    let mask: Constant

    init(_ d: Dimensions) {
        _tokenEmbedding.wrappedValue = Embedding(embeddingCount: d.nVocab, dimensions: d.nTextState)
        _positionalEmbedding.wrappedValue = MLX.zeros([d.nTextCtx, d.nTextState])
        _blocks.wrappedValue = (0..<d.nTextLayer).map { _ in DecoderBlock(d.nTextState, d.nTextHead) }
        _ln.wrappedValue = LayerNorm(dimensions: d.nTextState)
        // nn.MultiHeadAttention.create_additive_causal_mask(n_ctx).astype(float16)
        let idx = MLXArray(0..<d.nTextCtx)
        let upper = (idx.expandedDimensions(axis: 1) .< idx.expandedDimensions(axis: 0)).asType(.float32)
        let causal = (upper * -Float.greatestFiniteMagnitude).asType(.float16)  // finfo(float32).min -> -inf in fp16
        eval(causal)
        mask = Constant(causal)
    }

    /// Returns float32 logits for every input position plus the updated caches. `cross`: each
    /// block's cross-attention keys and values of `xa` from an earlier call without `cache` (language
    /// detection), so a new sequence over the same window does not project them again.
    func callAsFunction(_ tokens: MLXArray, xa: MLXArray, cache: [(KV, KV)]?, cross: [KV]? = nil) -> (MLXArray, [(KV, KV)]) {
        let offset = cache?.first?.0.0.dim(1) ?? 0
        var x = tokenEmbedding(tokens) + positionalEmbedding[offset..<(offset + tokens.dim(-1))]
        var newCache: [(KV, KV)] = []
        for (i, block) in blocks.enumerated() {
            let c = cache?[i]
            let (y, kv) = block(x, xa: xa, mask: mask.value, cache: (c?.0, c?.1 ?? cross?[i]))
            x = y
            newCache.append(kv)
        }
        x = ln(x)
        return (tokenEmbedding.asLinear(x).asType(.float32), newCache)
    }

    /// Whisper's alternatives: one token per row, each row branching off the decoded sequence at
    /// its own position. `base` is the window's cache (one sequence); row r sees the keys before
    /// `positions[r]`, then its own branch tokens (`extra`, from the previous call). `step`
    /// counts the tokens each row has fed before. Returns float32 logits [rows, 1, vocab] and the
    /// rows' self-attention keys and values.
    func branch(_ tokens: [Int], positions: [Int], step: Int, xa: MLXArray, base: [(KV, KV)], extra: [KV]?) -> (MLXArray, [KV]) {
        let rows = tokens.count
        let length = base[0].0.0.dim(1)
        let keys = length + step + 1
        var m = [Float](repeating: 0, count: rows * keys)
        for (r, p) in positions.enumerated() where p < length {
            for j in p..<length { m[r * keys + j] = -.infinity }
        }
        let mask = MLXArray(m, [rows, 1, 1, keys]).asType(.float16)
        let at = MLXArray(positions.map { Int32($0 + step) })
        var x = tokenEmbedding(MLXArray(tokens.map(Int32.init)).reshaped(rows, 1)) + positionalEmbedding[at].expandedDimensions(axis: 1)
        var kv: [KV] = []
        for (i, block) in blocks.enumerated() {
            let h = block.attnLn(x)
            var k = block.attn.key(h), v = block.attn.value(h)
            if let e = extra?[i] {
                k = MLX.concatenated([e.0, k], axis: 1)
                v = MLX.concatenated([e.1, v], axis: 1)
            }
            kv.append((k, v))
            let (bk, bv) = base[i].0
            let allK = MLX.concatenated([MLX.broadcast(bk, to: [rows, length, bk.dim(2)]), k], axis: 1)
            let allV = MLX.concatenated([MLX.broadcast(bv, to: [rows, length, bv.dim(2)]), v], axis: 1)
            x = x + block.attn.attend(block.attn.query(h), allK, allV, mask: mask)
            let (ck, cv) = base[i].1
            x = x + block.crossAttn.attend(block.crossAttn.query(block.crossAttnLn(x)), ck, cv,
                                           mask: MLXArray.zeros([1, 1, 1, ck.dim(1)], type: Float16.self))
            x = x + block.mlp2(gelu(block.mlp1(block.mlpLn(x))))
        }
        x = ln(x)
        return (tokenEmbedding.asLinear(x).asType(.float32), kv)
    }
}

final class Whisper: Module {
    let dims: Dimensions
    @ModuleInfo var encoder: AudioEncoder
    @ModuleInfo var decoder: TextDecoder

    init(_ dims: Dimensions, encoder: AudioEncoder) {
        self.dims = dims
        _encoder.wrappedValue = encoder
        _decoder.wrappedValue = TextDecoder(dims)
    }

    /// Loads HF-layout safetensors (model.encoder.layers...) and renames keys the
    /// way mlx-audio's `Model.sanitize` does. The encoder positions stay computed.
    static func loadEncoder(directory: URL) throws -> AudioEncoder {
        let dims = try Dimensions(configURL: directory.appendingPathComponent("config.json"))
        let encoder = AudioEncoder(dims)
        try loadWeights(directory: directory, into: encoder, component: "encoder")
        return encoder
    }

    static func load(directory: URL, reusing encoder: AudioEncoder? = nil) throws -> Whisper {
        let dims = try Dimensions(configURL: directory.appendingPathComponent("config.json"))
        let model = Whisper(dims, encoder: encoder ?? AudioEncoder(dims))
        if encoder == nil {
            try loadWeights(directory: directory, into: model, component: nil)
        } else {
            try loadWeights(directory: directory, into: model.decoder, component: "decoder")
        }
        return model
    }

    private static func loadWeights(directory: URL, into model: Module, component: String?) throws {
        let keyMap: [(String, String?)] = [
            ("encoder.embed_positions.weight", nil),
            ("decoder.embed_positions.weight", "decoder.positional_embedding"),
            ("encoder.layer_norm.", "encoder.ln_post."),
            ("decoder.layer_norm.", "decoder.ln."),
            ("encoder.layers.", "encoder.blocks."),
            ("decoder.layers.", "decoder.blocks."),
            (".self_attn_layer_norm.", ".attn_ln."),
            (".final_layer_norm.", ".mlp_ln."),
            (".encoder_attn_layer_norm.", ".cross_attn_ln."),
            (".fc1.", ".mlp1."),
            (".fc2.", ".mlp2."),
            (".self_attn.q_proj.", ".attn.query."),
            (".self_attn.k_proj.", ".attn.key."),
            (".self_attn.v_proj.", ".attn.value."),
            (".self_attn.out_proj.", ".attn.out."),
            (".encoder_attn.q_proj.", ".cross_attn.query."),
            (".encoder_attn.k_proj.", ".cross_attn.key."),
            (".encoder_attn.v_proj.", ".cross_attn.value."),
            (".encoder_attn.out_proj.", ".cross_attn.out."),
            ("decoder.embed_tokens.", "decoder.token_embedding."),
        ]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
        var weights: [String: MLXArray] = [:]
        for file in files {
            for (raw, value) in try MLX.loadArrays(url: file) {
                var key = raw
                var v = value
                let hf = raw.hasPrefix("model.")
                if hf {
                    key = String(key.dropFirst("model.".count))
                    var skip = false
                    for (old, new) in keyMap where key.contains(old) {
                        guard let new else { skip = true; break }
                        key = key.replacingOccurrences(of: old, with: new)
                    }
                    if skip || key == "proj_out.weight" { continue }
                    if (key.contains("conv1.weight") || key.contains("conv2.weight")), v.ndim == 3 {
                        v = v.transposed(0, 2, 1)
                    }
                }
                if let component {
                    guard key.hasPrefix(component + ".") else { continue }
                    key.removeFirst(component.count + 1)
                }
                if key == "alignment_heads" { continue }
                if v.dtype != .float16 && v.dtype != .uint32 { v = v.asType(.float16) }
                weights[key] = v
            }
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(model)
    }
}
