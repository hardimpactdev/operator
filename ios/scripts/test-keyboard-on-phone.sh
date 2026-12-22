#!/usr/bin/env bash
# Tests the Operator keyboard in real apps on a phone (DeviceUITests): it takes over the phone for
# about a minute; the phone must be unlocked. Builds and installs Operator on the Mac named by
# OPERATOR_IOS_BUILD_HOST (an ssh host with Xcode, a GUI session and the phone paired), runs the
# tests, and copies the summary and screenshots to /tmp/keyboard-phone here.
#   OPERATOR_IPHONE_UDID: the phone's UDID (xcrun devicectl list devices).
#   OPERATOR_GUI_RUN: optional command that runs xcodebuild in the GUI session (e.g. gui-run).
#   scripts/test-keyboard-on-phone.sh [-only-testing:DeviceUITests/DeviceKeyboardTests/testName]
set -euo pipefail
cd "$(dirname "$0")/.."
host="${OPERATOR_IOS_BUILD_HOST:?set OPERATOR_IOS_BUILD_HOST to the Mac (ssh host) that builds}"
udid=${OPERATOR_IPHONE_UDID:?set OPERATOR_IPHONE_UDID to the UDID of the phone}
rsync -a --delete --exclude build --exclude design --exclude prediction-test ./ "$host:Developer/operator-ios/"
ssh "$host" "D=$(printf %q "$udid") GUI_RUN=$(printf %q "${OPERATOR_GUI_RUN:-}") bash -s" -- "$@" <<'REMOTE'
set -uo pipefail
cd ~/Developer/operator-ios
rm -rf build/phone-tests.xcresult build/phone-shots
${GUI_RUN:-} xcodebuild test -project Operator.xcodeproj -scheme Operator -destination "id=$D" \
  -derivedDataPath build/device -allowProvisioningUpdates -resultBundlePath build/phone-tests.xcresult "$@" 2>&1 \
  | grep -E "error:|Test Case .* (passed|failed)|TEST (SUCCEEDED|FAILED)" | sed 's/^.*error: //' | head -60
xcrun xcresulttool get test-results summary --path build/phone-tests.xcresult 2>/dev/null \
  | python3 -c "import json,sys; d=json.load(sys.stdin); print(f\"{d['passedTests']} passed, {d['failedTests']} failed\"); [print('FAILED', f['testName'], f['failureText'][:300]) for f in d.get('testFailures', [])]"
mkdir -p build/phone-shots
xcrun xcresulttool export attachments --path build/phone-tests.xcresult --output-path build/phone-shots >/dev/null 2>&1 || true
python3 - <<'PY'
import json, os
d = "build/phone-shots"
if os.path.exists(f"{d}/manifest.json"):
    for test in json.load(open(f"{d}/manifest.json")):
        for a in test.get("attachments", []):
            name = (a.get("suggestedHumanReadableName") or "").split("_0_")[0]
            if name and os.path.exists(f"{d}/{a['exportedFileName']}"):
                os.rename(f"{d}/{a['exportedFileName']}", f"{d}/{name}.png")
PY
REMOTE
rm -rf /tmp/keyboard-phone && mkdir -p /tmp/keyboard-phone
scp -q -r "$host:Developer/operator-ios/build/phone-shots/." /tmp/keyboard-phone/ 2>/dev/null || true
ls /tmp/keyboard-phone | grep -v manifest
