import Foundation
import Metal

/// Where a decoder layer's weights are.
struct DecoderLayer {
    /// Self-attention (q | k | v, out), cross-attention (q, out), then the MLP (gate | up, down).
    let w: Group
    let inputNorm, crossNorm, mlpNorm, queryNorm, keyNorm, crossQueryNorm: Ref

    /// Where each matrix starts in the group, in weights.
    static let selfOut = Size.qkv * Size.DD, query = selfOut + Size.DD * Size.DD, crossOut = query + Size.DD * Size.DD
    static let up = crossOut + Size.DD * Size.DD, down = up + 2 * Size.decF * Size.DD
    /// A layer's share of the self-attention cache and of the cross-attention keys and values, in bytes.
    static let cacheBytes = Size.kvHeads * Size.maxLength * 2 * Size.headDim * 2
    static let crossBytes = Size.heads * Size.maxT * 2 * Size.headDim * 2

    init(_ at: (String) -> Ref) {
        w = (at("w.q"), at("w.sb"))
        (inputNorm, crossNorm, mlpNorm) = (at("input_layernorm"), at("post_attention_layernorm"), at("final_layernorm"))
        (queryNorm, keyNorm, crossQueryNorm) = (at("self.qn"), at("self.kn"), at("cross.qn"))
    }
}

/// A serial step's matrix-vector products. The step's dispatches read their threadgroup counts from a buffer
/// (`arm`), which the GPU zeroes at the end of the text, so steps queued past it launch nothing.
struct Products {
    enum Slot: Int, CaseIterable { case qkv, selfAttention, selfOut, query, crossAttention, crossOut, up, down, head, next }
    struct Product {
        let pipeline: MTLComputePipelineState
        let N: Int, K: Int
        /// The matrix's start in its group, in weights.
        let at: Int
        let slot: Slot
        let groups: Int
    }

    let qkv, selfOut, query, crossOut, up, down, head: Product

    init(_ gpu: GPU) throws {
        let DD = Size.DD
        /// `rows`: output rows per simdgroup (8 simdgroups per threadgroup).
        func product(_ slot: Slot, N: Int, K: Int, at: Int, _ epilogue: Epilogue, norm: Bool = false, rows: Int = 4) throws -> Product {
            Product(pipeline: try gpu.pipeline("gemv_q8_r\(rows)", epilogue, norm: norm), N: N, K: K, at: at, slot: slot, groups: N / (8 * rows))
        }
        qkv = try product(.qkv, N: Size.qkv, K: DD, at: 0, .store, norm: true)
        selfOut = try product(.selfOut, N: DD, K: DD, at: DecoderLayer.selfOut, .residual)
        query = try product(.query, N: DD, K: DD, at: DecoderLayer.query, .store, norm: true)
        crossOut = try product(.crossOut, N: DD, K: DD, at: DecoderLayer.crossOut, .residual)
        up = try product(.up, N: Size.decF, K: DD, at: DecoderLayer.up, .swiglu, norm: true, rows: 2)
        down = try product(.down, N: DD, K: Size.decF, at: DecoderLayer.down, .residual)
        head = try product(.head, N: Size.vocab, K: DD, at: 0, .argmax, norm: true)
    }

    /// Writes every dispatch's threadgroup counts (width, 1, 1) before a run of serial steps.
    func arm(_ sizes: Ref) {
        var widths = [Int](repeating: 1, count: Slot.allCases.count)  // `next` is one threadgroup
        for product in [qkv, selfOut, query, crossOut, up, down, head] { widths[product.slot.rawValue] = product.groups }
        for attention in [Slot.selfAttention, .crossAttention] { widths[attention.rawValue] = Size.heads }
        let counts = sizes.pointer.assumingMemoryBound(to: UInt32.self)
        for (slot, width) in widths.enumerated() { (counts[slot * 3], counts[slot * 3 + 1], counts[slot * 3 + 2]) = (UInt32(width), 1, 1) }
    }
}

extension Engine {
    private var embedding: Group { (model.ref("dec.embed.q"), model.ref("dec.embed.sb")) }

