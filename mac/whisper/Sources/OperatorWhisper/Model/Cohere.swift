import Foundation
import MLX
import MLXNN

// Cohere Transcribe 2 (CohereLabs/cohere-transcribe-2.0, Apache 2.0) on MLX: a 48-layer
// FastConformer encoder (RoPE, per-head QK RMSNorm, SwiGLU, RMSNorm, 8x convolution subsampling)
// and an 8-layer Transformer decoder (GQA self-attention with QK RMSNorm + RoPE, MHA cross-attention
// with QK RMSNorm, SwiGLU, RMSNorm, tied embeddings).
//
// Module layout follows mlx-community/cohere-transcribe-2.0-8bit and Hugging Face transformers'
// cohere_asr_v2 (Apache 2.0): pre-emphasis, a symmetric 400-sample Hann window in a 512-point STFT,
// Slaney mel filters, log(x + 2^-24), per-feature normalization over the valid frames (unbiased
// variance), and the prompt ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>",
// "<|clean|>", "<|language|>" / "<|unklang|>"].

struct CohereConfig {
    var dModel = 1280, encoderIntermediate = 3840, heads = 8, convKernel = 9, layers = 48
    var subsamplingChannels = 256, featIn = 128
    var encoderRmsEps: Float = 2.44140625e-10, encoderRopeTheta: Float = 10000.0
    var decoderHidden = 1024, decoderIntermediate = 3072, decoderHeads = 8, decoderKVHeads = 4
    var decoderHeadDim = 128, decoderLayers = 8, maxSequence = 4096
    var decoderRmsEps: Float = 2.44140625e-10, decoderRopeTheta: Float = 10000.0
    var vocabulary = 16384
    var groupSize = 64, bits = 8

    init(directory: URL) throws {
        let url = directory.appendingPathComponent("config.json")
        guard let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
              root["model_type"] as? String == "cohere_asr_v2" else {
            throw WorkerError("The Cohere model folder has no cohere_asr_v2 config.json.")
        }
        func int(_ d: [String: Any]?, _ k: String, _ v: Int) -> Int { (d?[k] as? NSNumber)?.intValue ?? v }
        func flt(_ d: [String: Any]?, _ k: String, _ v: Float) -> Float { (d?[k] as? NSNumber)?.floatValue ?? v }
        let e = root["encoder_config"] as? [String: Any]
        dModel = int(e, "hidden_size", dModel)
        encoderIntermediate = int(e, "intermediate_size", encoderIntermediate)
        heads = int(e, "num_attention_heads", heads)
        convKernel = int(e, "conv_kernel_size", convKernel)
        layers = int(e, "num_hidden_layers", layers)
        subsamplingChannels = int(e, "subsampling_conv_channels", subsamplingChannels)
        featIn = int(e, "num_mel_bins", featIn)
        encoderRmsEps = flt(e, "rms_norm_eps", encoderRmsEps)
        encoderRopeTheta = flt(e?["rope_parameters"] as? [String: Any], "rope_theta", encoderRopeTheta)
        guard int(e, "subsampling_factor", 8) == 8 else {
            throw WorkerError("Unsupported Cohere subsampling.")
        }
        let d = root["decoder_config"] as? [String: Any]
        decoderHidden = int(d, "hidden_size", decoderHidden)
        decoderIntermediate = int(d, "intermediate_size", decoderIntermediate)
        decoderHeads = int(d, "num_attention_heads", decoderHeads)
        decoderKVHeads = int(d, "num_key_value_heads", decoderKVHeads)
        decoderHeadDim = int(d, "head_dim", decoderHidden / decoderHeads)
        decoderLayers = int(d, "num_hidden_layers", decoderLayers)
        maxSequence = int(d, "max_position_embeddings", maxSequence)
        decoderRmsEps = flt(d, "rms_norm_eps", decoderRmsEps)
        decoderRopeTheta = flt(d?["rope_parameters"] as? [String: Any], "rope_theta", decoderRopeTheta)
        vocabulary = int(root, "vocab_size", int(d, "vocab_size", vocabulary))
        let q = (root["quantization"] as? [String: Any]) ?? (root["quantization_config"] as? [String: Any])
        groupSize = int(q, "group_size", groupSize); bits = int(q, "bits", bits)
    }
}

// MARK: Features

enum CohereFeatures {
    static let nFFT = 512, hop = 160, window = 400, nMels = 128

    /// librosa.filters.mel(sr=16000, n_fft=512, n_mels=128, fmin=0, fmax=8000, norm="slaney"),
    /// transposed to (257, 128). Computed in Double like librosa, stored as float32.
    static let filters: MLXArray = {
        let fSp = 200.0 / 3, minLogHz = 1000.0, minLogMel = 15.0, logstep = log(6.4) / 27
        func hzToMel(_ f: Double) -> Double { f >= minLogHz ? minLogMel + log(f / minLogHz) / logstep : f / fSp }
        func melToHz(_ m: Double) -> Double { m >= minLogMel ? minLogHz * exp(logstep * (m - minLogMel)) : m * fSp }
        let bins = nFFT / 2 + 1
        let fft = (0..<bins).map { 8000.0 * Double($0) / Double(bins - 1) }
        let top = hzToMel(8000)
        let mel = (0..<(nMels + 2)).map { melToHz(top * Double($0) / Double(nMels + 1)) }
        var weights = [Float](repeating: 0, count: bins * nMels)
        for i in 0..<nMels {
            let enorm = 2 / (mel[i + 2] - mel[i])
            for j in 0..<bins {
                let lower = -(mel[i] - fft[j]) / (mel[i + 1] - mel[i])
                let upper = (mel[i + 2] - fft[j]) / (mel[i + 2] - mel[i + 1])
                weights[j * nMels + i] = Float(max(0, min(lower, upper)) * enorm)
            }
        }
        return MLXArray(weights, [bins, nMels])
    }()

