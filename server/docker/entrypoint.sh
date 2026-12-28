#!/bin/bash
# The operator-server image: the engine and, unless OPERATOR_SERVER_WEB=off, the web UI and its scheduler. The container
# stops when either stops, so Docker's restart policy restarts both.
set -euo pipefail
app=$(cd "$(dirname "$0")" && pwd)
source "$app/environment.sh"
data=${OPERATOR_SERVER_DATA:-/data}

if [ "${OPERATOR_SERVER_WEB:-on}" != off ]; then
    # The web UI keeps its database, app key and storage in the data volume.
    mkdir -p "$data"/web/storage/{app/public,framework/cache/data,framework/sessions,framework/views,logs}
    [ -s "$data/web/app-key" ] || (umask 077; echo "base64:$(head -c 32 /dev/urandom | base64)" > "$data/web/app-key")
    APP_KEY=$(cat "$data/web/app-key")
    export APP_KEY
    touch "$data/web/database.sqlite"
    # The engine makes its admin token on start; make it now, so the UI can read it at once.
    python -c "from pathlib import Path; from operator_server.clients import load_admin_token; load_admin_token(Path('$data'))"
    (cd "$app/web" && php artisan migrate --force --no-interaction -q)
    # Once per data volume, while nobody can sign in; it stops the start when it cannot import everything.
    (cd "$app/web" && bash "$app/import-sign-in-methods.sh" "$data/web")
    (cd "$app/web" && php artisan optimize -q)
fi

# Signed-in devices need the web platform; without it only the engine's own clients connect.
[ "${OPERATOR_SERVER_WEB:-on}" != off ] || export OPERATOR_SERVER_PLATFORM_URL=""
python -m operator_server &
pids=($!)
if [ "${OPERATOR_SERVER_WEB:-on}" != off ]; then
    frankenphp run --config "$app/Caddyfile" &
    pids+=($!)
    (cd "$app/web" && exec bash "$app/prune-devices.sh" "$data/web/last-device-prune-day") &
    pids+=($!)
fi
trap 'kill -TERM "${pids[@]}" 2>/dev/null' TERM INT
status=0
wait -n || status=$?
kill -TERM "${pids[@]}" 2>/dev/null || true
wait || true
exit "$status"
