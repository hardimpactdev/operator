import Foundation
import MLX
import MLXNN

// Qwen3.5 (text part: Gated DeltaNet layers with full attention every fourth layer) for
// dictation cleanup. Ported from mlx-lm 0.32.0 (`qwen3_5.py`, `qwen3_next.py`,
// `gated_delta.py`; MIT, Apple) with the same op order, so results match
// mlx-lm's. Inference only: one sequence, no padding masks, greedy decoding in Cleaner.swift.
// Qwen3.5's vision tower and multi-token-prediction head are not loaded; its multimodal RoPE
// reduces to ordinary RoPE on text, as in mlx-lm.

struct QwenConfig {
    var hiddenSize = 2048
    var layers = 24
    var intermediateSize = 6144
    var heads = 8
    var kvHeads = 2
    var headDim = 256
    var rmsNormEps: Float = 1e-6
    var vocabularySize = 151_936
    var ropeTheta: Float = 1_000_000
    var ropeDims = 128
    var tieEmbeddings = true
    var fullAttentionInterval = 4
    var linearValueHeads = 16
    var linearKeyHeads = 16
    var linearKeyDim = 128
    var linearValueDim = 128
    var convKernel = 4
    var groupSize = 64
    var bits = 4

    init(directory: URL) throws {
        guard let root = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as? [String: Any]
        else { throw WorkerError("The cleanup model's config.json is not valid.") }
        let type = root["model_type"] as? String ?? ""
        let c = (root["text_config"] as? [String: Any]) ?? root
        func int(_ k: String, _ d: Int) -> Int { (c[k] as? NSNumber)?.intValue ?? d }
        func float(_ k: String, _ d: Float) -> Float { (c[k] as? NSNumber)?.floatValue ?? d }
        guard type == "qwen3_5" || type == "qwen3_5_text" else { throw WorkerError("Unsupported cleanup model type \(type).") }
        if (c["num_experts"] as? NSNumber)?.intValue ?? 0 > 0 { throw WorkerError("Mixture-of-experts cleanup models are not supported.") }
        hiddenSize = int("hidden_size", hiddenSize)
        layers = int("num_hidden_layers", layers)
        intermediateSize = int("intermediate_size", intermediateSize)
        heads = int("num_attention_heads", heads)
        kvHeads = int("num_key_value_heads", kvHeads)
        headDim = int("head_dim", hiddenSize / heads)
        rmsNormEps = float("rms_norm_eps", rmsNormEps)
        vocabularySize = int("vocab_size", vocabularySize)
        tieEmbeddings = (c["tie_word_embeddings"] as? Bool) ?? (root["tie_word_embeddings"] as? Bool) ?? false
        let rope = c["rope_parameters"] as? [String: Any] ?? [:]
        let kind = rope["rope_type"] as? String ?? rope["type"] as? String ?? "default"
        guard kind == "default" else { throw WorkerError("Unsupported RoPE type \(kind).") }
        ropeTheta = (rope["rope_theta"] as? NSNumber)?.floatValue ?? 100_000
        ropeDims = Int(Float(headDim) * ((rope["partial_rotary_factor"] as? NSNumber)?.floatValue ?? 0.25))
        fullAttentionInterval = int("full_attention_interval", 4)
        linearValueHeads = int("linear_num_value_heads", 64)
        linearKeyHeads = int("linear_num_key_heads", 16)
        linearKeyDim = int("linear_key_head_dim", 192)
        linearValueDim = int("linear_value_head_dim", 128)
        convKernel = int("linear_conv_kernel_dim", 4)
        guard linearKeyDim % 32 == 0, linearValueHeads % linearKeyHeads == 0 else {
            throw WorkerError("Unsupported Gated DeltaNet shape.")
        }
        let q = (root["quantization"] as? [String: Any]) ?? (root["quantization_config"] as? [String: Any]) ?? [:]
        groupSize = (q["group_size"] as? NSNumber)?.intValue ?? 64
        bits = (q["bits"] as? NSNumber)?.intValue ?? 4
        if let mode = q["mode"] as? String, mode != "affine" { throw WorkerError("Unsupported quantization mode \(mode).") }
    }

    func isLinear(_ layer: Int) -> Bool { (layer + 1) % fullAttentionInterval != 0 }
}

// MARK: Caches

