#!/usr/bin/env bash
# Isolated layout captures; never claim active-window/glass or audible playback acceptance.
# For native interaction, use OPERATOR_UI_PANELS=panel-live OPERATOR_UI_REVIEW_PROBE=<dir>.
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:-$PWD/build/native-derived/Build/Products/Debug/Operator.app}
out=${2:-$PWD/build/review-polish-evidence/ui}
mkdir -p "$out"
# Caller owns the shared GUI lock, even for isolated fixture processes.
[[ -d /tmp/vm-gui.lock ]] || { echo 'Acquire /tmp/vm-gui.lock first.' >&2; exit 1; }
for appearance in light dark; do
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_REVIEW=1 OPERATOR_UI_REVIEW_HISTORY=1 OPERATOR_UI_REVIEW_DIRTY=1 \
    OPERATOR_UI_SIZE=660x740 OPERATOR_UI_APPEARANCE="$appearance" OPERATOR_UI_SNAPSHOT="$out/review-layout-$appearance.png" \
    "$app/Contents/MacOS/operator" > "$out/review-layout-$appearance.log" 2>&1
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_PANELS=panel OPERATOR_UI_REVIEW=1 OPERATOR_UI_REVIEW_HISTORY=1 \
    OPERATOR_UI_SIZE=360x620 OPERATOR_UI_PANEL_LAYOUT_SNAPSHOT=1 OPERATOR_UI_APPEARANCE="$appearance" \
    OPERATOR_UI_SNAPSHOT="$out/menu-layout-$appearance.png" "$app/Contents/MacOS/operator" > "$out/menu-layout-$appearance.log" 2>&1
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_REVIEW=1 OPERATOR_UI_REVIEW_FAULT=1 \
    OPERATOR_UI_SIZE=660x900 OPERATOR_UI_APPEARANCE="$appearance" OPERATOR_UI_SNAPSHOT="$out/review-fault-$appearance.png" \
    "$app/Contents/MacOS/operator" > "$out/review-fault-$appearance.log" 2>&1
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_PANELS=panel OPERATOR_UI_GRADES=1 \
    OPERATOR_UI_SIZE=360x620 OPERATOR_UI_PANEL_LAYOUT_SNAPSHOT=1 OPERATOR_UI_APPEARANCE="$appearance" \
    OPERATOR_UI_SNAPSHOT="$out/menu-grades-$appearance.png" "$app/Contents/MacOS/operator" > "$out/menu-grades-$appearance.log" 2>&1
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_REVIEW=1 \
    OPERATOR_UI_SIZE=660x900 OPERATOR_UI_APPEARANCE="$appearance" OPERATOR_UI_SNAPSHOT="$out/review-unmarked-$appearance.png" \
    "$app/Contents/MacOS/operator" > "$out/review-unmarked-$appearance.log" 2>&1
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_REVIEW=1 OPERATOR_UI_REVIEW_FAULT=formatting \
    OPERATOR_UI_SIZE=660x900 OPERATOR_UI_APPEARANCE="$appearance" OPERATOR_UI_SNAPSHOT="$out/review-fault-formatting-$appearance.png" \
    "$app/Contents/MacOS/operator" > "$out/review-fault-formatting-$appearance.log" 2>&1
done