    /// torch.hann_window(400, periodic=False), centered in 512 points as torch.stft pads it.
    static let windowed: MLXArray = {
        var w = [Float](repeating: 0, count: nFFT)
        let left = (nFFT - window) / 2
        for n in 0..<window { w[left + n] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(window - 1))) }
        return MLXArray(w)
    }()

    /// Normalized log-mel features (1, frames, 128) for 16 kHz samples; frames = samples / 160.
    /// Nil when the audio is too short for per-feature statistics.
    static func compute(_ samples: [Float]) -> MLXArray? {
        let frames = samples.count / hop
        guard frames >= 2 else { return nil }
        var emphasized = samples
        for i in stride(from: samples.count - 1, through: 1, by: -1) { emphasized[i] = samples[i] - 0.97 * samples[i - 1] }
        let padded = MLX.padded(MLXArray(emphasized), widths: [.init((nFFT / 2, nFFT / 2))])
        let strided = MLX.asStrided(padded, [frames, nFFT], strides: [hop, 1])
        let spectrum = MLX.rfft(strided * windowed)
        let power = MLX.square(MLX.abs(spectrum))
        let mel = MLX.log(MLX.matmul(power, filters) + Float(pow(2.0, -24.0)))
        let mean = mel.mean(axis: 0, keepDims: true)
        let variance = MLX.square(mel - mean).sum(axis: 0, keepDims: true) / Float(frames - 1)
        let normalized = (mel - mean) / (MLX.sqrt(variance) + Float(1e-5))
        return normalized.expandedDimensions(axis: 0)
    }
}

// MARK: Encoder

final class CohereSubsampling: Module {
    @ModuleInfo(key: "layers") var layers: [Module]
    @ModuleInfo(key: "linear") var linear: Linear

    init(_ c: CohereConfig) {
        let ch = c.subsamplingChannels
        // Matches CohereAsrV2EncoderSubsamplingConv2D: layers 0, 2, 3, 5, 6 are Conv2d; 1, 4, 7 are SiLU.
        _layers.wrappedValue = [
            Conv2d(inputChannels: 1, outputChannels: ch, kernelSize: 3, stride: 2, padding: 1),
            SiLU(),
            Conv2d(inputChannels: ch, outputChannels: ch, kernelSize: 3, stride: 2, padding: 1, groups: ch),
            Conv2d(inputChannels: ch, outputChannels: ch, kernelSize: 1),
            SiLU(),
            Conv2d(inputChannels: ch, outputChannels: ch, kernelSize: 3, stride: 2, padding: 1, groups: ch),
            Conv2d(inputChannels: ch, outputChannels: ch, kernelSize: 1),
            SiLU(),
        ]
        _linear.wrappedValue = Linear(ch * (c.featIn / 8), c.dModel)
    }

    /// (1, T, 128) → (1, T', d) with T' = ceil(T / 8) (three stride-2 convolutions).
    func callAsFunction(_ features: MLXArray) -> MLXArray {
        var h = features.expandedDimensions(axis: -1)  // NHWC: time, frequency, 1 channel
        for layer in layers {
            if let conv = layer as? Conv2d {
                h = conv(h)
            } else {
                h = silu(h)
            }
        }
        let (b, t, f, ch) = (h.dim(0), h.dim(1), h.dim(2), h.dim(3))
        return linear(h.transposed(0, 1, 3, 2).reshaped(b, t, ch * f))
    }
}

final class CohereSwiGLU: Module {
    @ModuleInfo(key: "gate_proj") var gate: Linear
    @ModuleInfo(key: "up_proj") var up: Linear
    @ModuleInfo(key: "down_proj") var down: Linear

    init(_ d: Int, _ ff: Int, bias: Bool) {
        _gate.wrappedValue = Linear(d, ff, bias: bias)
        _up.wrappedValue = Linear(d, ff, bias: bias)
        _down.wrappedValue = Linear(ff, d, bias: bias)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { down(silu(gate(x)) * up(x)) }
}

/// Inference-only batch norm with running statistics.
final class CohereBatchNorm: Module {
    @ParameterInfo(key: "weight") var weight: MLXArray
    @ParameterInfo(key: "bias") var bias: MLXArray
    @ParameterInfo(key: "running_mean") var mean: MLXArray
    @ParameterInfo(key: "running_var") var variance: MLXArray

