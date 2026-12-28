#!/usr/bin/env bash
# Checks for operator-stt, Operator's speech worker, and the Operator server's protocol. Part of
# `bun run test`. Needs no model and no MLX build:
#   1. Compiles whisper/Sources/OperatorWhisper/Text with whisper/Tests/Checks.swift and runs them:
#      the ported unit tests of the former Python worker plus golden comparisons with its outputs,
#      frozen in whisper/Tests/Fixtures/python-golden.json.gz, and the speech stack's checks
#      (language routing, the Dictionary term fix and decisions, live transcription). The tokenizer sections run when
#      the model is cached; so do the Gemma 4 vocabulary checks, in six launches (OPERATOR_DATA, default: the installed app's data folder).
#   2. Compiles whisper/Sources/CohereMetal with whisper/Tests/CohereMetalChecks.swift (see there).
#   3. Compiles whisper/Sources/Gemma4Metal with whisper/Tests/Gemma4MetalChecks.swift (see there).
#   4. If src-tauri/binaries/operator-stt exists, checks its protocol without a model and its
#      model downloader against a local fake download server and Hugging Face (download_check.py).
# With the model: python3 whisper/scripts/protocol_golden.py check <clips> (see its header).
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build
work=$(mktemp -d "${OPERATOR_SCRATCH:-$PWD/build}/whisper-checks.XXXXXX")
trap 'rm -rf "$work"' EXIT

gunzip -c whisper/Tests/Fixtures/python-golden.json.gz > "$work/golden.json"
swiftc -O -swift-version 5 whisper/Sources/OperatorWhisper/Text/*.swift whisper/Sources/OperatorWhisper/SessionAudio.swift whisper/Sources/OperatorWhisper/Server/ServerClient.swift whisper/Sources/OperatorWhisper/Server/ServerTest.swift shared/ScratchDirectory.swift whisper/Tests/Checks.swift -o "$work/whisper-checks"
data=${OPERATOR_DATA:-"$HOME/Library/Application Support/com.nckrtl.operator"}
model="$data/models/huggingface/hub/models--mlx-community--whisper-large-v3-turbo-asr-fp16/snapshots"
tokenizer=$(ls -d "$model"/*/ 2>/dev/null | while read -r dir; do [[ -f $dir/tokenizer.json ]] && echo "${dir%/}"; done | head -1 || true)
# Post-processing models (Settings → Post-processing), when cached: the Qwen tokenizer parity check.
qwen=()
for pair in "qwen35-4b models--mlx-community--Qwen3.5-4B-MLX-4bit"; do
  set -- $pair
  dir=$(ls -d "$data/models/huggingface/hub/$2/snapshots"/*/ 2>/dev/null | while read -r d; do [[ -f $d/tokenizer.json ]] && echo "${d%/}"; done | head -1 || true)
  [[ -n $dir ]] && qwen+=("$1=$dir")
done
# Gemma 4's vocabulary (pieces that differ only by canonical equivalence), when cached.
gemma=()
for pair in "gemma4-e4b models--mlx-community--gemma-4-e4b-it-4bit" "gemma4-e2b models--mlx-community--gemma-4-e2b-it-4bit"; do
  set -- $pair
  dir=$(ls -d "$data/models/huggingface/hub/$2/snapshots"/*/ 2>/dev/null | while read -r d; do [[ -f $d/tokenizer.json ]] && echo "${d%/}"; done | head -1 || true)
  [[ -n $dir ]] && gemma+=("$1=$dir")
