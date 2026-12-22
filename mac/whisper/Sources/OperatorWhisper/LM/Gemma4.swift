import Foundation
import MLX
import MLXNN

// Gemma 4 text model (E4B / E2B: sliding + full attention, proportional RoPE, Q/K/V RMSNorm,
// KV-shared upper layers, Per-Layer Embeddings, final logit softcapping) for dictation cleanup.
// Ported from mlx-lm 0.32.2 (`gemma4_text.py`, MIT, Apple). Vision and audio towers are skipped
// at load time so only the text backbone (~4.2 GB for E4B 4-bit) stays in memory.

protocol CleanupLM: AnyObject {
    func makeCache() -> [LayerCache]
    func callAsFunction(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray
    func verify(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray
}

extension QwenModel: CleanupLM {}

struct Gemma4Config {
    var hiddenSize = 2560
    var layers = 42
    var intermediateSize = 10240
    var heads = 8
    var kvHeads = 2
    var headDim = 256
    var globalHeadDim = 512
    var rmsNormEps: Float = 1e-6
    var vocabSize = 262_144
    var vocabSizePerLayerInput = 262_144
    var hiddenSizePerLayerInput = 256
    var numKVSharedLayers = 18
    var slidingWindow = 512
    var finalLogitSoftcapping: Float? = 30.0
    var useDoubleWideMLP = false
    var tieEmbeddings = true
    var layerTypes: [String] = []
    var slidingRopeTheta: Float = 10_000.0
    var fullRopeTheta: Float = 1_000_000.0
    var fullPartialRotaryFactor: Float = 0.25
    var fullRopeType = "proportional"
    var groupSize = 64
    var bits = 4

    init(directory: URL) throws {
        guard let root = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent("config.json"))) as? [String: Any]
        else { throw WorkerError("The Gemma 4 config.json is not valid.") }
        let type = root["model_type"] as? String ?? ""
        guard type == "gemma4" || type == "gemma4_text" else {
            throw WorkerError("Unsupported Gemma 4 model type \(type).")
        }
        let c = (root["text_config"] as? [String: Any]) ?? root
        func int(_ k: String, _ d: Int) -> Int { (c[k] as? NSNumber)?.intValue ?? d }
        func flt(_ k: String, _ d: Float) -> Float { (c[k] as? NSNumber)?.floatValue ?? d }

        hiddenSize = int("hidden_size", hiddenSize)
        layers = int("num_hidden_layers", layers)
        intermediateSize = int("intermediate_size", intermediateSize)
        heads = int("num_attention_heads", heads)
        kvHeads = int("num_key_value_heads", kvHeads)
        headDim = int("head_dim", headDim)
        globalHeadDim = int("global_head_dim", headDim)
        rmsNormEps = flt("rms_norm_eps", rmsNormEps)
        vocabSize = int("vocab_size", vocabSize)
        vocabSizePerLayerInput = int("vocab_size_per_layer_input", vocabSize)
        hiddenSizePerLayerInput = int("hidden_size_per_layer_input", hiddenSizePerLayerInput)
        numKVSharedLayers = int("num_kv_shared_layers", numKVSharedLayers)
        slidingWindow = int("sliding_window", slidingWindow)
        if let cap = c["final_logit_softcapping"] as? NSNumber {
            finalLogitSoftcapping = cap.floatValue
        } else if c["final_logit_softcapping"] is NSNull {
            finalLogitSoftcapping = nil
        }
        useDoubleWideMLP = (c["use_double_wide_mlp"] as? Bool) ?? useDoubleWideMLP
        tieEmbeddings = (c["tie_word_embeddings"] as? Bool) ?? (root["tie_word_embeddings"] as? Bool) ?? true

        if let lt = c["layer_types"] as? [String], lt.count == layers {
            layerTypes = lt
        } else {
            let pattern = int("sliding_window_pattern", 6)
            layerTypes = (0..<layers).map { ($0 + 1) % pattern == 0 ? "full_attention" : "sliding_attention" }
        }

        if let rp = c["rope_parameters"] as? [String: Any] {
            if let s = rp["sliding_attention"] as? [String: Any] {
                slidingRopeTheta = (s["rope_theta"] as? NSNumber)?.floatValue ?? slidingRopeTheta
            }
            if let f = rp["full_attention"] as? [String: Any] {
                fullRopeTheta = (f["rope_theta"] as? NSNumber)?.floatValue ?? fullRopeTheta
                fullPartialRotaryFactor = (f["partial_rotary_factor"] as? NSNumber)?.floatValue ?? fullPartialRotaryFactor
                fullRopeType = f["rope_type"] as? String ?? fullRopeType
            }
        }

        let q = (root["quantization"] as? [String: Any]) ?? (root["quantization_config"] as? [String: Any]) ?? [:]
        groupSize = (q["group_size"] as? NSNumber)?.intValue ?? 64
        bits = (q["bits"] as? NSNumber)?.intValue ?? 4
    }
}

