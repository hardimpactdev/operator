import Foundation
import Metal

/// The pipelines of the kernels that take no epilogue.
struct Kernels {
    let unpack, rmsnorm, melFrames, melStats, subConv0, subDepthwise, queryKeyNorm, attention, depthwise, crossKV: MTLComputePipelineState
    let embed, prepare, selfAttention, selfAttentionOne, crossAttention, next, snapshot, verify: MTLComputePipelineState

    init(_ gpu: GPU) throws {
        unpack = try gpu.pipeline("unpack_q8")
        rmsnorm = try gpu.pipeline("rmsnorm_rows")
        melFrames = try gpu.pipeline("mel_frames")
        melStats = try gpu.pipeline("mel_stats")
        subConv0 = try gpu.pipeline("sub_conv0")
        subDepthwise = try gpu.pipeline("sub_dw")
        queryKeyNorm = try gpu.pipeline("enc_qk_norm_rope")
        attention = try gpu.pipeline("attn_enc")
        depthwise = try gpu.pipeline("dwconv_silu")
        crossKV = try gpu.pipeline("cross_kv_norm_transpose")
        embed = try gpu.pipeline("dec_embed")
        prepare = try gpu.pipeline("dec_prep")
        selfAttention = try gpu.pipeline("dec_self_attn")
        selfAttentionOne = try gpu.pipeline("dec_self_attn_one")
        crossAttention = try gpu.pipeline("dec_cross_attn")
        next = try gpu.pipeline("dec_next")
        snapshot = try gpu.pipeline("dec_snapshot")
        verify = try gpu.pipeline("dec_verify")
    }
}

/// A sequence multiply of one shape, Y[rows, N] = X[rows, K] · W[N, K]ᵀ, with its pipeline per row count.
struct Multiply {
    /// `split` > 1: the pipeline writes that many partial sums over slices of K, and `join` adds them (split-K).
    typealias Tile = (pipeline: MTLComputePipelineState, rows: Int, columns: Int, threads: Int, split: Int, join: MTLComputePipelineState?)
    let N: Int, K: Int
    /// Rows of the matrix: a paired epilogue reads two rows per output.
    let rows: Int
    /// Round the unpacked weights to bf16, as MLX's sequence multiply does (`unpack_q8`).
    let bf16: Bool
    let outElemBytes: Int
    private let tiles: [(upTo: Int, tile: Tile)]
    private let q8Pipes: [MTLComputePipelineState]
    let q8Stripes: Int

    init(_ gpu: GPU, N: Int, K: Int, _ epilogue: Epilogue, bias: Bool = false, bf16: Bool = true) throws {
        self.N = N
        self.K = K
        self.bf16 = bf16
        self.outElemBytes = (epilogue == .residual || epilogue == .residualBF16 || epilogue == .float) ? 4 : 2
        let paired = epilogue == .swiglu || epilogue == .glu
        rows = paired ? 2 * N : N
        // Few rows against a long K, or a paired K of this size, leave the GPU idle: split K in two.
        let splits = K == Size.F || epilogue == .glu
        tiles = try [50, 110, 2000, Int.max].map { upTo in
            if splits, upTo <= 110 {
                return (upTo, (try gpu.pipeline("gemm_part_16x64_4", epilogue), 16, 64, 128, 2, try gpu.pipeline("gemm_join", epilogue, bias: bias)))
            }
            let (rows, columns, simdgroups) = Multiply.tile(N: N, K: K, paired: paired, rows: upTo)
            return (upTo, (try gpu.pipeline("gemm_\(rows)x\(columns)_\(simdgroups)", epilogue, bias: bias), rows, columns, 32 * simdgroups, 1, nil))
        }
        let stripes = (!paired && N <= 1280 && K >= 1024) ? 8 : 4
        q8Stripes = stripes
        let pVal = paired ? 2 : 1
        q8Pipes = try (1...4).map { t in try gpu.pipeline("q8_gemm_\(stripes)_\(t)_\(pVal)", epilogue, bias: bias) }
    }

    func q8Pipeline(tileRows: Int) -> MTLComputePipelineState { q8Pipes[tileRows - 1] }

    func tile(rows: Int) -> Tile { tiles.first { rows <= $0.upTo }!.tile }