done
checks() { "$work/whisper-checks" whisper/Resources "$work/golden.json" ${tokenizer:+"$tokenizer"} ${qwen[@]+"${qwen[@]}"} ${gemma[@]+"${gemma[@]}"}; }
checks | tee "$work/checks.log"
# Swift seeds its hashing per process: the Gemma tokenizer must not depend on the seed, so
# further launches (the tokenizer checks alone) must print the same system prompt tokens.
if [[ ${#gemma[@]} -gt 0 ]]; then
  want=$(grep 'system prompt:' "$work/checks.log")
  for launch in 2 3 4 5 6; do
    "$work/whisper-checks" --gemma "${gemma[@]}" > "$work/launch.log" || { cat "$work/launch.log"; exit 1; }
    got=$(grep 'system prompt:' "$work/launch.log")
    [[ $got == "$want" ]] || { printf 'FAILED: Gemma tokenizer differs in launch %s:\n%s\n%s\n' "$launch" "$want" "$got" >&2; exit 1; }
  done
  echo "whisper-checks: Gemma 4 system prompt tokens equal in 6 launches"
fi

# Cohere's shared relative-position table equals the per-length table (no MLX).
swiftc -O whisper/Sources/OperatorWhisper/Model/CoherePositionTable.swift whisper/Tests/CoherePositionTests.swift -o "$work/cohere-positions"
"$work/cohere-positions"

# The Metal engine for Cohere Transcribe (no MLX): corrupt model files must throw. With OPERATOR_COHERE_WAV
# (a synthetic 16 kHz mono 16-bit recording of 5 to 25 s), the cached model and the built kernels, also the
# engine on the GPU: interruption and candidate scoring. Run that alone on the GPU.
swiftc -O -swift-version 5 whisper/Sources/CohereMetal/*.swift shared/ScratchDirectory.swift whisper/Tests/CohereMetalChecks.swift -o "$work/cohere-metal-checks"
cohere=$(ls -d "$data/models/huggingface/hub/models--mlx-community--cohere-transcribe-2.0-8bit/snapshots"/*/ 2>/dev/null | head -1 || true)
if [[ -n ${OPERATOR_COHERE_WAV:-} && -n $cohere && -s src-tauri/binaries/cohere-kernels.metallib ]]; then
  "$work/cohere-metal-checks" "${cohere%/}" src-tauri/binaries/cohere-kernels.metallib "$OPERATOR_COHERE_WAV"
else
  "$work/cohere-metal-checks"
fi

# The Metal engine for Gemma 4 E4B (no MLX): a config that is not E4B 4-bit, missing kernels and corrupt
# weights must throw. With the cached model and the built kernels, also the engine on the GPU (synthetic
# token ids): drafted rows against one-token steps, saved prefixes, interruption, more than 2,048
# positions. Run that alone on the GPU. The engine reads safetensors with CohereMetal's reader, a module here.
swiftc -O -swift-version 5 -parse-as-library -module-name CohereMetal -emit-module -emit-module-path "$work/CohereMetal.swiftmodule" \
  -emit-library -static -o "$work/libCohereMetal.a" whisper/Sources/CohereMetal/*.swift
swiftc -O -swift-version 5 -I "$work" -L "$work" -lCohereMetal whisper/Sources/Gemma4Metal/*.swift shared/ScratchDirectory.swift whisper/Tests/Gemma4MetalChecks.swift \
  -o "$work/gemma4-metal-checks"
gemma=$(ls -d "$data/models/huggingface/hub/models--mlx-community--gemma-4-e4b-it-4bit/snapshots"/*/ 2>/dev/null | head -1 || true)
if [[ -n $gemma && -s src-tauri/binaries/gemma-kernels.metallib ]]; then
  "$work/gemma4-metal-checks" "${gemma%/}" src-tauri/binaries/gemma-kernels.metallib
else
  "$work/gemma4-metal-checks"
fi

binary=src-tauri/binaries/operator-stt
if [[ -x $binary ]]; then
  python3 -B whisper/scripts/protocol_smoke.py "$binary"
  python3 -B whisper/scripts/download_check.py "$binary"
else
  echo "whisper protocol smoke: skipped ($binary not built; run scripts/build-whisper.sh)"
fi

# The Operator server's protocol with stub models (server/test_protocol.py; uv fetches websockets and numpy).
if [[ ${OPERATOR_SKIP_SERVER_CHECKS:-} == 1 ]]; then
  echo "Operator server protocol checks: skipped (OPERATOR_SKIP_SERVER_CHECKS=1)"
elif command -v uv >/dev/null; then
  for suite in test_protocol.py test_environment.py test_usage.py test_transcripts.py test_security.py; do
    uv run -q --no-project --with websockets==17.1 --with numpy --with aiohttp==3.14.3 python3 -B "../server/engine/$suite"
  done
else
  echo "Operator server protocol checks: skipped (uv not installed)"
fi
