#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/designkit-path.sh
python3 scripts/sync-product-identity.py
# Keep the tracked relative project; Xcode resolves this link inside an isolated worktree.
link=app/DesignKit
if [[ -L $link && $(readlink "$link") != "$designkit/DesignKit" ]]; then rm "$link"; fi
[[ -e $link ]] || ln -s "$designkit/DesignKit" "$link"
(cd app && xcodegen generate --quiet)
