#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
task_voice_reference=$(mktemp "${OPERATOR_SCRATCH:-$PWD/build}/voice-reference.XXXXXX")
trap 'rm -f "$task_voice_reference"' EXIT
swiftc -parse-as-library ../ios/Shared/VoiceMotion.swift scripts/voice-motion-reference.swift -o "$task_voice_reference"
bun scripts/check-voice-parity.ts "$task_voice_reference"
