#!/usr/bin/env bash
# All local UI checks run headlessly on a new, disposable simulator in the build VM.
# No physical device, installed Mac app, certificate or shared simulator is touched.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $(/usr/sbin/scutil --get LocalHostName) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo 'Run in the build VM.' >&2; exit 1; }
source scripts/vm-build-cleanup.sh
mkdir -p build
output=${OPERATOR_IOS_EVIDENCE:-$(mktemp -d "$PWD/build/ios-evidence.XXXXXX")}
mkdir -p "$output"
output=$(cd "$output" && pwd)
derived=${OPERATOR_IOS_DERIVED_DATA:-$PWD/build/ios-vm-dd}
sim=
cleanup() {
    local task_status=$?
    if [[ -n $sim ]]; then
        xcrun simctl shutdown "$sim" 2>/dev/null || true
        xcrun simctl delete "$sim" 2>/dev/null || true
    fi
    vm_build_cleanup "$task_status" "$derived"
}
trap cleanup EXIT
bash scripts/test-storage.sh > "$output/storage.log"
python3 scripts/test-simulator-preflight.py > "$output/preflight-test.log"
python3 scripts/sync-product-identity.py
xcodegen generate
identity() { sed -n "s/.*static let $1 = \"\([^\"]*\)\".*/\1/p" Shared/ProductIdentity.swift; }
app_id=$(identity appBundleID)
group_id=$(identity appGroup)
sim=$(xcrun simctl create "OperatorRename-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max com.apple.CoreSimulator.SimRuntime.iOS-27-0)
xcrun simctl boot "$sim"
xcrun simctl bootstatus "$sim" -b > "$output/boot.log" 2>&1
# Ad-hoc signing preserves app-group entitlements. No provisioning updates or certificates.
build=(xcodebuild -jobs 4 -project Operator.xcodeproj -destination "id=$sim" -derivedDataPath "$derived" -parallel-testing-enabled NO -collect-test-diagnostics never CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
"${build[@]}" build-for-testing -scheme Operator > "$output/build.log" 2>&1
python3 scripts/check-simulator-app.py "$derived/Build/Products/Debug-iphonesimulator/Operator.app" > "$output/preflight.log"
xcrun simctl install "$sim" "$derived/Build/Products/Debug-iphonesimulator/Operator.app"
xcrun simctl status_bar "$sim" override --time '9:41' --batteryState charged --batteryLevel 100
for appearance in light dark; do
    xcrun simctl ui "$sim" appearance "$appearance"
    "${build[@]}" test-without-building -scheme Operator -resultBundlePath "$output/onboarding-$appearance.xcresult" \
        -only-testing:DeviceUITests/RenameScreensTests/testOnboardingAndSettings \
        -only-testing:DeviceUITests/RenameScreensTests/testReturnPromptOverSetupAndSettings \
        -only-testing:DeviceUITests/RenameScreensTests/testDictionaryAndKeyboardSetup \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testServerSetupWithoutToken \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testServerAddressHasQRScanner \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testPairingLinkAsksBeforeConnecting \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testTranscriptionLanguagePersists > "$output/onboarding-$appearance.log" 2>&1
    xcrun xcresulttool export attachments --path "$output/onboarding-$appearance.xcresult" --output-path "$output/captures/onboarding-$appearance" > /dev/null
 done
# This new simulator belongs only to this script. Seed its shared notes for offline UI checks.
group=$(xcrun simctl get_app_container "$sim" "$app_id" "$group_id")
python3 - "$group/notes.json" <<'PY'
import datetime, json, sys, time, uuid
from pathlib import Path
now = time.time()
notes = [{'id': str(uuid.uuid4()), 'text': 'Saved on this iPhone', 'created_at': now}]
notes += [{'id': str(uuid.uuid4()), 'text': f'Today note {i}', 'created_at': now - i * 60} for i in range(1, 41)]
old = datetime.datetime(2026, 10, 1, 12, tzinfo=datetime.timezone.utc).timestamp()
notes.append({'id': str(uuid.uuid4()), 'text': 'Older saved note', 'created_at': old})
notes += [{'id': str(uuid.uuid4()), 'text': f'Older note {i}', 'created_at': old - i * 60} for i in range(1, 31)]
Path(sys.argv[1]).write_text(json.dumps({'notes': notes, 'pendingPuts': [], 'pendingDeletes': []}))
PY
for appearance in light dark; do
    xcrun simctl ui "$sim" appearance "$appearance"
    "${build[@]}" test-without-building -scheme Operator -resultBundlePath "$output/notes-$appearance.xcresult" \
        -only-testing:DeviceUITests/RenameScreensTests/testSavedNotesAndEditor \
        -only-testing:DeviceUITests/RenameScreensTests/testReturnPromptOverNotesAndEditor \
        -only-testing:DeviceUITests/RenameScreensTests/testDayHeaderFollowsNotes \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testSavedNotesWithoutServer \
        -only-testing:DeviceUITests/DeviceKeyboardTests/testNoteEditorUsesKeyboardControls > "$output/notes-$appearance.log" 2>&1
    xcrun xcresulttool export attachments --path "$output/notes-$appearance.xcresult" --output-path "$output/captures/notes-$appearance" > /dev/null
 done
# WidgetKit's simulator host can leave a blank cell when re-requesting an activity.
# Capture one complete activity per appearance after a fresh boot of our own device.
for appearance in light dark; do
    xcrun simctl shutdown "$sim"
    xcrun simctl boot "$sim"
    xcrun simctl bootstatus "$sim" -b > "$output/widget-boot-$appearance.log" 2>&1
    xcrun simctl ui "$sim" appearance "$appearance"
    "${build[@]}" test-without-building -scheme Operator -resultBundlePath "$output/widget-$appearance.xcresult" \
        -only-testing:DeviceUITests/RenameScreensTests/testRecordingActivitySnapshot > "$output/widget-$appearance.log" 2>&1
    xcrun xcresulttool export attachments --path "$output/widget-$appearance.xcresult" --output-path "$output/captures/widget-$appearance" > /dev/null
done
"${build[@]}" test -scheme KeyboardHarness -resultBundlePath "$output/keyboard.xcresult" > "$output/keyboard.log" 2>&1
xcrun xcresulttool export attachments --path "$output/keyboard.xcresult" --output-path "$output/captures/keyboard" > /dev/null
swiftc Shared/ProductIdentity.swift App/PairingLink.swift scripts/test-pairing-link.swift -o "$output/pairing-test"
"$output/pairing-test" > "$output/pairing.log"
swiftc Shared/ProductIdentity.swift App/NotesStore.swift scripts/test-notes-store.swift -o "$output/notes-test"
"$output/notes-test" > "$output/notes.log"
swiftc Keyboard/HeldDelete.swift scripts/test-held-delete.swift -o "$output/held-delete-test"
"$output/held-delete-test" > "$output/held-delete.log"
swiftc Keyboard/TrackpadMotion.swift Keyboard/TextMemory.swift Keyboard/TrackpadCursor.swift scripts/test-trackpad.swift -o "$output/trackpad-test"
"$output/trackpad-test" > "$output/trackpad.log"
printf 'iOS tests and captures: %s\n' "$output"
