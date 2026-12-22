#!/usr/bin/env bash
# Checks the retained Tauri Operator bundle and its last built frontend.
#
#   scripts/check-product.sh <app>
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:?usage: check-product.sh <app>}
id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist")
# Rust and Swift: command routes and actions, Rooms, the planner's proxy, the trials.
native=(routine_inventory plan_routine switch_room url_candidates open_navigation_app
  positionNavigationWindow manageNavigationApp openNavigationURL ensureRegisteredControl ensureAppControl
  .local/bin/rooms CLIPROXY_BASE_URL cliproxy.env)
# UI: the command sections and their storage.
ui=(routine_inventory plan_routine switch_room operator.commandHistory.v1 operator.routines.v1 operator.customTriggers.v1 "Saved commands" "Rooms")
# The speech stack (binary:marker). Swift keeps strings of up to 15 bytes
# inline, where `strings` cannot see them: use longer markers there.
shared=("whisper:cohere_asr" "whisper:operator-stt: route" "whisper:Downloading Whisper Turbo for language detection" "whisper:operator-stt: self pass"
  "whisper:Skipped speech decoding: no speech detected."
  "native:OPERATOR_SENTENCE_CUT" "native:LSApplicationCategoryType" "native:Nothing had keyboard focus" "native:did not reach a text field" "native:Return not pressed" "operator:shortcut-recorded"
  "ui:cohere-transcribe" "ui:record_shortcut" "ui:prepareSpeech" "ui:pasteFailed" "ui:Sentence rewrite" "ui:Paragraphs and lists" "ui:Test connection" "ui:server_token" "ui:server_transcript")
# Collected first: with pipefail, `strings … | grep -q` fails when grep stops reading early.
mkdir -p build
text=$(mktemp "$PWD/build/product-check.XXXXXX")
trap 'rm -f "$text"*' EXIT
strings "$app/Contents/MacOS/operator" > "$text.operator"
strings "$app/Contents/Resources/operator-native" > "$text.native"
strings "$app/Contents/Resources/operator-stt" > "$text.whisper"
cat dist/assets/*.js > "$text.ui"
cat "$text.operator" "$text.native" > "$text"
missing=()
for marker in "${native[@]}"; do
  grep -qF -- "$marker" "$text" || missing+=("$marker")
done
for marker in "${ui[@]}"; do
  grep -qF -- "$marker" "$text.ui" || missing+=("ui:$marker")
done
for entry in "${shared[@]}"; do
  grep -qF -- "${entry#*:}" "$text.${entry%%:*}" || missing+=("$entry")
done
[[ $id == com.nckrtl.operator ]] || { echo "FAILED: unexpected bundle $id" >&2; exit 1; }
for stale in skills.json speech/models-dev.json operator-whisper; do
  [[ ! -e $app/Contents/Resources/$stale ]] || { echo "FAILED: stale $stale" >&2; exit 1; }
done
if (( ${#missing[@]} )); then
  printf 'FAILED: Operator lacks: %s\n' "${missing[*]}" >&2; exit 1
fi
echo "Operator: identity, speech stack and voice command paths check out"
