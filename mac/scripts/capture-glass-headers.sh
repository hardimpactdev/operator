#!/usr/bin/env bash
# Capture isolated native fixtures, including system Liquid Glass, in both appearances.
# Use only while the VM desktop is available. No helpers, installed app, or system appearance changes.
# Usage: scripts/capture-glass-headers.sh <absolute-output-folder>
# Build first with test-native.sh; OPERATOR_NATIVE_DERIVED_DATA selects that build.
# OPERATOR_CAPTURE_APP can select a preserved baseline UI bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:?Pass an absolute output folder}
[[ $out == /* ]] || { echo "Use an absolute output folder" >&2; exit 2; }
derived=${OPERATOR_NATIVE_DERIVED_DATA:-$PWD/build/native-derived}
app=${OPERATOR_CAPTURE_APP:-$derived/Build/Products/Debug/Operator.app}
[[ -x $app/Contents/MacOS/operator ]] || { echo "Build the Debug app first" >&2; exit 1; }
mkdir -p "$out"
capture_pid=""
cleanup() {
    if [[ -n $capture_pid ]]; then kill "$capture_pid" 2>/dev/null || true; wait "$capture_pid" 2>/dev/null || true; fi
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$app" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM
capture() {
    local name=$1; shift
    if [[ -n ${OPERATOR_SNAPSHOT_FILTER:-} && $name != *"$OPERATOR_SNAPSHOT_FILTER"* ]]; then return; fi
    local log="$out/$appearance-$name.log"
    local marker='snapshot: current-process fixture window, no services, isolated storage'
    if [[ ${OPERATOR_CAPTURE_RESUME:-0} == 1 && -s $out/$appearance-$name.png ]] && grep -q "$marker" "$log"; then return; fi
    for attempt in 1 2 3; do
        env OPERATOR_UI_DEMO=1 OPERATOR_UI_NATIVE_SNAPSHOT=1 OPERATOR_UI_APPEARANCE="$appearance" \
            OPERATOR_UI_SNAPSHOT="$out/$appearance-$name.png" "$@" \
            "$app/Contents/MacOS/operator" -ApplePersistenceIgnoreState YES >"$log" 2>&1 &
        capture_pid=$!
        for _ in $(seq 150); do
            if ! kill -0 "$capture_pid" 2>/dev/null; then break; fi
            sleep 0.1
        done
        if kill -0 "$capture_pid" 2>/dev/null; then echo "Capture timed out: $name" >&2; exit 1; fi
        if wait "$capture_pid" && [[ -s $out/$appearance-$name.png ]] && grep -q "$marker" "$log"; then
            capture_pid=""
            echo "$out/$appearance-$name.png"
            return
        fi
        capture_pid=""
        # AppKit may transfer key status late when the previous isolated process exits.
        # Preserve the failed log; a fresh fixture must pass the same active-window assertion.
        mv "$log" "$out/$appearance-$name-attempt-$attempt.log"
        sleep 1
    done
    echo "Capture failed after three attempts: $name" >&2
    exit 1
}
for appearance in light dark; do
    capture transcriptions OPERATOR_UI_SCREEN=transcriptions
    capture search OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_SEARCH=the
    capture search-empty-minimum OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_SEARCH=no-match OPERATOR_UI_SIZE=900x560
    capture setup-skip OPERATOR_UI_SCREEN=setup OPERATOR_UI_SETUP=1 OPERATOR_UI_PERMISSIONS=none OPERATOR_UI_STATUS=loading
    capture setup-ready OPERATOR_UI_SCREEN=setup OPERATOR_UI_SETUP=1 OPERATOR_UI_PRACTISED=1
    capture dictionary OPERATOR_UI_SCREEN=dictionary
    capture word OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_DICT_WORD=Operator
    capture commands OPERATOR_UI_SCREEN=commands
    capture saved OPERATOR_UI_SCREEN=saved
    capture triggers OPERATOR_UI_SCREEN=triggers
    capture settings OPERATOR_UI_SCREEN=settings
    capture panel-transcriptions OPERATOR_UI_PANELS=panel OPERATOR_UI_BACKDROP=0
    capture panel-commands OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_BACKDROP=0
    capture panel-transcriptions-scrolled OPERATOR_UI_PANELS=panel OPERATOR_UI_FIXTURE_COPIES=8 OPERATOR_UI_PANEL_SCROLL=140 OPERATOR_UI_BACKDROP=0
    capture panel-transcriptions-older OPERATOR_UI_PANELS=panel OPERATOR_UI_PANEL_SCROLL=600 OPERATOR_UI_BACKDROP=0
    capture panel-transcriptions-long OPERATOR_UI_PANELS=panel OPERATOR_UI_LONG_TRANSCRIPT=1 OPERATOR_UI_BACKDROP=0
    capture panel-scrolled OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_FIXTURE_COPIES=8 OPERATOR_UI_PANEL_SCROLL=140 OPERATOR_UI_BACKDROP=0
    capture panel-search OPERATOR_UI_PANELS=panel OPERATOR_UI_PANEL_SEARCH= OPERATOR_UI_BACKDROP=0
    capture panel-search-transcriptions OPERATOR_UI_PANELS=panel OPERATOR_UI_PANEL_SEARCH=notes OPERATOR_UI_BACKDROP=0
    capture panel-search-commands OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_PANEL_SEARCH=Safari OPERATOR_UI_BACKDROP=0
    capture panel-search-transcriptions-empty OPERATOR_UI_PANELS=panel OPERATOR_UI_PANEL_SEARCH=no-match OPERATOR_UI_BACKDROP=0
    capture panel-search-commands-empty OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_PANEL_SEARCH=no-match OPERATOR_UI_BACKDROP=0
    capture trigger-editor OPERATOR_UI_SCREEN=triggers OPERATOR_UI_EXPAND=trigger-editor
    capture calibration OPERATOR_UI_SCREEN=triggers OPERATOR_UI_EXPAND=calibration
    capture test-connection OPERATOR_UI_SCREEN=settings OPERATOR_UI_SERVER=1 OPERATOR_UI_ACCOUNT=signed-in OPERATOR_UI_SERVER_TEST=passed
done
