// Cohere Transcribe 2.0 Full: every GPU kernel the engine runs.
//
// Conventions
//   - Every kernel takes its buffers at indices 0..<n and one parameter struct at index n (see `Pass.run`).
//   - Weights are MLX's 8-bit matrices as stored: uint8, row-major [out, in], with a (scale, bias) pair per group of
//     64 along the input (w = q * scale + bias). The few matrices MLX keeps unquantized are fp16. Small vectors
//     (norm weights, biases) are fp32.
//   - Activations entering a matrix multiply are fp16. The residual streams are fp32 (the encoder's reaches ~900,
//     where fp16 keeps only half a unit of precision).
//   - MLX computes in bf16. Two of its roundings decide which transcripts match MLX's, so the encoder copies them:
//     its residual stream is rounded to bf16 after every add, and its unpacked weights are rounded to bf16.
//   - Whole sequences multiply with Metal 4 tensor ops (MetalPerformancePrimitives) on fp16 weights, so 8-bit
//     matrices are unpacked into scratch first (`unpack_q8`). The work after a multiply (bias, activation, residual
//     add) happens on the result while it is still in registers.
//   - The decoder's serial steps run one token at a time, bound by how fast the GPU streams the weights: `gemv_q8`
//     multiplies the 8-bit weights directly. Steps are queued ahead of the CPU, with the position and the
//     end-of-text flag kept on the GPU (`DecState`).

#include <metal_stdlib>
#include <metal_tensor>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>

using namespace metal;
using namespace mpp::tensor_ops;

// The model's sizes. The kernels are built for exactly these.
constant int D = 1280;      // encoder width
constant int EHD = 160;     // encoder head width (8 heads)
constant int DD = 1024;     // decoder width
constant int HD = 128;      // decoder head width (8 query heads, 4 key and value heads)
constant int QKV = 2048;    // decoder q | k | v row: 8 + 4 + 4 heads
constant int VOCAB = 16384;

// What happens to a product before it is stored.
constant int EPI [[function_constant(0)]];
constant bool HAS_BIAS [[function_constant(1)]];  // sequence multiply only
constant bool NORM [[function_constant(2)]];      // matrix-vector product only
enum {
    EPI_STORE,     // half y = acc
    EPI_SWIGLU,    // half y = silu(gate) * up; the matrix holds the N gate rows, then the N up rows
    EPI_GLU,       // half y = a * sigmoid(b), same pairing
    EPI_SILU,      // half y = silu(acc)
    EPI_RESIDUAL,  // float x += scale * acc
    EPI_FLOAT,     // float y = acc
    EPI_ARGMAX,    // matrix-vector product only: the best row per threadgroup
    EPI_RESIDUAL_BF16,  // float x = bf16(x + scale * bf16(acc)): a residual stream rounded as MLX rounds its own
};

inline float silu(float x) { return x / (1.0f + exp(-x)); }
inline float sigmoid(float x) { return 1.0f / (1.0f + exp(-x)); }

// ---------------------------------------------------------------------------------------------------------------------
// Sequence matrix multiply: Y[M, N] = X[M, K] · W[N, K]ᵀ (+ bias), then the epilogue.
// The tile (TM x TN, NSG simdgroups) is a template parameter. The engine picks one per shape (`Multiply.tile`).
// ---------------------------------------------------------------------------------------------------------------------

struct GemmParams {
    int M, N, K;
    float scale;
    int split;
};

template <int TM, int TN, int NSG>
kernel void gemm(device const half *X [[buffer(0)]],
                 device const half *W [[buffer(1)]],
                 device const float *bias [[buffer(2)]],
                 device void *out [[buffer(3)]],
                 constant GemmParams &p [[buffer(4)]],
                 uint2 tg [[threadgroup_position_in_grid]])
{
    const bool paired = EPI == EPI_SWIGLU || EPI == EPI_GLU;
    const int m0 = tg.y * TM, n0 = tg.x * TN;
    typedef tensor<device half, dextents<int32_t, 2>, tensor_inline> Matrix;
    auto x = Matrix((device half *)X, dextents<int32_t, 2>(p.K, p.M)).slice(0, m0);
    auto weights = Matrix((device half *)W, dextents<int32_t, 2>(p.K, paired ? 2 * p.N : p.N));
    constexpr auto descriptor = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<descriptor, execution_simdgroups<NSG>> op;

    auto w = weights.slice(0, n0);
    auto acc = op.template get_destination_cooperative_tensor<decltype(x), decltype(w), float>();
    op.run(x, w, acc);
    // The second half of a paired matrix. Its result has the same layout, so element i pairs with element i.
    auto w2 = weights.slice(0, paired ? n0 + p.N : n0);
    auto acc2 = op.template get_destination_cooperative_tensor<decltype(x), decltype(w2), float>();
    if (paired) op.run(x, w2, acc2);

    _Pragma("unroll")
    for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
        if (!acc.is_valid_element(i)) continue;
        const auto at = acc.get_multidimensional_index(i);  // (n, m) within the tile
        const int n = n0 + at[0], m = m0 + at[1];
        if (n >= p.N || m >= p.M) continue;
        const int o = m * p.N + n;
        float a = acc[i];
        if (HAS_BIAS) a += bias[n];
        if (paired) {
            float b = acc2[i];
            if (HAS_BIAS) b += bias[n + p.N];
            ((device half *)out)[o] = half(EPI == EPI_SWIGLU ? silu(a) * b : a * sigmoid(b));
        } else if (EPI == EPI_RESIDUAL) {
            ((device float *)out)[o] += p.scale * a;
        } else if (EPI == EPI_RESIDUAL_BF16) {
            ((device float *)out)[o] = float(bfloat(((device float *)out)[o] + p.scale * float(bfloat(a))));
        } else if (EPI == EPI_FLOAT) {
            ((device float *)out)[o] = a;
        } else {
            ((device half *)out)[o] = half(EPI == EPI_SILU ? silu(a) : a);
        }
    }
}

#define GEMM(NAME, TM, TN, NSG) template [[host_name(NAME)]] kernel void gemm<TM, TN, NSG>( \
    device const half *, device const half *, device const float *, device void *, constant GemmParams &, uint2);
GEMM("gemm_8x32_2", 8, 32, 2)
GEMM("gemm_16x32_2", 16, 32, 2)
GEMM("gemm_16x32_4", 16, 32, 4)
GEMM("gemm_64x64_8", 64, 64, 8)

// Split-K. Few rows against a long K leave most of the GPU idle, so `split` slices of K run side by side (the
// grid's depth), each into its own float partial in `part`: [half of a paired matrix][slice][M][N].
// `gemm_join` adds the slices and applies the epilogue. Grid (ceil(N / 1024), M) x 256: a thread per four outputs.
template <int TM, int TN, int NSG>
kernel void gemm_part(device const half *X [[buffer(0)]],
                      device const half *W [[buffer(1)]],
                      device float *part [[buffer(2)]],
                      constant GemmParams &p [[buffer(3)]],
                      uint3 tg [[threadgroup_position_in_grid]])
{
    const int halves = EPI == EPI_SWIGLU || EPI == EPI_GLU ? 2 : 1;
    const int m0 = tg.y * TM, n0 = tg.x * TN;
    const int slice = (p.K / p.split + 15) / 16 * 16, k0 = tg.z * slice, k = min(slice, p.K - k0);
    typedef tensor<device half, dextents<int32_t, 2>, tensor_inline> Matrix;
    auto x = Matrix((device half *)X + k0, dextents<int32_t, 2>(k, p.M), array<int32_t, 2>{1, p.K}).slice(0, m0);
    auto weights = Matrix((device half *)W + k0, dextents<int32_t, 2>(k, halves * p.N), array<int32_t, 2>{1, p.K});
    constexpr auto descriptor = matmul2d_descriptor(TM, TN, static_cast<int>(dynamic_extent), false, true, false);
    matmul2d<descriptor, execution_simdgroups<NSG>> op;
    for (int half_ = 0; half_ < halves; ++half_) {
        auto w = weights.slice(0, n0 + half_ * p.N);
        auto acc = op.template get_destination_cooperative_tensor<decltype(x), decltype(w), float>();
        op.run(x, w, acc);
        device float *out = part + size_t(half_ * p.split + tg.z) * p.M * p.N;
        _Pragma("unroll")
        for (uint16_t i = 0; i < acc.get_capacity(); ++i) {
            if (!acc.is_valid_element(i)) continue;
            const auto at = acc.get_multidimensional_index(i);
            const int n = n0 + at[0], m = m0 + at[1];
            if (n < p.N && m < p.M) out[m * p.N + n] = acc[i];
        }
    }
}

