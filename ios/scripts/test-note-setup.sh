#!/usr/bin/env bash
# Simulator-only UI checks. Back up and restore its local notes; never use the phone.
# OPERATOR_IOS_BUILD_HOST: the Mac (ssh host) that runs it; OPERATOR_IOS_SIMULATOR: the simulator's UDID there.
set -euo pipefail
cd "$(dirname "$0")/.."
host="${OPERATOR_IOS_BUILD_HOST:?set OPERATOR_IOS_BUILD_HOST to the Mac (ssh host) that builds}"
sim=${OPERATOR_IOS_SIMULATOR:?set OPERATOR_IOS_SIMULATOR to the simulator UDID on that Mac}
rsync -a --delete --exclude build --exclude design --exclude prediction-test ./ "$host:Developer/operator-ios/"
ssh "$host" "SIM=$(printf %q "$sim") bash -s" <<'REMOTE'
set -euo pipefail
cd ~/Developer/operator-ios
GROUP=$(xcrun simctl get_app_container "$SIM" com.nckrtl.operator.ios groups | cut -f2)
BACKUP=$(mktemp -d /tmp/operator-setup-test.XXXXXX)
xcrun simctl terminate "$SIM" com.nckrtl.operator.ios 2>/dev/null || true
if [ -f "$GROUP/notes.json" ]; then cp "$GROUP/notes.json" "$BACKUP/notes.json"; fi
restore() {
    xcrun simctl terminate "$SIM" com.nckrtl.operator.ios 2>/dev/null || true
    if [ -f "$BACKUP/notes.json" ]; then cp "$BACKUP/notes.json" "$GROUP/notes.json"; else rm -f "$GROUP/notes.json"; fi
    rm -rf "$BACKUP"
}
trap restore EXIT
rm -f "$GROUP/notes.json"
xcodebuild test -project Operator.xcodeproj -scheme Operator -destination "id=$SIM" -derivedDataPath build/sim \
    -only-testing:DeviceUITests/DeviceKeyboardTests/testServerSetupWithoutToken > /tmp/operator-setup-empty-test.log 2>&1
GROUP_PATH="$GROUP" /opt/homebrew/bin/python3 - <<'PY'
import json, os, time, uuid
with open(os.path.join(os.environ['GROUP_PATH'], 'notes.json'), 'w') as f:
    json.dump({'notes': [{'id': str(uuid.uuid4()), 'text': 'Saved on this iPhone', 'created_at': time.time()}],
               'pendingPuts': [], 'pendingDeletes': []}, f)
PY
xcodebuild test -project Operator.xcodeproj -scheme Operator -destination "id=$SIM" -derivedDataPath build/sim \
    -only-testing:DeviceUITests/DeviceKeyboardTests/testSavedNotesWithoutServer \
    -only-testing:DeviceUITests/DeviceKeyboardTests/testConnectionFailureUsesBottomNotice \
    -only-testing:DeviceUITests/DeviceKeyboardTests/testNoteEditorUsesKeyboardControls > /tmp/operator-setup-saved-test.log 2>&1
rg 'Test Case .* (passed|failed)|TEST (SUCCEEDED|FAILED)' /tmp/operator-setup-empty-test.log /tmp/operator-setup-saved-test.log
REMOTE