/// Gemma 4 Proportional RoPE: rotates the first `rotatedDims` channels using exponents over `dims`
/// and sets frequencies to +inf for the remaining unrotated channels (matching `mlx_lm.ProportionalRoPE`).
private final class Gemma4RoPE {
    let dims: Int
    let freqs: MLXArray?
    let base: Float?

    init(dims: Int, base: Float, partialFactor: Float, proportional: Bool) {
        self.dims = dims
        if proportional && partialFactor < 1.0 {
            let rotated = Int(Float(dims) * partialFactor)
            var values = [Float]()
            values.reserveCapacity(dims / 2)
            for i in stride(from: 0, to: rotated, by: 2) {
                values.append(pow(base, Float(i) / Float(dims)))
            }
            for _ in 0..<((dims - rotated) / 2) {
                values.append(Float.infinity)
            }
            self.freqs = MLXArray(values)
            self.base = nil
        } else {
            self.freqs = nil
            self.base = base
        }
    }

    func callAsFunction(_ x: MLXArray, offset: Int) -> MLXArray {
        MLXFast.RoPE(x, dimensions: dims, traditional: false, base: base, scale: 1.0, offset: offset, freqs: freqs)
    }
}

final class Gemma4MLP: Module {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(_ c: Gemma4Config, layerIndex: Int) {
        let firstShared = c.layers - c.numKVSharedLayers
        let isShared = firstShared > 0 && layerIndex >= firstShared
        let inter = c.intermediateSize * ((c.useDoubleWideMLP && isShared) ? 2 : 1)
        _gate.wrappedValue = Linear(c.hiddenSize, inter, bias: false)
        _up.wrappedValue = Linear(c.hiddenSize, inter, bias: false)
        _down.wrappedValue = Linear(inter, c.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        down(geluApproximate(gate(x)) * up(x))
    }
}

final class Gemma4Attention: Module {
    let isSliding: Bool
    let hasKV: Bool
    let headDim: Int
    let heads: Int
    let kvHeads: Int
    let eps: Float
    let windowSize: Int
    private let rope: Gemma4RoPE

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear?
    @ModuleInfo(key: "v_proj") var vProj: Linear?
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm?

