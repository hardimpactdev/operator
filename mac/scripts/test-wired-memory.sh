#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
output=$(mktemp -d "$PWD/build/wired-policy.XXXXXX")
trap 'rm -rf "$output"' EXIT
swiftc whisper/Sources/OperatorWhisper/WiredMemoryPolicy.swift \
  whisper/Tests/WiredMemoryPolicyTests.swift -o "$output/test"
"$output/test"