    /// The tile (rows, columns, simdgroups) per shape and row count, tuned on an M4 Max: small tiles keep the GPU
    /// busy when there are few rows, and the subsampler's thousands of rows take a large one.
    private static func tile(N: Int, K: Int, paired: Bool, rows M: Int) -> (Int, Int, Int) {
        if N == 256 { return M <= 2000 ? (16, 32, 4) : (64, 64, 8) }
        if M <= 50 || K == Size.DD || K == Size.decF { return (8, 32, 2) }
        return N == Size.D ? (16, 32, 4) : (16, 32, 2)
    }
}

/// Every multiply shape of the encoder and of the decoder's verification rows.
struct Multiplies {
    let subPointwise, subOut, up, down, qkv, attentionOut, convIn, convOut, bridge, crossKV: Multiply
    let rowQKV, rowOut, rowQuery, rowUp, rowDown, head: Multiply

    init(_ gpu: GPU) throws {
        let D = Size.D, F = Size.F, DD = Size.DD
        // MLX computes in bf16. The encoder copies two of its roundings: the residual stream (`.residualBF16`) and
        // the unpacked weights (`bf16`). 128 of 131 corpus clips then match MLX's tokens, against 124 without.
        // The decoder's rows stay exact, like the serial steps (MLX multiplies both with unrounded weights).
        subPointwise = try Multiply(gpu, N: 256, K: 256, .silu, bias: true)
        subOut = try Multiply(gpu, N: D, K: 4096, .float, bias: true)
        up = try Multiply(gpu, N: F, K: D, .swiglu, bias: true)
        down = try Multiply(gpu, N: D, K: F, .residualBF16, bias: true)
        qkv = try Multiply(gpu, N: 3 * D, K: D, .store)
        attentionOut = try Multiply(gpu, N: D, K: D, .residualBF16, bias: true)
        convIn = try Multiply(gpu, N: D, K: D, .glu, bias: true)
        convOut = try Multiply(gpu, N: D, K: D, .residualBF16, bias: true)
        bridge = try Multiply(gpu, N: DD, K: D, .store)
        crossKV = try Multiply(gpu, N: Size.decLayers * 2 * DD, K: DD, .store)
        rowQKV = try Multiply(gpu, N: Size.qkv, K: DD, .store, bf16: false)
        rowOut = try Multiply(gpu, N: DD, K: DD, .residual, bf16: false)
        rowQuery = try Multiply(gpu, N: DD, K: DD, .store, bf16: false)
        rowUp = try Multiply(gpu, N: Size.decF, K: DD, .swiglu, bf16: false)
        rowDown = try Multiply(gpu, N: DD, K: Size.decF, .residual, bf16: false)
        head = try Multiply(gpu, N: Size.vocab, K: DD, .float, bf16: false)
    }
}

/// An 8-bit group: matrices one after another, with their scale and bias pairs.
typealias Group = (q: Ref, sb: Ref)

/// Where an encoder layer's weights are.
struct EncoderLayer {
    /// Feed-forward 1 (gate | up, down) and attention (q | k | v, out); feed-forward 2 (gate | up, down); the
    /// convolution module's two pointwise matrices.
    let a, b, convIn, convOut: Group
    let norm1, normAttention, normConv, norm2: Ref
    let upBias1, downBias1, upBias2, downBias2, outBias, queryNorm, keyNorm: Ref
    let convInBias, taps, tapsBias, convOutBias: Ref

    /// Where the matrices after a group's first start, in weights.
    static let down = 2 * Size.F * Size.D, qkv = down + Size.D * Size.F, out = qkv + 3 * Size.D * Size.D

    init(_ at: (String) -> Ref) {
        a = (at("a.q"), at("a.sb"))
        b = (at("b.q"), at("b.sb"))
        (norm1, normAttention, normConv, norm2) = (at("norm_feed_forward1"), at("norm_self_att"), at("norm_conv"), at("norm_feed_forward2"))
        (upBias1, downBias1, upBias2, downBias2) = (at("ff1.gu.b"), at("ff1.down.b"), at("ff2.gu.b"), at("ff2.down.b"))
        (outBias, queryNorm, keyNorm) = (at("attn.o.b"), at("attn.qn"), at("attn.kn"))
        convIn = (at("conv.pw1.q"), at("conv.pw1.sb"))
        convOut = (at("conv.pw2.q"), at("conv.pw2.sb"))
        (convInBias, taps, tapsBias, convOutBias) = (at("conv.pw1.b"), at("conv.dw.w"), at("conv.dw.b"), at("conv.pw2.b"))
    }
}