    /// The decoder over tokens[start..<(start + count)] (the prompt, a draft, or a candidate continuation),
    /// a batch of rows at a time. Fills the self-attention cache and runs the output head / `dec_verify`
    /// only for rows at or after `headFrom`.
    func encodeRows(_ pass: Pass, from start: Int = 0, count: Int, keys: Int, headFrom: Int = 0, needScore: Bool = false,
                    tokBuf: Ref? = nil, stateSlot: Int = 0, verdictBase: Int = -1) {
        guard count > 0 else { return }
        let k = kernels, m = multiplies, DD = Size.DD, rope = model.ref("dec.rope"), embedding = embedding
        let states = rowStates.pointer.assumingMemoryBound(to: Int32.self)
        let tRef = tokBuf ?? tokens
        let end = start + count
        for (batchIdx, first) in stride(from: start, to: end, by: Engine.verifyRows).enumerated() {
            let batch = stateSlot + batchIdx
            let rows = min(Engine.verifyRows, end - first), M = Int32(rows), st = rowStates + batch * 16
            (states[batch * 4], states[batch * 4 + 1]) = (Int32(first + rows - 1), 0)
            (states[batch * 4 + 2], states[batch * 4 + 3]) = (Int32(Size.maxLength), Int32(model.eos))
            pass.run(k.embed, [embedding.q, embedding.sb, tRef, dx, st], M, groups: (1, rows, 1), threads: 256)
            for (index, l) in decoder.enumerated() {
                let cache = cache + index * DecoderLayer.cacheBytes, kv = crossKV + index * DecoderLayer.crossBytes
                // Self-attention.
                rmsnorm(pass, dx, l.inputNorm, dxn, rows: rows, width: DD)
                multiply(pass, m.rowQKV, l.w, at: 0, x: dxn, out: dqkv, rows: rows)
                pass.run(k.prepare, [dqkv, l.queryNorm, l.keyNorm, rope, cache, st], (M, Size.eps), groups: (Size.heads + Size.kvHeads, rows, 1), threads: 32)
                pass.run(k.selfAttention, [dqkv, cache, dattn, st], M, groups: (Size.heads, rows, 1), threads: 128)
                multiply(pass, m.rowOut, l.w, at: DecoderLayer.selfOut, x: dattn, out: dx, rows: rows)
                // Cross-attention.
                rmsnorm(pass, dx, l.crossNorm, dxn, rows: rows, width: DD)
                multiply(pass, m.rowQuery, l.w, at: DecoderLayer.query, x: dxn, out: dq, rows: rows)
                pass.run(k.crossAttention, [dq, l.crossQueryNorm, kv, dattn, st], (Int32(keys), Int32(Size.maxT), Size.eps), groups: (Size.heads, rows, 1), threads: 256)
                multiply(pass, m.rowOut, l.w, at: DecoderLayer.crossOut, x: dattn, out: dx, rows: rows)
                // MLP.
                rmsnorm(pass, dx, l.mlpNorm, dxn, rows: rows, width: DD)
                multiply(pass, m.rowUp, l.w, at: DecoderLayer.up, x: dxn, out: dh, rows: rows)
                multiply(pass, m.rowDown, l.w, at: DecoderLayer.down, x: dh, out: dx, rows: rows)
            }
            let hStart = max(first, headFrom)
            let hRows = (first + rows) - hStart
            if hRows > 0 {
                let hOff = hStart - first
                rmsnorm(pass, dx + hOff * DD * 4, model.ref("dec.norm"), dxn, rows: hRows, width: DD)
                multiply(pass, m.head, embedding, at: 0, x: dxn, out: tail, rows: hRows)
                let vBase: Int32 = verdictBase >= 0 ? Int32(verdictBase + (hStart - max(start, headFrom))) : -1
                pass.run(k.verify, [tail, verdicts, tRef, st], (Int32(hRows), Int32(needScore ? 1 : 0), vBase), groups: (hRows, 1, 1), threads: 256)
            }
        }
    }

    /// One serial step: the token at the GPU's position in, the next token out (see `DecState` in Kernels.metal).
    func encodeStep(_ pass: Pass, keys: Int) {
        let k = kernels, p = products, rope = model.ref("dec.rope"), embedding = embedding
        func size(_ slot: Products.Slot) -> Ref { sizes + slot.rawValue * 12 }
        func product(_ product: Products.Product, _ group: Group, x: Ref, norm: Ref? = nil, out: Ref) {
            pass.run(product.pipeline, [group.q + product.at, group.sb + product.at / 16, x, norm ?? group.q, out, state],
                     (Int32(product.N), Int32(product.K), Size.eps), sizes: size(product.slot), threads: 256)
        }
        for (index, l) in decoder.enumerated() {
            let cache = cache + index * DecoderLayer.cacheBytes, kv = crossKV + index * DecoderLayer.crossBytes
            product(p.qkv, l.w, x: dx, norm: l.inputNorm, out: dqkv)
            pass.run(k.selfAttentionOne, [dqkv, l.queryNorm, l.keyNorm, rope, cache, dattn, state], Size.eps, sizes: size(.selfAttention), threads: 256)
            product(p.selfOut, l.w, x: dattn, out: dx)
            product(p.query, l.w, x: dx, norm: l.crossNorm, out: dq)
            pass.run(k.crossAttention, [dq, l.crossQueryNorm, kv, dattn, state], (Int32(keys), Int32(Size.maxT), Size.eps), sizes: size(.crossAttention), threads: 256)
            product(p.crossOut, l.w, x: dattn, out: dx)
            product(p.up, l.w, x: dx, norm: l.mlpNorm, out: dh)
            product(p.down, l.w, x: dh, out: dx)
        }
        product(p.head, embedding, x: dx, norm: model.ref("dec.norm"), out: pairs)
        pass.run(k.next, [pairs, tokens, state, embedding.q, embedding.sb, dx, sizes], (Int32(p.head.groups), Int32(Products.Slot.allCases.count)),
                 sizes: size(.next), threads: 256)
    }
}
