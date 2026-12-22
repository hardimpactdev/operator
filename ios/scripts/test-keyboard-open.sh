#!/usr/bin/env bash
# The Operator keyboard must open as one layout (its bottom row slid into place).
# Records the simulator screen while SystemKeyboardTests/testKeyboardOpensInOnePlace opens the
# installed keyboard five times, then measures the key rows in every frame
# (scripts/keyboard-open-frames.py) and copies the keyboard's open-time log. Fails when a frame
# of any opening, the first one too, has a row missing or out of place in the visible sheet.
#
# Usage: test-keyboard-open.sh <simulator udid> <derived data> <output folder>
# The simulator must be booted, with the Operator app installed and the KeyboardHarness built for
# testing (see test-system-keyboard-vm.sh). This script makes Operator's keyboard the first one,
# so the recording shows only Operator's keyboard: the frames are judged without guessing which
# keyboard is up. The report is keyboard-open-report.sh (checked by test-keyboard-open-report.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
sim=$1 derived=$2 output=$3
xcrun simctl spawn "$sim" defaults write com.nckrtl.operator.ios.keyboard operator.keyboardDiagnostics -bool YES
trap 'xcrun simctl spawn "$sim" defaults delete com.nckrtl.operator.ios.keyboard operator.keyboardDiagnostics || true' EXIT
rm -rf "$output/open.xcresult"
mkdir -p "$output"
log_dir=$(xcrun simctl get_app_container "$sim" com.nckrtl.operator.ios data)
keyboard_log=$(find "$(dirname "$(dirname "$log_dir")")" -path '*Caches/keyboard-diagnostics.txt' 2>/dev/null | head -1 || true)
[[ -n $keyboard_log ]] && : > "$keyboard_log"
xcrun simctl spawn "$sim" defaults write -g AppleKeyboards -array com.nckrtl.operator.ios.keyboard 'en_US@sw=QWERTY;hw=Automatic' 'emoji@sw=Emoji'

xcrun simctl io "$sim" recordVideo --codec=h264 --force "$output/open.mp4" > "$output/record.log" 2>&1 &
recorder=$!
sleep 2
TEST_RUNNER_OPERATOR_SYSTEM_KEYBOARD=1 xcodebuild -project Operator.xcodeproj -destination "id=$sim" -derivedDataPath "$derived" \
    -parallel-testing-enabled NO test-without-building -scheme KeyboardHarness -resultBundlePath "$output/open.xcresult" \
    -only-testing:HarnessUITests/SystemKeyboardTests/testKeyboardOpensInOnePlace > "$output/test.log" 2>&1 || status=$?
sleep 1
kill -INT "$recorder"
wait "$recorder" || true

keyboard_log=${keyboard_log:-$(find "$(dirname "$(dirname "$log_dir")")" -path '*Caches/keyboard-diagnostics.txt' 2>/dev/null | head -1 || true)}
[[ -n $keyboard_log ]] && cp "$keyboard_log" "$output/keyboard-log.txt"
if ! grep -h 'OPENTIME' "$output/keyboard-log.txt" > "$output/open-times.txt"; then
    echo "The keyboard did not record an open timing." >&2
    exit 1
fi
# The launch and the five rounds: at least six openings.
bash scripts/keyboard-open-report.sh "$output" 6 || frames_status=$?
exit "${status:-${frames_status:-0}}"
