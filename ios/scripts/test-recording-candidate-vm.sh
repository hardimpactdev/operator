#!/usr/bin/env bash
# Build and check the candidate in owned derived data. Only this script's simulator/video process.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || exit 1
derived=${OPERATOR_IOS_DERIVED_DATA:?Set owned derived-data path}
output=${OPERATOR_IOS_EVIDENCE:?Set a new evidence path}
mkdir -p "$output"
sim=
video_pid=
cleanup() {
    local status=$?
    if [[ -n $video_pid ]]; then kill -INT "$video_pid" 2>/dev/null || true; wait "$video_pid" || true; fi
    if [[ -n $sim ]]; then xcrun simctl shutdown "$sim" 2>/dev/null || true; xcrun simctl delete "$sim" 2>/dev/null || true; fi
    return "$status"
}
trap cleanup EXIT
sim=$(xcrun simctl create "OperatorRecordingCandidate-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max com.apple.CoreSimulator.SimRuntime.iOS-27-0)
printf '%s\n' "$sim" > "$output/simulator.txt"
overall=0
if [[ $# -gt 0 ]]; then
    tests=("$@")
else
    tests=(RenameScreensTests/testRecordingTimerWithoutMeterUpdates DeviceKeyboardTests/testLockScreenWaveformMoves)
fi
for test in "${tests[@]}"; do
    name=${test##*/}
    xcrun simctl boot "$sim"
    xcrun simctl bootstatus "$sim" -b > "$output/$name-boot.log" 2>&1
    xcrun simctl status_bar "$sim" override --time '9:41' --batteryState charged --batteryLevel 100
    xcrun simctl io "$sim" recordVideo "$output/$name.mov" > "$output/$name-video.log" 2>&1 &
    video_pid=$!
    status=0
    xcodebuild -jobs 4 -project Operator.xcodeproj -scheme Operator -destination "id=$sim" \
        -derivedDataPath "$derived" -parallel-testing-enabled NO -collect-test-diagnostics never \
        CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
        -resultBundlePath "$output/$name.xcresult" -only-testing:"DeviceUITests/$test" \
        test > "$output/$name.log" 2>&1 || status=$?
    kill -INT "$video_pid" 2>/dev/null || true
    wait "$video_pid" || true
    video_pid=
    xcrun xcresulttool get test-results summary --path "$output/$name.xcresult" > "$output/$name-summary.json"
    xcrun xcresulttool export attachments --path "$output/$name.xcresult" --output-path "$output/captures/$name" >/dev/null
    xcrun simctl shutdown "$sim"
    if [[ $status != 0 ]]; then overall=$status; fi
done
exit "$overall"