    init(_ c: Gemma4Config, layerIndex: Int) {
        isSliding = c.layerTypes[layerIndex] == "sliding_attention"
        hasKV = layerIndex < (c.layers - c.numKVSharedLayers)
        headDim = isSliding ? c.headDim : c.globalHeadDim
        heads = c.heads
        kvHeads = c.kvHeads
        eps = c.rmsNormEps
        windowSize = c.slidingWindow
        if isSliding {
            rope = Gemma4RoPE(dims: headDim, base: c.slidingRopeTheta, partialFactor: 1.0, proportional: false)
        } else {
            rope = Gemma4RoPE(dims: headDim, base: c.fullRopeTheta, partialFactor: c.fullPartialRotaryFactor,
                              proportional: c.fullRopeType == "proportional")
        }
        _qProj.wrappedValue = Linear(c.hiddenSize, heads * headDim, bias: false)
        if hasKV {
            _kProj.wrappedValue = Linear(c.hiddenSize, kvHeads * headDim, bias: false)
            _vProj.wrappedValue = Linear(c.hiddenSize, kvHeads * headDim, bias: false)
            _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.rmsNormEps)
        }
        _oProj.wrappedValue = Linear(heads * headDim, c.hiddenSize, bias: false)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.rmsNormEps)
    }

    func callAsFunction(_ x: MLXArray, cache: KVCache?, sharedKV: (MLXArray, MLXArray)?,
                        sharedOffset: Int?, mask: MLXFast.ScaledDotProductAttentionMaskMode, exact: Bool = false) -> (MLXArray, (MLXArray, MLXArray), Int) {
        let (b, l) = (x.dim(0), x.dim(1))
        var q = qNorm(qProj(x).reshaped(b, l, heads, headDim)).transposed(0, 2, 1, 3)

        let keys: MLXArray
        let values: MLXArray
        let offset: Int

        if let sharedKV, let sharedOffset {
            (keys, values) = sharedKV
            offset = sharedOffset
        } else {
            offset = cache?.offset ?? 0
            var k = kNorm!(kProj!(x).reshaped(b, l, kvHeads, headDim)).transposed(0, 2, 1, 3)
            k = rope(k, offset: offset)
            let vRaw = vProj!(x).reshaped(b, l, kvHeads, headDim)
            let v = MLXFast.rmsNorm(vRaw, weight: MLXArray.ones([headDim], dtype: vRaw.dtype), eps: eps).transposed(0, 2, 1, 3)
            if let cache {
                (keys, values) = cache.update(k, v)
            } else {
                (keys, values) = (k, v)
            }
        }

        q = rope(q, offset: offset)
        let out: MLXArray
        // MLX's fused one-query SDPA kernel handles up to 8 queries identically to l == 1 for
        // headDim <= 256, but falls back to matmul (gemm vs gemv) for globalHeadDim == 512.
        // Stepping 1 query at a time for headDim > 256 in exact verification keeps logits
        // bit-identical to one-token decoding so speculative decoding stays enabled.
        let chunk = VerificationWindow.queries(headDim: headDim, gqa: heads / kvHeads)
        if exact && l > chunk {
            var parts: [MLXArray] = []
            for from in stride(from: 0, to: l, by: chunk) {
                let to = min(from + chunk, l)
                let sliceLen = offset + to
                let sliceMask: MLXFast.ScaledDotProductAttentionMaskMode
                if isSliding && sliceLen > windowSize {
                    let qPos = MLXArray(Int32(offset + from)..<Int32(offset + to)).expandedDimensions(axis: 1)
                    let kPos = MLXArray(Int32(0)..<Int32(sliceLen)).expandedDimensions(axis: 0)
                    sliceMask = .array((kPos .<= qPos) .&& ((qPos - kPos) .< Int32(windowSize)))
                } else {
                    sliceMask = (to - from > 1) ? .causal : .none
                }
                parts.append(MLXFast.scaledDotProductAttention(
                    queries: q[0..., 0..., from..<to, 0...],
                    keys: keys[.ellipsis, ..<sliceLen, 0...],
                    values: values[.ellipsis, ..<sliceLen, 0...],
                    scale: 1.0, mask: sliceMask))
            }
            out = concatenated(parts, axis: 2)
        } else {
            out = MLXFast.scaledDotProductAttention(queries: q, keys: keys, values: values, scale: 1.0, mask: mask)
        }
        return (oProj(out.transposed(0, 2, 1, 3).reshaped(b, l, -1)), (keys, values), offset)
    }
}

final class Gemma4Layer: Module {
    let layerType: String
    @ModuleInfo(key: "self_attn") var selfAttn: Gemma4Attention
    @ModuleInfo(key: "mlp") var mlp: Gemma4MLP
    @ModuleInfo(key: "input_layernorm") var inputNorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttnNorm: RMSNorm
    @ModuleInfo(key: "pre_feedforward_layernorm") var preFFNorm: RMSNorm
    @ModuleInfo(key: "post_feedforward_layernorm") var postFFNorm: RMSNorm
    @ModuleInfo(key: "per_layer_input_gate") var pliGate: Linear?
    @ModuleInfo(key: "per_layer_projection") var pliProj: Linear?
    @ModuleInfo(key: "post_per_layer_input_norm") var postPLINorm: RMSNorm?
    @ParameterInfo(key: "layer_scalar") var layerScalar: MLXArray

    init(_ c: Gemma4Config, layerIndex: Int) {
        layerType = c.layerTypes[layerIndex]
        _selfAttn.wrappedValue = Gemma4Attention(c, layerIndex: layerIndex)
        _mlp.wrappedValue = Gemma4MLP(c, layerIndex: layerIndex)
        _inputNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _postAttnNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _preFFNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        _postFFNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        if c.hiddenSizePerLayerInput > 0 {
            _pliGate.wrappedValue = Linear(c.hiddenSize, c.hiddenSizePerLayerInput, bias: false)
            _pliProj.wrappedValue = Linear(c.hiddenSizePerLayerInput, c.hiddenSize, bias: false)
            _postPLINorm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)
        }
        _layerScalar.wrappedValue = MLXArray.ones([1])
    }

    func callAsFunction(_ x: MLXArray, cache: KVCache?, perLayerInput: MLXArray?,
                        sharedKV: (MLXArray, MLXArray)?, sharedOffset: Int?,
                        mask: MLXFast.ScaledDotProductAttentionMaskMode, exact: Bool = false) -> (MLXArray, (MLXArray, MLXArray), Int) {
        let (attnOut, kv, offset) = selfAttn(inputNorm(x), cache: cache, sharedKV: sharedKV, sharedOffset: sharedOffset, mask: mask, exact: exact)
        var h = x + postAttnNorm(attnOut)
        h = h + postFFNorm(mlp(preFFNorm(h)))
        if let pliGate, let pliProj, let postPLINorm, let perLayerInput {
            let gated = geluApproximate(pliGate(h)) * perLayerInput
            h = h + postPLINorm(pliProj(gated))
        }
        return (h * layerScalar, kv, offset)
    }
}