extension Engine {
    func multiply(_ pass: Pass, _ m: Multiply, x: Ref, weights: Ref, bias: Ref? = nil, out: Ref, rows: Int, scale: Float = 1) {
        let tile = m.tile(rows: rows), parameters = (Int32(rows), Int32(m.N), Int32(m.K), scale, Int32(tile.split))
        let groups = ((m.N + tile.columns - 1) / tile.columns, (rows + tile.rows - 1) / tile.rows, tile.split)
        guard let join = tile.join else {
            return pass.run(tile.pipeline, [x, weights, bias ?? weights, out], parameters, groups: groups, threads: tile.threads)
        }
        pass.run(tile.pipeline, [x, weights, tail], parameters, groups: groups, threads: tile.threads)
        pass.run(join, [tail, bias ?? weights, out], parameters, groups: ((m.N / 4 + 255) / 256, rows, 1), threads: 256)
    }

    /// A multiply by the 8-bit matrix that starts at weight `at` of a group. For up to 176 rows, a fused
    /// 8-bit GEMM reads quantized weights directly into simdgroup fragments (eliminating the `unpack_q8`
    /// write+read round-trip); larger matrices unpack to fp16 and use `matmul2d`.
    func multiply(_ pass: Pass, _ m: Multiply, _ group: Group, at: Int, x: Ref, bias: Ref? = nil, out: Ref, rows: Int, scale: Float = 1) {
        if rows <= 176 {
            let roundBF16: Int32 = m.bf16 ? 1 : 0
            let threads = m.q8Stripes * 32
            let wRef = group.q + at, sbRef = group.sb + at / 16, bRef = bias ?? wRef
            let elemBytes = m.outElemBytes
            let full32 = rows / 32 * 32
            if full32 > 0 {
                let params = (Int32(full32), Int32(m.N), Int32(m.K), scale, roundBF16)
                pass.run(m.q8Pipeline(tileRows: 4), [x, wRef, sbRef, bRef, out], params, groups: (m.N / 8, full32 / 32, 1), threads: threads)
            }
            let rest = rows - full32
            if rest > 0 {
                let t = (rest + 7) / 8
                let params = (Int32(rest), Int32(m.N), Int32(m.K), scale, roundBF16)
                pass.run(m.q8Pipeline(tileRows: t), [x + full32 * m.K * 2, wRef, sbRef, bRef, out + full32 * m.N * elemBytes],
                         params, groups: (m.N / 8, 1, 1), threads: threads)
            }
            return
        }
        let count = m.rows * m.K / 4
        pass.run(kernels.unpack, [group.q + at, group.sb + at / 16, unpacked], (Int32(count), Int32(m.bf16 ? 1 : 0)), groups: ((count + 255) / 256, 1, 1), threads: 256)
        multiply(pass, m, x: x, weights: unpacked, bias: bias, out: out, rows: rows, scale: scale)
    }

    func rmsnorm(_ pass: Pass, _ x: Ref, _ weight: Ref, _ out: Ref, rows: Int, width: Int) {
        pass.run(kernels.rmsnorm, [x, weight, out], (Int32(width), Size.eps), groups: (rows, 1, 1), threads: 64)
    }