    init(_ d: Int) {
        _weight.wrappedValue = MLXArray.ones([d]); _bias.wrappedValue = MLXArray.zeros([d])
        _mean.wrappedValue = MLXArray.zeros([d]); _variance.wrappedValue = MLXArray.ones([d])
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray { (x - mean) * MLX.rsqrt(variance + Float(1e-5)) * weight + bias }
}

final class CohereConvolution: Module {
    @ModuleInfo(key: "pointwise_conv1") var pointwise1: Linear
    @ModuleInfo(key: "depthwise_conv") var depthwise: Conv1d
    @ModuleInfo(key: "norm") var norm: CohereBatchNorm
    @ModuleInfo(key: "pointwise_conv2") var pointwise2: Linear
    let kernel: Int
    /// Pre-transposed `[kernel, d]` depthwise weights with BatchNorm folded in at load time.
    var foldedWeight: MLXArray?
    var foldedBias: MLXArray?

    init(_ d: Int, kernel: Int) {
        self.kernel = kernel
        _pointwise1.wrappedValue = Linear(d, 2 * d)
        _depthwise.wrappedValue = Conv1d(inputChannels: d, outputChannels: d, kernelSize: kernel, padding: (kernel - 1) / 2, groups: d)
        _norm.wrappedValue = CohereBatchNorm(d)
        _pointwise2.wrappedValue = Linear(d, d)
    }

    func foldBatchNorm() {
        let scale = (norm.weight.asType(.float32) * MLX.rsqrt(norm.variance.asType(.float32) + Float(1e-5)))
        let w = depthwise.weight.asType(.float32).reshaped(-1, kernel).transposed(1, 0) * scale
        let dwBias = depthwise.bias?.asType(.float32) ?? MLXArray.zeros([scale.dim(0)], type: Float.self)
        let b = (dwBias - norm.mean.asType(.float32)) * scale + norm.bias.asType(.float32)
        foldedWeight = w.asType(.bfloat16)
        foldedBias = b.asType(.bfloat16)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let parts = MLX.split(pointwise1(x), parts: 2, axis: -1)
        let h = parts[0] * sigmoid(parts[1])
        let t = h.dim(1)
        let pad = (kernel - 1) / 2
        let padded = MLX.padded(h, widths: [.init(0), .init((pad, pad)), .init(0)])
        if let w = foldedWeight, let b = foldedBias {
            var y = padded[0..., 0..<t, 0...] * w[0]
            for k in 1..<kernel { y = y + padded[0..., k..<(k + t), 0...] * w[k] }
            return pointwise2(silu(y + b))
        }
        let w = depthwise.weight.reshaped(-1, kernel).transposed(1, 0)  // (kernel, d)
        var y = padded[0..., 0..<t, 0...] * w[0]
        for k in 1..<kernel { y = y + padded[0..., k..<(k + t), 0...] * w[k] }
        if let b = depthwise.bias { y = y + b }
        return pointwise2(silu(norm(y)))
    }
}

final class CohereEncoderAttention: Module {
    let heads: Int
    let headDim: Int
    let rope: RoPE
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(_ c: CohereConfig) {
        heads = c.heads
        headDim = c.dModel / c.heads
        rope = RoPE(dimensions: headDim, traditional: false, base: c.encoderRopeTheta)
        _qProj.wrappedValue = Linear(c.dModel, c.dModel, bias: false)
        _kProj.wrappedValue = Linear(c.dModel, c.dModel, bias: false)
        _vProj.wrappedValue = Linear(c.dModel, c.dModel, bias: false)
        _oProj.wrappedValue = Linear(c.dModel, c.dModel, bias: true)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.encoderRmsEps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.encoderRmsEps)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        let (b, t) = (x.dim(0), x.dim(1))
        var q = qNorm(qProj(x).reshaped(b, t, heads, headDim)).transposed(0, 2, 1, 3)
        var k = kNorm(kProj(x).reshaped(b, t, heads, headDim)).transposed(0, 2, 1, 3)
        let v = vProj(x).reshaped(b, t, heads, headDim).transposed(0, 2, 1, 3)
        q = rope(q)
        k = rope(k)
        let scale = Float(1 / Double(headDim).squareRoot())
        let out = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale, mask: .none)
        return oProj(out.transposed(0, 2, 1, 3).reshaped(b, t, -1))
    }
}

final class CohereConformerLayer: Module {
    @ModuleInfo(key: "norm_feed_forward1") var normFF1: RMSNorm
    @ModuleInfo(key: "feed_forward1") var ff1: CohereSwiGLU
    @ModuleInfo(key: "norm_self_att") var normAttention: RMSNorm
    @ModuleInfo(key: "self_attn") var attention: CohereEncoderAttention
    @ModuleInfo(key: "norm_conv") var normConv: RMSNorm
    @ModuleInfo(key: "conv") var conv: CohereConvolution
    @ModuleInfo(key: "norm_feed_forward2") var normFF2: RMSNorm
    @ModuleInfo(key: "feed_forward2") var ff2: CohereSwiGLU