final class Gemma4Body: Module {
    let config: Gemma4Config
    let embedScale: Float
    let pliEmbedScale: Float
    let pliProjScale: Float
    let pliScale: Float
    let previousKVs: [Int]

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [Gemma4Layer]
    @ModuleInfo(key: "norm") var norm: RMSNorm
    @ModuleInfo(key: "embed_tokens_per_layer") var embedTokensPerLayer: Embedding?
    @ModuleInfo(key: "per_layer_model_projection") var pliModelProj: Linear?
    @ModuleInfo(key: "per_layer_projection_norm") var pliProjNorm: RMSNorm?

    init(_ c: Gemma4Config) {
        config = c
        embedScale = Float(c.hiddenSize).squareRoot()
        pliEmbedScale = Float(c.hiddenSizePerLayerInput).squareRoot()
        pliProjScale = 1.0 / Float(c.hiddenSize).squareRoot()
        pliScale = 1.0 / Float(2.0).squareRoot()

        _embedTokens.wrappedValue = Embedding(embeddingCount: c.vocabSize, dimensions: c.hiddenSize)
        _layers.wrappedValue = (0..<c.layers).map { Gemma4Layer(c, layerIndex: $0) }
        _norm.wrappedValue = RMSNorm(dimensions: c.hiddenSize, eps: c.rmsNormEps)

        if c.hiddenSizePerLayerInput > 0 {
            _embedTokensPerLayer.wrappedValue = Embedding(
                embeddingCount: c.vocabSizePerLayerInput,
                dimensions: c.layers * c.hiddenSizePerLayerInput)
            _pliModelProj.wrappedValue = Linear(c.hiddenSize, c.layers * c.hiddenSizePerLayerInput, bias: false)
            _pliProjNorm.wrappedValue = RMSNorm(dimensions: c.hiddenSizePerLayerInput, eps: c.rmsNormEps)
        }

        var prev = Array(0..<c.layers)
        if c.numKVSharedLayers > 0 {
            let m = c.layers - c.numKVSharedLayers
            var byType: [String: Int] = [:]
            for i in 0..<m { byType[c.layerTypes[i]] = i }
            for j in m..<c.layers { prev[j] = byType[c.layerTypes[j]]! }
        }
        previousKVs = prev
    }

    private func slidingMask(queryLen: Int, totalLen: Int, offset: Int) -> MLXFast.ScaledDotProductAttentionMaskMode {
        let w = config.slidingWindow
        if totalLen <= w {
            return queryLen > 1 ? .causal : .none
        }
        let qPos = (MLXArray(Int32(offset)..<Int32(offset + queryLen))).expandedDimensions(axis: 1)
        let kPos = (MLXArray(Int32(0)..<Int32(totalLen))).expandedDimensions(axis: 0)
        let allowed = (kPos .<= qPos) .&& ((qPos - kPos) .< Int32(w))
        return .array(allowed)
    }

