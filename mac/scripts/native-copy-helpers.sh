#!/usr/bin/env bash
# Places individually identified helper bundles and speech resources in native Operator.app. Xcode runs it after each build of mac/app (project.yml, "Copy helpers").
#
#   scripts/native-copy-helpers.sh <Operator.app>
#
# The helpers come from src-tauri/binaries (scripts/build-native.sh, scripts/build-whisper.sh).
# When they are not built yet, it warns and leaves them out, so UI work is not blocked; such a
# bundle cannot dictate. Copies are APFS clones, and unchanged files are skipped.
set -euo pipefail
app=${1:?usage: native-copy-helpers.sh <Operator.app>}
root=$(cd "$(dirname "$0")/.." && pwd)
binaries=$root/src-tauri/binaries
speech=$root/whisper/Resources
resources=$app/Contents/Resources
mkdir -p "$resources"

missing=()
copy_file() { # source destination
  if [[ ! -f $1 ]]; then missing+=("${1#"$root"/}"); return; fi
  mkdir -p "$(dirname "$2")"
  if ! cmp -s "$1" "$2"; then rm -f "$2"; cp -c "$1" "$2" 2>/dev/null || cp "$1" "$2"; fi
  chmod u+w "$2"
}
copy_dir() { # source destination
  if [[ ! -d $1 ]]; then missing+=("${1#"$root"/}/"); return; fi
  rm -rf "$2"
  mkdir -p "$(dirname "$2")"
  cp -cR "$1" "$2" 2>/dev/null || ditto "$1" "$2"
  chmod -R u+w "$2"
}

# AppKit must see each helper's own Info.plist, never the parent's bundle ID.
# These are ordinary child processes, not login items; do not launch them with `open`.
native=$app/Contents/Helpers/OperatorNative.app
whisper=$app/Contents/Helpers/OperatorSTT.app
for helper in "$native" "$whisper"; do mkdir -p "$helper/Contents/MacOS" "$helper/Contents/Resources"; done
copy_file "$root/native/Helper-Info.plist" "$native/Contents/Info.plist"
copy_file "$root/whisper/Helper-Info.plist" "$whisper/Contents/Info.plist"
copy_file "$binaries/operator-native" "$native/Contents/MacOS/operator-native"
copy_file "$binaries/operator-stt" "$whisper/Contents/MacOS/operator-stt"
copy_file "$binaries/mlx.metallib" "$whisper/Contents/Resources/mlx.metallib"
for helper in "$native" "$whisper"; do
  copy_dir "$binaries/silero-vad" "$helper/Contents/Resources/silero-vad"
  # Existing readers look beside the executable. Keep links inside their own bundle.
  ln -sfn ../Resources/silero-vad "$helper/Contents/MacOS/silero-vad"
done
ln -sfn ../Resources/mlx.metallib "$whisper/Contents/MacOS/mlx.metallib"
# The opt-in Metal engines' kernels. A build without the Metal compiler has none, and the worker stays on MLX.
for kernels in cohere-kernels.metallib gemma-kernels.metallib; do
  rm -f "$whisper/Contents/Resources/$kernels" "$whisper/Contents/MacOS/$kernels"
  if [[ -s $binaries/$kernels ]]; then
    copy_file "$binaries/$kernels" "$whisper/Contents/Resources/$kernels"
    ln -sfn "../Resources/$kernels" "$whisper/Contents/MacOS/$kernels"
  fi
done
copy_dir "$binaries/OperatorNative_OperatorNative.bundle" "$native/Contents/Resources/OperatorNative_OperatorNative.bundle"
rm -rf "$native/Contents/Resources/FluidAudio_FluidAudio.bundle"
# Remove retired helper layouts when Xcode updates an existing build directory.
rm -rf "$app/Contents/Helpers/OperatorWhisper.app"
rm -f "$resources/operator-whisper"
rm -f "$resources/operator-native" "$resources/operator-stt" "$resources/mlx.metallib"
rm -rf "$resources/silero-vad" "$resources/FluidAudio_FluidAudio.bundle" "$resources/OperatorNative_OperatorNative.bundle"
copy_file "$speech/cleanup_rules.json" "$resources/speech/cleanup_rules.json"
copy_file "$speech/models.json" "$resources/speech/models.json"
copy_dir "$speech/vendor/stopwords_iso" "$resources/speech/vendor/stopwords_iso"
copy_dir "$speech/vendor/common_words" "$resources/speech/vendor/common_words"
copy_file "$speech/vendor/dictation_cleanup/LICENSE" "$resources/speech/vendor/dictation_cleanup/LICENSE"
copy_file "$speech/vendor/dictation_cleanup/UPSTREAM.md" "$resources/speech/vendor/dictation_cleanup/UPSTREAM.md"
# The retired app-control trial registry is not bundled.
rm -f "$resources/skills.json"

if (( ${#missing[@]} )); then
  # Xcode shows "warning:" lines as build warnings.
  for path in "${missing[@]}"; do echo "warning: native-copy-helpers: $path is missing; run scripts/build-native.sh and scripts/build-whisper.sh"; done
  echo "warning: native-copy-helpers: $app has no complete helpers and cannot dictate"
fi
exit 0
