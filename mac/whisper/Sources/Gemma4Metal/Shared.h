#include <metal_stdlib>
using namespace metal;

// All dispatches bind their small parameter vector at slot 0.
struct Args {
    uint m, n, k, offset, mode;
};
#define PARAM constant Args &p [[buffer(0)]]
#define GRID uint2 g [[threadgroup_position_in_grid]], uint t [[thread_index_in_threadgroup]]
#define SIMD uint l [[thread_index_in_simdgroup]], uint s [[simdgroup_index_in_threadgroup]]
#define QWEIGHTS device const uint *w, device const bfloat2 *sb
