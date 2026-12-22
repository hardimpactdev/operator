#!/usr/bin/env bash
# Recorded command input for the build VM desktop checks. The helper opens current.wav anew
# for each recording, so selecting another clip does not require restarting Operator.
#   bash mac/scripts/command-test-audio.sh prepare
#   bash mac/scripts/command-test-audio.sh open-safari-left|safari-left
set -euo pipefail
[[ $(hostname -s) == "${OPERATOR_BUILD_VM:?set OPERATOR_BUILD_VM to the LocalHostName of the build VM}" ]] || { echo 'Run this only in the build VM.' >&2; exit 1; }
folder="$HOME/operator-e2e/commands"
selection=${1:-prepare}
case "$selection" in
  prepare)
    mkdir -p "$folder"
    say -v Samantha -o "$folder/open-safari-left.aiff" 'open Safari and move it left'
    say -v Samantha -o "$folder/safari-left.aiff" 'Safari left'
    for name in open-safari-left safari-left; do
      afconvert "$folder/$name.aiff" "$folder/$name.wav" -f WAVE -d LEI16@16000 -c 1
    done
    selection=open-safari-left
    ;;
  open-safari-left|safari-left) ;;
  *) echo 'usage: command-test-audio.sh prepare|open-safari-left|safari-left' >&2; exit 2 ;;
esac
[[ -s "$folder/$selection.wav" ]] || { echo 'Run command-test-audio.sh prepare first.' >&2; exit 1; }
# Replace the link atomically; an active recording has already loaded its samples in memory.
link="$folder/.current-$$.wav"
trap 'rm -f "$link"' EXIT
ln -s "$selection.wav" "$link"
mv -f "$link" "$folder/current.wav"
echo "Next recording: $selection ($folder/current.wav)"