    init(_ c: CohereConfig) {
        let d = c.dModel
        _normFF1.wrappedValue = RMSNorm(dimensions: d, eps: c.encoderRmsEps)
        _ff1.wrappedValue = CohereSwiGLU(d, c.encoderIntermediate, bias: true)
        _normAttention.wrappedValue = RMSNorm(dimensions: d, eps: c.encoderRmsEps)
        _attention.wrappedValue = CohereEncoderAttention(c)
        _normConv.wrappedValue = RMSNorm(dimensions: d, eps: c.encoderRmsEps)
        _conv.wrappedValue = CohereConvolution(d, kernel: c.convKernel)
        _normFF2.wrappedValue = RMSNorm(dimensions: d, eps: c.encoderRmsEps)
        _ff2.wrappedValue = CohereSwiGLU(d, c.encoderIntermediate, bias: true)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        var h = x + 0.5 * ff1(normFF1(x))
        h = h + attention(normAttention(h))
        h = h + conv(normConv(h))
        h = h + 0.5 * ff2(normFF2(h))
        return h
    }
}

final class CohereEncoder: Module {
    @ModuleInfo(key: "subsampler") var subsampler: CohereSubsampling
    @ModuleInfo(key: "layers") var layers: [CohereConformerLayer]
    @ModuleInfo(key: "out_norm") var outNorm: RMSNorm

    init(_ c: CohereConfig) {
        _subsampler.wrappedValue = CohereSubsampling(c)
        _layers.wrappedValue = (0..<c.layers).map { _ in CohereConformerLayer(c) }
        _outNorm.wrappedValue = RMSNorm(dimensions: c.dModel, eps: c.encoderRmsEps)
    }

    func callAsFunction(_ features: MLXArray) -> MLXArray {
        var h = subsampler(features)
        for layer in layers { h = layer(h) }
        return outNorm(h)
    }
}

// MARK: Decoder

/// Keep verification on MLX's short-query attention kernel while batching
/// all projections, normalizations and MLPs across the entire draft.
private func decoderAttention(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray,
                              scale: Float, causal: Bool, verifying: Bool) -> MLXArray {
    let count = q.dim(2)
    let width = min(VerificationWindow.queries(headDim: q.dim(3), gqa: q.dim(1) / k.dim(1)), k.dim(2))
    guard verifying && count > width else {
        return MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale,
                                                 mask: causal && count > 1 ? .causal : .none)
    }
    let parts = stride(from: 0, to: count, by: width).map { start in
        let end = min(start + width, count)
        let keys = causal ? k.dim(2) - count + end : k.dim(2)
        return MLXFast.scaledDotProductAttention(queries: q[0..., 0..., start..<end, 0...],
            keys: k[.ellipsis, ..<keys, 0...], values: v[.ellipsis, ..<keys, 0...], scale: scale,
            mask: causal && end - start > 1 ? .causal : .none)
    }
    return concatenated(parts, axis: 2)
}

final class CohereDecoderSelfAttention: Module {
    let heads: Int
    let kvHeads: Int
    let headDim: Int
    let rope: RoPE
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(_ c: CohereConfig) {
        heads = c.decoderHeads
        kvHeads = c.decoderKVHeads
        headDim = c.decoderHeadDim
        rope = RoPE(dimensions: headDim, traditional: false, base: c.decoderRopeTheta)
        _qProj.wrappedValue = Linear(c.decoderHidden, heads * headDim, bias: false)
        _kProj.wrappedValue = Linear(c.decoderHidden, kvHeads * headDim, bias: false)
        _vProj.wrappedValue = Linear(c.decoderHidden, kvHeads * headDim, bias: false)
        _oProj.wrappedValue = Linear(heads * headDim, c.decoderHidden, bias: false)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.decoderRmsEps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.decoderRmsEps)
    }

    func callAsFunction(_ x: MLXArray, start: Int, cache: CohereLayerCache, verifying: Bool) -> MLXArray {
        let (b, t) = (x.dim(0), x.dim(1))
        var q = qNorm(qProj(x).reshaped(b, t, heads, headDim)).transposed(0, 2, 1, 3)
        var k = kNorm(kProj(x).reshaped(b, t, kvHeads, headDim)).transposed(0, 2, 1, 3)
        var v = vProj(x).reshaped(b, t, kvHeads, headDim).transposed(0, 2, 1, 3)
        q = rope(q, offset: start)
        k = rope(k, offset: start)
        if let keys = cache.keys, let values = cache.values {
            k = MLX.concatenated([keys, k], axis: 2)
            v = MLX.concatenated([values, v], axis: 2)
        }
        cache.keys = k; cache.values = v
        let scale = Float(1 / Double(headDim).squareRoot())
        let out = decoderAttention(q, k, v, scale: scale, causal: true, verifying: verifying)
        return oProj(out.transposed(0, 2, 1, 3).reshaped(b, t, -1))
    }
}

