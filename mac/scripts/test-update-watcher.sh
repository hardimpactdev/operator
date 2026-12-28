#!/usr/bin/env bash
# Compiles and runs UpdateWatcher unit tests directly against mac/app/App/UpdateWatcher.swift.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
task_tmp=$(mktemp -d "${OPERATOR_SCRATCH:-$PWD/build}/update-watcher-test.XXXXXX")
trap 'rm -rf "$task_tmp"' EXIT
swiftc -swift-version 6 -parse-as-library \
  app/App/UpdateWatcher.swift \
  shared/ScratchDirectory.swift \
  scripts/test-update-watcher.swift \
  -o "$task_tmp/update-watcher-tests"
"$task_tmp/update-watcher-tests"
