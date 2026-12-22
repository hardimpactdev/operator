#!/usr/bin/env bash
# Checks a signed native Operator (mac/app) before it ships: the bundle layout the scripts and
# install.sh rely on (the Tauri app's), Info.plist, the signatures of the app and its two
# helpers (identifiers, Developer ID team, hardened runtime, entitlements) and the model server
# the app was built with. vm-build.sh and release.sh run it on the signed app.
#
#   scripts/check-native-bundle.sh <Operator.app>
#
# MODEL_BASE_URL, else src-tauri/model-base-url.txt, names the expected model server (as
# release.sh). The native app has it compiled in (OperatorPlatform, HelperConfiguration).
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
cd "$(dirname "$0")/.."
app=${1:?usage: check-native-bundle.sh <Operator.app>}
team=9SVJ4SYB9B
failures=()
fail() { failures+=("$*"); }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$app/Contents/Info.plist" 2>/dev/null || true; }

[[ -f $app/Contents/Info.plist ]] || { echo "FAILED: $app has no Info.plist" >&2; exit 1; }

# Info.plist
[[ $(plist CFBundleIdentifier) == "$OPERATOR_BUNDLE_ID" ]] || fail "CFBundleIdentifier is \"$(plist CFBundleIdentifier)\", not $OPERATOR_BUNDLE_ID"
[[ $(plist CFBundleExecutable) == operator ]] || fail "CFBundleExecutable is \"$(plist CFBundleExecutable)\", not operator"
[[ $(plist CFBundlePackageType) == APPL ]] || fail "CFBundlePackageType is not APPL"
[[ $(plist LSMinimumSystemVersion) == 27.0 ]] || fail "LSMinimumSystemVersion is \"$(plist LSMinimumSystemVersion)\", not 27.0"
[[ -n $(plist CFBundleShortVersionString) ]] || fail "no CFBundleShortVersionString"
for key in NSMicrophoneUsageDescription NSLocalNetworkUsageDescription OperatorCommit OperatorBuildDate; do
  [[ -n $(plist "$key") ]] || fail "no $key"
done
# Operator's Info.plist is never left with unexpanded build settings.
grep -q '\$(' "$app/Contents/Info.plist" && fail "Info.plist has unexpanded build settings: $(grep -o '\$([A-Z_]*)' "$app/Contents/Info.plist" | sort -u | tr '\n' ' ')"

# Layout: separately identified helpers (native-copy-helpers.sh).
resources=$app/Contents/Resources
native=$app/Contents/Helpers/OperatorNative.app
whisper=$app/Contents/Helpers/OperatorSTT.app
native_exe=$native/Contents/MacOS/operator-native
speech_exe=$whisper/Contents/MacOS/operator-stt
for stale in "$app/Contents/Helpers/OperatorWhisper.app" "$resources/operator-whisper"; do
  [[ ! -e $stale ]] || fail "retired speech helper remains: $stale"
done
[[ $(/usr/libexec/PlistBuddy -c "Print :CFBundleName" "$whisper/Contents/Info.plist" 2>/dev/null) == operator-stt ]] \
  || fail "speech helper CFBundleName is not operator-stt"
