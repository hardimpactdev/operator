#!/usr/bin/env bash
# The report of test-keyboard-open.sh, on its output folder: measures every frame of open.mp4
# (keyboard-open-frames.py, into frames.txt) and prints the test's outcome, the wrong frames, the
# summary and the open times. Exits 1 when a frame is wrong or too few openings were recorded;
# a clean report exits 0 (no wrong frame is not an error). scripts/test-keyboard-open-report.sh
# checks both.
#
# Usage: keyboard-open-report.sh <output folder> [openings, default 6: the launch and five rounds]
set -uo pipefail
cd "$(dirname "$0")/.."
output=$1 openings=${2:-6}
python3 -I scripts/keyboard-open-frames.py "$output/open.mp4" --openings "$openings" > "$output/frames.txt"
status=$?
[[ -f $output/test.log ]] && { grep -E 'Test Case|error:' "$output/test.log" || true; } | tail -20
{ grep '^FAIL' "$output/frames.txt" || true; } | head -40
tail -3 "$output/frames.txt"
[[ -f $output/open-times.txt ]] && cat "$output/open-times.txt"
[[ $status -eq 0 ]] || echo "keyboard-open-frames: rows missing or out of place (see $output/frames.txt)" >&2
exit "$status"