final class CohereDecoderCrossAttention: Module {
    let heads: Int
    let headDim: Int
    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    init(_ c: CohereConfig) {
        heads = c.decoderHeads
        headDim = c.decoderHeadDim
        _qProj.wrappedValue = Linear(c.decoderHidden, heads * headDim, bias: false)
        _kProj.wrappedValue = Linear(c.decoderHidden, heads * headDim, bias: false)
        _vProj.wrappedValue = Linear(c.decoderHidden, heads * headDim, bias: false)
        _oProj.wrappedValue = Linear(heads * headDim, c.decoderHidden, bias: false)
        _qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.decoderRmsEps)
        _kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: c.decoderRmsEps)
    }

    func crossKV(_ encoded: MLXArray) -> (MLXArray, MLXArray) {
        let (b, s) = (encoded.dim(0), encoded.dim(1))
        let k = kNorm(kProj(encoded).reshaped(b, s, heads, headDim)).transposed(0, 2, 1, 3)
        let v = vProj(encoded).reshaped(b, s, heads, headDim).transposed(0, 2, 1, 3)
        return (k, v)
    }

    func callAsFunction(_ x: MLXArray, keys: MLXArray, values: MLXArray, verifying: Bool) -> MLXArray {
        let (b, t) = (x.dim(0), x.dim(1))
        let q = qNorm(qProj(x).reshaped(b, t, heads, headDim)).transposed(0, 2, 1, 3)
        let scale = Float(1 / Double(headDim).squareRoot())
        let out = decoderAttention(q, keys, values, scale: scale, causal: false, verifying: verifying)
        return oProj(out.transposed(0, 2, 1, 3).reshaped(b, t, -1))
    }
}

/// One decoder layer's cache: self-attention keys and values so far, and the encoder's.
final class CohereLayerCache {
    var keys: MLXArray?
    var values: MLXArray?
    func trim(to count: Int) {
        keys = keys?[.ellipsis, ..<count, 0...]
        values = values?[.ellipsis, ..<count, 0...]
    }

    let crossKeys: MLXArray
    let crossValues: MLXArray
    init(cross: (MLXArray, MLXArray)) { (crossKeys, crossValues) = cross }
}

final class CohereDecoderLayer: Module {
    @ModuleInfo(key: "input_layernorm") var inputNorm: RMSNorm
    @ModuleInfo(key: "self_attn") var selfAttention: CohereDecoderSelfAttention
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionNorm: RMSNorm
    @ModuleInfo(key: "encoder_attn") var crossAttention: CohereDecoderCrossAttention
    @ModuleInfo(key: "final_layernorm") var finalNorm: RMSNorm
    @ModuleInfo(key: "mlp") var mlp: CohereSwiGLU

    init(_ c: CohereConfig) {
        _inputNorm.wrappedValue = RMSNorm(dimensions: c.decoderHidden, eps: c.decoderRmsEps)
        _selfAttention.wrappedValue = CohereDecoderSelfAttention(c)
        _postAttentionNorm.wrappedValue = RMSNorm(dimensions: c.decoderHidden, eps: c.decoderRmsEps)
        _crossAttention.wrappedValue = CohereDecoderCrossAttention(c)
        _finalNorm.wrappedValue = RMSNorm(dimensions: c.decoderHidden, eps: c.decoderRmsEps)
        _mlp.wrappedValue = CohereSwiGLU(c.decoderHidden, c.decoderIntermediate, bias: false)
    }

    func callAsFunction(_ x: MLXArray, start: Int, cache: CohereLayerCache, verifying: Bool) -> MLXArray {
        var h = x + selfAttention(inputNorm(x), start: start, cache: cache, verifying: verifying)
        h = h + crossAttention(postAttentionNorm(h), keys: cache.crossKeys, values: cache.crossValues, verifying: verifying)
        return h + mlp(finalNorm(h))
    }
}

final class CohereDecoder: Module {
    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "proj") var proj: Linear
    @ModuleInfo(key: "layers") var layers: [CohereDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(_ c: CohereConfig) {
        _embedTokens.wrappedValue = Embedding(embeddingCount: c.vocabulary, dimensions: c.decoderHidden)
        _proj.wrappedValue = Linear(c.dModel, c.decoderHidden, bias: false)
        _layers.wrappedValue = (0..<c.decoderLayers).map { _ in CohereDecoderLayer(c) }
        _norm.wrappedValue = RMSNorm(dimensions: c.decoderHidden, eps: c.decoderRmsEps)
    }
}

// MARK: Model

final class CohereModel: Module {
    let config: CohereConfig
    @ModuleInfo(key: "encoder") var encoder: CohereEncoder
    @ModuleInfo(key: "decoder") var decoder: CohereDecoder

    init(_ c: CohereConfig) {
        config = c
        _encoder.wrappedValue = CohereEncoder(c)
        _decoder.wrappedValue = CohereDecoder(c)
    }

    /// The encoder output projected to the decoder's width, and every layer's cross-attention cache.
    func encode(_ features: MLXArray) -> [CohereLayerCache] {
        let encoded = decoder.proj(encoder(features.asType(.bfloat16)))
        return decoder.layers.map { CohereLayerCache(cross: $0.crossAttention.crossKV(encoded)) }
    }

    /// Logits of the last position after `tokens` at `start`.
    func step(_ tokens: MLXArray, start: Int, cache: [CohereLayerCache], allRows: Bool = false) -> MLXArray {
        let n = tokens.dim(1)
        var h = decoder.embedTokens(tokens)
        for (layer, c) in zip(decoder.layers, cache) { h = layer(h, start: start, cache: c, verifying: allRows) }
        if allRows { return decoder.embedTokens.asLinear(decoder.norm(h))[0] }
        return decoder.embedTokens.asLinear(decoder.norm(h[0..., (n - 1)..<n, 0...]))[0, 0]
    }

