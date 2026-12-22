#!/usr/bin/env bash
# Builds the retained Tauri shell as Operator. The shipping native app uses build-native-app.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
trap 'vm_build_cleanup "$?"' EXIT
bash scripts/build-native.sh
bash scripts/build-whisper.sh
bun run tauri build
