#!/bin/sh
# Copies this checkout and origin/main to the GPU host, for run.sh and test.sh there.
# usage: bench/sync.sh [host] [folder on the host]   (or OPV_HOST and OPV_ROOT)
#
# Only files git tracks are copied, as they are in the working tree: an untracked file (a new
# probe, an .env, a recording) never leaves this machine. `git add` a new file to have it copied.
# The folders for private text and results on the host are readable by their owner only.
set -eu
host=${1:-${OPV_HOST:?usage: sync.sh <host> [folder], or set OPV_HOST}}
root=${2:-${OPV_ROOT:-/var/tmp/op-server-verify}}
case "$root" in
  /*) ;;
  *) echo "the folder on the host must be an absolute path: $root" >&2; exit 2 ;;
esac
case "$root" in
  *[!A-Za-z0-9/._-]*|*..*) echo "the folder on the host may hold only letters, digits, / . _ and -: $root" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "$0")/../../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ssh "$host" "mkdir -p '$root/branch' '$root/main' '$root/probe' '$root/private' '$root/out' && chmod 700 '$root/private' '$root/out'"
(cd "$here" && git ls-files > "$work/files.txt")
# A tracked file that the working tree no longer has cannot be copied.
(cd "$here" && while IFS= read -r file; do [ -e "$file" ] && printf '%s\n' "$file"; done < "$work/files.txt" > "$work/present.txt")
# Through a folder that holds exactly those files, so that the host's copy is exactly them too
# (a file copied by an earlier run and no longer tracked is removed there).
mkdir -p "$work/branch" "$work/main" "$work/probe" "$work/scripts"
rsync -a --files-from="$work/present.txt" "$here/" "$work/branch/"
rsync -a --delete "$work/branch/" "$host:$root/branch/repo/"
(cd "$here" && git archive origin/main | tar -x -C "$work/main")
rsync -a --delete "$work/main/" "$host:$root/main/repo/"
bench=server/engine/bench
[ -d "$work/branch/$bench" ] || { echo "no tracked files in $bench" >&2; exit 2; }
find "$work/branch/$bench" -maxdepth 1 -name '*.py' -exec cp {} "$work/probe/" \;
rsync -a --delete "$work/probe/" "$host:$root/probe/"
cp "$work/branch/$bench/run.sh" "$work/branch/$bench/test.sh" "$work/scripts/"
rsync -a "$work/scripts/" "$host:$root/"