    static func load(directory: URL) throws -> CohereModel {
        let config = try CohereConfig(directory: directory)
        let model = CohereModel(config)
        var weights: [String: MLXArray] = [:]
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
        for file in files {
            for (key, value) in try MLX.loadArrays(url: file) where !key.hasSuffix("num_batches_tracked") {
                // Skip alignment/word-boundary heads; strip "model." prefix from mlx-community checkpoint.
                guard key.hasPrefix("model.") else { continue }
                let stripped = String(key.dropFirst("model.".count))
                // Squeeze kernel-1 pointwise Conv1d weights [out, 1, in] -> [out, in] for Linear.
                if (stripped.hasSuffix(".pointwise_conv1.weight") || stripped.hasSuffix(".pointwise_conv2.weight")),
                   value.ndim == 3, value.dim(1) == 1 {
                    weights[stripped] = value.squeezed(axis: 1)
                } else {
                    weights[stripped] = value
                }
            }
        }
        quantize(model: model) { path, _ in
            weights["\(path).scales"] != nil ? (config.groupSize, config.bits, .affine) : nil
        }
        try model.update(parameters: ModuleParameters.unflattened(weights), verify: [.all])
        // Quantize the 451 MiB of unquantized BF16 pointwise_conv Linear layers to 8-bit in-place (~225 MiB saved).
        quantize(model: model) { path, _ in
            (path.hasSuffix(".pointwise_conv1") || path.hasSuffix(".pointwise_conv2")) && weights["\(path).scales"] == nil
                ? (config.groupSize, config.bits, .affine) : nil
        }
        for layer in model.encoder.layers { layer.conv.foldBatchNorm() }
        eval(model)
        eval(model.encoder.layers.compactMap { $0.conv.foldedWeight } + model.encoder.layers.compactMap { $0.conv.foldedBias })
        return model
    }
}

// MARK: Tokenizer

