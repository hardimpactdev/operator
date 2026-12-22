#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
trap 'vm_build_cleanup "$?" "${scratch:-}"' EXIT
# Operator includes dictation and voice command actions.
scratch=$PWD/build/helper-native
swift build --package-path native --scratch-path "$scratch" -c release -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PWD/native/Info.plist"
mkdir -p src-tauri/binaries
chmod -R u+w src-tauri/binaries
cp "$scratch"/release/OperatorNative src-tauri/binaries/operator-native
# The retired app-control trial registry is not bundled.
rm -f src-tauri/binaries/skills.json
# Silero VAD for pause transcription (Core ML, precompiled; loaded from beside operator-native).
rm -rf src-tauri/binaries/silero-vad
cp -R native/Models/silero-vad src-tauri/binaries/silero-vad
# SwiftPM model resources are copied alongside the helper when present.
cp -R "$scratch/release/OperatorNative_OperatorNative.bundle" src-tauri/binaries/
# The retained Tauri resource map still packages this path. Keep only the model attribution there.
legacy=src-tauri/binaries/FluidAudio_FluidAudio.bundle
rm -rf "$legacy"
mkdir -p "$legacy"
cp native/Models/silero-vad/LICENSE "$legacy/"
# Some package resources are read-only; Tauri copies them into target/ and cannot overwrite them on the next build.
chmod -R u+w src-tauri/binaries
if [[ -z ${OPERATOR_SKIP_ADHOC_CODESIGN:-} ]]; then
  codesign --force --sign - --identifier "$OPERATOR_BUNDLE_ID.native" src-tauri/binaries/operator-native
fi
