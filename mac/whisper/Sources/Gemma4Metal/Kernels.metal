#include "Shared.h"
#include "Norm.metal"
#include "Attention.metal"
kernel void lookup(PARAM, QWEIGHTS, device const uint *ids, device bfloat *x, GRID) {
    ulong i = g.x * 256 + t, j = ulong(p.mode ? g.y : ids[g.y]) * p.n + i;
    bfloat2 pair = sb[j / 64];
    bfloat v = bfloat((w[j / 8] >> (4 * (j % 8))) & 15) * pair.x + pair.y;
    x[g.y * p.n + i] = v * bfloat(p.mode == 1 ? 16.f : sqrt(2560.f));
}
inline bfloat gelu(bfloat x) {
    float a = x;
    return bfloat(.5f * a * (1 + tanh(clamp(.79788456f * (a + .044715f * a * a * a), -10.f, 10.f))));
}
struct Winner {
    float score;
    uint id;
};
inline float cap(bfloat x) { return float(bfloat(tanh(float(bfloat(x / bfloat(30))))) * bfloat(30)); }

// Eight output channels by 8 T rows. S SIMD groups reduce independent K stripes.
// Each group builds FP32 affine weight fragments in registers and reuses them across
// the T row tiles, and X across gate and up. A row has the same sums in every tile.
template <uint T, uint Op, uint S>
kernel void product(PARAM, QWEIGHTS, device const bfloat *x, device bfloat *y, device const bfloat *ple, GRID,
                    SIMD) {
    constexpr uint M = T * 8, P = Op == 1 ? 2 : 1;
    threadgroup float2 sums[P * T * S * 32];
    threadgroup float tile[Op == 2 ? M * 8 : 1];
    uint r = (l / 4 & 4) + (l / 2 % 4), c = (l / 4 & 2) * 2 + (l % 2) * 2;
    uint row = g.x * 8 + r, base = g.y * M;
    simdgroup_float8x8 acc[P][T];
    for (uint u = 0; u < P; u++)
        for (uint i = 0; i < T; i++)
            acc[u][i] = make_filled_simdgroup_matrix<float, 8, 8>(0);
    for (uint k = s * 64; k < p.k; k += 64 * S) {
        uint2 packed[P];
        float2 pair[P];
        for (uint u = 0; u < P; u++) {
            uint j = ((row + u * p.n) * p.k + k) / 64;
            packed[u] = uint2(w[j * 8 + c / 2], w[j * 8 + c / 2 + 4]);
            pair[u] = float2(sb[j]);
        }
#pragma unroll
        for (uint a = 0; a < 8; a++) {
            simdgroup_float8x8 A[P], B;
            for (uint u = 0; u < P; u++) {
                uint q = packed[u][a / 4] >> (8 * (a % 4));
                A[u].thread_elements()[0] = float(q & 15) * pair[u].x + pair[u].y;
                A[u].thread_elements()[1] = float((q >> 4) & 15) * pair[u].x + pair[u].y;
            }
#pragma unroll
            for (uint i = 0; i < T; i++) {
                uint col = base + i * 8 + c;
                uint j = (p.offset + min(col, p.m - 1)) * p.k + k + (r / 2) * 8 + r % 2 + 2 * (a % 4) +
                         32 * (a / 4);
                B.thread_elements()[0] = x[j];
                B.thread_elements()[1] = x[j + (col + 1 < p.m ? p.k : 0)];
                for (uint u = 0; u < P; u++)
                    simdgroup_multiply_accumulate(acc[u][i], A[u], B, acc[u][i]);
            }
        }
    }
    for (uint u = 0; u < P; u++)
        for (uint i = 0; i < T; i++)
            sums[(u * T + i) * S * 32 + t] =
                float2(acc[u][i].thread_elements()[0], acc[u][i].thread_elements()[1]);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (!s)
        for (uint i = 0; i < T; i++) {
            float2 v2[P];
            for (uint u = 0; u < P; u++) {
                v2[u] = 0;
                for (uint a = 0; a < S; a++)
                    v2[u] += sums[(u * T + i) * S * 32 + a * 32 + l];
            }
            for (uint j = 0; j < 2; j++) {
                uint token = i * 8 + c + j;
                bfloat v = bfloat(v2[0][j]);
                if (Op == 2)
                    tile[token * 8 + r] = cap(v);
                else if (base + token < p.m) {
                    if (Op == 1)
                        v = gelu(v) * bfloat(v2[1][j]);
                    if (Op == 3)
                        v = gelu(v) * ple[(base + token) * 10752 + p.mode * 256 + row];
                    y[(base + token) * p.n + row] = v;
                }
            }
        }
    if (Op == 2) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = s; i < M && base + i < p.m; i += S) {
            float v = l < 8 ? tile[i * 8 + l] : -FLT_MAX, hi = simd_max(v);
            uint id = simd_min(v == hi ? g.x * 8 + l : UINT_MAX);
            if (!l)
                ((device Winner *)y)[(base + i) * 32768 + g.x] = {hi, id};
        }
    }
}
#define GEMM(T, OP, S, NAME)                                                                                 \
    template [[host_name(#NAME #T #OP)]] kernel void product<T, OP, S>(                                      \
        PARAM, QWEIGHTS, device const bfloat *, device bfloat *, device const bfloat *, GRID, SIMD);
#define ROWS(T) GEMM(T, 0, 4, mm4_) GEMM(T, 0, 8, mm8_) GEMM(T, 1, 4, mm4_) GEMM(T, 2, 4, mm4_) GEMM(T, 3, 16, mm16_)
ROWS(1)
ROWS(2)
ROWS(3)
ROWS(4)

kernel void best(PARAM, device const Winner *block, device Winner *result, GRID, SIMD) {
    threadgroup Winner bests[8];
    Winner a = {-FLT_MAX, UINT_MAX};
    for (uint i = t; i < p.n; i += 256) {
        Winner b = block[g.x * p.n + i];
        if (b.score > a.score || (b.score == a.score && b.id < a.id))
            a = b;
    }
    float hi = simd_max(a.score);
    uint id = simd_min(a.score == hi ? a.id : UINT_MAX);
    if (!l)
        bests[s] = {hi, id};
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (!s) {
        if (l < 8)
            a = bests[l];
        else
            a = {-FLT_MAX, UINT_MAX};
        hi = simd_max(a.score);
        id = simd_min(a.score == hi ? a.id : UINT_MAX);
        if (!l)
            result[g.x] = {hi, id};
    }
}

// Scores of chosen vocabulary rows for one input row (decisions compare only the allowed digits).
// One SIMD group per row, FP32 affine weights, softcapped as the head does.
kernel void pick(PARAM, QWEIGHTS, device const bfloat *x, device const uint *rows, device float *out, GRID, SIMD) {
    uint row = p.mode ? g.x : rows[g.x];
    float sum = 0;
    for (uint k = l; k < p.k; k += 32) {
        uint j = row * p.k + k;
        float2 pair = float2(sb[j / 64]);
        sum += (float((w[j / 8] >> (4 * (j % 8))) & 15) * pair.x + pair.y) * float(x[p.offset * p.k + k]);
    }
    sum = simd_sum(sum);
    if (!l)
        out[g.x] = cap(bfloat(sum));
}
