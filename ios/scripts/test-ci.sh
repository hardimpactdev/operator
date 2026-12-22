#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/test-storage.sh
python3 scripts/test-simulator-preflight.py
python3 scripts/sync-product-identity.py
xcodegen generate

mkdir -p build
ready=$(mktemp "$PWD/build/fixture-port.XXXXXX")
fixture_pid=
sim=
cleanup() {
    if [[ -n $fixture_pid ]]; then
        kill "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    rm -f "$ready"
    if [[ -n $sim ]]; then
        xcrun simctl shutdown "$sim" 2>/dev/null || true
        xcrun simctl delete "$sim"
    fi
}
trap cleanup EXIT

sim=$(xcrun simctl create "operator-ci-$$" "iPhone 18 Pro")
xcrun simctl bootstatus "$sim" -b

# Preserve app-group entitlements with ad-hoc signing on the simulator.
build=(xcodebuild -project Operator.xcodeproj -destination "id=$sim"
    -derivedDataPath "$PWD/build/ios-ci-dd" -parallel-testing-enabled NO
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
"${build[@]}" build -scheme Operator

# DictationLifecycleTests talk to a local fixture on an ephemeral port.
python3 scripts/dictation-fixture.py --port 0 --ready-file "$ready" &
fixture_pid=$!
# Python can spend tens of seconds resolving the loopback hostname during bind.
deadline=$((SECONDS + 90))
while [[ ! -s $ready && $SECONDS -lt $deadline ]]; do
    kill -0 "$fixture_pid"
    sleep 0.1
done
[[ -s $ready ]] || { echo 'Dictation fixture did not start within 90 seconds.' >&2; exit 1; }

# Operator's test action runs DeviceUITests. Only run the harness unit tests.
TEST_RUNNER_OPERATOR_FIXTURE_PORT=$(cat "$ready") \
    "${build[@]}" test -scheme DictationHarness -only-testing:DictationTests
