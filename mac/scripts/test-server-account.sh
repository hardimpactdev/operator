#!/usr/bin/env bash
# Run after the native Swift tests; compiles the actual app model with isolated boundaries.
set -euo pipefail
cd "$(dirname "$0")/.."
products=${OPERATOR_NATIVE_SPM:-$PWD/build/spm}/out/Products/Debug
mkdir -p build/checks
swiftc -swift-version 6 -I "$products" -L "$products" -lOperatorCore -lOperatorPlatform \
  app/App/Server/ServerAccountModel.swift scripts/test-server-account.swift -o build/checks/server-account
build/checks/server-account
