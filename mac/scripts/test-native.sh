#!/usr/bin/env bash
# Tests the native Operator: OperatorKit's Swift tests (mac/app/Core), then a Debug build of the app,
# so a change in OperatorKit or DesignKit that breaks the app fails here too.
#
#   scripts/test-native.sh [swift test arguments, e.g. --filter OperatorCoreTests]
#
# Build folders: SwiftPM $PWD/build/native-spm, derived data $PWD/build/native-derived (OPERATOR_NATIVE_SPM and
# OPERATOR_NATIVE_DERIVED_DATA override them).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/vm-build-cleanup.sh
spm=${OPERATOR_NATIVE_SPM:-$PWD/build/native-spm}
derived=${OPERATOR_NATIVE_DERIVED_DATA:-$PWD/build/native-derived}

mkdir -p build
task_frontmost_check=$(mktemp -d "${OPERATOR_SCRATCH:-$PWD/build}/frontmost-check.XXXXXX")
trap 'task_status=$?; rm -rf "$task_frontmost_check"; vm_build_cleanup "$task_status" "$spm" "$derived"' EXIT
swiftc native/Sources/OperatorNative/FrontmostPID.swift scripts/test-frontmost-pid.swift -o "$task_frontmost_check/check"
"$task_frontmost_check/check"

bash scripts/test-demo-storage.sh
bash scripts/test-update-watcher.sh

swift test --package-path app/Core --scratch-path "$spm" "$@"

bash scripts/generate-native-project.sh
xcodebuild -project app/Operator.xcodeproj -scheme Operator -configuration Debug \
  -derivedDataPath "$derived" -destination 'platform=macOS,arch=arm64' -quiet build
# Xcode registers each built app with LaunchServices. This build has the installed Operator's bundle
# ID, so take it out again: `open -b com.nckrtl.operator` and the login item must keep finding
# ~/Applications/Operator.app. An up-to-date build is not registered (-10814): that is fine.
"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" -u "$derived/Build/Products/Debug/Operator.app" 2>/dev/null || true
echo "OperatorKit tests passed; the app builds."
