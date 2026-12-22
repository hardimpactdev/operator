#!/usr/bin/env bash
# Source the native compatibility decisions; no independent bundle/data defaults here.
identity_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
identity_value() { sed -n "s/.*public static let $1 = \"\\([^\"]*\\)\".*/\\1/p" "$identity_root/app/Core/Sources/OperatorCore/ProductIdentity.swift"; }
OPERATOR_BUNDLE_ID=$(identity_value bundleID)
OPERATOR_DATA_FOLDER=$(identity_value dataFolder)
[[ -n $OPERATOR_BUNDLE_ID && -n $OPERATOR_DATA_FOLDER ]] || { echo "Missing product identity" >&2; return 1; }
