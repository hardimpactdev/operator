# CohereMetal

Cohere Transcribe 2.0 Full on hand-written Metal kernels, without MLX. It reads the cached
`mlx-community/cohere-transcribe-2.0-8bit` `model.safetensors` directly. It is opt-in: Operator
runs Cohere on MLX (`Model/Cohere.swift`) unless Settings → General → Metal engine is on, or
`OPERATOR_COHERE_BACKEND=metal` is set for the worker. `Model/CohereSpeech.swift` chooses.
The same switch also turns on `Gemma4Metal` for Gemma 4 E4B cleanup. Each engine has its own
override (`OPERATOR_COHERE_BACKEND`, `OPERATOR_CLEANUP_BACKEND`) and its own fallback to MLX.

The kernels and the encoder structure come from cohere-metal by Bradley Farquharson (MIT,
`LICENSE-cohere-metal`), extended from Nano to the Full model.

## Parts

- `Model.swift`: the safetensors loader and the tokenizer. Every weight and table goes into one
  private GPU buffer, through a 64 MB staging buffer, so loading needs little more memory than the
  weights. MLX's 8-bit matrices are copied as stored (uint8 plus a scale and bias per group of 64).
  The pointwise convolutions are quantized with MLX's arithmetic, because MLX quantizes them when
  it loads them. BatchNorm folds into the depthwise convolution.
- `GPU.swift`: the device, the pipelines, and `Pass`, the one way to encode a dispatch.
- `Engine.swift`: buffers, residency, and one chunk's flow: encoder, decoder rows, serial steps.
- `Encoder.swift`: the multiply shapes and tiles, and the encoder.
- `Decoder.swift`: the decoder over a batch of rows (prompt and draft) and the serial step.
- `Kernels.metal`: every kernel.

## How a pass runs

1. Log-mel features, the subsampler and 48 Conformer layers. Sequence multiplies use Metal 4 tensor
   ops on fp16 weights, so `unpack_q8` writes each 8-bit matrix to a scratch buffer just before its
   multiply. Few rows against a long input split the multiply over K (`gemm_part`, `gemm_join`).
2. The encoder's output goes through the bridge. One multiply by all layers' projections makes
   every decoder layer's cross-attention keys and values.
3. The decoder runs the prompt and a previous pass's tokens as one batch. Each row gives its next
   token and the margin between its top two logits.
4. The CPU accepts rows while the batch agrees with the draft. A row with a margin under 0.5 is
   decided by a serial step. Serial steps (`gemv_q8`, one token each, straight from the 8-bit
   weights) continue from the first token the draft does not have. The GPU keeps the position and
   stops at the end of the text, so the steps are queued ahead of it.

A draft only saves steps. The tokens are the same without one.

## In the worker

- `scripts/build-whisper.sh` compiles `Kernels.metal` to `cohere-kernels.metallib` beside
  `operator-stt` when this Mac has the Metal compiler (Xcode). The app bundle carries it in
  `OperatorSTT.app` (`scripts/native-copy-helpers.sh`).
- The worker loads one engine: MLX, or this one. It falls back to MLX, and says why in `loaded`
  (`cohereBackend`, `cohereFallback`), for Nano, without the kernels file, and for weights that are
  not the 8-bit Full safetensors.
- `transcribe` asks `interrupted` before every chunk, after the encoder and between batches of
  serial steps. An interrupted pass waits for the GPU and returns nil, so the next pass starts clean.
- `encodeFrames` gives the encoder's frames for command prints. `scoreCandidates` teacher-forces
  candidates for the Dictionary's acoustic check.
- Checks: `whisper/Tests/CohereMetalChecks.swift` (in `scripts/test-whisper.sh`) feeds the loader corrupt model
  files and, with `OPERATOR_COHERE_WAV`, runs interruption and candidate scoring on the GPU.
  `operator-stt cohere-check <model folder> <language> <wav>...` compares this engine with
  MLX (tokens, a pass with a draft, interruption, frames, candidate scores).
  `whisper/scripts/cohere_metal_check.py` runs the opt-in, the trace, a live pass and the fallbacks
  through the worker's protocol. `OPERATOR_COHERE_BACKEND=metal operator-stt cohere …` measures.

## Decisions the measurements support

- Weights live in a private GPU buffer. An `MTLResidencySet` on the command queue keeps them
  wired, and a timer renews the request every second. Without the renewal the driver wires the
  weights again after about 3 s of idle, which costs 65 to 85 ms before the GPU starts.
- MLX computes in bf16, and two of its roundings decide which transcripts match MLX's. The encoder
  copies both: it rounds its residual stream to bf16 after every add (`EPI_RESIDUAL_BF16`), and it
  rounds its unpacked weights to bf16 (`unpack_q8`). On the 131-clip corpus 128 clips then give
  MLX's tokens exactly, against 124 with an exact fp32 stream and fp16 weights. Neither costs
  time. The decoder stays exact: rounding there makes a pass with a draft differ from one without.
- 8-bit weights with an unpack before each multiply, not fp16 weights: fp16 saves about 6 ms per
  clip and costs 1.9 GB. The unpack is bound by memory bandwidth: no kernel shape changes its time.
- Unpack one matrix at a time into the same scratch. Unpacking a layer's matrices together is
  about 2 ms per clip slower: the multiply no longer reads the weights while they are close.
- The tensor-op multiply, not `MPSMatrixMultiplication` or MPSGraph: both are as fast for the
  largest shape and up to 1.5 times slower for the others, and they cannot apply the bias,
  activation and residual add while the result is in registers.
- A multiply straight from the 8-bit weights (the tensor op takes uint8) needs one call per group
  of 64 for the scales, and is 1.7 times slower than unpack and multiply.
- Four multiply tiles and one rule (`Multiply.tile`). A tile per shape and row count is 1 to 3%
  faster in a tuner and not measurably faster on clips.

## Limits

- Full only. Nano runs on MLX.
- One transcription at a time.
- The first launch after an install compiles the pipelines (about a second). Later launches take
  them from the system's shader cache.
