#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
work=$(mktemp -d "${OPERATOR_SCRATCH:-$PWD/build}/speech-presence.XXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc -O -swift-version 5 shared/SileroPredictor.swift whisper/Sources/OperatorWhisper/Text/SpeechPresence.swift \
  whisper/Sources/OperatorWhisper/Text/SpeechActivity.swift scripts/test-speech-presence.swift -o "$work/check"
phrases=("Thank you" "Thanks for watching" "Send the invoice tomorrow" "Yes" "No")
wavs=()
for phrase in "${phrases[@]}"; do
  say -v Samantha -o "$work/$phrase.aiff" "$phrase."
  afconvert "$work/$phrase.aiff" "$work/$phrase.wav" -f WAVE -d LEI16@16000 -c 1
  wavs+=("$work/$phrase.wav")
done
"$work/check" src-tauri/binaries/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc "${wavs[@]}"