    func forward(_ tokens: MLXArray, cache: [LayerCache], exact: Bool = false) -> MLXArray {
        let (b, l) = (tokens.dim(0), tokens.dim(1))
        let h0 = embedTokens(tokens) * embedScale

        var perLayer: [MLXArray]? = nil
        if let embedPL = embedTokensPerLayer, let projPL = pliModelProj, let normPL = pliProjNorm {
            let tokPL = (embedPL(tokens) * pliEmbedScale).reshaped(b, l, config.layers, config.hiddenSizePerLayerInput)
            let modPL = normPL((projPL(h0) * pliProjScale).reshaped(b, l, config.layers, config.hiddenSizePerLayerInput))
            let combined = (modPL + tokPL) * pliScale
            perLayer = (0..<config.layers).map { combined[0..., 0..., $0, 0...] }
        }

        let kvCaches: [KVCache?] = cache.map {
            if case .attention(let kv) = $0 { return kv }
            return nil
        }
        let baseOffset = kvCaches.first??.offset ?? 0
        let totalLen = baseOffset + l
        let fullMask: MLXFast.ScaledDotProductAttentionMaskMode = l > 1 ? .causal : .none
        let slideMask = slidingMask(queryLen: l, totalLen: totalLen, offset: baseOffset)

        var h = h0
        var intermediates = [((MLXArray, MLXArray)?, Int?)](repeating: (nil, nil), count: config.layers)
        for i in 0..<config.layers {
            let layer = layers[i]
            let prev = previousKVs[i]
            let (sharedKV, sharedOff) = (prev != i) ? intermediates[prev] : (nil, nil)
            let c = i < kvCaches.count ? kvCaches[i] : nil
            let mask = layer.layerType == "sliding_attention" ? slideMask : fullMask
            let (nextH, kv, off) = layer(h, cache: c, perLayerInput: perLayer?[i],
                                         sharedKV: sharedKV, sharedOffset: sharedOff, mask: mask, exact: exact)
            h = nextH
            intermediates[i] = (kv, off)
        }
        return norm(h)
    }
}

final class Gemma4Model: Module, CleanupLM {
    let config: Gemma4Config
    @ModuleInfo(key: "model") var body: Gemma4Body

    init(_ c: Gemma4Config) {
        config = c
        _body.wrappedValue = Gemma4Body(c)
    }

    func makeCache() -> [LayerCache] {
        let count = config.layers - config.numKVSharedLayers
        return (0..<count).map { _ in .attention(KVCache()) }
    }

    private func projectLogits(_ h: MLXArray) -> MLXArray {
        softcap(body.embedTokens.asLinear(h))
    }

    private func softcap(_ logits: MLXArray) -> MLXArray {
        if let cap = config.finalLogitSoftcapping {
            return tanh(logits / cap) * cap
        }
        return logits
    }

    func callAsFunction(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray {
        let h = body.forward(tokens, cache: cache)
        let last = h[0..., (h.dim(1) - 1)..., 0...]
        return projectLogits(last)[0..., 0, 0...]
    }

    /// The affine qmv kernel uses eight-row output tiles. Preserve its alignment
    /// and gather packed rows (including scales and biases) before projection.
    func digitLogits(_ tokens: MLXArray, cache: [LayerCache], digits: [Int]) -> MLXArray {
        guard let embedding = body.embedTokens as? QuantizedEmbedding, embedding.mode == .affine,
              digits.count <= 16, embedding.weight.dim(0) % 8 == 0 else {
            return take(self(tokens, cache: cache)[0], MLXArray(digits.map(Int32.init)))
        }
        let h = body.forward(tokens, cache: cache)
        let indices = MLXArray((digits + Array(repeating: 0, count: 16 - digits.count)).map(Int32.init))
        func rows(_ x: MLXArray) -> MLXArray { take(x, indices, axis: 0) }
        let logits = quantizedMM(h[0..., (h.dim(1) - 1)..., 0...], rows(embedding.weight),
                                 scales: rows(embedding.scales), biases: embedding.biases.map(rows),
                                 transpose: true, groupSize: embedding.groupSize, bits: embedding.bits, mode: embedding.mode)
        return softcap(logits)[0, 0, ..<digits.count]
    }

    func verify(_ tokens: MLXArray, cache: [LayerCache]) -> MLXArray {
        let h = body.forward(tokens, cache: cache, exact: true)
        return projectLogits(h)[0]
    }

    static func load(directory: URL) throws -> Gemma4Model {
        let config = try Gemma4Config(directory: directory)
        let model = Gemma4Model(config)
        let firstShared = config.layers - config.numKVSharedLayers
        var weights: [String: MLXArray] = [:]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
        for file in files {
            for (raw, value) in try MLX.loadArrays(url: file) {
                // Keep text backbone only; skip vision & audio towers.
                guard raw.hasPrefix("language_model.") else { continue }
                let key = String(raw.dropFirst("language_model.".count))
                if key.contains("rotary_emb") || key.contains("input_max") || key.contains("input_min")
                    || key.contains("output_max") || key.contains("output_min") { continue }
                if key.contains(".self_attn.k_proj") || key.contains(".self_attn.v_proj") || key.contains(".self_attn.k_norm") {
                    if let range = key.range(of: "layers."),
                       let dot = key[range.upperBound...].firstIndex(of: "."),
                       let idx = Int(key[range.upperBound..<dot]), idx >= firstShared {
                        continue
                    }
                }
                weights[key] = value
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