template [[host_name("gemm_part_16x64_4")]] kernel void gemm_part<16, 64, 4>(
    device const half *, device const half *, device float *, constant GemmParams &, uint3);

kernel void gemm_join(device const float4 *part [[buffer(0)]],
                      device const float4 *bias [[buffer(1)]],
                      device void *out [[buffer(2)]],
                      constant GemmParams &p [[buffer(3)]],
                      uint2 gid [[thread_position_in_grid]])
{
    const int n4 = p.N / 4;
    if (int(gid.x) >= n4) return;
    const size_t o = size_t(gid.y) * n4 + gid.x, plane = size_t(p.M) * n4;
    const bool paired = EPI == EPI_SWIGLU || EPI == EPI_GLU;
    float4 a = 0, b = 0;
    for (int s = 0; s < p.split; ++s) {
        a += part[s * plane + o];
        if (paired) b += part[(p.split + s) * plane + o];
    }
    if (HAS_BIAS) {
        a += bias[gid.x];
        if (paired) b += bias[gid.x + n4];
    }
    if (EPI == EPI_SWIGLU) ((device half4 *)out)[o] = half4(a / (1.0f + exp(-a)) * b);
    else if (EPI == EPI_GLU) ((device half4 *)out)[o] = half4(a / (1.0f + exp(-b)));
    else if (EPI == EPI_RESIDUAL) ((device float4 *)out)[o] += p.scale * a;
    else if (EPI == EPI_RESIDUAL_BF16) ((device float4 *)out)[o] = float4(bfloat4(((device float4 *)out)[o] + p.scale * float4(bfloat4(a))));
    else if (EPI == EPI_FLOAT) ((device float4 *)out)[o] = a;
    else ((device half4 *)out)[o] = half4(EPI == EPI_SILU ? a / (1.0f + exp(-a)) : a);
}

// MLX's 8-bit weights to fp16, before a sequence multiply. One thread per four weights; sb: one pair per 64.
// `bf16`: round each weight to bf16 first, as MLX's sequence multiply does when it unpacks one.
struct UnpackParams {
    int count, bf16;
};

kernel void unpack_q8(device const uchar4 *q [[buffer(0)]],
                      device const half2 *sb [[buffer(1)]],
                      device half4 *out [[buffer(2)]],
                      constant UnpackParams &p [[buffer(3)]],
                      uint i [[thread_position_in_grid]])
{
    if (int(i) >= p.count) return;
    const float2 m = float2(sb[i >> 4]);
    const float4 w = float4(q[i]) * m.x + m.y;
    out[i] = p.bf16 ? half4(bfloat4(w)) : half4(w);
}

// Fused 8-bit sequence GEMM: dequantizes 8-bit weights directly into simdgroup fragments (eliminating the
// `unpack_q8` write+read round-trip for short/medium row counts). S simdgroups split K in 64-element groups,
// computing 8 output channels x 8*T input rows per threadgroup.
struct Q8GemmParams {
    int M, N, K;
    float scale;
    int bf16;
};

template <int S, int T, int P>
kernel void q8_gemm(device const half *X [[buffer(0)]],
                    device const uchar *Q [[buffer(1)]],
                    device const half2 *SB [[buffer(2)]],
                    device const float *bias [[buffer(3)]],
                    device void *out [[buffer(4)]],
                    constant Q8GemmParams &p [[buffer(5)]],
                    uint2 tg [[threadgroup_position_in_grid]],
                    uint tid [[thread_index_in_threadgroup]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int M_TILE = T * 8;
    threadgroup float2 sums[P * T * S * 32];
    const uint r = (lane / 4 & 4) + (lane / 2 % 4);
    const uint c = (lane / 4 & 2) * 2 + (lane % 2) * 2;
    const uint row = tg.x * 8 + r;
    const uint base = tg.y * M_TILE;
    simdgroup_float8x8 acc[P][T];
    _Pragma("unroll")
    for (int u = 0; u < P; ++u) {
        _Pragma("unroll")
        for (int i = 0; i < T; ++i) acc[u][i] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
    }
    const bool roundBF16 = p.bf16 != 0;
    for (int k = int(sg) * 64; k < p.K; k += 64 * S) {
        uint2 lo[P], hi[P];
        float2 pair[P];
        _Pragma("unroll")
        for (int u = 0; u < P; ++u) {
            const size_t nIdx = size_t(row + u * p.N);
            const size_t g = (nIdx * p.K + k) >> 6;
            const size_t qBase = nIdx * p.K + k + (c / 2) * 8;
            lo[u] = *(device const uint2 *)(Q + qBase);
            hi[u] = *(device const uint2 *)(Q + qBase + 32);
            pair[u] = float2(SB[g]);
        }
        _Pragma("unroll")
        for (int a = 0; a < 8; ++a) {
            simdgroup_float8x8 A[P], B;
            const int word = (a & 3) >> 1;
            const int shift = (a & 1) * 16;
            _Pragma("unroll")
            for (int u = 0; u < P; ++u) {
                const uint packed = ((a < 4 ? lo[u] : hi[u])[word] >> shift);
                const float2 wf = float2(float(packed & 0xFFu), float((packed >> 8) & 0xFFu)) * pair[u].x + pair[u].y;
                const half2 wh = roundBF16 ? half2(bfloat2(wf)) : half2(wf);
                A[u].thread_elements()[0] = float(wh.x);
                A[u].thread_elements()[1] = float(wh.y);
            }
            const int xOff = k + int(r / 2) * 8 + int(r % 2) + 2 * (a % 4) + 32 * (a / 4);
            _Pragma("unroll")
            for (int i = 0; i < T; ++i) {
                const int col = int(base) + i * 8 + int(c);
                const int m0 = min(col, p.M - 1);
                const int m1 = min(col + 1, p.M - 1);
                B.thread_elements()[0] = float(X[size_t(m0) * p.K + xOff]);
                B.thread_elements()[1] = float(X[size_t(m1) * p.K + xOff]);
                _Pragma("unroll")
                for (int u = 0; u < P; ++u) simdgroup_multiply_accumulate(acc[u][i], A[u], B, acc[u][i]);
            }
        }
    }
    _Pragma("unroll")
    for (int u = 0; u < P; ++u) {
        _Pragma("unroll")
        for (int i = 0; i < T; ++i) {
            sums[(u * T + i) * S * 32 + tid] = float2(acc[u][i].thread_elements()[0], acc[u][i].thread_elements()[1]);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg != 0) return;
    const float b0 = HAS_BIAS ? bias[row] : 0.0f;
    const float b1 = (HAS_BIAS && P == 2) ? bias[row + p.N] : 0.0f;
    _Pragma("unroll")
    for (int i = 0; i < T; ++i) {
        float2 v[P];
        _Pragma("unroll")
        for (int u = 0; u < P; ++u) {
            v[u] = float2(0.0f);
            _Pragma("unroll")
            for (int s = 0; s < S; ++s) v[u] += sums[(u * T + i) * S * 32 + s * 32 + lane];
        }
        _Pragma("unroll")
        for (int j = 0; j < 2; ++j) {
            const int m = int(base) + i * 8 + int(c) + j;
            if (m >= p.M) continue;
            const size_t o = size_t(m) * p.N + row;
            const float a = v[0][j] + b0;
            if (EPI == EPI_SWIGLU) {
                const float g = v[P == 2 ? 1 : 0][j] + b1;
                ((device half *)out)[o] = half(silu(a) * g);
            } else if (EPI == EPI_GLU) {
                const float g = v[P == 2 ? 1 : 0][j] + b1;
                ((device half *)out)[o] = half(a / (1.0f + exp(-g)));
            } else if (EPI == EPI_RESIDUAL) {
                ((device float *)out)[o] += p.scale * a;
            } else if (EPI == EPI_RESIDUAL_BF16) {
                ((device float *)out)[o] = float(bfloat(((device float *)out)[o] + p.scale * float(bfloat(a))));
            } else if (EPI == EPI_FLOAT) {
                ((device float *)out)[o] = a;
            } else {
                ((device half *)out)[o] = half(EPI == EPI_SILU ? silu(a) : a);
            }
        }
    }
}

#define Q8_GEMM(S, T, P) template [[host_name("q8_gemm_" #S "_" #T "_" #P)]] kernel void q8_gemm<S, T, P>( \
    device const half *, device const uchar *, device const half2 *, device const float *, device void *, \
    constant Q8GemmParams &, uint2, uint, uint, uint);
#define Q8_ROWS(T) Q8_GEMM(4, T, 1) Q8_GEMM(8, T, 1) Q8_GEMM(4, T, 2)
Q8_ROWS(1)
Q8_ROWS(2)
Q8_ROWS(3)
Q8_ROWS(4)

// RMSNorm of fp32 rows into fp16 rows (the input of the next sequence multiply). One threadgroup of 64 per row.
struct NormParams {
    int width;
    float eps;
};

kernel void rmsnorm_rows(device const float4 *x [[buffer(0)]],
                         device const float4 *w [[buffer(1)]],
                         device half4 *y [[buffer(2)]],
                         constant NormParams &p [[buffer(3)]],
                         uint row [[threadgroup_position_in_grid]],
                         uint tid [[thread_position_in_threadgroup]],
                         uint lane [[thread_index_in_simdgroup]],
                         uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int PER = 5;  // vectors of four per thread, at most: 1280 / 4 / 64
    threadgroup float part[2];
    const int n = p.width / 4, base = row * n;
    float4 v[PER];
    float ss = 0;
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) {
        const int at = tid + 64 * i;
        v[i] = at < n ? x[base + at] : float4(0);
        ss += dot(v[i], v[i]);
    }
    ss = simd_sum(ss);
    if (lane == 0) part[sg] = ss;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float r = rsqrt((part[0] + part[1]) / p.width + p.eps);
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) {
        const int at = tid + 64 * i;
        if (at < n) y[base + at] = half4(v[i] * (r * w[at]));
    }
}

