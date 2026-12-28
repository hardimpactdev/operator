#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
probe=$(mktemp -d "${OPERATOR_SCRATCH:-/tmp}/operator-ios-storage.XXXXXX")
trap 'rm -rf "$probe"' EXIT
swiftc Shared/ProductStorage.swift scripts/test-storage.swift -o "$probe/check"
"$probe/check"
for failure in missing-group missing-defaults; do
    status=0
    "$probe/check" "$failure" > "$probe/$failure.log" 2>&1 || status=$?
    [[ $status == 1 ]] || { echo "Expected a clean exit 1 for $failure, got $status" >&2; exit 1; }
    rg -q 'Operator storage:' "$probe/$failure.log"
done
echo 'Missing app group and defaults both exit 1 without trapping'