/// mlx-lm's KVCache: grows in steps of 256 positions and writes new keys into place.
/// Arrays are values, so a copy shares storage until either side writes (a prefix snapshot).
final class KVCache {
    var keys: MLXArray?
    var values: MLXArray?
    var offset = 0
    static let step = 256

    func copy() -> KVCache {
        let c = KVCache()
        c.keys = keys; c.values = values; c.offset = offset
        return c
    }

    /// Forgets the last `count` positions. Their keys and values stay in the buffer until the
    /// next update overwrites them; attention reads only the first `offset`.
    func drop(_ count: Int) { offset -= count }

    func update(_ k: MLXArray, _ v: MLXArray) -> (MLXArray, MLXArray) {
        let previous = offset
        let n = k.dim(2)
        if keys == nil || previous + n > keys!.dim(2) {
            let (b, h, d) = (k.dim(0), k.dim(1), k.dim(3))
            let steps = (KVCache.step + n - 1) / KVCache.step
            let newK = MLXArray.zeros([b, h, steps * KVCache.step, d], dtype: k.dtype)
            let newV = MLXArray.zeros([b, h, steps * KVCache.step, v.dim(3)], dtype: v.dtype)
            if var keys, var values {
                if previous % KVCache.step != 0 {
                    keys = keys[.ellipsis, ..<previous, 0...]
                    values = values[.ellipsis, ..<previous, 0...]
                }
                self.keys = concatenated([keys, newK], axis: 2)
                self.values = concatenated([values, newV], axis: 2)
            } else {
                keys = newK
                values = newV
            }
        }
        offset += n
        keys![.ellipsis, previous..<offset, 0...] = k
        values![.ellipsis, previous..<offset, 0...] = v
        return (keys![.ellipsis, ..<offset, 0...], values![.ellipsis, ..<offset, 0...])
    }
}

/// Gated DeltaNet state: the last convolution inputs and the recurrent state.
final class LinearCache {
    var conv: MLXArray?
    var state: MLXArray?
    /// The last speculative window (`QwenModel.verify`): what `keep` needs to go back to an
    /// earlier position. The recurrent state cannot be cut like a key-value cache, so `keep`
    /// replays the kept steps of the recurrence from the state before the window, with the
    /// window's own inputs (no projections, one small kernel per layer).
    var window: Window?

    struct Window {
        /// Convolution inputs: the previous `convKernel - 1` rows, then one row per position.
        let convInput: MLXArray
        let state: MLXArray
        let q, k, v, g, beta: MLXArray
        let count: Int
    }

    func copy() -> LinearCache {
        let c = LinearCache()
        c.conv = conv; c.state = state
        return c
    }

    /// Keeps the first `count` positions of the last window.
    func keep(_ count: Int) {
        guard let w = window, count < w.count else { window = nil; return }
        let kernel = w.convInput.dim(1) - w.count
        conv = w.convInput[0..., count..<(count + kernel), 0...].contiguous()
        state = GatedDelta.update(q: w.q[0..., ..<count], k: w.k[0..., ..<count], v: w.v[0..., ..<count],
                                  g: w.g[0..., ..<count], beta: w.beta[0..., ..<count], state: w.state).1
        window = nil
    }
}

enum LayerCache {
    case attention(KVCache)
    case linear(LinearCache)

    func copy() -> LayerCache {
        switch self {
        case .attention(let c): return .attention(c.copy())
        case .linear(let c): return .linear(c.copy())
        }
    }

    var arrays: [MLXArray] {
        switch self {
        case .attention(let c): return [c.keys, c.values].compactMap { $0 }
        case .linear(let c): return [c.conv, c.state].compactMap { $0 }
        }
    }

    /// After `QwenModel.verify` of `count` positions: keeps the first `kept`.
    func keep(_ kept: Int, of count: Int) {
        switch self {
        case .attention(let c): c.drop(count - kept)
        case .linear(let c): c.keep(kept)
        }
    }
}

// MARK: Layers