    /// The encoder for the samples in `audio`: log-mel features, the subsampler and the Conformer layers. Then every
    /// decoder layer's cross-attention keys and values, into `crossKV`. Returns the number of encoder frames.
    func encodeEncoder(_ pass: Pass, samples: Int) -> Int {
        let k = kernels, m = multiplies, D = Size.D, w = model.ref
        let T = samples / Size.hop, T1 = (T - 1) / 2 + 1, T2 = (T1 - 1) / 2 + 1, T3 = (T2 - 1) / 2 + 1
        pass.run(k.melFrames, [audio, w("mel.window"), w("mel.twiddles"), w("mel.filters"), w("mel.ranges"), mel],
                 (Int32(samples), Int32(T), Float(0.97), Float(pow(2.0, -24.0))), groups: ((T + 3) / 4, 1, 1), threads: 128)
        pass.run(k.melStats, [mel, melStats], (Int32(T), Float(1e-5)), groups: (4, 1, 1), threads: 256)

        // Subsampler: three stride-2 stages. Its activations alternate between `big` and `small`.
        pass.run(k.subConv0, [mel, melStats, w("sub.conv0.w"), w("sub.conv0.b"), big], Int32(T), groups: (1, 16, T1), threads: 256)
        pass.run(k.subDepthwise, [big, w("sub.dw1.w"), w("sub.dw1.b"), small], (Int32(T1), Int32(64)), groups: (1, 8, T2), threads: 256)
        multiply(pass, m.subPointwise, x: small, weights: w("sub.pw1.w"), bias: w("sub.pw1.b"), out: big, rows: T2 * 32)
        pass.run(k.subDepthwise, [big, w("sub.dw2.w"), w("sub.dw2.b"), small], (Int32(T2), Int32(32)), groups: (1, 4, T3), threads: 256)
        multiply(pass, m.subPointwise, x: small, weights: w("sub.pw2.w"), bias: w("sub.pw2.b"), out: big, rows: T3 * 16)
        multiply(pass, m.subOut, x: big, weights: w("sub.out.w"), bias: w("sub.out.b"), out: x, rows: T3)

        let rope = w("enc.rope")
        for (index, l) in encoder.enumerated() {
            // Feed-forward 1 (half step).
            rmsnorm(pass, x, l.norm1, xn, rows: T3, width: D)
            multiply(pass, m.up, l.a, at: 0, x: xn, bias: l.upBias1, out: h, rows: T3)
            multiply(pass, m.down, l.a, at: EncoderLayer.down, x: h, bias: l.downBias1, out: x, rows: T3, scale: 0.5)
            // Self-attention.
            rmsnorm(pass, x, l.normAttention, xn, rows: T3, width: D)
            multiply(pass, m.qkv, l.a, at: EncoderLayer.qkv, x: xn, out: qkv, rows: T3)
            pass.run(k.queryKeyNorm, [qkv, l.queryNorm, l.keyNorm, rope], Size.eps, groups: (T3, 4, 1), threads: 128)
            pass.run(k.attention, [qkv, attn], Int32(T3), groups: ((T3 + 31) / 32, Size.encHeads, 1), threads: 128)
            multiply(pass, m.attentionOut, l.a, at: EncoderLayer.out, x: attn, bias: l.outBias, out: x, rows: T3)
            // Convolution module.
            rmsnorm(pass, x, l.normConv, xn, rows: T3, width: D)
            multiply(pass, m.convIn, l.convIn, at: 0, x: xn, bias: l.convInBias, out: g, rows: T3)
            pass.run(k.depthwise, [g, l.taps, l.tapsBias, g2], Int32(T3), groups: (D / 256, (T3 + 3) / 4, 1), threads: 256)
            multiply(pass, m.convOut, l.convOut, at: 0, x: g2, bias: l.convOutBias, out: x, rows: T3)
            // Feed-forward 2 (half step).
            rmsnorm(pass, x, l.norm2, xn, rows: T3, width: D)
            multiply(pass, m.up, l.b, at: 0, x: xn, bias: l.upBias2, out: h, rows: T3)
            multiply(pass, m.down, l.b, at: EncoderLayer.down, x: h, bias: l.downBias2, out: x, rows: T3, scale: 0.5)
            // The GPU starts on the first layers while the CPU encodes the rest.
            if index == 3 { pass.commit() }
        }
        rmsnorm(pass, x, w("enc.out_norm"), encoded, rows: T3, width: D)

        // Through the bridge to the decoder's width. Then one multiply by all layers' key and value projections,
        // the key norm, and the layout the decoder reads.
        multiply(pass, m.bridge, (w("dec.bridge.q"), w("dec.bridge.sb")), at: 0, x: encoded, out: xn, rows: T3)
        multiply(pass, m.crossKV, (w("dec.cross.q"), w("dec.cross.sb")), at: 0, x: xn, out: tail, rows: T3)
        pass.run(k.crossKV, [tail, w("dec.cross.kn"), crossKV], (Int32(Size.maxT), Size.eps), groups: (T3, Size.decLayers, 1), threads: 256)
        return T3
    }
}