/// Hugging Face `tokenizer.json` vocabulary: enough to build the Transcribe 2 decoder prompt and
/// decode generated token ids into UTF-8 text.
struct CohereTokenizer {
    let pieces: [String]
    let special: Set<Int>
    let ids: [String: Int]

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int], !vocab.isEmpty else {
            throw WorkerError("The Cohere tokenizer.json has no vocabulary.")
        }
        var maxID = vocab.values.max() ?? 0
        var specialSet: Set<Int> = []
        var added: [(Int, String)] = []
        if let addedTokens = root["added_tokens"] as? [[String: Any]] {
            for item in addedTokens {
                guard let id = item["id"] as? Int, let content = item["content"] as? String else { continue }
                maxID = max(maxID, id)
                added.append((id, content))
                if item["special"] as? Bool == true { specialSet.insert(id) }
            }
        }
        var pieces = [String](repeating: "", count: maxID + 1)
        var ids = vocab
        for (piece, id) in vocab where id >= 0 && id < pieces.count { pieces[id] = piece }
        for (id, content) in added where id >= 0 && id < pieces.count {
            pieces[id] = content
            ids[content] = id
        }
        self.pieces = pieces
        self.special = specialSet
        self.ids = ids
    }

    func id(_ piece: String) throws -> Int {
        guard let id = ids[piece] else { throw WorkerError("The Cohere tokenizer has no \(piece).") }
        return id
    }

    /// transformers' CohereAsrV2Processor prompt_template:
    /// ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|{transcript_mode}|>", "<|{language}|>"]
    /// where `language` is one of the 14 supported codes or `nil` ("unklang") for automatic detection.
    func prompt(language: String?, transcriptMode: String = "clean") throws -> [Int] {
        let langToken: String
        if let language, CohereTranscriber.languages.contains(language) {
            langToken = "<|\(language)|>"
        } else {
            langToken = "<|unklang|>"
        }
        return try ["▁", "<|startofcontext|>", "<|startoftranscript|>", "<|pnc|>", "<|\(transcriptMode)|>", langToken].map(id)
    }

    /// Text of generated ids without special tokens (byte pieces joined as UTF-8).
    func decode(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        for t in tokens where t >= 0 && t < pieces.count && !special.contains(t) {
            let piece = pieces[t]
            if piece.hasPrefix("<0x"), piece.hasSuffix(">"),
               let b = UInt8(piece.dropFirst(3).dropLast(), radix: 16) {
                bytes.append(b)
            } else {
                bytes += Array(piece.replacingOccurrences(of: "▁", with: " ").utf8)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

// MARK: Transcription

/// Token estimate for choosing screen-context terms without Whisper's tokenizer (Cohere has no
/// prompt; the terms only go to the cleanup model's reference list): one token per three
/// characters, about Whisper's rate on English text.
struct EstimatedTokens: TokenCounter {
    func tokenCount(_ text: Scalars) -> Int { (text.count + 2) / 3 }
}

/// Greedy transcription with Cohere Transcribe 2. Supports explicit language codes or automatic
/// language detection ("auto" / empty -> <|unklang|>); recordings over 30 s are split at their
/// quietest 0.1 s in the last 5 s before each 35 s boundary, as transformers' feature extractor does.
final class CohereTranscriber {
    static let languages = SpeechRouting.cohereLanguages
    let model: CohereModel
    let tokenizer: CohereTokenizer
    let endOfText: Int
    private let loadedRevision: String
    private var warmingUp = true
    private(set) var verifiesExactly = false

    struct Result {
        var text: String
        var encodeSeconds = 0.0
        var decodeSeconds = 0.0
        var tokens = 0
        var chunks = 0
        var tokenIDs: [[Int]] = []
        var verified = 0
        var guarded = 0
        var accepted = 0
    }

    init(directory: URL) throws {
        loadedRevision = directory.lastPathComponent
        model = try CohereModel.load(directory: directory)
        tokenizer = try CohereTokenizer(url: directory.appendingPathComponent("tokenizer.json"))
        endOfText = try tokenizer.id("<|endoftext|>")
        // Warm up: Metal builds its pipelines on first use (about a second of speech).
        _ = transcribe((0..<16000).map { Float(sin(Double($0) * 0.05)) * 0.1 }, language: "en")
        warmingUp = false
    }

    /// Reuse the warm-up encoder. Exercise multiple attention tiles, then
    /// overwrite a rejected suffix and compare the next logits as well.
    private func checkVerification(_ encoded: [CohereLayerCache], prompt: [Int]) -> Bool {
        func primed() -> [CohereLayerCache] {
            let cache = encoded.map { CohereLayerCache(cross: ($0.crossKeys, $0.crossValues)) }
            eval(model.step(MLXArray(prompt.map(Int32.init)).reshaped(1, -1), start: 0, cache: cache))
            return cache
        }
        let serial = primed(), parallel = primed()
        let tokens = (1...13).map(Int32.init)
        let rows = model.step(MLXArray(tokens).reshaped(1, -1), start: prompt.count, cache: parallel, allRows: true)
        RowExact.evaluate([rows])
        for (i, token) in tokens.enumerated() {
            let step = model.step(MLXArray([token]).reshaped(1, 1), start: prompt.count + i, cache: serial)
            guard arrayEqual(step, rows[i]).item(Bool.self) else { return false }
        }
        let position = prompt.count + 5
        for layer in parallel + serial { layer.trim(to: position) }
        let retry = MLXArray([Int32(42)]).reshaped(1, 1)
        return arrayEqual(model.step(retry, start: position, cache: parallel),
                          model.step(retry, start: position, cache: serial)).item(Bool.self)
    }

    /// Encode raw 16 kHz mono samples into 80 ms frames at the selected model's width.
    func encodeFrames(_ samples: [Float]) -> MLXArray? {
        guard let features = CohereFeatures.compute(samples) else { return nil }
        return model.encoder(features.asType(.bfloat16))[0]
    }

    /// Chunk boundaries for long audio: transformers' _split_audio_chunks_energy.
    static func chunks(_ count: Int, energy: (Int, Int) -> Float) -> [Range<Int>] {
        let rate = 16000, size = 35 * rate, context = 5 * rate, window = 1600
        guard count > 30 * rate else { return [0..<count] }
        var result: [Range<Int>] = []
        var start = 0
        while start < count {
            if start + size >= count { result.append(start..<count); break }
            let from = start + size - context, to = start + size
            var split = (from + to) / 2
            if to - from > window {
                var lowest = Float.infinity
                var i = 0
                while i < to - from - window {
                    let e = energy(from + i, from + i + window)
                    if e < lowest { lowest = e; split = from + i }
                    i += window
                }
            }
            split = max(start + 1, min(split, count))
            result.append(start..<split)
            start = split
        }
        return result
    }

    func transcribe(_ audio: [Float], language: String) -> Result {
        // Only an explicit interruption returns nil; ordinary transcription cannot cancel.
        transcribe(audio, language: language, interrupted: { false })!
    }

    func transcribe(_ audio: [Float], language: String, draft: [[Int]] = [], interrupted: () -> Bool) -> Result? {
        guard !interrupted() else { return nil }
        let ranges = CohereTranscriber.chunks(audio.count) { a, b in
            var sum: Float = 0
            for i in a..<b { sum += audio[i] * audio[i] }
            return (sum / Float(b - a)).squareRoot()
        }
        var result = Result(text: "", chunks: ranges.count)
        var texts: [String] = []
        for (index, range) in ranges.enumerated() {
            let previous = index < draft.count ? draft[index] : []
            guard let part = transcribeChunk(Array(audio[range]), language: language, draft: previous, interrupted: interrupted) else { return nil }
            if !warmingUp {
                ReviewTrace.record("cohereChunk", ["model": "cohere-transcribe", "revision": loadedRevision, "location": "local",
                    "output": part.text, "language": language, "relativeStartSample": range.lowerBound,
                    "relativeEndSample": range.upperBound, "outputMeaning": "exact decoded chunk before trim and joining",
                    "audioRange": "relative to this call; absolute live-window offset unavailable"])
            }
            result.encodeSeconds += part.encodeSeconds
            result.decodeSeconds += part.decodeSeconds
            result.tokens += part.tokens
            result.tokenIDs.append(part.tokenIDs.first ?? [])
            result.verified += part.verified
            result.guarded += part.guarded
            result.accepted += part.accepted
            let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { texts.append(text) }
        }
        result.text = texts.joined(separator: " ")
        return result
    }

    private func transcribeChunk(_ audio: [Float], language: String, draft: [Int], interrupted: () -> Bool) -> Result? {
        guard !interrupted() else { return nil }
        let started = DispatchTime.now().uptimeNanoseconds
        func elapsed(_ since: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - since) / 1e9 }
        let langArg: String? = (language.isEmpty || language == "auto") ? nil : language
        guard let features = CohereFeatures.compute(audio), let prompt = try? tokenizer.prompt(language: langArg) else {
            return Result(text: "")
        }
        guard !interrupted() else { return nil }
        let cache = model.encode(features)
        eval(cache.flatMap { [$0.crossKeys, $0.crossValues] })
        guard !interrupted() else { return nil }
        if warmingUp { verifiesExactly = checkVerification(cache, prompt: prompt) }
        let encodeSeconds = elapsed(started)
        let decodeStarted = DispatchTime.now().uptimeNanoseconds
        // Up to 12 tokens per second of audio (speech is 3–6) plus room for short clips.
        let limit = min(model.config.maxSequence - prompt.count, 24 + audio.count * 12 / 16000)
        var position = prompt.count
        var y = argMax(model.step(MLXArray(prompt.map(Int32.init)).reshaped(1, -1), start: 0, cache: cache), axis: -1)
        var out: [Int] = []
        var verified = 0, guarded = 0
        // Keep both attention operations on the same vector kernel as serial
        // decoding. The prompt above must retain its original kernel selection.
        let width = 64
        let end = verifiesExactly ? min(limit, draft.count) : 0
        while end - out.count >= 4 && position + width < RowExact.keyLimit {
            guard !interrupted() else { return nil }
            let token = y.item(Int.self)
            guard token != endOfText, token == draft[out.count] else { break }
            let inputs = Array(draft[out.count..<min(end, out.count + width)])
            let logits = model.step(MLXArray(inputs.map(Int32.init)).reshaped(1, -1), start: position, cache: cache, allRows: true)
            let choices = argMax(logits, axis: -1)
            // Exclude the winning index, not its value. Equal maxima have zero margin.
            let others = putAlong(logits, choices.expandedDimensions(axis: 1),
                                  values: MLXArray(-Float.infinity).asType(logits.dtype), axis: -1)
            let margins = logits.max(axis: -1).asType(.float32) - others.max(axis: -1).asType(.float32)
            RowExact.evaluate([choices, margins])
            let prefix = PreviousPass.prefix(inputs: inputs, choices: choices.asArray(Int32.self).map(Int.init),
                                             margins: margins.asArray(Float.self), eos: endOfText)
            verified += inputs.count
            out += inputs.prefix(prefix.kept)
            position += prefix.kept
            if prefix.kept < inputs.count { for layer in cache { layer.trim(to: position) } }
            if let next = prefix.next {
                y = MLXArray(Int32(next))
                if prefix.kept < inputs.count { break }
            } else {
                guarded += 1
                let retry = inputs[prefix.kept]
                out.append(retry)
                y = argMax(model.step(MLXArray([Int32(retry)]).reshaped(1, 1), start: position, cache: cache), axis: -1)
                position += 1
            }
        }
        let accepted = out.count
        while out.count < limit {
            guard !interrupted() else { return nil }
            let next = argMax(model.step(y.reshaped(1, 1), start: position, cache: cache), axis: -1)
            asyncEval(next)
            position += 1
            let token = y.item(Int.self)
            if token == endOfText { break }
            out.append(token)
            y = next
        }
        return Result(text: tokenizer.decode(out), encodeSeconds: encodeSeconds, decodeSeconds: elapsed(decodeStarted),
                      tokens: out.count, tokenIDs: [out], verified: verified, guarded: guarded, accepted: accepted)
    }

    /// Teacher-force candidate token sequences against the audio's encoder cross-KV cache and return
    /// each candidate's sum log-probability (for acoustic Dictionary disambiguation).
    func scoreCandidates(prefix: [Int], candidates: [[Int]], crossCache: [CohereLayerCache]) -> [Float] {
        guard !prefix.isEmpty, !candidates.isEmpty else { return [] }
        return candidates.map { cand in
            guard !cand.isEmpty else { return -.infinity }
            // Fresh self-attention KV cache per candidate; reuse the audio's cross-attention KV.
            let cache = crossCache.map { CohereLayerCache(cross: ($0.crossKeys, $0.crossValues)) }
            var logProb: Float = 0
            // Prefill prefix and get logits for cand[0], then step through cand[1...].
            var logits = model.step(MLXArray(prefix.map(Int32.init)).reshaped(1, -1), start: 0, cache: cache)
            for (i, tok) in cand.enumerated() {
                let lp = logits - logSumExp(logits, axis: -1)
                let score = lp[tok]
                if i + 1 < cand.count {
                    let nextLogits = model.step(MLXArray([Int32(tok)]).reshaped(1, 1), start: prefix.count + i, cache: cache)
                    asyncEval(score, nextLogits)
                    logProb += score.item(Float.self)
                    logits = nextLogits
                } else {
                    logProb += score.item(Float.self)
                }
            }
            return logProb
        }
    }
}
