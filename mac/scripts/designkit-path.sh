#!/usr/bin/env bash
# Source after changing to mac/. Works in the main checkout and isolated worktrees.
designkit=${OPERATOR_DESIGNKIT_PATH:-}
if [[ -z $designkit ]]; then
  if [[ -d ../../design-kit/DesignKit ]]; then designkit=$(cd ../../design-kit && pwd)
  else designkit=$HOME/apps/design-kit; fi
fi
[[ -d $designkit/DesignKit ]] || { echo "No DesignKit at $designkit" >&2; exit 1; }
export OPERATOR_DESIGNKIT_PATH=$designkit
