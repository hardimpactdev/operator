#!/usr/bin/env bash
# The installed Operator keyboard extension, as iOS hosts it, against Apple's keyboard in a real
# text view (HarnessUITests/SystemKeyboardTests). Runs headlessly on a new, disposable simulator
# in the build VM. No physical device, certificate or shared simulator is touched.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo 'Run in the build VM.' >&2; exit 1; }
mkdir -p build
output=${OPERATOR_IOS_EVIDENCE:-$(mktemp -d "$PWD/build/system-keyboard.XXXXXX")}
mkdir -p "$output"
derived=${OPERATOR_IOS_DERIVED_DATA:-$PWD/build/system-keyboard-dd}
sim=$(xcrun simctl create "OperatorSystemKeyboard-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max com.apple.CoreSimulator.SimRuntime.iOS-27-0)
trap 'xcrun simctl shutdown "$sim" 2>/dev/null || true; xcrun simctl delete "$sim" 2>/dev/null || true' EXIT
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b > "$output/boot.log" 2>&1
xcodegen generate > /dev/null
# Ad-hoc signing keeps the app group, which the keyboard needs.
build=(xcodebuild -jobs 4 -project Operator.xcodeproj -destination "id=$sim" -derivedDataPath "$derived" -parallel-testing-enabled NO -collect-test-diagnostics never CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
"${build[@]}" build -scheme Operator > "$output/app-build.log" 2>&1
xcrun simctl install "$sim" "$derived/Build/Products/Debug-iphonesimulator/Operator.app"
# The keyboard list as Settings would write it: Apple's, Operator's, emoji.
xcrun simctl spawn "$sim" defaults write -g AppleKeyboards -array 'en_US@sw=QWERTY;hw=Automatic' com.nckrtl.operator.ios.keyboard 'emoji@sw=Emoji'
xcrun simctl spawn "$sim" defaults write -g AppleKeyboardsExpanded -int 1
TEST_RUNNER_OPERATOR_SYSTEM_KEYBOARD=1 "${build[@]}" test -scheme KeyboardHarness -resultBundlePath "$output/system-keyboard.xcresult" \
    -only-testing:HarnessUITests/SystemKeyboardTests "$@" > "$output/system-keyboard.log" 2>&1 || status=$?
grep -h '^TRACKPAD' "$output/system-keyboard.log" > "$output/trackpad-against-apple.txt" || true
xcrun xcresulttool export attachments --path "$output/system-keyboard.xcresult" --output-path "$output/captures" > /dev/null 2>&1 || true
printf 'System keyboard tests: %s\n' "$output"
exit "${status:-0}"