// ---------------------------------------------------------------------------------------------------------------------
// Encoder
// ---------------------------------------------------------------------------------------------------------------------

// Log-mel features, exactly as Cohere's feature extractor makes them (dither off): pre-emphasis, a centred STFT with
// a 400-sample Hann window inside a 512-point frame, power spectrum, Slaney mel filters, log. Each simdgroup makes
// one frame with a 256-point complex FFT in registers. mel: float [frames][128]. Grid ceil(frames / 4) x 128.
struct MelParams {
    int samples, frames;
    float preemphasis, logGuard;
};

inline float2 cmul(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }

kernel void mel_frames(device const float *audio [[buffer(0)]],
                       device const float *window [[buffer(1)]],   // [400] Hann
                       device const float2 *tw [[buffer(2)]],      // [256] exp(-2 pi i k / 512)
                       device const float *filters [[buffer(3)]],  // [128][257]
                       device const int2 *binRange [[buffer(4)]],  // [128] the filter's nonzero range
                       device float *mel [[buffer(5)]],
                       constant MelParams &p [[buffer(6)]],
                       uint tg [[threadgroup_position_in_grid]],
                       uint tid [[thread_index_in_threadgroup]],
                       uint lane [[thread_index_in_simdgroup]],
                       uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int MF = 4, HOP = 160, NB = 257, SPAN = HOP * (MF - 1) + 400;
    threadgroup float xs[SPAN];
    threadgroup float2 Z[MF][256];

    const int f0 = tg * MF, s0 = f0 * HOP - 200;
    for (int i = tid; i < SPAN; i += MF * 32) {
        const int t = s0 + i;
        float v = 0;
        if (t == 0) v = audio[0];
        else if (t > 0 && t < p.samples) v = audio[t] - p.preemphasis * audio[t - 1];
        xs[i] = v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    float2 a[8];
    const int xoff = int(sg) * HOP - 56;
    _Pragma("unroll")
    for (int r = 0; r < 8; ++r) {
        const int m = r * 32 + int(lane), i0 = 2 * m, i1 = i0 + 1;
        a[r] = float2((i0 >= 56 && i0 < 456) ? xs[xoff + i0] * window[i0 - 56] : 0.0f,
                      (i1 >= 56 && i1 < 456) ? xs[xoff + i1] * window[i1 - 56] : 0.0f);
    }

    // 256-point complex decimation-in-frequency FFT: three stages across registers, five across lanes.
    _Pragma("unroll")
    for (int r = 0; r < 4; ++r) {
        const int j = r * 32 + int(lane);
        const float2 u = a[r], v = a[r + 4];
        a[r] = u + v;
        a[r + 4] = cmul(u - v, tw[2 * j]);
    }
    _Pragma("unroll")
    for (int b = 0; b < 8; b += 4) {
        _Pragma("unroll")
        for (int r = 0; r < 2; ++r) {
            const int j = r * 32 + int(lane);
            const float2 u = a[b + r], v = a[b + r + 2];
            a[b + r] = u + v;
            a[b + r + 2] = cmul(u - v, tw[4 * j]);
        }
    }
    _Pragma("unroll")
    for (int b = 0; b < 8; b += 2) {
        const float2 u = a[b], v = a[b + 1];
        a[b] = u + v;
        a[b + 1] = cmul(u - v, tw[8 * int(lane)]);
    }
    _Pragma("unroll")
    for (int r = 0; r < 8; ++r) {
        float2 x = a[r];
        { const float2 o = simd_shuffle_xor(x, 16); x = (lane & 16) == 0 ? (x + o) : cmul(o - x, tw[16 * int(lane & 15)]); }
        { const float2 o = simd_shuffle_xor(x, 8);  x = (lane & 8) == 0  ? (x + o) : cmul(o - x, tw[32 * int(lane & 7)]); }
        { const float2 o = simd_shuffle_xor(x, 4);  x = (lane & 4) == 0  ? (x + o) : cmul(o - x, tw[64 * int(lane & 3)]); }
        { const float2 o = simd_shuffle_xor(x, 2);  x = (lane & 2) == 0  ? (x + o) : cmul(o - x, tw[128 * int(lane & 1)]); }
        { const float2 o = simd_shuffle_xor(x, 1);  x = (lane & 1) == 0  ? (x + o) : (o - x); }
        Z[sg][reverse_bits(uint(r * 32 + int(lane))) >> 24] = x;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // The 512-point real FFT's power spectrum [0...256] from the complex one.
    float plo[4], phi[4];
    float p128 = 0;
    _Pragma("unroll")
    for (int r = 0; r < 4; ++r) {
        const int k = r * 32 + int(lane);
        if (k == 0) {
            const float2 z0 = Z[sg][0];
            const float p0 = z0.x + z0.y, p256 = z0.x - z0.y;
            plo[r] = p0 * p0;
            phi[r] = p256 * p256;
            p128 = dot(Z[sg][128], Z[sg][128]);
        } else {
            const float2 za = Z[sg][k], zb = Z[sg][256 - k];
            const float2 E = 0.5f * float2(za.x + zb.x, za.y - zb.y);
            const float2 O = 0.5f * float2(za.y + zb.y, zb.x - za.x);
            const float2 WO = cmul(tw[k], O);
            const float2 Xk = E + WO, Xmk = E - WO;
            plo[r] = dot(Xk, Xk);
            phi[r] = dot(Xmk, Xmk);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    threadgroup float *pw = (threadgroup float *)Z[sg];
    _Pragma("unroll")
    for (int r = 0; r < 4; ++r) {
        const int k = r * 32 + int(lane);
        pw[k] = plo[r];
        pw[256 - k] = phi[r];
    }
    if (lane == 0) pw[128] = p128;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int f = f0 + int(sg);
    if (f >= p.frames) return;
    _Pragma("unroll")
    for (int r = 0; r < 4; ++r) {
        const int b = int(lane) + 32 * r;
        const int2 range = binRange[b];
        float m = 0;
        for (int k = range.x; k < range.y; ++k) m += pw[k] * filters[b * NB + k];
        mel[f * 128 + b] = log(m + p.logGuard);
    }
}

// Per-bin mean and 1 / (unbiased std + eps) over the clip's frames. 4 threadgroups of 256 (8 simdgroups x 32 bins).
struct MelStatsParams {
    int frames;
    float eps;
};

kernel void mel_stats(device const float *mel [[buffer(0)]],
                      device float2 *stats [[buffer(1)]],
                      constant MelStatsParams &p [[buffer(2)]],
                      uint tg [[threadgroup_position_in_grid]],
                      uint lane [[thread_index_in_simdgroup]],
                      uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float part[8][32];
    const int b = tg * 32 + lane, T = p.frames;
    float s = 0;
    for (int t = sg; t < T; t += 8) s += mel[t * 128 + b];
    part[sg][lane] = s;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        float total = 0;
        _Pragma("unroll")
        for (int g = 0; g < 8; ++g) total += part[g][lane];
        part[0][lane] = total / T;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float mean = part[0][lane];
    // Every simdgroup must read the mean before part[] is reused for the variance below.
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float v = 0;
    for (int t = sg; t < T; t += 8) {
        const float d = mel[t * 128 + b] - mean;
        v += d * d;
    }
    part[sg][lane] = v;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        float var = 0;
        _Pragma("unroll")
        for (int g = 0; g < 8; ++g) var += part[g][lane];
        stats[b] = float2(mean, 1.0f / (sqrt(var / (T - 1)) + p.eps));
    }
}

// Subsampler: 3x3 stride-2 convolutions over (time, mel), channel-last [time][frequency][256], weights [9][256].
// Every thread is one channel and makes four frequency outputs, so it reuses its weights and the shared input.

// First convolution: 1 -> 256 channels over the normalised features ((mel - mean) * inv per bin), then SiLU.
// mel: float [T][128] -> y: half [T1][64][256]. Grid (1, 16, T1) x 256.
kernel void sub_conv0(device const float *mel [[buffer(0)]],
                      device const float2 *stats [[buffer(1)]],
                      device const float *w [[buffer(2)]],
                      device const float *b [[buffer(3)]],
                      device half *y [[buffer(4)]],
                      constant int &T [[buffer(5)]],
                      uint3 tg [[threadgroup_position_in_grid]],
                      uint c [[thread_index_in_threadgroup]])
{
    const int f0 = tg.y * 4, t = tg.z;
    threadgroup float patch[3][9];
    if (c < 27) {
        const int dt = c / 9, df = c % 9;
        const int ti = 2 * t + dt - 1, fi = 2 * f0 + df - 1;
        patch[dt][df] = (ti >= 0 && ti < T && fi >= 0 && fi < 128) ? (mel[ti * 128 + fi] - stats[fi].x) * stats[fi].y : 0.0f;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    float wk[9];
    _Pragma("unroll")
    for (int k = 0; k < 9; ++k) wk[k] = w[k * 256 + c];
    _Pragma("unroll")
    for (int u = 0; u < 4; ++u) {
        float acc = b[c];
        _Pragma("unroll")
        for (int dt = 0; dt < 3; ++dt) {
            _Pragma("unroll")
            for (int df = 0; df < 3; ++df) acc += wk[dt * 3 + df] * patch[dt][2 * u + df];
        }
        y[(t * 64 + f0 + u) * 256 + c] = half(silu(acc));
    }
}

// Depthwise convolution, no activation (the pointwise multiply after it applies SiLU).
// x: half [Ti][Fi][256] -> y: half [To][Fi / 2][256]. Grid (1, Fi / 8, To) x 256.
kernel void sub_dw(device const half *x [[buffer(0)]],
                   device const float *w [[buffer(1)]],
                   device const float *b [[buffer(2)]],
                   device half *y [[buffer(3)]],
                   constant int2 &dims [[buffer(4)]],  // (Ti, Fi)
                   uint3 tg [[threadgroup_position_in_grid]],
                   uint c [[thread_index_in_threadgroup]])
{
    const int f0 = tg.y * 4, t = tg.z, Ti = dims.x, Fi = dims.y, Fo = Fi / 2;
    float wk[9];
    _Pragma("unroll")
    for (int k = 0; k < 9; ++k) wk[k] = w[k * 256 + c];
    float acc[4] = { b[c], b[c], b[c], b[c] };
    _Pragma("unroll")
    for (int dt = 0; dt < 3; ++dt) {
        const int ti = 2 * t + dt - 1;
        if (ti < 0 || ti >= Ti) continue;
        float row[9];
        _Pragma("unroll")
        for (int df = 0; df < 9; ++df) {
            const int fi = 2 * f0 + df - 1;
            row[df] = (fi >= 0 && fi < Fi) ? float(x[(ti * Fi + fi) * 256 + c]) : 0.0f;
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) acc[u] += wk[dt * 3] * row[2 * u] + wk[dt * 3 + 1] * row[2 * u + 1] + wk[dt * 3 + 2] * row[2 * u + 2];
    }
    _Pragma("unroll")
    for (int u = 0; u < 4; ++u) y[(t * Fo + f0 + u) * 256 + c] = half(acc[u]);
}

// Per-head RMSNorm of the encoder's queries and keys, then rotary position embedding (rotate-half), in place.
// qkv: half [T][3 * D] = q | k | v. One simdgroup per (row, head); heads 0..<8 are queries, 8..<16 keys.
// A lane holds dimensions lane + 32 i. Dimension d pairs with d ± 80, which sits 16 lanes away.
// Grid (T, 4) x 128.
kernel void enc_qk_norm_rope(device half *qkv [[buffer(0)]],
                             device const float *qw [[buffer(1)]],
                             device const float *kw [[buffer(2)]],
                             device const float2 *cosSin [[buffer(3)]],  // [position][80]
                             constant float &eps [[buffer(4)]],
                             uint2 tg [[threadgroup_position_in_grid]],
                             uint lane [[thread_index_in_simdgroup]],
                             uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int PER = 5, HALF = 80;
    const int row = tg.x, h = tg.y * 4 + sg;
    device half *v = qkv + row * 3 * D + h * EHD;  // the keys follow the queries
    device const float *w = h < 8 ? qw : kw;
    float x[PER];
    float ss = 0;
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) {
        x[i] = float(v[lane + 32 * i]);
        ss += x[i] * x[i];
    }
    const float r = rsqrt(simd_sum(ss) / EHD + eps);
    float partner[PER];
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) {
        x[i] *= r * w[lane + 32 * i];
        partner[i] = simd_shuffle_xor(x[i], 16);
    }
    const device float2 *cs = cosSin + row * HALF;
    const float2 cs0 = cs[lane], cs1 = cs[lane + 32], cs2 = cs[lane < 16 ? lane + 64 : lane - 16];
    const float2 cs3 = cs[lane + 16], cs4 = cs[lane + 48];
    if (lane < 16) {
        x[0] = x[0] * cs0.x - partner[2] * cs0.y;
        x[1] = x[1] * cs1.x - partner[3] * cs1.y;
        x[2] = x[2] * cs2.x - partner[4] * cs2.y;
        x[3] = x[3] * cs3.x + partner[0] * cs3.y;
        x[4] = x[4] * cs4.x + partner[1] * cs4.y;
    } else {
        x[0] = x[0] * cs0.x - partner[3] * cs0.y;
        x[1] = x[1] * cs1.x - partner[4] * cs1.y;
        x[2] = x[2] * cs2.x + partner[0] * cs2.y;
        x[3] = x[3] * cs3.x + partner[1] * cs3.y;
        x[4] = x[4] * cs4.x + partner[2] * cs4.y;
    }
    _Pragma("unroll")
    for (int i = 0; i < PER; ++i) v[lane + 32 * i] = half(x[i]);
}

// Encoder self-attention (bidirectional), flash-style. qkv: half [T][3 * D] = q | k | v. out: half [T][D].
// Grid (ceil(T / 32), heads) x 128: each simdgroup owns 8 queries. Keys and values come 16 at a time through
// threadgroup memory. The logits are pre-scaled to base 2, so the softmax uses exp2.
kernel void attn_enc(device const half *qkv [[buffer(0)]],
                     device half *out [[buffer(1)]],
                     constant int &T [[buffer(2)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint tid [[thread_index_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]],
                     uint sg [[simdgroup_index_in_threadgroup]])
{
    constexpr int ST = 3 * D, BK = 16, DT = EHD / 8, PER = BK / 4;
    const int h = tg.y, q0 = tg.x * 32 + sg * 8;
    threadgroup half kv[32 * EHD];
    threadgroup float sp[4][8 * BK];
    threadgroup half *Ks = kv, *Vs = kv + BK * EHD;
    simdgroup_half8x8 Q[DT];
    for (int d = 0; d < DT; ++d) simdgroup_load(Q[d], qkv + size_t(q0) * ST + h * EHD + d * 8, ST);
    simdgroup_float8x8 O[DT];
    for (int d = 0; d < DT; ++d) O[d] = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);

    const float scaleLog2 = rsqrt(float(EHD)) * M_LOG2E_F;
    const int r = lane / 4, c0 = (lane % 4) * PER;
    const int mat_row = ((lane & 16) >> 2) | ((lane >> 1) & 3);
    float m = -1e30f, l = 0;
    for (int k0 = 0; k0 < T; k0 += BK) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int i = tid; i < BK * EHD / 4; i += 128) {
            const int row = i / (EHD / 4), col = (i % (EHD / 4)) * 4, j = k0 + row;
            half4 kk = 0, vv = 0;
            if (j < T) {
                kk = *(device const half4 *)(qkv + size_t(j) * ST + D + h * EHD + col);
                vv = *(device const half4 *)(qkv + size_t(j) * ST + 2 * D + h * EHD + col);
            }
            *(threadgroup half4 *)(Ks + row * EHD + col) = kk;
            *(threadgroup half4 *)(Vs + row * EHD + col) = vv;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        for (int jt = 0; jt < BK / 8; ++jt) {
            simdgroup_float8x8 acc = make_filled_simdgroup_matrix<float, 8, 8>(0.0f);
            for (int d = 0; d < DT; ++d) {
                simdgroup_half8x8 kt;
                simdgroup_load(kt, Ks + jt * 8 * EHD + d * 8, EHD, ulong2(0, 0), true);
                simdgroup_multiply_accumulate(acc, Q[d], kt, acc);
            }
            simdgroup_store(acc, sp[sg] + jt * 8, BK);
        }
        simdgroup_barrier(mem_flags::mem_threadgroup);

        float sv[PER], mx = -1e30f;
        for (int c = 0; c < PER; ++c) {
            sv[c] = k0 + c0 + c < T ? sp[sg][r * BK + c0 + c] * scaleLog2 : -1e30f;
            mx = max(mx, sv[c]);
        }
        mx = max(mx, simd_shuffle_xor(mx, 1));
        mx = max(mx, simd_shuffle_xor(mx, 2));
        const float mn = max(m, mx), corr = exp2(m - mn);
        simdgroup_barrier(mem_flags::mem_threadgroup);
        threadgroup half *pr = (threadgroup half *)sp[sg];
        float sum = 0;
        for (int c = 0; c < PER; ++c) {
            const float pk = exp2(sv[c] - mn);
            pr[r * BK + c0 + c] = half(pk);
            sum += pk;
        }
        sum += simd_shuffle_xor(sum, 1);
        sum += simd_shuffle_xor(sum, 2);
        l = l * corr + sum;
        m = mn;
        const float o_corr = simd_shuffle(corr, mat_row * 4);
        simdgroup_barrier(mem_flags::mem_threadgroup);

        simdgroup_half8x8 P[BK / 8];
        for (int kt = 0; kt < BK / 8; ++kt) simdgroup_load(P[kt], pr + kt * 8, BK);
        for (int d = 0; d < DT; ++d) {
            O[d].thread_elements()[0] *= o_corr;
            O[d].thread_elements()[1] *= o_corr;
            for (int kt = 0; kt < BK / 8; ++kt) {
                simdgroup_half8x8 vt;
                simdgroup_load(vt, Vs + kt * 8 * EHD + d * 8, EHD);
                simdgroup_multiply_accumulate(O[d], P[kt], vt, O[d]);
            }
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float inv_l = simd_shuffle(1.0f / l, mat_row * 4);
    threadgroup half *o = kv + sg * 8 * EHD;
    for (int d = 0; d < DT; ++d) {
        simdgroup_half8x8 oh;
        oh.thread_elements()[0] = half(O[d].thread_elements()[0] * inv_l);
        oh.thread_elements()[1] = half(O[d].thread_elements()[1] * inv_l);
        simdgroup_store(oh, o + d * 8, EHD);
    }
    simdgroup_barrier(mem_flags::mem_threadgroup);
    for (int i = lane; i < 8 * EHD; i += 32) {
        const int row = i / EHD, col = i % EHD, t = q0 + row;
        if (t < T) out[size_t(t) * D + h * EHD + col] = o[i];
    }
}

// Depthwise convolution over time (kernel 9, BatchNorm folded in, weights [9][D]), then SiLU. g, y: half [T][D].
// One thread per channel and four frames. Grid (D / 256, ceil(T / 4)) x 256.
kernel void dwconv_silu(device const half *g [[buffer(0)]],
                        device const float *w [[buffer(1)]],
                        device const float *b [[buffer(2)]],
                        device half *y [[buffer(3)]],
                        constant int &T [[buffer(4)]],
                        uint2 gid [[thread_position_in_grid]])
{
    constexpr int KS = 9, PAD = 4, TW = 4;
    const int c = gid.x, t0 = gid.y * TW;
    float wk[KS];
    _Pragma("unroll")
    for (int k = 0; k < KS; ++k) wk[k] = w[k * D + c];
    float win[8];
    _Pragma("unroll")
    for (int i = 0; i < 8; ++i) {
        const int s = t0 - PAD + i;
        win[i] = (s >= 0 && s < T) ? float(g[s * D + c]) : 0.0f;
    }
    for (int t = t0; t < min(t0 + TW, T); ++t) {
        const float newest = t + PAD < T ? float(g[(t + PAD) * D + c]) : 0.0f;
        const float acc = b[c]
            + wk[0] * win[0] + wk[1] * win[1] + wk[2] * win[2] + wk[3] * win[3]
            + wk[4] * win[4] + wk[5] * win[5] + wk[6] * win[6] + wk[7] * win[7]
            + wk[8] * newest;
        y[t * D + c] = half(silu(acc));
        _Pragma("unroll")
        for (int i = 0; i < 7; ++i) win[i] = win[i + 1];
        win[7] = newest;
    }
}

// Cross-attention keys and values for every decoder layer, from one multiply by all layers' projections: the
// per-head RMSNorm of the keys, and a transpose into the layout the decoder reads.
// src: half [T][layers][keys 8 x 128 | values 8 x 128]. dst: half [layers][8 heads][maxT][key 128 | value 128].
// Grid (T, layers) x 256: one simdgroup per head.
struct CrossKVParams {
    int maxT;
    float eps;
};

kernel void cross_kv_norm_transpose(device const half *src [[buffer(0)]],
                                    device const float4 *kn [[buffer(1)]],  // [layers][128]
                                    device half4 *dst [[buffer(2)]],
                                    constant CrossKVParams &p [[buffer(3)]],
                                    uint2 tg [[threadgroup_position_in_grid]],
                                    uint lane [[thread_index_in_simdgroup]],
                                    uint h [[simdgroup_index_in_threadgroup]])
{
    const int t = tg.x, layer = tg.y;
    device const half4 *in = (device const half4 *)(src + (size_t(t) * 8 + layer) * 2 * DD);
    float4 k = float4(in[h * 32 + lane]);
    k *= rsqrt(simd_sum(dot(k, k)) / float(HD) + p.eps) * kn[layer * 32 + lane];
    device half4 *o = dst + ((size_t(layer) * 8 + h) * p.maxT + t) * 64;
    o[lane] = half4(k);
    o[32 + lane] = in[(8 + h) * 32 + lane];
}

// ---------------------------------------------------------------------------------------------------------------------
// Decoder. A step feeds in M consecutive tokens that end at position `pos` (row i is position pos - (M - 1) + i).
// Verification feeds the prompt and a whole draft at once. A serial step feeds one token: it writes the next token,
// moves `pos` on, and sets `done` at the end of the text. Every later kernel then returns at once.
// ---------------------------------------------------------------------------------------------------------------------

struct DecState {
    int pos;   // position of the last token fed in
    int done;
    int maxLen;
    int eos;
};

// The embeddings of M tokens (the 8-bit matrix the output head shares), as float rows. Grid (1, M) x 256.
kernel void dec_embed(device const uchar4 *E [[buffer(0)]],
                      device const half2 *sb [[buffer(1)]],
                      device const int *tokens [[buffer(2)]],
                      device float4 *x [[buffer(3)]],
                      device const DecState *st [[buffer(4)]],
                      constant int &M [[buffer(5)]],
                      uint2 gid [[thread_position_in_grid]])
{
    if (st->done) return;
    const int token = tokens[st->pos - (M - 1) + gid.y];
    const float2 m = float2(sb[token * 16 + (gid.x >> 4)]);
    x[gid.y * 256 + gid.x] = float4(E[token * 256 + gid.x]) * m.x + m.y;
}

// Matrix-vector product for a serial step: y[N] = W[N, K] · x[K] over MLX's 8-bit weights as stored. Each lane
// reads 16 weights at a time, for ROWS output rows per simdgroup. The bias term needs only the sum of a lane's x.
// K is a multiple of 512. Grid ceil(N / (8 * ROWS)) x 256.
//
// With NORM, x is the fp32 residual stream and the product includes the RMSNorm in front of the matrix: each lane
// scales the x it reads by the norm's weight, and 1 / rms comes from the squares of those same values.
// EPI_ARGMAX writes each threadgroup's best row for `dec_next` (the norm's positive factor cannot change it).
struct GemvParams {
    int N, K;
    float eps;
};

struct ArgmaxPair {
    float value;
    int index;
};

template <int ROWS>
kernel void gemv_q8(device const uchar *W [[buffer(0)]],
                    device const half2 *sb [[buffer(1)]],
                    device const void *xin [[buffer(2)]],
                    device const float4 *normW [[buffer(3)]],
                    device void *out [[buffer(4)]],
                    device const DecState *st [[buffer(5)]],
                    constant GemvParams &p [[buffer(6)]],
                    uint tg [[threadgroup_position_in_grid]],
                    uint lane [[thread_index_in_simdgroup]],
                    uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup ArgmaxPair best[8];
    const bool paired = EPI == EPI_SWIGLU;
    const int row0 = (tg * 8 + sg) * ROWS, G = p.K >> 6;
    float acc[ROWS], acc2[ROWS], ss = 0;
    _Pragma("unroll")
    for (int r = 0; r < ROWS; ++r) { acc[r] = 0; acc2[r] = 0; }
    if (row0 < p.N) {
        for (int k = lane * 16; k < p.K; k += 512) {
            // Every weight load first, so many are in flight.
            uint4 w[ROWS], w2[ROWS];
            float2 m[ROWS], m2[ROWS];
            _Pragma("unroll")
            for (int r = 0; r < ROWS; ++r) {
                const int row = min(row0 + r, p.N - 1);
                w[r] = *(device const uint4 *)(W + size_t(row) * p.K + k);
                m[r] = float2(sb[row * G + (k >> 6)]);
                if (paired) {
                    w2[r] = *(device const uint4 *)(W + size_t(row + p.N) * p.K + k);
                    m2[r] = float2(sb[(row + p.N) * G + (k >> 6)]);
                }
            }
            float4 x[4];
            _Pragma("unroll")
            for (int i = 0; i < 4; ++i) {
                if (NORM) {
                    x[i] = ((device const float4 *)xin)[k / 4 + i];
                    if (EPI != EPI_ARGMAX) ss += dot(x[i], x[i]);
                    x[i] *= normW[k / 4 + i];
                } else {
                    x[i] = float4(((device const half4 *)xin)[k / 4 + i]);
                }
            }
            const float4 s4 = (x[0] + x[1]) + (x[2] + x[3]);
            const float xs = (s4.x + s4.y) + (s4.z + s4.w);
            _Pragma("unroll")
            for (int r = 0; r < ROWS; ++r) {
                acc[r] += (dot(float4(as_type<uchar4>(w[r].x)), x[0]) + dot(float4(as_type<uchar4>(w[r].y)), x[1])
                         + dot(float4(as_type<uchar4>(w[r].z)), x[2]) + dot(float4(as_type<uchar4>(w[r].w)), x[3])) * m[r].x + m[r].y * xs;
                if (paired) {
                    acc2[r] += (dot(float4(as_type<uchar4>(w2[r].x)), x[0]) + dot(float4(as_type<uchar4>(w2[r].y)), x[1])
                              + dot(float4(as_type<uchar4>(w2[r].z)), x[2]) + dot(float4(as_type<uchar4>(w2[r].w)), x[3])) * m2[r].x + m2[r].y * xs;
                }
            }
        }
    }

    if (EPI == EPI_ARGMAX) {
        ArgmaxPair mine = { -INFINITY, 0x7FFFFFFF };
        _Pragma("unroll")
        for (int r = 0; r < ROWS; ++r) {
            const float a = simd_sum(acc[r]);
            if (row0 + r < p.N && a > mine.value) mine = { a, row0 + r };
        }
        if (lane == 0) best[sg] = mine;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (sg == 0 && lane == 0) {
            _Pragma("unroll")
            for (int g = 1; g < 8; ++g) {
                if (best[g].value > mine.value) mine = best[g];  // rows rise with g, so a tie keeps the lower row
            }
            ((device ArgmaxPair *)out)[tg] = mine;
        }
        return;
    }
    const float inv = NORM ? rsqrt(simd_sum(ss) / p.K + p.eps) : 1.0f;
    _Pragma("unroll")
    for (int r = 0; r < ROWS; ++r) {
        const float a = simd_sum(acc[r]) * inv;
        const float b = paired ? simd_sum(acc2[r]) * inv : 0.0f;
        const int n = row0 + r;
        if (lane != 0 || n >= p.N) continue;
        if (EPI == EPI_SWIGLU) ((device half *)out)[n] = half(silu(a) * b);
        else if (EPI == EPI_RESIDUAL) ((device float *)out)[n] += a;
        else ((device half *)out)[n] = half(a);
    }
}

#define GEMV(NAME, ROWS) template [[host_name(NAME)]] kernel void gemv_q8<ROWS>(device const uchar *, device const half2 *, \
    device const void *, device const float4 *, device void *, device const DecState *, constant GemvParams &, uint, uint, uint);
GEMV("gemv_q8_r2", 2)
GEMV("gemv_q8_r4", 4)

// RMSNorm of one 128-wide head (weight w), then rotary position embedding at `pos`, by one simdgroup: a lane holds
// dimensions lane + 32 i, so the rotate-half partner of x[0] is x[2] and of x[1] is x[3], in the same lane.
inline void norm_rope(device const half *v, device const float *w, device const float2 *cosSin, int pos, float eps,
                      uint lane, thread float *x)
{
    float ss = 0;
    _Pragma("unroll")
    for (int i = 0; i < 4; ++i) { x[i] = float(v[lane + 32 * i]); ss += x[i] * x[i]; }
    const float r = rsqrt(simd_sum(ss) / HD + eps);
    _Pragma("unroll")
    for (int i = 0; i < 4; ++i) x[i] *= r * w[lane + 32 * i];
    const float2 cs0 = cosSin[pos * 64 + lane], cs1 = cosSin[pos * 64 + lane + 32];
    const float x0 = x[0], x1 = x[1], x2 = x[2], x3 = x[3];
    x[0] = x0 * cs0.x - x2 * cs0.y;
    x[1] = x1 * cs1.x - x3 * cs1.y;
    x[2] = x2 * cs0.x + x0 * cs0.y;
    x[3] = x3 * cs1.x + x1 * cs1.y;
}

// Attention for one query and one head by a whole threadgroup of NSG simdgroups. Each simdgroup takes every NSG-th
// block of 4 keys and keeps its own online softmax. Its lanes split the 128 dimensions (4 each), so a key with its
// value is one coalesced 512-byte read, and the next block loads while this one is summed. The partial results
// merge in threadgroup memory. kv: half [keys][key 128 | value 128]. q: this lane's 4 dimensions of the query,
// scaled by ATTN_SCALE_LOG2. Thread t < 128 returns output dimension t.
constant float ATTN_SCALE_LOG2 = 0.08838834764831844f * M_LOG2E_F;  // rsqrt(128), in base 2 for exp2

template <int NSG>
inline float attend(float4 q, device const half4 *kv, int nkeys, uint tid, uint lane, uint sg, threadgroup float *red)
{
    float m = -1e30f, l = 0.0f;
    float4 o = 0.0f;
    half4 k[4], v[4];
    int j0 = int(sg) * 4;
    _Pragma("unroll")
    for (int u = 0; u < 4; ++u) {
        device const half4 *at = kv + size_t(min(j0 + u, nkeys - 1)) * 64 + lane;
        k[u] = at[0];
        v[u] = at[32];
    }
    while (j0 < nkeys) {
        float s[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = dot(float4(k[u]), q);
        const half4 v0[4] = { v[0], v[1], v[2], v[3] };
        const int j1 = j0 + NSG * 4;
        if (j1 < nkeys) {
            _Pragma("unroll")
            for (int u = 0; u < 4; ++u) {
                device const half4 *at = kv + size_t(min(j1 + u, nkeys - 1)) * 64 + lane;
                k[u] = at[0];
                v[u] = at[32];
            }
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < nkeys ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp2(m - mn);
        l *= corr;
        o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const float pk = exp2(s[u] - mn);
            l += pk;
            o += pk * float4(v0[u]);
        }
        m = mn;
        j0 = j1;
    }
    // red: [NSG][128] partial outputs, then NSG maxima and NSG sums.
    threadgroup float *rm = red + NSG * 128, *rl = rm + NSG;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        const float my_m = lane < NSG ? rm[lane] : -1e30f;
        const float my_l = lane < NSG ? rl[lane] : 0.0f;
        const float w = lane < NSG ? exp2(my_m - simd_max(my_m)) : 0.0f;
        const float total = simd_sum(w * my_l);
        if (lane < NSG) rm[lane] = w / total;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return 0;
    float acc = 0;
    _Pragma("unroll")
    for (int g = 0; g < NSG; ++g) acc += rm[g] * red[g * 128 + tid];
    return acc;
}

// Verification rows: per-head norm and rotary embedding of every row's queries (in place) and keys. Keys and
// values go to the cache at the row's position. qkv: half [M][q 8 x 128 | k 4 x 128 | v 4 x 128].
// cache: half [4 heads][maxLen][key 128 | value 128]. Grid (12, M) x 32.
struct RowsParams {
    int M;
    float eps;
};

kernel void dec_prep(device half *qkv [[buffer(0)]],
                     device const float *qw [[buffer(1)]],
                     device const float *kw [[buffer(2)]],
                     device const float2 *cosSin [[buffer(3)]],
                     device half *cache [[buffer(4)]],
                     device const DecState *st [[buffer(5)]],
                     constant RowsParams &p [[buffer(6)]],
                     uint2 tg [[threadgroup_position_in_grid]],
                     uint lane [[thread_index_in_simdgroup]])
{
    const int h = tg.x, row = tg.y, pos = st->pos - (p.M - 1) + row;
    device half *base = qkv + row * QKV;
    float x[4];
    if (h < 8) {
        norm_rope(base + h * HD, qw, cosSin, pos, p.eps, lane, x);
        for (int i = 0; i < 4; ++i) base[h * HD + lane + 32 * i] = half(x[i]);
    } else {
        const int kvh = h - 8;
        norm_rope(base + DD + kvh * HD, kw, cosSin, pos, p.eps, lane, x);
        device half *slot = cache + (kvh * st->maxLen + pos) * 2 * HD;
        for (int i = 0; i < 4; ++i) {
            slot[lane + 32 * i] = half(x[i]);
            slot[HD + lane + 32 * i] = base[DD + 4 * HD + kvh * HD + lane + 32 * i];
        }
    }
}

// Verification rows: causal self-attention over the cache up to each row's own position (query head h reads key
// head h / 2). Grid (8 heads, M) x 128.
kernel void dec_self_attn(device const half *qkv [[buffer(0)]],
                          device const half *cache [[buffer(1)]],
                          device half *out [[buffer(2)]],
                          device const DecState *st [[buffer(3)]],
                          constant int &M [[buffer(4)]],
                          uint2 tg [[threadgroup_position_in_grid]],
                          uint tid [[thread_index_in_threadgroup]],
                          uint lane [[thread_index_in_simdgroup]],
                          uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float red[4 * (HD + 2)];
    const int h = tg.x, row = tg.y, pos = st->pos - (M - 1) + row;
    const float4 q = float4(*(device const half4 *)(qkv + row * QKV + h * HD + lane * 4)) * ATTN_SCALE_LOG2;
    const float o = attend<4>(q, (device const half4 *)(cache + size_t(h / 2) * st->maxLen * 2 * HD), pos + 1, tid, lane, sg, red);
    if (tid < HD) out[row * DD + h * HD + tid] = half(o);
}

// Serial step: `dec_prep` and `dec_self_attn` for the one new token in one kernel. Grid 8 heads x 256.
// Only the even query head `(h & 1) == 0` writes the shared KV head's slot to device cache (eliminating
// the cross-threadgroup write race); every head reads the new position's K/V from threadgroup memory.
kernel void dec_self_attn_one(device const half *qkv [[buffer(0)]],
                              device const float *qw [[buffer(1)]],
                              device const float *kw [[buffer(2)]],
                              device const float2 *cosSin [[buffer(3)]],
                              device half *cache [[buffer(4)]],
                              device half *out [[buffer(5)]],
                              device const DecState *st [[buffer(6)]],
                              constant float &eps [[buffer(7)]],
                              uint h [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]],
                              uint lane [[thread_index_in_simdgroup]],
                              uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float query[HD];
    threadgroup half newKV[2 * HD];
    threadgroup float red[8 * (HD + 2)];
    const int pos = st->pos, kvh = h / 2;
    device half *keys = cache + size_t(kvh) * st->maxLen * 2 * HD, *slot = keys + pos * 2 * HD;
    float x[4];
    if (sg == 0) {
        norm_rope(qkv + h * HD, qw, cosSin, pos, eps, lane, x);
        for (int i = 0; i < 4; ++i) query[lane + 32 * i] = x[i] * ATTN_SCALE_LOG2;
    } else if (sg == 1) {
        norm_rope(qkv + DD + kvh * HD, kw, cosSin, pos, eps, lane, x);
        for (int i = 0; i < 4; ++i) {
            half v = half(x[i]);
            newKV[lane + 32 * i] = v;
            if ((h & 1) == 0) slot[lane + 32 * i] = v;
        }
    } else if (sg == 2) {
        for (int i = 0; i < 4; ++i) {
            half v = qkv[DD + 4 * HD + kvh * HD + lane + 32 * i];
            newKV[HD + lane + 32 * i] = v;
            if ((h & 1) == 0) slot[HD + lane + 32 * i] = v;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    const float4 q = *(threadgroup float4 *)(query + lane * 4);
    float m = -1e30f, l = 0.0f;
    float4 o = 0.0f;
    const int nkeys = pos + 1;
    device const half4 *kv4 = (device const half4 *)keys;
    threadgroup const half4 *newKV4 = (threadgroup const half4 *)newKV;
    int j0 = int(sg) * 4;
    while (j0 < nkeys) {
        half4 k[4], v0[4];
        float s[4];
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const int idx = j0 + u;
            if (idx < pos) {
                device const half4 *at = kv4 + size_t(idx) * 64 + lane;
                k[u] = at[0]; v0[u] = at[32];
            } else if (idx == pos) {
                k[u] = newKV4[lane]; v0[u] = newKV4[32 + lane];
            } else {
                k[u] = 0; v0[u] = 0;
            }
            s[u] = dot(float4(k[u]), q);
        }
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) s[u] = j0 + u < nkeys ? simd_sum(s[u]) : -1e30f;
        const float mn = max(m, max(max(s[0], s[1]), max(s[2], s[3])));
        const float corr = exp2(m - mn);
        l *= corr; o *= corr;
        _Pragma("unroll")
        for (int u = 0; u < 4; ++u) {
            const float pk = exp2(s[u] - mn);
            l += pk; o += pk * float4(v0[u]);
        }
        m = mn;
        j0 += 32;
    }
    threadgroup float *rm = red + 8 * 128, *rl = rm + 8;
    *(threadgroup float4 *)(red + sg * 128 + lane * 4) = o;
    if (lane == 0) { rm[sg] = m; rl[sg] = l; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        const float my_m = lane < 8 ? rm[lane] : -1e30f;
        const float my_l = lane < 8 ? rl[lane] : 0.0f;
        const float w = lane < 8 ? exp2(my_m - simd_max(my_m)) : 0.0f;
        const float total = simd_sum(w * my_l);
        if (lane < 8) rm[lane] = w / total;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid >= 128) return;
    float acc = 0;
    _Pragma("unroll")
    for (int g = 0; g < 8; ++g) acc += rm[g] * red[g * 128 + tid];
    out[h * HD + tid] = half(acc);
}

// Cross-attention for each row: the query's per-head norm, then attention over the encoder's keys and values
// (`cross_kv_norm_transpose` made them). Grid (8 heads, M) x 256.
struct CrossParams {
    int keys, maxT;
    float eps;
};

kernel void dec_cross_attn(device const half *qin [[buffer(0)]],
                           device const float4 *qw [[buffer(1)]],
                           device const half4 *kv [[buffer(2)]],
                           device half *out [[buffer(3)]],
                           device const DecState *st [[buffer(4)]],
                           constant CrossParams &p [[buffer(5)]],
                           uint2 tg [[threadgroup_position_in_grid]],
                           uint tid [[thread_index_in_threadgroup]],
                           uint lane [[thread_index_in_simdgroup]],
                           uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup float red[8 * (HD + 2)];
    const int h = tg.x, row = tg.y;
    const float4 x = float4(*(device const half4 *)(qin + row * DD + h * HD + lane * 4));
    const float4 q = x * (rsqrt(simd_sum(dot(x, x)) / float(HD) + p.eps) * ATTN_SCALE_LOG2) * qw[lane];
    const float o = attend<8>(q, kv + size_t(h) * p.maxT * 64, p.keys, tid, lane, sg, red);
    if (tid < HD) out[row * DD + h * HD + tid] = half(o);
}

// End of a serial step: the best of the output head's per-threadgroup rows becomes tokens[pos + 1]. Then either
// `done` (end of text, or the position limit), or pos + 1 with that token's embedding in x for the next step.
// Finishing also zeroes the indirect dispatch sizes, so steps that are already queued launch nothing.
struct NextParams {
    int pairs, dispatches;
};

kernel void dec_next(device const ArgmaxPair *pairs [[buffer(0)]],
                     device int *tokens [[buffer(1)]],
                     device DecState *st [[buffer(2)]],
                     device const uchar4 *E [[buffer(3)]],
                     device const half2 *sb [[buffer(4)]],
                     device float4 *x [[buffer(5)]],
                     device uint *dispatches [[buffer(6)]],
                     constant NextParams &p [[buffer(7)]],
                     uint tid [[thread_position_in_threadgroup]],
                     uint lane [[thread_index_in_simdgroup]],
                     uint sg [[simdgroup_index_in_threadgroup]])
{
    if (st->done) return;
    threadgroup ArgmaxPair part[8];
    threadgroup int next, finished = 0;
    const int pos = st->pos;
    ArgmaxPair best = { -INFINITY, 0x7FFFFFFF };
    for (int i = tid; i < p.pairs; i += 256) {
        const ArgmaxPair c = pairs[i];
        if (c.value > best.value || (c.value == best.value && c.index < best.index)) best = c;
    }
    for (int off = 16; off > 0; off >>= 1) {
        const float v = simd_shuffle_down(best.value, off);
        const int i = simd_shuffle_down(best.index, off);
        if (v > best.value || (v == best.value && i < best.index)) best = { v, i };
    }
    if (lane == 0) part[sg] = best;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid == 0) {
        _Pragma("unroll")
        for (int g = 1; g < 8; ++g) {
            if (part[g].value > best.value || (part[g].value == best.value && part[g].index < best.index)) best = part[g];
        }
        tokens[pos + 1] = best.index;
        next = best.index;
        finished = best.index == st->eos || pos + 2 >= st->maxLen;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (finished) {
        if (tid == 0) st->done = 1;
        if (int(tid) < p.dispatches * 3) dispatches[tid] = 0;
        return;
    }
    const float2 m = float2(sb[next * 16 + (tid >> 4)]);
    x[tid] = float4(E[next * 256 + tid]) * m.x + m.y;
    if (tid == 0) st->pos = pos + 1;
}

// The last dispatch of a batch of serial steps: the stop flag as this batch leaves it, in the batch's own slot.
// The CPU reads a slot once that batch's command buffer has completed, so it never reads `DecState`, or any
// other memory, that a running command buffer can write. One thread.
kernel void dec_snapshot(device const DecState *st [[buffer(0)]],
                         device int *stopped [[buffer(1)]],
                         constant int &batch [[buffer(2)]])
{
    stopped[batch] = st->done;
}

// Folds a simdgroup's lanes [0, 2 * from) into lane 0: the best value, its lowest index, and the runner-up.
inline void fold_top2(thread float &b1, thread float &b2, thread int &i1, int from)
{
    for (int off = from; off > 0; off >>= 1) {
        const float ob1 = simd_shuffle_down(b1, off), ob2 = simd_shuffle_down(b2, off);
        const int oi1 = simd_shuffle_down(i1, off);
        if (ob1 > b1 || (ob1 == b1 && oi1 < i1)) {
            b2 = max(b1, ob2); b1 = ob1; i1 = oi1;
        } else {
            b2 = max(b2, ob1);
        }
    }
}

// Verification: for each of M rows of float logits, the best token, its margin over the runner-up, and the
// log-probability of the token that follows the row in `tokens`. Written at the row's position. Grid M x 256.
struct VerifyOut {
    int token;
    float margin;
    float score;
};

struct VerifyParams {
    int M;
    int needScore;
    int outBase; // >= 0 writes to out[outBase + row]; < 0 writes to out[position]
};

kernel void dec_verify(device const float *logits [[buffer(0)]],
                       device VerifyOut *out [[buffer(1)]],
                       device const int *tokens [[buffer(2)]],
                       device const DecState *st [[buffer(3)]],
                       constant VerifyParams &p [[buffer(4)]],
                       uint row [[threadgroup_position_in_grid]],
                       uint tid [[thread_position_in_threadgroup]],
                       uint lane [[thread_index_in_simdgroup]],
                       uint sg [[simdgroup_index_in_threadgroup]])
{
    threadgroup float bv1[8], bv2[8], top;
    threadgroup int bi1[8];
    device const float *l = logits + row * VOCAB;
    const int position = st->pos - (p.M - 1) + row;
    const int outIdx = p.outBase >= 0 ? (p.outBase + int(row)) : position;
    float b1 = -INFINITY, b2 = -INFINITY;
    int i1 = 0x7FFFFFFF;
    for (int i = int(tid); i < VOCAB; i += 256) {
        const float v = l[i];
        if (v > b1 || (v == b1 && i < i1)) {
            b2 = b1; b1 = v; i1 = i;
        } else if (v > b2) {
            b2 = v;
        }
    }
    fold_top2(b1, b2, i1, 16);
    if (lane == 0) { bv1[sg] = b1; bv2[sg] = b2; bi1[sg] = i1; }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (sg == 0) {
        b1 = lane < 8 ? bv1[lane] : -INFINITY;
        b2 = lane < 8 ? bv2[lane] : -INFINITY;
        i1 = lane < 8 ? bi1[lane] : 0x7FFFFFFF;
        fold_top2(b1, b2, i1, 4);
        if (lane == 0) top = b1;
    }
    if (!p.needScore) {
        if (tid == 0) out[outIdx] = { i1, b1 - b2, 0.0f };
        return;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    // log(sum(exp(logits))) around the best logit, for the score.
    float sum = 0;
    for (int i = int(tid); i < VOCAB; i += 256) sum += exp(l[i] - top);
    sum = simd_sum(sum);
    if (lane == 0) bv2[sg] = sum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (tid != 0) return;
    sum = 0;
    for (int g = 0; g < 8; ++g) sum += bv2[g];
    out[outIdx] = { i1, b1 - b2, l[clamp(tokens[position + 1], 0, VOCAB - 1)] - top - log(sum) };
}
