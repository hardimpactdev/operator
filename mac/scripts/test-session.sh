#!/usr/bin/env bash
# Checks that need the services of a logged-in Mac session: pasteboard, spell checker, window server.
#
#   scripts/test-session.sh [all|helpers]
#
# helpers: the clipboard and cursor insertion checks (also in `bun run test`). all (default): also
# OperatorKit's WindowServerTests, which scripts/test-native.sh runs too.
# CI runs this script in its own job, "Mac session checks", on a GitHub-hosted runner. A self-hosted
# runner is a background service: its pasteboard refuses writes, and creating a key event never returns.
set -euo pipefail
cd "$(dirname "$0")/.."
part=${1:-all}
case $part in all|helpers) ;; *) echo "usage: test-session.sh [all|helpers]" >&2; exit 2 ;; esac

mkdir -p build
task_session_check=$(mktemp "${OPERATOR_SCRATCH:-$PWD/build}/session-check.XXXXXX")
trap 'rm -f "$task_session_check"' EXIT
swiftc native/Sources/OperatorNative/PasteClipboard.swift scripts/test-clipboard.swift -o "$task_session_check"
"$task_session_check"
swiftc native/Sources/OperatorNative/ProductIdentity.swift native/Sources/OperatorNative/PasteCheck.swift native/Sources/OperatorNative/CursorInsertion.swift native/Sources/OperatorNative/CursorContext.swift scripts/test-cursor-insertion.swift -o "$task_session_check"
"$task_session_check"

if [[ $part == all ]]; then
  swift test --package-path app/Core --scratch-path "${OPERATOR_NATIVE_SPM:-$PWD/build/native-spm}" --filter WindowServerTests
fi
