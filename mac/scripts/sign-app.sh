#!/usr/bin/env bash
# Signs a built Operator app, inside out: the two helper programs, then the app.
#
#   scripts/sign-app.sh [--hardened] [--entitlements <plist>] <app> [identity]
#
# identity: optional, and only the one in scripts/signing.sh is accepted (another identity resets
# Operator's macOS permissions).
# OPERATOR_SIGNING_KEYCHAIN selects an explicit keychain (vm-build.sh sets it in the build VM).
# --hardened adds the hardened runtime and a secure timestamp, as a Developer ID build for
# notarization needs. --entitlements names the app's entitlements: default the Tauri app's
# src-tauri/Entitlements.plist; the native app's are app/Resources/Operator.entitlements.
# Both helpers record or run on their own, so each is signed with its own identifier;
# operator-native records the microphone, so it gets the app's audio-input entitlement.
# mlx.metallib, cohere-kernels.metallib, gemma-kernels.metallib, silero-vad/*.mlmodelc, speech/ and the SwiftPM resource bundles are data: the
# app's signature seals them.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
usage="usage: sign-app.sh [--hardened] [--entitlements <plist>] <app> [identity]"
root=$(cd "$(dirname "$0")/.." && pwd)
hardened=0
entitlements=$root/src-tauri/Entitlements.plist
while [[ ${1:-} == --* ]]; do
  case $1 in
    --hardened) hardened=1; shift ;;
    --entitlements) entitlements=${2:?$usage}; shift 2 ;;
    *) echo "$usage" >&2; exit 2 ;;
  esac
done
app=${1:?$usage}
[[ -f $entitlements ]] || { echo "No entitlements at $entitlements" >&2; exit 1; }
source "$root/scripts/signing.sh"
identity=${2:-$OPERATOR_SIGNING_IDENTITY}
if [[ $identity != "$OPERATOR_SIGNING_IDENTITY" ]]; then
  echo "Refusing to sign with \"$identity\": Operator is signed with \"$OPERATOR_SIGNING_IDENTITY\" (scripts/signing.sh)." >&2
  exit 1
fi
require_signing_identity
options=(--force --sign "$identity")
if [[ -n ${OPERATOR_SIGNING_KEYCHAIN:-} ]]; then
  [[ -f $OPERATOR_SIGNING_KEYCHAIN ]] || { echo "No signing keychain at $OPERATOR_SIGNING_KEYCHAIN" >&2; exit 1; }
  options+=(--keychain "$OPERATOR_SIGNING_KEYCHAIN")
fi
if [[ $hardened == 1 ]]; then options+=(--options runtime --timestamp); fi
# Native bundles have their own LaunchServices identity. Keep the existing code identifiers.
# The retained Tauri shell still has the legacy bare-executable layout.
native=$app/Contents/Helpers/OperatorNative.app
whisper=$app/Contents/Helpers/OperatorSTT.app
if [[ ! -d $native ]]; then
  native=$app/Contents/Resources/operator-native
  whisper=$app/Contents/Resources/operator-stt
fi
codesign "${options[@]}" --identifier "$OPERATOR_BUNDLE_ID.native" --entitlements "$entitlements" "$native"
codesign "${options[@]}" --identifier "$OPERATOR_BUNDLE_ID.whisper" "$whisper"
codesign "${options[@]}" --entitlements "$entitlements" "$app"
codesign --verify --deep --strict "$app"
