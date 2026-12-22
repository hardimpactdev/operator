#!/usr/bin/env bash
# Builds Operator for distribution: a Developer ID signature with the hardened runtime, notarized and
# stapled, inside a signed, notarized and stapled DMG. Then checks both as Gatekeeper would.
#
#   scripts/release.sh [--identity "<Developer ID Application: …>"] [--profile <notarytool profile>] [--skip-build] [--allow-dirty] [--no-notarize]
#
# OPERATOR_SHELL picks the shell: native (default; the SwiftUI app in mac/app, built by
# scripts/build-native-app.sh into build/native/Operator.app) or tauri (the Tauri app).
# A release is built from a commit: uncommitted changes, also in DesignKit (../design-kit) for
# the native app, stop it unless --allow-dirty (then the output folder ends in -dirty).
# --no-notarize stops after signing and checking the app, before anything goes to Apple's notary
# service: a dry run (the signature's secure timestamp still comes from Apple).
#
# Defaults: RELEASE_IDENTITY, else OPERATOR_SIGNING_IDENTITY (scripts/signing.sh); the notarytool
# keychain profile RELEASE_NOTARY_PROFILE, else "operator-notary". Output: release/<version>-<commit>/
# (Operator.app, Operator-<version>.dmg, notary logs). Only Operator, the public product, is released.
# Over SSH, codesign and notarytool need the GUI session: they run through a `gui-run` helper
# when it exists.
set -Eeuo pipefail
trap 'printf "\nFAILED: line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR
cd "$(dirname "$0")/.."

source scripts/vm-build-cleanup.sh
source scripts/signing.sh
identity=${RELEASE_IDENTITY:-$OPERATOR_SIGNING_IDENTITY}
profile=${RELEASE_NOTARY_PROFILE:-operator-notary}
build=1
dirty_ok=0
notarize_it=1
shell=${OPERATOR_SHELL:-native}
case $shell in native|tauri) ;; *) echo "OPERATOR_SHELL must be native or tauri, not $shell" >&2; exit 2 ;; esac
while [[ $# -gt 0 ]]; do
  case $1 in
    --identity) identity=$2; shift 2 ;;
    --profile) profile=$2; shift 2 ;;
    --skip-build) build=0; shift ;;
    --allow-dirty) dirty_ok=1; shift ;;
    --no-notarize) notarize_it=0; shift ;;
    *) echo "usage: release.sh [--identity <name>] [--profile <name>] [--skip-build] [--allow-dirty] [--no-notarize]" >&2; exit 2 ;;
  esac
done
step() { printf '\n==> %s\n' "$*"; }
die() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }
gui() { if command -v gui-run >/dev/null; then gui-run "$@"; else "$@"; fi; }

security find-identity -v -p codesigning | grep -qF "\"$identity\"" || die "signing identity \"$identity\" is not in the keychain"
dirty=
if [[ -n $(git status --porcelain --untracked-files=no) ]]; then
  (( dirty_ok )) || die "uncommitted changes: commit them, or pass --allow-dirty for a test build"
  dirty=-dirty
  echo "WARNING: uncommitted changes are part of this build"
fi
if [[ $shell == native ]]; then
  # DesignKit is a local package of mac/app (project.yml: ../../../design-kit/DesignKit).
  designkit=$(cd ../../design-kit 2>/dev/null && pwd) || die "no DesignKit next to the operator repository (../design-kit)"
  designkit_commit=$(git -C "$designkit" rev-parse --short HEAD) || die "$designkit is not a git repository"
  if [[ -n $(git -C "$designkit" status --porcelain) ]]; then
    (( dirty_ok )) || die "uncommitted changes in $designkit: commit them, or pass --allow-dirty for a test build"
    dirty=-dirty
    designkit_commit=$designkit_commit-dirty
    echo "WARNING: DesignKit's uncommitted changes are part of this build"
  fi
  echo "DesignKit: $designkit_commit"
  built=build/native/Operator.app
else
  built=src-tauri/target/release/bundle/macos/Operator.app
fi
commit=$(git rev-parse --short HEAD)$dirty
# Temporary folders and the mounted DMG of the checks below; removed however the script ends.
stage="" probe="" mount=""
cleanup() {
  local task_status=$?
  if [[ -n $mount ]]; then hdiutil detach -quiet "$mount" || true; fi
  if [[ -n $stage ]]; then rm -rf "$stage"; fi
  if [[ -n $probe ]]; then rm -rf "$probe"; fi
  vm_build_cleanup "$task_status" "$PWD/build/native-derived" "$PWD/build/native-spm"
}
trap cleanup EXIT

# Where the app downloads its models first (AGENTS.md, Model hosting); Hugging Face is the fallback.
# Same rule as src-tauri/build.rs: MODEL_BASE_URL, else the first non-comment line of the file.
models=${MODEL_BASE_URL-$(grep -v '^[[:space:]]*#' src-tauri/model-base-url.txt | grep -m1 '[^[:space:]]' || true)}
models=$(printf '%s' "$models" | tr -d '[:space:]'); models=${models%/}
echo "Model download server: ${models:-none (Hugging Face only; see src-tauri/model-base-url.txt)}"
if [[ $build == 1 ]]; then
  step "Build Operator ($shell, $commit)"
  if [[ $shell == native ]]; then bash scripts/build-native-app.sh; else bun run app:build; fi