for entry in "OperatorNative:native:operator-native:LSUIElement" "OperatorSTT:whisper:operator-stt:LSBackgroundOnly"; do
  IFS=: read -r name suffix executable policy <<<"$entry"
  helper=$app/Contents/Helpers/$name.app
  for pair in "CFBundleIdentifier:$OPERATOR_BUNDLE_ID.$suffix" "CFBundleExecutable:$executable" "CFBundlePackageType:APPL" "$policy:true"; do
    key=${pair%%:*}; expected=${pair#*:}
    actual=$(/usr/libexec/PlistBuddy -c "Print :$key" "$helper/Contents/Info.plist" 2>/dev/null || true)
    [[ $actual == "$expected" ]] || fail "$name: $key is $actual, expected $expected"
  done
  [[ -e $resources/$executable ]] && fail "stale Resources/$executable shares the parent identity"
  [[ -d $helper/Contents/MacOS/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc ]] \
    || fail "$name: missing Silero model"
done
[[ -s $whisper/Contents/MacOS/mlx.metallib ]] || fail "missing helper mlx.metallib"
# Optional: a build without the Metal compiler has no kernels for the opt-in Metal engines. One build
# compiles both, so a bundle has both or neither. With them, the worker reads them beside its executable:
# a file without its link, or a link without its file, fails.
metal_kernels=(cohere-kernels.metallib gemma-kernels.metallib)
has_kernels=false
for kernels in "${metal_kernels[@]}"; do
  if [[ -e $whisper/Contents/Resources/$kernels || -L $whisper/Contents/MacOS/$kernels ]]; then has_kernels=true; fi
done
if $has_kernels; then
  for kernels in "${metal_kernels[@]}"; do
    [[ -s $whisper/Contents/Resources/$kernels ]] || fail "helper $kernels is missing or empty in Resources"
    [[ -L $whisper/Contents/MacOS/$kernels && -s $whisper/Contents/MacOS/$kernels ]] \
      || fail "helper $kernels has no working link beside operator-stt"
  done
fi
for exe in "$app/Contents/MacOS/operator" "$native_exe" "$speech_exe"; do
  [[ -x $exe ]] || { fail "missing executable ${exe#"$app"/}"; continue; }
  lipo -archs "$exe" 2>/dev/null | grep -qw arm64 || fail "${exe#"$app"/} is not built for arm64"
done
for file in icon.icns speech/models.json speech/cleanup_rules.json \
  speech/vendor/dictation_cleanup/LICENSE speech/vendor/dictation_cleanup/UPSTREAM.md; do
  [[ -s $resources/$file ]] || fail "missing Resources/$file"
done
for dir in speech/vendor/stopwords_iso speech/vendor/common_words; do
  [[ -d $resources/$dir && -n $(ls -A "$resources/$dir" 2>/dev/null) ]] || fail "missing or empty Resources/$dir"
done
[[ -d $native/Contents/Resources/OperatorNative_OperatorNative.bundle ]] || fail "missing native helper notices"
[[ ! -e $native/Contents/Resources/FluidAudio_FluidAudio.bundle ]] || fail "unused FluidAudio bundle"
[[ -e $resources/skills.json ]] && fail "stale Resources/skills.json (retired app-control trial registry)"
[[ -e $resources/speech/models-dev.json ]] && fail "stale Resources/speech/models-dev.json"

# Voice commands: operator-native was built with the command actions (build-native.sh).
if [[ -x $native_exe ]]; then
  # Collected first: with pipefail, `strings … | grep -q` fails when grep stops reading early.
  strings "$native_exe" | grep -F positionNavigationWindow >/dev/null \
    || fail "operator-native lacks the voice command actions (run scripts/build-native-app.sh)"
fi

# The model server the app hands to operator-stt.
models=${MODEL_BASE_URL-$(grep -v '^[[:space:]]*#' src-tauri/model-base-url.txt | grep -m1 '[^[:space:]]' || true)}
models=$(printf '%s' "$models" | tr -d '[:space:]'); models=${models%/}
if [[ -n $models ]]; then
  # Collected first: with pipefail, `strings … | grep -q` fails when grep stops reading early.
  strings "$app/Contents/MacOS/operator" | grep -F "$models" >/dev/null \
    || fail "the app was not built with the model server $models (HelperConfiguration.defaultModelBaseURL)"
fi

# Signatures: the app and each helper, by the Developer ID, with the hardened runtime.
check_code() { # path identifier entitlements(yes|no)
  local info ents
  info=$(codesign -dvv "$1" 2>&1) || { fail "${1#"$app"/} is not signed"; return; }
  grep -qx "Identifier=$2" <<<"$info" || fail "${1#"$app"/}: identifier $(sed -n 's/^Identifier=//p' <<<"$info"), not $2"
  grep -qx "TeamIdentifier=$team" <<<"$info" || fail "${1#"$app"/}: not signed by team $team"
  grep -q "^Authority=Developer ID Application: .*($team)$" <<<"$info" || fail "${1#"$app"/}: not signed with a Developer ID Application certificate"
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]*\(.*runtime.*\)' <<<"$info" || fail "${1#"$app"/}: no hardened runtime"
  ents=$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || echo '{}')
  if [[ $3 == yes ]]; then
    # Exactly the audio input: macOS asks for the microphone; nothing else is needed.
    [[ $(/usr/bin/jq -c . <<<"$ents") == '{"com.apple.security.device.audio-input":true}' ]] \
      || fail "${1#"$app"/}: entitlements are $(/usr/bin/jq -c . <<<"$ents"), not the audio input only"
  else
    [[ $(/usr/bin/jq -c . <<<"$ents") == '{}' ]] || fail "${1#"$app"/}: unexpected entitlements $(/usr/bin/jq -c . <<<"$ents")"
  fi
}
check_code "$app" "$OPERATOR_BUNDLE_ID" yes
check_code "$native" "$OPERATOR_BUNDLE_ID.native" yes
check_code "$whisper" "$OPERATOR_BUNDLE_ID.whisper" no
codesign --verify --deep --strict "$app" 2>/dev/null || fail "codesign --verify --deep --strict fails: $(codesign --verify --deep --strict "$app" 2>&1 | tail -1)"

if (( ${#failures[@]} )); then
  printf 'FAILED: %s\n' "${failures[@]}" >&2
  exit 1
fi
echo "Native Operator: layout, Info.plist, signatures (team $team, hardened runtime, entitlements) and model server ${models:-none} check out"
