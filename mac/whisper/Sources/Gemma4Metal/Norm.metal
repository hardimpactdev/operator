// RMS normalization with optional residual, layer scalar or per-layer embedding.
kernel void norm(PARAM, device const bfloat *x, device const bfloat *weight, device bfloat *y,
                 device const bfloat *scalar, GRID, SIMD) {
    uint base = g.x * p.n;
    float sum = 0;
    for (uint i = t; i < p.n; i += 256) {
        float a = float(x[base + i]);
        if (p.mode == 3)
            a = float(bfloat(a) * bfloat(rsqrt(2560.f)));
        sum += a * a;
    }
    threadgroup float partial[8];
    sum = simd_sum(sum);
    if (!l)
        partial[s] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float inv = precise::rsqrt(simd_sum(l < 8 ? partial[l] : 0.f) / p.n + 1.e-6f);
    for (uint i = t; i < p.n; i += 256) {
        bfloat a = x[base + i];
        if (p.mode == 3)
            a *= bfloat(rsqrt(2560.f));
        bfloat z = bfloat(float(a) * inv) * weight[i];
        if (p.mode)
            z += y[base + i];
        if (p.mode == 2)
            z *= scalar[0];
        if (p.mode == 3)
            z *= bfloat(0.70710678f);
        y[base + i] = z;
    }
}

inline float pairInverseRMS(float sum, threadgroup float *partial, uint l, uint s) {
    sum = simd_sum(sum);
    if (!l)
        partial[s] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    return precise::rsqrt(simd_sum(l < 8 ? partial[l] : 0.f) / 2560.f + 1.e-6f);
}

kernel void pairNorm(PARAM, device const bfloat *x, device const bfloat *weight, device bfloat *h,
                     device const bfloat *scalar, device const bfloat *nextWeight, device bfloat *normalized,
                     GRID, SIMD) {
    uint base = g.x * 2560 + t;
    // Keep each lane's ten elements in Pass 1 reduction order across both norms.
    bfloat lane[10];
    float sum = 0;
#pragma unroll
    for (uint j = 0; j < 10; ++j) {
        lane[j] = x[base + 256 * j];
        float a = float(lane[j]);
        sum += a * a;
    }
    threadgroup float postPartial[8], nextPartial[8];
    float inv = pairInverseRMS(sum, postPartial, l, s);
    bfloat layerScale = p.mode == 2 ? scalar[0] : bfloat(1);
    sum = 0;
#pragma unroll
    for (uint j = 0; j < 10; ++j) {
        uint i = 256 * j;
        bfloat z = bfloat(float(lane[j]) * inv) * weight[t + i];
        z += h[base + i];
        if (p.mode == 2)
            z *= layerScale;
        h[base + i] = z;
        lane[j] = z;
        float a = float(z);
        sum += a * a;
    }
    inv = pairInverseRMS(sum, nextPartial, l, s);
#pragma unroll
    for (uint j = 0; j < 10; ++j) {
        uint i = 256 * j;
        normalized[base + i] = bfloat(float(lane[j]) * inv) * nextWeight[t + i];
    }
}

template <uint D>
inline void writeHead(device const bfloat *src, device const bfloat *gain, device bfloat *dst,
                      device const float2 *rope, uint position, bool isValue, uint t) {
    bfloat lane[D / 32];
    float sum = 0;
#pragma unroll
    for (uint j = 0; j < D / 32; ++j) {
        lane[j] = src[t + 32 * j];
        float a = float(lane[j]);
        sum += a * a;
    }
    float inv = precise::rsqrt(simd_sum(sum) / D + 1.e-6f);
    if (isValue) {
#pragma unroll
        for (uint j = 0; j < D / 32; ++j)
            dst[t + 32 * j] = bfloat(float(lane[j]) * inv);
        return;
    }
#pragma unroll
    for (uint j = 0; j < D / 64; ++j) {
        uint i = t + 32 * j;
        bfloat a = bfloat(float(lane[j]) * inv) * gain[i];
        bfloat b = bfloat(float(lane[j + D / 64]) * inv) * gain[i + D / 2];
        // The global heads rotate only the first 64 pairs.
        if (D == 256 || j < 2) {
            float2 r = rope[position * (D == 512 ? 64 : 128) + i];
            float u = float(a) * r.x - float(b) * r.y;
            b = bfloat(float(a) * r.y + float(b) * r.x);
            a = bfloat(u);
        }
        dst[i] = a;
        dst[i + D / 2] = b;
    }
}

kernel void heads(PARAM, device const bfloat *qkv, device const bfloat *qGain, device const bfloat *kGain,
                  device bfloat *query, device bfloat *keys, device bfloat *values, device const float2 *rope,
                  GRID) {
    uint row = g.x / p.n, head = g.x % p.n, position = p.offset + row;
    bool isValue = head >= 10;
    device const bfloat *gain = qGain;
    device bfloat *dst;
    if (head < 8) {
        dst = query + (row * 8 + head) * p.k;
    } else {
        gain = kGain;
        // Sliding layers keep a 1024-slot power-of-two ring (>= 512 window + 128 maxRows).
        uint slot = p.k == 256 ? (position & 1023u) : position;
        dst = (isValue ? values : keys) + (slot * 2 + (head & 1)) * p.k;
    }
    device const bfloat *src = qkv + g.x * p.k;
    if (p.k == 256)
        writeHead<256>(src, gain, dst, rope, position, isValue, t);
    else
        writeHead<512>(src, gain, dst, rope, position, isValue, t);
}
