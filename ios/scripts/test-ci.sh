#!/usr/bin/env bash
# Builds Operator for iPhone and runs the dictation tests on a simulator (CI's "iOS suite").
#
# A GitHub-hosted runner is new for each job, so its installed iPhone simulator is used and kept.
# Everywhere else the script creates its own simulator and deletes it.
#
# OPERATOR_IOS_DERIVED_DATA overrides the build folder. OPERATOR_CI_SIMULATOR names a file for the
# UDID of the created simulator, so the job can delete it if this script is killed.
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/test-storage.sh
python3 scripts/test-simulator-preflight.py
python3 scripts/sync-product-identity.py
xcodegen generate

mkdir -p build
derived=${OPERATOR_IOS_DERIVED_DATA:-$PWD/build/ios-ci-dd}
ready=$(mktemp "${OPERATOR_SCRATCH:-$PWD/build}/fixture-port.XXXXXX")
log=$(mktemp "${OPERATOR_SCRATCH:-$PWD/build}/test-log.XXXXXX")
fixture_pid=
created=
cleanup() {
    if [[ -n $fixture_pid ]]; then
        kill "$fixture_pid" 2>/dev/null || true
        wait "$fixture_pid" 2>/dev/null || true
    fi
    rm -f "$ready" "$log"
    if [[ -n $created ]]; then
        xcrun simctl shutdown "$created" 2>/dev/null || true
        xcrun simctl delete "$created"
    fi
}
trap cleanup EXIT

# The UDID of an installed iPhone with the newest iOS, preferably an iPhone 18 Pro. Empty without one.
installed_simulator() {
    xcrun simctl list devices available -j | python3 -c '
import json, re, sys
phones = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    version = re.search(r"\.iOS-([\d-]+)$", runtime)
    for device in devices if version else ():
        if device["name"].startswith("iPhone"):
            phones.append(([int(part) for part in version[1].split("-")], device["name"] == "iPhone 18 Pro", device["udid"]))
print(max(phones)[2] if phones else "")'
}

sim=
if [[ ${RUNNER_ENVIRONMENT:-} == github-hosted ]]; then sim=$(installed_simulator); fi
if [[ -n $sim ]]; then
    echo "Using the installed simulator $sim."
else
    created=$(xcrun simctl create "operator-ci-$$" "iPhone 18 Pro")
    sim=$created
    if [[ -n ${OPERATOR_CI_SIMULATOR:-} ]]; then echo "$sim" > "$OPERATOR_CI_SIMULATOR"; fi
fi
# It boots while Xcode builds. `bootstatus` below waits for it and reports a failed boot.
xcrun simctl boot "$sim" || true

# Preserve app-group entitlements with ad-hoc signing on the simulator.
build=(xcodebuild -project Operator.xcodeproj -destination "id=$sim"
    -derivedDataPath "$derived" -parallel-testing-enabled NO
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
"${build[@]}" build -scheme Operator
"${build[@]}" build-for-testing -scheme DictationHarness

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
run_tests() {
    xcrun simctl bootstatus "$sim" -b &&
        TEST_RUNNER_OPERATOR_FIXTURE_PORT=$(cat "$ready") \
            "${build[@]}" test-without-building -scheme DictationHarness -only-testing:DictationTests 2>&1 | tee "$log"
}
# The simulator sometimes fails to install or launch the test app. A test that started is never repeated.
simulator_failed() {
    ! grep -q "^Test Case .* started" "$log" &&
        grep -Eq 'IXErrorDomain|FBSOpenApplicationServiceErrorDomain|[Ff]ailed to (install|launch)' "$log"
}
if ! run_tests; then
    simulator_failed || exit 1
    echo 'The simulator did not install or launch the tests. Restarting it for one more try.' >&2
    xcrun simctl shutdown "$sim" || true
    run_tests
fi