final class QwenMLP: Module {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "down_proj") var down: Linear
    @ModuleInfo(key: "up_proj") var up: Linear

    init(_ dim: Int, _ hidden: Int) {
        _gate.wrappedValue = Linear(dim, hidden, bias: false)
        _down.wrappedValue = Linear(hidden, dim, bias: false)
        _up.wrappedValue = Linear(dim, hidden, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { down(silu(gate(x)) * up(x)) }
}

/// Full attention: q_proj is doubled for an output gate; partial RoPE.
final class QwenAttention: Module {
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let ropeDims: Int
    let ropeTheta: Float
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(_ c: QwenConfig) {
        heads = c.heads; kvHeads = c.kvHeads; headDim = c.headDim
        ropeDims = c.ropeDims; ropeTheta = c.ropeTheta
        scale = pow(Float(c.headDim), -0.5)
        _qProj.wrappedValue = Linear(c.hiddenSize, c.heads * c.headDim * 2, bias: false)
        _kProj.wrappedValue = Linear(c.hiddenSize, c.kvHeads * c.headDim, bias: false)
        _vProj.wrappedValue = Linear(c.hiddenSize, c.kvHeads * c.headDim, bias: false)
        _oProj.wrappedValue = Linear(c.heads * c.headDim, c.hiddenSize, bias: false)
        _qNorm.wrappedValue = RMSNorm(dimensions: c.headDim, eps: c.rmsNormEps)
        _kNorm.wrappedValue = RMSNorm(dimensions: c.headDim, eps: c.rmsNormEps)
    }

    /// Queries per attention call in exact mode: MLX's one-query kernel handles up to 8 and gives
    /// each query the same result as alone.
    static let exactQueries = 8

    func callAsFunction(_ x: MLXArray, cache: KVCache, exact: Bool = false) -> MLXArray {
        let (b, l) = (x.dim(0), x.dim(1))
        let parts = split(qProj(x).reshaped(b, l, heads, -1), parts: 2, axis: -1)
        var queries = parts[0]
        let gate = parts[1].reshaped(b, l, -1)
        queries = qNorm(queries).transposed(0, 2, 1, 3)
        var keys = kNorm(kProj(x).reshaped(b, l, kvHeads, -1)).transposed(0, 2, 1, 3)
        var values = vProj(x).reshaped(b, l, kvHeads, -1).transposed(0, 2, 1, 3)
        queries = MLXFast.RoPE(queries, dimensions: ropeDims, traditional: false, base: ropeTheta, scale: 1, offset: cache.offset)
        keys = MLXFast.RoPE(keys, dimensions: ropeDims, traditional: false, base: ropeTheta, scale: 1, offset: cache.offset)
        let start = cache.offset
        (keys, values) = cache.update(keys, values)
        var output: MLXArray
        if exact && l > QwenAttention.exactQueries {
            // Queries in groups, each against the keys up to its last position.
            var parts: [MLXArray] = []
            for from in stride(from: 0, to: l, by: QwenAttention.exactQueries) {
                let to = min(from + QwenAttention.exactQueries, l)
                parts.append(MLXFast.scaledDotProductAttention(
                    queries: queries[0..., 0..., from..<to, 0...], keys: keys[.ellipsis, ..<(start + to), 0...],
                    values: values[.ellipsis, ..<(start + to), 0...], scale: scale, mask: to - from > 1 ? .causal : .none))
            }
            output = concatenated(parts, axis: 2)
        } else {
            output = MLXFast.scaledDotProductAttention(
                queries: queries, keys: keys, values: values, scale: scale, mask: l > 1 ? .causal : .none)
        }
        output = output.transposed(0, 2, 1, 3).reshaped(b, l, -1)
        return oProj(output * sigmoid(gate))
    }
}

/// `Qwen3NextRMSNormGated`.
final class GatedRMSNorm: Module {
    let eps: Float
    let weight: MLXArray

    init(_ dimensions: Int, eps: Float) {
        self.eps = eps
        weight = MLXArray.ones([dimensions])
    }

    func callAsFunction(_ h: MLXArray, gate: MLXArray) -> MLXArray {
        let x = MLXFast.rmsNorm(h, weight: weight, eps: eps)
        // precise_swiglu
        return (silu(gate.asType(.float32)) * x.asType(.float32)).asType(h.dtype)
    }
}

final class GatedDeltaNet: Module {
    let numVHeads: Int
    let numKHeads: Int
    let headKDim: Int
    let headVDim: Int
    let keyDim: Int
    let valueDim: Int
    let convKernel: Int
    let convDim: Int

    @ModuleInfo(key: "conv1d") var conv1d: Conv1d
    @ModuleInfo(key: "in_proj_qkv") var inProjQKV: Linear
    @ModuleInfo(key: "in_proj_z") var inProjZ: Linear
    @ModuleInfo(key: "in_proj_b") var inProjB: Linear
    @ModuleInfo(key: "in_proj_a") var inProjA: Linear
    @ParameterInfo(key: "dt_bias") var dtBias: MLXArray
    @ParameterInfo(key: "A_log") var aLog: MLXArray
    @ModuleInfo(key: "norm") var norm: GatedRMSNorm
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ c: QwenConfig) {
        numVHeads = c.linearValueHeads; numKHeads = c.linearKeyHeads
        headKDim = c.linearKeyDim; headVDim = c.linearValueDim
        keyDim = headKDim * numKHeads; valueDim = headVDim * numVHeads
        convKernel = c.convKernel
        convDim = keyDim * 2 + valueDim
        _conv1d.wrappedValue = Conv1d(inputChannels: convDim, outputChannels: convDim, kernelSize: convKernel,
                                      padding: 0, groups: convDim, bias: false)
        _inProjQKV.wrappedValue = Linear(c.hiddenSize, keyDim * 2 + valueDim, bias: false)
        _inProjZ.wrappedValue = Linear(c.hiddenSize, valueDim, bias: false)
        _inProjB.wrappedValue = Linear(c.hiddenSize, numVHeads, bias: false)
        _inProjA.wrappedValue = Linear(c.hiddenSize, numVHeads, bias: false)
        _dtBias.wrappedValue = MLXArray.ones([numVHeads])
        _aLog.wrappedValue = MLXArray.zeros([numVHeads])
        _norm.wrappedValue = GatedRMSNorm(headVDim, eps: c.rmsNormEps)
        _outProj.wrappedValue = Linear(valueDim, c.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray, cache: LinearCache, exact: Bool = false) -> MLXArray {
        let (b, s) = (x.dim(0), x.dim(1))
        let qkv = inProjQKV(x)
        let z = inProjZ(x).reshaped(b, s, numVHeads, headVDim)
        let beta = sigmoid(inProjB(x))
        let a = inProjA(x)
        let convState = cache.conv ?? MLXArray.zeros([b, convKernel - 1, convDim], dtype: x.dtype)
        let convInput = concatenated([convState, qkv], axis: 1)
        cache.conv = convInput[0..., (convInput.dim(1) - (convKernel - 1))..., 0...].contiguous()
        let convOut = silu(conv1d(convInput))
        let parts = split(convOut, indices: [keyDim, 2 * keyDim], axis: -1)
        var q = parts[0].reshaped(b, s, numKHeads, headKDim)
        var k = parts[1].reshaped(b, s, numKHeads, headKDim)
        let v = parts[2].reshaped(b, s, numVHeads, headVDim)
        // normalize_qk: L2 norm with the Dk^-0.5 readout scale folded into q.
        let invScale = pow(Float(headKDim), -0.5)
        let eps = 1e-6 * invScale * invScale
        let ones = MLXArray.ones([headKDim], dtype: q.dtype)
        q = (invScale * invScale) * MLXFast.rmsNorm(q, weight: ones, eps: eps)
        k = invScale * MLXFast.rmsNorm(k, weight: ones, eps: eps)
        let g = GatedDelta.decay(aLog, a, dtBias)
        let state = cache.state ?? MLXArray.zeros([b, numVHeads, headVDim, headKDim], dtype: .float32)
        let (y, newState) = GatedDelta.update(q: q, k: k, v: v, g: g, beta: beta, state: state)
        cache.window = exact ? LinearCache.Window(convInput: convInput, state: state, q: q, k: k, v: v, g: g, beta: beta, count: s) : nil
        cache.state = newState
        return outProj(norm(y, gate: z).reshaped(b, s, -1))
    }
}

final class QwenLayer: Module {
    @ModuleInfo(key: "self_attn") var attention: QwenAttention?
    @ModuleInfo(key: "linear_attn") var linear: GatedDeltaNet?
    @ModuleInfo(key: "mlp") var mlp: QwenMLP
    @ModuleInfo(key: "input_layernorm") var inputNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postNorm: RMSNorm

    init(_ c: QwenConfig, index: Int) {
        if c.isLinear(index) {
            _linear.wrappedValue = GatedDeltaNet(c)
        } else {
            _attention.wrappedValue = QwenAttention(c)
        }
        _mlp.wrappedValue = QwenMLP(c.hiddenSize, c.intermediateSize)
        _inputNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _postNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, cache: LayerCache, exact: Bool = false) -> MLXArray {
        let r: MLXArray
        switch cache {
        case .attention(let kv): r = attention!(inputNorm(x), cache: kv, exact: exact)
        case .linear(let state): r = linear!(inputNorm(x), cache: state, exact: exact)
        }
        let h = x + r
        return h + mlp(postNorm(h))
    }
}

final class QwenBody: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [QwenLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(_ c: QwenConfig) {
        _embedTokens.wrappedValue = Embedding(embeddingCount: c.vocabularySize, dimensions: c.hiddenSize)
        _layers.wrappedValue = (0..<c.layers).map { QwenLayer(c, index: $0) }
        _norm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
    }
}

final class QwenModel: Module {
    let config: QwenConfig
    @ModuleInfo(key: "model") var body: QwenBody
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    init(_ c: QwenConfig) {
        config = c
        _body.wrappedValue = QwenBody(c)
        if !c.tieEmbeddings { _lmHead.wrappedValue = Linear(c.hiddenSize, c.vocabularySize, bias: false) }
    }

    func makeCache() -> [LayerCache] {
        (0..<config.layers).map { config.isLinear($0) ? .linear(LinearCache()) : .attention(KVCache()) }
    }

    /// Runs `tokens` ([1, n]) through the model, extending `cache`, and returns the logits of the
    /// last position only ([1, vocabulary]).
    func callAsFunction(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray {
        var h = body.embedTokens(tokens)
        for (layer, c) in zip(body.layers, cache) { h = layer(h, cache: c) }
        h = body.norm(h[0..., (h.dim(1) - 1)..., 0...])
        let logits = lmHead.map { $0(h) } ?? body.embedTokens.asLinear(h)
        return logits[0..., 0, 0...]
    }

    /// Speculative verification: runs `tokens` ([1, n]) through the model, extending `cache`, and
    /// returns the logits after every position ([n, vocabulary]). Each position gets exactly the
    /// logits that one-token steps would give, provided the graph is evaluated with
    /// `RowExact.evaluate` (LM/Speculative.swift). Linear-attention layers keep the window for
    /// `LayerCache.keep`.
    func verify(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray {
        var h = body.embedTokens(tokens)
        for (layer, c) in zip(body.layers, cache) { h = layer(h, cache: c, exact: true) }
        h = body.norm(h)
        let logits = lmHead.map { $0(h) } ?? body.embedTokens.asLinear(h)
        return logits[0]
    }

    /// Loads a quantized MLX checkpoint (mlx-community layout).
    static func load(directory: URL) throws -> QwenModel {
        let config = try QwenConfig(directory: directory)
        let model = QwenModel(config)
        var weights: [String: MLXArray] = [:]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
        for file in files {
            for (raw, value) in try MLX.loadArrays(url: file) {
                var key = raw
                // Qwen3.5: keep the language model only (no vision tower, no MTP head).
                if key.hasPrefix("vision_tower") || key.hasPrefix("model.visual") || key.contains("mtp.") { continue }
                if key.hasPrefix("model.language_model.") { key = "model." + key.dropFirst("model.language_model.".count) }
                if key.hasPrefix("language_model.") { key = String(key.dropFirst("language_model.".count)) }
                if config.tieEmbeddings && key == "lm_head.weight" { continue }
                weights[key] = value
            }
        }
        // mlx-lm's sanitize for checkpoints converted from Hugging Face's layout: conv weights
        // channel-last and RMSNorm weights stored as an offset from 1. MLX checkpoints are done.
        let unsanitized = weights.contains { $0.key.contains("conv1d.weight") && $0.value.dim(-1) != 1 }
        if unsanitized {
            for (key, value) in weights {
                if key.contains("conv1d.weight") { weights[key] = movedAxis(value, source: 2, destination: 1) }
                let norms = [".input_layernorm.weight", ".post_attention_layernorm.weight", "model.norm.weight", ".q_norm.weight", ".k_norm.weight"]
                if norms.contains(where: key.hasSuffix), value.ndim == 1 { weights[key] = value + 1 }
            }
        }
        quantize(model: model) { path, _ in
            weights["\(path).scales"] != nil ? (config.groupSize, config.bits, .affine) : nil
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        eval(model)
        return model
    }
}
