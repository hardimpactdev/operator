#!/usr/bin/env bash
# Fast check of the commits on this branch, on Linux or macOS. Takes no arguments.
#
#   scripts/task-check.sh
#   TASK_CHECK_BASE=<commit or branch> scripts/task-check.sh      default: origin/main
#
# Compares the merge base with HEAD, selects what the change affects with CI's own path selector
# (scripts/ci/affected.py) and runs the quick checks this system can run (scripts/ci/task_check.py).
# Installs nothing and changes no tracked file. The full suites run in CI.
set -euo pipefail
[[ $# == 0 ]] || { echo "usage: scripts/task-check.sh (no arguments; TASK_CHECK_BASE sets the base)" >&2; exit 2; }
cd "$(dirname "${BASH_SOURCE[0]}")/.."
command -v python3 >/dev/null || { echo "task-check: python3 is required" >&2; exit 1; }
export PYTHONDONTWRITEBYTECODE=1
exec python3 scripts/ci/task_check.py "$(uname -s)"
