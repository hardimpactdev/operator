#!/usr/bin/env bash
# Records the system's Live Activity views while RecordingEnvelopeTests plays a scripted envelope.
# Simulator only, in the build VM. Uses the caller's own simulator and derived data; touches nothing else.
#   SIM=<udid> OPERATOR_IOS_DERIVED_DATA=<dir> OPERATOR_IOS_EVIDENCE=<dir> \
#   bash scripts/test-island-waveform-vm.sh <run-name> [Script|Constant|Stale] [phases] [interval] [controls 0|1] [second 0|1]
# ENVELOPE_CANCEL=1 ends the run by tapping Cancel on the lock screen. ENVELOPE_ARGS adds app
# launch arguments, for example "-liveActivity.playback jump".
# Output in $OPERATOR_IOS_EVIDENCE/<run-name>/: screen.mov, video-start.txt (uptime of the first
# frame), test.log (ENVELOPE-MARK lines with uptime), envelope-check.jsonl (script, buffers,
# submitted states), captures/ and the result bundle. Analyse it:
#   swiftc -O -o <tools>/measure-bars scripts/island-waveform/measure-bars.swift
#   python3 scripts/island-waveform/analyze.py <run> <tools>   (onset/offset, gaps, freeze, controls)
#   python3 scripts/island-waveform/match.py <run>             (Random mode: which snapshots appeared)
# filmstrip.swift stacks crops of the recording for looking at motion frame by frame.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo 'Run in the build VM.' >&2; exit 1; }
sim=${SIM:?Set SIM to your own simulator}
derived=${OPERATOR_IOS_DERIVED_DATA:?Set owned derived-data path}
name=${1:?run name}
mode=${2:-Script}
phases=${3:-compact:60,lock:150,expanded:30}
interval=${4:-0}
controls=${5:-0}
second=${6:-0}
out=${OPERATOR_IOS_EVIDENCE:?Set an evidence path}/$name
mkdir -p "$out"
video_pid=
cleanup() {
    local status=$?
    if [[ -n $video_pid ]]; then kill -INT "$video_pid" 2>/dev/null || true; wait "$video_pid" 2>/dev/null || true; fi
    return "$status"
}
trap cleanup EXIT
xcrun simctl bootstatus "$sim" -b > "$out/boot.log" 2>&1
xcrun simctl status_bar "$sim" override --time '9:41' --batteryState charged --batteryLevel 100
xcrun simctl privacy "$sim" grant microphone com.nckrtl.operator.ios || true
xcrun simctl io "$sim" recordVideo --codec h264 --force "$out/screen.mov" > "$out/video.log" 2>&1 &
video_pid=$!
for _ in {1..100}; do
    grep -q 'Recording started' "$out/video.log" 2>/dev/null && break
    sleep 0.05
done
python3 -c 'import time; print(time.clock_gettime(time.CLOCK_UPTIME_RAW))' > "$out/video-start.txt"
status=0
TEST_RUNNER_ENVELOPE_MODE=$mode TEST_RUNNER_ENVELOPE_PHASES=$phases TEST_RUNNER_ENVELOPE_INTERVAL=$interval \
TEST_RUNNER_ENVELOPE_CONTROLS=$controls TEST_RUNNER_ENVELOPE_SECOND_ACTIVITY=$second TEST_RUNNER_ENVELOPE_CANCEL=${ENVELOPE_CANCEL:-0} TEST_RUNNER_ENVELOPE_ARGS="${ENVELOPE_ARGS:-}" \
xcodebuild -project Operator.xcodeproj -scheme Operator -destination "id=$sim" -derivedDataPath "$derived" \
    -parallel-testing-enabled NO -collect-test-diagnostics never \
    -resultBundlePath "$out/test.xcresult" -only-testing:DeviceUITests/RecordingEnvelopeTests/testEnvelopeScriptSurfaces \
    test-without-building > "$out/test.log" 2>&1 || status=$?
kill -INT "$video_pid" 2>/dev/null || true
wait "$video_pid" 2>/dev/null || true
video_pid=
container=$(xcrun simctl get_app_container "$sim" com.nckrtl.operator.ios data)
cp "$container/Library/Caches/envelope-check.jsonl" "$out/" 2>/dev/null || true
defaults_file="$container/Library/Preferences/com.nckrtl.operator.ios.plist"
[[ -f $defaults_file ]] && python3 -c 'import json, plistlib, sys; d = plistlib.load(open(sys.argv[1], "rb")).get("diagnostics.liveActivity"); print(json.dumps(d, indent=1, default=str))' "$defaults_file" > "$out/diagnostics-liveActivity.json" || true
xcrun xcresulttool export attachments --path "$out/test.xcresult" --output-path "$out/captures" >/dev/null 2>&1 || true
grep -E 'ENVELOPE-MARK|error|Test Case' "$out/test.log" > "$out/marks.txt" || true
echo "run $name status $status"
exit "$status"
