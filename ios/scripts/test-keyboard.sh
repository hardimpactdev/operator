#!/usr/bin/env bash
# Tests the keyboard in the simulator on the Mac named by OPERATOR_IOS_BUILD_HOST (an ssh host),
# without a phone: copies ios/ there, runs the UI tests of the test app (Harness/, HarnessUITests/)
# on an iPhone 16 Pro Max simulator (440 pt wide) and brings the result summary and the
# screenshots back to /tmp/keyboard-tests here.
#   scripts/test-keyboard.sh [-only-testing:HarnessUITests/KeyboardUITests/testName]
set -euo pipefail
cd "$(dirname "$0")/.."
host="${OPERATOR_IOS_BUILD_HOST:?set OPERATOR_IOS_BUILD_HOST to the Mac (ssh host) that builds}"
rsync -a --delete --exclude build --exclude design --exclude prediction-test ./ "$host:Developer/operator-ios/"
ssh "$host" 'bash -s' -- "$@" <<'REMOTE'
set -uo pipefail
cd ~/Developer/operator-ios
# The newest iOS runtime installed.
RUNTIME=$(xcrun simctl list runtimes available | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+' | sort -t- -k2,2n -k3,3n | tail -1)
NAME="Operator test (iPhone 16 Pro Max, ${RUNTIME##*.})"
SIM=$(xcrun simctl list devices available | grep -F "$NAME" | grep -oE '[0-9A-F-]{36}' | head -1)
if [ -z "$SIM" ]; then
  SIM=$(xcrun simctl create "$NAME" com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max "$RUNTIME")
fi
echo "simulator: $NAME"
rm -rf build/keyboard-tests.xcresult build/keyboard-shots
xcodebuild test -project Operator.xcodeproj -scheme KeyboardHarness -destination "id=$SIM" \
  -derivedDataPath build/harness -resultBundlePath build/keyboard-tests.xcresult "$@" 2>&1 \
  | grep -E "error:|Test Case .* (passed|failed)|XCTAssert|failed \(|TEST (SUCCEEDED|FAILED)|Executed" | sed 's/^.*error: //' | head -80
xcrun xcresulttool get test-results summary --path build/keyboard-tests.xcresult 2>/dev/null \
  | python3 -c "import json,sys; d=json.load(sys.stdin); print(f\"{d['passedTests']} passed, {d['failedTests']} failed\"); [print('FAILED', f['testName'], f['failureText']) for f in d.get('testFailures', [])]"
mkdir -p build/keyboard-shots
xcrun xcresulttool export attachments --path build/keyboard-tests.xcresult --output-path build/keyboard-shots >/dev/null 2>&1 || true
# Screenshots under their names (dark-typing.png, ...).
python3 - <<'PY'
import json, os
d = "build/keyboard-shots"
if os.path.exists(f"{d}/manifest.json"):
    for test in json.load(open(f"{d}/manifest.json")):
        for a in test.get("attachments", []):
            name = (a.get("suggestedHumanReadableName") or "").split("_0_")[0]
            if name and os.path.exists(f"{d}/{a['exportedFileName']}"):
                os.rename(f"{d}/{a['exportedFileName']}", f"{d}/{name}.png")
PY
REMOTE
rm -rf /tmp/keyboard-tests && mkdir -p /tmp/keyboard-tests
scp -q -r "$host:Developer/operator-ios/build/keyboard-shots/." /tmp/keyboard-tests/ 2>/dev/null || true
ls /tmp/keyboard-tests | head -20
