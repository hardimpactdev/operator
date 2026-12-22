#!/usr/bin/env bash
# Checks keyboard-open-report.sh (and keyboard-open-frames.py) on synthetic recordings
# (keyboard-open-fixtures.py): a clean one must exit 0, one with a row missing in the first opening
# and one with rows out of place in the first opening must exit 1. Needs only python3 and ffmpeg.
set -uo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d "${TMPDIR:-/tmp}/keyboard-open-report.XXXXXX")
trap 'rm -rf "$work"' EXIT
python3 -I scripts/keyboard-open-fixtures.py "$work/fixtures" || exit 1
failures=0
for case in clean:0 missing-row:1 inward:1; do
    name=${case%%:*} want=${case##*:}
    mkdir -p "$work/$name"
    cp "$work/fixtures/$name.mp4" "$work/$name/open.mp4"
    bash scripts/keyboard-open-report.sh "$work/$name" 3 > "$work/$name/report.txt" 2>&1
    got=$?
    if [[ $got -eq $want ]]; then
        echo "ok   $name: exit $got ($(grep -E '^# [0-9]+ openings' "$work/$name/frames.txt"))"
    else
        echo "FAIL $name: exit $got, want $want"
        cat "$work/$name/report.txt"
        failures=$((failures + 1))
    fi
done
exit $((failures > 0))
