#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Speech presence needs the real model. Tauri only needs the other bundled
# helpers to exist for cargo test. Leave any local builds untouched.
bin=src-tauri/binaries
mkdir -p "$bin"
if [[ ! -e $bin/silero-vad && ! -L $bin/silero-vad ]]; then
  cp -R native/Models/silero-vad "$bin/"
fi
for resource in operator-native operator-stt mlx.metallib FluidAudio_FluidAudio.bundle OperatorNative_OperatorNative.bundle; do
  [[ -e $bin/$resource || -L $bin/$resource ]] && continue
  case $resource in
    *.bundle) mkdir "$bin/$resource" ;;
    *) touch "$bin/$resource" ;;
  esac
done

bun run build
# CI's "Mac session checks" job runs scripts/test-session.sh, which has what these two leave out.
OPERATOR_SKIP_SERVER_CHECKS=1 OPERATOR_SKIP_SESSION_CHECKS=1 bash scripts/test.sh
bash scripts/test-native.sh --skip WindowServerTests
