#!/bin/bash
# Run from the Laravel app directory, after its migrations and before the web UI starts, with the
# web UI's data directory. Once per data volume it copies the sign-in methods of the release before
# Keyring (authenticator apps, recovery codes, passkeys) into Keyring, then signs everyone out.
# Anything that would leave a user with fewer sign-in methods stops the start, and only success
# writes the marker. It must never run again after sign-in has opened: that could bring back a
# passkey its user removed.
set -euo pipefail
data=$1
marker=$data/sign-in-methods-imported
reports=$data/sign-in-import
[ ! -e "$marker" ] || exit 0

stop() {
    echo "The web UI did not start: $1" >&2
    echo "Nobody can sign in until the import succeeds. Reports: $reports/dry-run.txt and $reports/import.txt. Help: server/README.md \"Sign-in import\"." >&2
    exit 1
}

# Runs the import with the given options, writes its report to $1 and stops on anything it left out.
import() {
    local report=$1 failed=0 skipped unconfirmed
    shift
    php artisan keyring:import fortify --fortify-confirm=on --no-interaction --no-ansi "$@" > "$report" 2>&1 || failed=1
    cat "$report"
    (( failed == 0 )) || stop "the import of sign-in methods failed ($report)."
    # The import exits 0 for these, and a second run no longer names them.
    if grep -q "will be refused at sign in" "$report"; then
        stop "some passkeys will be refused at sign in ($report)."
    fi
    # A secret that was never confirmed was never asked for either. Every other skip loses something.
    skipped=$(sed -nE 's/^ *Skipped[ .]+([0-9]+) *$/\1/p' "$report")
    unconfirmed=$(grep -cE "^Skipped user .*: its secret was never confirmed" "$report" || true)
    [ -n "$skipped" ] || stop "the import's report has no count of skipped sign-in methods ($report)."
    (( skipped == unconfirmed )) || stop "the import skipped sign-in methods it should not skip ($report)."
}

umask 077
mkdir -p "$reports"
import "$reports/dry-run.txt" --dry-run
import "$reports/import.txt"
php artisan app:clear-sessions --no-interaction || stop "the old sessions could not be cleared."
date -u +%Y-%m-%dT%H:%M:%SZ > "$marker.tmp"
mv "$marker.tmp" "$marker"
