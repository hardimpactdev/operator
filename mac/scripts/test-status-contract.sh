#!/bin/bash
# Checks a live GET /status against the fields the host installer reads (scripts/install.sh), with jq.
# Works for the Tauri app and the native app alike; GET only, it never starts a dictation.
#
#   scripts/test-status-contract.sh [port]        default: control.json's port, else 12321
#   scripts/test-status-contract.sh --file x.json check a saved snapshot (app/Core/Tests/Fixtures/status)
#
# The token comes from $OPERATOR_TOKEN or ~/Library/Application Support/com.nckrtl.operator/control.json.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
JQ=/usr/bin/jq
[[ -x $JQ ]] || JQ=jq
CONFIG="$HOME/Library/Application Support/$OPERATOR_DATA_FOLDER/control.json"

if [[ ${1:-} == --file ]]; then
  status=$(cat "$2")
  where=$2
else
  port=${1:-$($JQ -r '.port // empty' "$CONFIG" 2>/dev/null || true)}
  port=${port:-12321}
  token=${OPERATOR_TOKEN:-$($JQ -r '.token // ""' "$CONFIG" 2>/dev/null || true)}
  status=$(curl -s -m 3 ${token:+-H "Authorization: Bearer $token"} "http://127.0.0.1:$port/status") || true
  where="127.0.0.1:$port"
  [[ -n $status ]] || { echo "FAIL: no answer from $where/status (is the Local API on?)"; exit 1; }
fi

failed=0
check() { # name, jq expression that must be true
  if $JQ -e "$2" >/dev/null 2>&1 <<<"$status"; then echo "ok   $1"; else echo "FAIL $1"; failed=1; fi
}

check "a JSON object, not an error reply" 'type == "object" and (has("code") | not)'
# app_busy
check ".status is idle, ready, loading, arming, recording or transcribing" \
  '.status | IN("idle", "ready", "loading", "arming", "recording", "transcribing")'
check ".commandActive is a boolean" '.commandActive | type == "boolean"'
check ".queued is a boolean" '.queued | type == "boolean"'
# app_ready
check ".loaded is a string or null" '.loaded | type == "string" or type == "null"'
check ".server is null or {state: string, keepLocal: boolean}" \
  '.server == null or ((.server.state | type == "string") and (.server.keepLocal | type == "boolean"))'
# app_missing
check ".keyboard.accessibility is a boolean" '.keyboard.accessibility | type == "boolean"'
check ".keyboard.inputMonitoring is a boolean" '.keyboard.inputMonitoring | type == "boolean"'
check ".keyboard.hotkey is a boolean" '.keyboard.hotkey | type == "boolean"'
check ".microphone is a boolean" '.microphone | type == "boolean"'
check ".keyboard.shortcutHotkey.error is a number" '.keyboard.shortcutHotkey.error | type == "number"'

# install.sh's own expressions must evaluate without a jq error.
for expression in \
  '(.status == "ready" or .status == "idle") and (.commandActive | not) and (.queued | not)' \
  '.loaded or (.server.state == "ready" and .server.keepLocal == false)' \
  '[(if .keyboard.accessibility then empty else "Accessibility" end), (if .keyboard.inputMonitoring then empty else "Input Monitoring" end), (if .keyboard.hotkey then empty else "keyboard event tap (the shortcut)" end), (if .microphone then empty else "Microphone" end), (if (.keyboard.shortcutHotkey.error // 0) == 0 then empty else "dictation shortcut (macOS refused its key combination)" end)] | .[]'; do
  if $JQ "$expression" >/dev/null 2>&1 <<<"$status"; then echo "ok   install: ${expression:0:60}…"; else echo "FAIL install: $expression"; failed=1; fi
done

if [[ $failed == 0 ]]; then echo "The /status contract holds ($where)."; else echo "The /status contract is broken ($where): $status"; fi
exit $failed
