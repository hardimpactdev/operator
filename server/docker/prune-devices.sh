#!/bin/bash
# Run from the Laravel app directory. The last successful UTC day lives on the data volume.
set -eu
stamp=$1
while true; do
    now=$(date +%s)
    day=$((now / 86400))
    if [[ ! -f "$stamp" || $(<"$stamp") != "$day" ]]; then
        if ! php artisan devices:prune --no-interaction; then
            sleep 300
            continue
        fi
        printf '%s\n' "$day" > "$stamp.tmp"
        mv "$stamp.tmp" "$stamp"
    fi

    remaining=$(((day + 1) * 86400 - $(date +%s)))
    if (( remaining > 0 )); then sleep "$remaining"; fi
done
