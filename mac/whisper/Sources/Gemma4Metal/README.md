# Gemma4Metal

Gemma 4 E4B (4-bit) cleanup on Operator's own Metal kernels, without MLX. Opt-in: Settings → General → Metal engine, or `OPERATOR_CLEANUP_BACKEND=metal`. MLX stays the default. The worker holds one engine's weights at a time and falls back to MLX whenever this engine cannot load.

Measured on an M4 Max against production-configured MLX (110 archived dictations, medians):

| | MLX | Metal |
|---|---:|---:|
| Short rewrite (60) | 95 ms | 48 ms |
| Long rewrite (50) | 269 ms | 127 ms |
| Steady memory | 4.63 GB | 3.03 GB |
| Load | 2.1 s | 1.1 s |

Replies equal MLX's on 108 of 110 dictations. Both differences are ties that BF16 arithmetic settles by chance: production MLX disagrees with its own one-row arithmetic on 3 of the 110. The spike that produced the engine (`spike/mac-gemma4-e4b-metal-mlp-fable`, `67dbc989`) has the full measurements, the kernel ceilings and the parity analysis; this engine gives the spike's replies on all 110.

## What it is

- **`GemmaEngine`** (Engine.swift): token ids in, greedy token ids or scores out. One cache of keys and values per position. A caller appends rows, takes rows back (`truncate`), and saves or restores a prefix (`snapshot`, `restore`). Every failure throws; nothing traps.
- **`MetalCleaner`** (OperatorWhisper/LM/MetalCleaner.swift): `Cleaner`'s prompts and rules on the engine. The rewrite prompt, a dictation's reference line, the decision prompt and the layout prompt are snapshots. A call writes only after its prefix, so a call that ends or fails leaves every prefix intact.
- **Kernels** (Kernels.metal with Norm.metal, Attention.metal, Shared.h): `scripts/build-whisper.sh` compiles them to `gemma-kernels.metallib`, which the worker reads beside its executable. Without Xcode's Metal compiler there is no such file and the worker stays on MLX.

## Design

- **Weights** stay packed: 4-bit values with a BF16 scale and bias per group of 64, uploaded once into one private buffer. The 1.6 GB per-layer embedding table stays in the mapped file; each pass gathers the rows it needs.
- **Matrix products**: one register-tiled kernel family for every matrix. Weights are dequantized to FP32 in registers; activations stay BF16 in memory. Gate, up and GELU are one kernel. A pass runs full 32-row tiles, then one tile of 8, 16 or 24 rows.
- **Row equality**: a row's numbers do not depend on the batch it is in, so verifying drafted tokens in one pass equals decoding them one at a time. The cleaner checks this at load and turns drafting off if it ever fails.
- **Attention**: two key and value heads serve eight query heads (GQA), with an online softmax over 512-key tiles. Sliding layers see 512 positions; global layers see all.
- **Drafting**: the prompt's own pass carries the first 16 transcript tokens (plus enough to fill its last 8-row tile). Later passes draft 7, 7, 15 or 23 tokens by how the draft was found.
- **Length**: the cache starts at 1,536 positions and doubles on demand up to 8,192. A longer input throws `GemmaError.tooLong`; the call has no answer and the engine keeps working.
- **Memory**: every allocation is in one residency set, committed before it is attached to the queue and renewed each second so an idle pause does not unwire it.
- **Interruption**: `CleanupInterrupt` and the deadline are checked between passes of at most 128 rows and between decoding steps.

## Limits

- Gemma 4 E4B 4-bit only. E2B, Qwen, another quantization, missing kernels or a failed load fall back to MLX, and `cleanupLoaded` says why (`cleanupFallback`).
- No edit-list mode (`OPERATOR_DECISIONS=off`, a measurement): MLX runs it.
- A one-row pass is slower than MLX's one-row kernel. Drafting makes one-row passes rare.

## Checks

- `scripts/test-whisper.sh` compiles `Tests/Gemma4MetalChecks.swift`: configs and files that must throw, and with the cached model the engine on the GPU.
- `whisper/scripts/gemma4_metal_check.py <operator-stt> <models dir>`: the worker's protocol with both engines, the fallbacks, tail preparation and Cohere on Metal beside it.
- `OPERATOR_CLEANUP_BACKEND=metal operator-stt clean <data folder> gemma4-e4b` runs the engine without the protocol (main.swift).
