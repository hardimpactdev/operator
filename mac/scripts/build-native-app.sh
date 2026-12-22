#!/usr/bin/env bash
# Builds the native Operator (mac/app) in Release and copies it to mac/build/native/Operator.app.
# The bundle is not signed: sign it with scripts/sign-app.sh (the Developer ID, inside out).
#
#   scripts/build-native-app.sh [--ui-only]
#
# Without --ui-only it first builds the helpers (scripts/build-native.sh: operator-native, Silero VAD,
# the SwiftPM bundles; scripts/build-whisper.sh: operator-stt and mlx.metallib) into
# src-tauri/binaries, where scripts/native-copy-helpers.sh takes them from during the build.
# --ui-only skips them: a bundle without built helpers cannot dictate.
#
# Derived data: $PWD/build/native-derived (OPERATOR_NATIVE_DERIVED_DATA overrides it).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
trap 'vm_build_cleanup "$?" "${derived:-}"' EXIT
ui_only=0
case ${1:-} in
  --ui-only) ui_only=1 ;;
  "") ;;
  *) echo "usage: build-native-app.sh [--ui-only]" >&2; exit 2 ;;
esac
derived=${OPERATOR_NATIVE_DERIVED_DATA:-$PWD/build/native-derived}

if [[ $ui_only == 0 ]]; then
  bash scripts/build-native.sh
  bash scripts/build-whisper.sh
fi

command -v xcodegen >/dev/null || { echo "xcodegen is missing: brew install xcodegen" >&2; exit 1; }
bash scripts/generate-native-project.sh
xcodebuild -project app/Operator.xcodeproj -scheme Operator -configuration Release \
  -derivedDataPath "$derived" -destination 'platform=macOS,arch=arm64' -quiet build

built=$derived/Build/Products/Release/Operator.app
[[ -x $built/Contents/MacOS/operator ]] || { echo "No executable at $built/Contents/MacOS/operator" >&2; exit 1; }
# Xcode registers each built app with LaunchServices. This build has the installed Operator's bundle
# ID, so take it out again: `open -b com.nckrtl.operator` and the login item must keep finding
# ~/Applications/Operator.app. An up-to-date build is not registered (-10814): that is fine.
"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" -u "$built" 2>/dev/null || true
mkdir -p build/native
rm -rf build/native/Operator.app
ditto "$built" build/native/Operator.app
# Xcode may process Info.plist after its "Build info" phase. Stamp the completed bundle,
# before signing, so the About page and installer always identify the actual build.
plist=build/native/Operator.app/Contents/Info.plist
commit=$(git rev-parse --short HEAD)
if [[ -n $(git status --porcelain --untracked-files=no) ]]; then commit=$commit-dirty; fi
for pair in "OperatorCommit:$commit" "OperatorBuildDate:$(date -u +%Y-%m-%d)"; do
  key=${pair%%:*}; value=${pair#*:}
  /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist"
done
echo "Built $(pwd)/build/native/Operator.app (unsigned; sign with scripts/sign-app.sh)"
