#!/usr/bin/env bash
# Tests, builds, signs and checks the native Operator in the macOS development VM, then puts the
# signed app in the VM's shared folder, where scripts/install.sh on your everyday Mac takes it from.
# Run it in the build VM only (OPERATOR_BUILD_VM names its LocalHostName): Xcode builds and tests
# run there; only tested builds move to your everyday Mac.
#
#   scripts/vm-build.sh
#
# Output: build/vm/Operator.app (signed) and <share>/Operator-<commit>.zip, the only Operator zip there
# (older zips are removed only after two days). <share> is
# "/Volumes/My Shared Files/operator" (OPERATOR_VM_SHARE overrides it).
#
# Refuses uncommitted changes in this checkout or in DesignKit (../design-kit), so the zip's
# commit says what was built; OPERATOR_ALLOW_DIRTY=1 builds them anyway, for a test build (the
# commit then ends in -dirty). Signing uses the Developer ID in the VM's dedicated signing
# keychain (scripts/signing.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
trap 'vm_build_cleanup "$?" "$PWD/build/native-derived" "$PWD/build/native-spm" "$PWD/build/helper-native" "$PWD/build/helper-whisper"' EXIT
[[ $# == 0 ]] || { echo "usage: vm-build.sh" >&2; exit 2; }
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo "Run this in the build VM." >&2; exit 1; }
share=${OPERATOR_VM_SHARE:-"/Volumes/My Shared Files/operator"}
step() { printf '\n==> %s\n' "$*"; }
die() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }
# The VM keeps this Developer ID key in a dedicated keychain. Unlock it noninteractively;
# never print the password or require a GUI prompt in a build. The key partition list must
# already permit codesign (configured once when the key is imported).
keychain="$HOME/Library/Keychains/signing.keychain-db"
password_file="$HOME/.config/signing/keychain-password"
unlock_signing_keychain() {
  [[ -f $keychain && -f $password_file ]] || return 0
  step "Unlock the VM signing keychain"
  if ! security unlock-keychain -p "$(cat "$password_file")" "$keychain"; then
    # securityd can hold stale state even with the correct password. A lock/unlock clears it.
    security lock-keychain "$keychain"
    security unlock-keychain -p "$(cat "$password_file")" "$keychain"
  fi
  export OPERATOR_SIGNING_KEYCHAIN="$keychain"
}
unlock_signing_keychain
source scripts/signing.sh
require_signing_identity

# What is built: this checkout's commit and DesignKit's (project.yml: ../../../design-kit/DesignKit).
source scripts/designkit-path.sh
revision=$(git rev-parse HEAD)
commit=$(git rev-parse --short HEAD)
designkit_commit=$(git -C "$designkit" rev-parse --short HEAD)
if [[ -n $(git status --porcelain) ]]; then
  [[ ${OPERATOR_ALLOW_DIRTY:-0} == 1 ]] || die "this checkout has uncommitted changes (OPERATOR_ALLOW_DIRTY=1 builds them anyway):
$(git status --short)"
  commit=$commit-dirty
fi
if [[ -n $(git -C "$designkit" status --porcelain) ]]; then
  [[ ${OPERATOR_ALLOW_DIRTY:-0} == 1 ]] || die "$designkit has uncommitted changes (OPERATOR_ALLOW_DIRTY=1 builds them anyway)"
  designkit_commit=$designkit_commit-dirty
fi
echo "Operator $commit, DesignKit $designkit_commit"

step "Test: OperatorKit and a Debug build (scripts/test-native.sh)"
bash scripts/test-native.sh

step "Build: the helpers and the Release app (scripts/build-native-app.sh)"
bash scripts/build-native-app.sh

# A second thread may be editing this checkout while Xcode runs. Do not label that build
# with a commit it no longer represents. Dirty builds remain explicitly marked test builds.
[[ $(git rev-parse HEAD) == "$revision" ]] || die "HEAD changed during the build; run again"
if [[ ${OPERATOR_ALLOW_DIRTY:-0} != 1 ]]; then
  [[ -z $(git status --porcelain) && -z $(git -C "$designkit" status --porcelain) &&
     $(git -C "$designkit" rev-parse --short HEAD) == "$designkit_commit" ]] \
    || die "the checkout or DesignKit changed during the build; run again"
fi

step "Sign (Developer ID, hardened runtime) and check"
unlock_signing_keychain
stage=build/vm
rm -rf "$stage/Operator.app"
mkdir -p "$stage"
ditto build/native/Operator.app "$stage/Operator.app"
# Which DesignKit the app was built with, for the About page and bug reports.
/usr/libexec/PlistBuddy -c "Delete :OperatorDesignKitCommit" "$stage/Operator.app/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :OperatorDesignKitCommit string $designkit_commit" "$stage/Operator.app/Contents/Info.plist"
bash scripts/sign-app.sh --hardened --entitlements "$PWD/app/Resources/Operator.entitlements" "$stage/Operator.app"
bash scripts/check-native-bundle.sh "$stage/Operator.app"

step "Hand over through the shared folder"
if [[ -d $share || -d $(dirname "$share") ]]; then
  mkdir -p "$share"
  zip=$share/Operator-$commit.zip
  rm -f "$zip.part"
  ditto -c -k --keepParent "$stage/Operator.app" "$zip.part"
  mv "$zip.part" "$zip"
  (cd "$share" && shasum -a 256 "$(basename "$zip")" > "$(basename "$zip").sha256")
  {
    echo "Operator $revision; $OPERATOR_SIGNING_IDENTITY"
    for code in "$stage/Operator.app" "$stage/Operator.app/Contents/Helpers/OperatorNative.app" "$stage/Operator.app/Contents/Helpers/OperatorSTT.app"; do
      echo "$code"
      codesign -d -r- "$code" 2>/dev/null
    done
  } > "$share/REQUIREMENTS.txt"
  find "$share" -maxdepth 1 -name 'Operator-*.zip' ! -name "$(basename "$zip")" -mmin +2880 -delete
  echo "Signed and checked: $PWD/$stage/Operator.app"
  echo "Complete the desktop checks before installing on your everyday Mac."
  echo "On that Mac: OPERATOR_INSTALL_HOST=<its LocalHostName> bash mac/scripts/install.sh   (takes $(basename "$zip"))"
else
  echo "Signed and checked: $PWD/$stage/Operator.app (no shared folder at $share)"
fi
