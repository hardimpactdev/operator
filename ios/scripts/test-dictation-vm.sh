#!/usr/bin/env bash
# Real iOS drivers with synthetic audio and a local protocol fixture. No physical-device claim.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo 'Run in the build VM.' >&2; exit 1; }
mkdir -p build
output=${OPERATOR_IOS_EVIDENCE:-$(mktemp -d "$PWD/build/dictation-evidence.XXXXXX")}
mkdir -p "$output"
output=$(cd "$output" && pwd)
derived=${OPERATOR_IOS_DERIVED_DATA:-$PWD/build/dictation-test-dd}
sim=
fixture_pid=
cleanup() {
    local status=$?
    if [[ -n $fixture_pid ]]; then kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; fi
    if [[ -n $sim ]]; then
        xcrun simctl shutdown "$sim" 2>/dev/null || true
        xcrun simctl delete "$sim" 2>/dev/null || true
    fi
    df -h /System/Volumes/Data > "$output/disk-after.txt"
    return "$status"
}
trap cleanup EXIT
# The caller must run vm-disk-guard with cleanup disabled or scoped to owned intermediates.
# Never invoke its global cleanup here: other agents share the VM.
df -h /System/Volumes/Data > "$output/disk-before.txt"
rm -f "$output/fixture-ready"
python3 scripts/dictation-fixture.py --port 0 --ready-file "$output/fixture-ready" > "$output/fixture.log" 2>&1 &
fixture_pid=$!
for _ in {1..100}; do
    kill -0 "$fixture_pid" 2>/dev/null || { cat "$output/fixture.log" >&2; exit 1; }
    [[ -f $output/fixture-ready ]] && break
    sleep 0.1
done
[[ -f $output/fixture-ready ]] || { echo 'Fixture did not start.' >&2; exit 1; }
xcodegen generate
sim=$(xcrun simctl create "OperatorDictation-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max com.apple.CoreSimulator.SimRuntime.iOS-27-0)
printf '%s\n' "$sim" > "$output/simulator.txt"
test_status=0
TEST_RUNNER_OPERATOR_FIXTURE_PORT=$(cat "$output/fixture-ready") \
xcodebuild -project Operator.xcodeproj -scheme DictationHarness -destination "id=$sim" \
    -derivedDataPath "$derived" -jobs 4 -parallel-testing-enabled NO -collect-test-diagnostics never \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    -resultBundlePath "$output/dictation.xcresult" "$@" test > "$output/dictation.log" 2>&1 || test_status=$?
if [[ -f $output/dictation.xcresult/Info.plist ]]; then
    xcrun xcresulttool get test-results summary --path "$output/dictation.xcresult" > "$output/summary.json"
fi
printf 'Dictation lifecycle evidence: %s\n' "$output"
exit "$test_status"