fi
[[ -d $built ]] || die "no build at $built (run without --skip-build)"
if [[ $shell == native ]]; then
  version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$built/Contents/Info.plist")
else
  version=$(/usr/bin/python3 -c 'import json; print(json.load(open("src-tauri/tauri.conf.json"))["version"])')
  bash scripts/check-product.sh "$built"
fi
out=release/$version-$commit
echo "Operator $version ($commit)"
# The app passes its build-time base URL to operator-stt; a stale or --skip-build app may differ.
if [[ -n $models ]]; then
  # grep without -q reads to the end: with pipefail, an early exit would fail `strings`.
  strings "$built/Contents/MacOS/operator" | grep -F "$models" >/dev/null || die "$built was not built with the model server $models (rebuild without --skip-build)"
else
  echo "WARNING: this release downloads its models from Hugging Face only"
fi

step "Sign inside out with the hardened runtime: $identity"
rm -rf "$out"; mkdir -p "$out"
app=$PWD/$out/Operator.app
ditto "$built" "$app"
sign=(--hardened)
if [[ $shell == native ]]; then
  /usr/libexec/PlistBuddy -c "Delete :OperatorDesignKitCommit" "$app/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :OperatorDesignKitCommit string $designkit_commit" "$app/Contents/Info.plist"
  sign+=(--entitlements "$PWD/app/Resources/Operator.entitlements")
fi
gui bash scripts/sign-app.sh "${sign[@]}" "$app" "$identity"
if [[ $shell == native ]]; then
  helpers=("$app/Contents/Helpers/OperatorNative.app" "$app/Contents/Helpers/OperatorSTT.app")
else
  helpers=("$app/Contents/Resources/operator-native" "$app/Contents/Resources/operator-stt")
fi
for code in "$app" "${helpers[@]}"; do
  info=$(codesign -dvv "$code" 2>&1)
  grep -q "flags=0x10000(runtime)" <<<"$info" || die "$code lacks the hardened runtime"
  grep -qF "Authority=$identity" <<<"$info" || die "$code is not signed by $identity"
  grep -q "^Timestamp=" <<<"$info" || die "$code has no secure timestamp"
done
echo "Entitlements of Operator.app:"; codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -p - || true
if [[ $shell == native ]]; then bash scripts/check-native-bundle.sh "$app"; fi
if (( ! notarize_it )); then
  step "Stopped before notarization (--no-notarize): $app is signed and checked, not notarized"
  exit 0
fi

notarize() {  # <file> <log name>
  local result
  result=$(gui xcrun notarytool submit "$1" --keychain-profile "$profile" --wait --output-format json)
  echo "$result" > "$out/$2.json"
  local id status
  id=$(/usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$result")
  status=$(/usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["status"])' <<<"$result")
  gui xcrun notarytool log "$id" --keychain-profile "$profile" "$out/$2-log.json" >/dev/null || true
  [[ $status == Accepted ]] || die "notarization of $1: $status (see $out/$2-log.json)"
  echo "Notarized $1: $status ($id)"
}

step "Notarize and staple the app"
ditto -c -k --keepParent "$app" "$out/Operator-notarize.zip"
notarize "$out/Operator-notarize.zip" notary-app
rm "$out/Operator-notarize.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"

step "Package, sign, notarize and staple the DMG"
dmg=$PWD/$out/Operator-$version.dmg
mkdir -p build
stage=$(mktemp -d "$PWD/build/release-stage.XXXXXX")
ditto "$app" "$stage/Operator.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "Operator" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
rm -rf "$stage"; stage=""
gui codesign --force --sign "$identity" --timestamp "$dmg"
notarize "$dmg" notary-dmg
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"

step "Gatekeeper checks"
spctl -a -vv -t exec "$app"
spctl -a -vv -t open --context context:primary-signature "$dmg"
# As if downloaded: a quarantined copy of the DMG, and of the app inside it.
probe=$(mktemp -d "$PWD/build/release-probe.XXXXXX")
cp "$dmg" "$probe/Operator.dmg"
quarantine="0081;$(printf '%x' "$(date +%s)");Safari;$(uuidgen)"
xattr -w com.apple.quarantine "$quarantine" "$probe/Operator.dmg"
spctl -a -vv -t open --context context:primary-signature "$probe/Operator.dmg"
mount=$(hdiutil attach -nobrowse -readonly -noautoopen "$probe/Operator.dmg" | awk -F'\t' '/\/Volumes\// {print $NF}')
[[ -n $mount ]] || die "could not mount $probe/Operator.dmg"
ditto "$mount/Operator.app" "$probe/Operator.app"
hdiutil detach -quiet "$mount"; mount=""
xattr -w com.apple.quarantine "$quarantine" "$probe/Operator.app"
spctl -a -vv -t exec "$probe/Operator.app"
if command -v syspolicy_check >/dev/null; then syspolicy_check distribution "$probe/Operator.app"; fi
rm -rf "$probe"; probe=""

step "Done: $dmg"
shasum -a 256 "$dmg"
