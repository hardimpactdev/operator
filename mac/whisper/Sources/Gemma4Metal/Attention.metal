// Split-KV flash attention: 4 splits per (query row, KV head), 128 threads per split.
// Every loaded K or V serves all four GQA heads. Running the exact same 4-way split at
// every batch size M preserves row-exactness (speculative == serial) while saturating the GPU.
template <uint D>
inline void flashSplitRow(device const bfloat4 *q, device const bfloat4 *k, device const bfloat4 *v,
                          device float4 *partOut, device float4 *partMeta, uint pos, uint split,
                          uint t, uint l, uint s, threadgroup float4 *scores, threadgroup float4 *scratch) {
    constexpr uint V = D / 4, splits = 128 / V;
    uint start = D == 256 && pos >= 512u ? pos - 511u : 0u;
    uint total = pos - start + 1u;
    uint chunk = (total + 3u) / 4u;
    uint sStart = start + split * chunk;
    uint sEnd = min(pos + 1u, sStart + chunk);
    if (sStart >= sEnd) {
        if (!t) {
            partMeta[0] = float4(-FLT_MAX);
            partMeta[1] = float4(0.f);
        }
        return;
    }
    float4 query[4][V / 32], numerator[4] = {};
    for (uint h = 0; h < 4; h++)
        for (uint i = 0; i < V / 32; i++)
            query[h][i] = float4(q[h * V + i * 32 + l]);
    float4 peak = -FLT_MAX, sum = 0;
    for (uint tile = sStart; tile < sEnd; tile += 128u) {
        uint count = min(128u, sEnd - tile);
        for (uint j = s; j < count; j += 4u) {
            uint idx = tile + j;
            uint slot = D == 256 ? (idx & 1023u) : idx;
            float4 z = 0;
#pragma unroll
            for (uint i = 0; i < V / 32; i++) {
                float4 key = float4(k[slot * 2 * V + i * 32 + l]);
                for (uint h = 0; h < 4; h++)
                    z[h] += dot(query[h][i], key);
            }
            z = simd_sum(z);
            if (!l)
                scores[j] = D == 512 ? float4(bfloat4(z)) : z;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float4 z = t < count ? scores[t] : float4(-FLT_MAX);
        float4 hi = simd_max(z);
        if (!l)
            scratch[s] = hi;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        hi = max(peak, simd_max(l < 4u ? scratch[l] : float4(-FLT_MAX)));
        float4 rescale = exp(peak - hi);
        peak = hi;
        float4 w = t < count ? exp(z - hi) : float4(0.f);
        scores[t] = w;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float4 totalW = simd_sum(w);
        if (!l)
            scratch[s] = totalW;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        sum = sum * rescale + simd_sum(l < 4u ? scratch[l] : float4(0.f));
        for (uint h = 0; h < 4; h++)
            numerator[h] *= rescale[h];
        for (uint j = t % splits; j < count; j += splits) {
            uint idx = tile + j;
            uint slot = D == 256 ? (idx & 1023u) : idx;
            float4 value = float4(v[slot * 2 * V + t / splits]);
            float4 weights = scores[j];
            for (uint h = 0; h < 4; h++)
                numerator[h] = fma(value, weights[h], numerator[h]);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    for (uint h = 0; h < 4; h++) {
        float4 n = numerator[h];
        for (uint i = splits / 2; i > 0; i /= 2)
            n += simd_shuffle_xor(n, ushort(i));
        if (t % splits == 0)
            partOut[h * V + t / splits] = n;
    }
    if (!t) {
        partMeta[0] = peak;
        partMeta[1] = sum;
    }
}

kernel void flashSplit(PARAM, device const bfloat *q, device const bfloat *k, device const bfloat *v,
                       device float4 *partials, device float4 *meta, GRID, SIMD) {
    threadgroup float4 scores[128], scratch[4];
    uint kvHead = g.x / 4u, split = g.x % 4u;
    uint V = p.k / 4u;
    ulong qBase = (ulong(g.y) * 8 + kvHead * 4) * p.k;
    ulong slotIdx = (ulong(g.y) * 2 + kvHead) * 4 + split;
    auto Q = (device const bfloat4 *)(q + qBase);
    auto K = (device const bfloat4 *)(k + kvHead * p.k);
    auto Vbuf = (device const bfloat4 *)(v + kvHead * p.k);
    auto P = partials + slotIdx * (4 * V);
    auto M = meta + slotIdx * 2;
    if (p.k == 256)
        flashSplitRow<256>(Q, K, Vbuf, P, M, p.offset + g.y, split, t, l, s, scores, scratch);
    else
        flashSplitRow<512>(Q, K, Vbuf, P, M, p.offset + g.y, split, t, l, s, scores, scratch);
}

kernel void flashReduce(PARAM, device const float4 *partials, device const float4 *meta,
                        device bfloat *out, GRID) {
    uint V = p.k / 4u;
    if (t >= V)
        return;
    uint kvHead = g.x;
    ulong baseSlot = (ulong(g.y) * 2 + kvHead) * 4;
    float4 peak[4], sum[4];
    float4 hi = -FLT_MAX;
    for (uint sp = 0; sp < 4; sp++) {
        peak[sp] = meta[(baseSlot + sp) * 2];
        sum[sp] = meta[(baseSlot + sp) * 2 + 1];
        hi = max(hi, peak[sp]);
    }
    float4 w[4], total = 0;
    for (uint sp = 0; sp < 4; sp++) {
        w[sp] = select(float4(0.f), exp(peak[sp] - hi), sum[sp] > 0.f);
        total += w[sp] * sum[sp];
    }
    ulong oBase = (ulong(g.y) * 8 + kvHead * 4) * p.k;
    auto O = (device bfloat4 *)(out + oBase);
    for (uint h = 0; h < 4; h++) {
        float4 acc = 0;
        for (uint sp = 0; sp < 4; sp++) {
            if (w[sp][h] > 0.f)
                acc = fma(partials[(baseSlot + sp) * (4 * V) + h * V + t], w[sp][h], acc);
        }
        O[h * V + t] = bfloat4(acc / total[h]);
    }
}
