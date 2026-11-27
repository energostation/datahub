#!/bin/sh
# Rotate the management API token (ENERGO__DATA_API__MANAGE_API_TOKEN in .env).
#
# Runs as the `rotate-manage-token` job (datahub-services.yml, `jobs` profile), see
# docs/scheduler.md. Containers read the token only at start, so every holder is
# recreated, in an order that loses no data:
#   1. back up .env to config-backups/ and write a new token (64 hex chars)
#   2. stop auditor + notifier: their MQTT sessions are persistent, so messages queue
#      in the broker instead of hitting the api with the old token (401 = dropped)
#   3. recreate api and wait until it is healthy
#   4. check that api accepts the new token and rejects the old one
#   5. start auditor + notifier, recreate config (core project)
# If any step fails after .env was changed, the backup is restored, the same services
# are recreated with the old token and the script exits non-zero.
# Token values are never printed.
set -eu

: "${DATAHUB_DIR:?DATAHUB_DIR is not set}"
: "${WAIT_TIMEOUT:=120}"

key=ENERGO__DATA_API__MANAGE_API_TOKEN
# Any /manage/ endpoint that accepts MANAGE_API_TOKEN; with an unknown username it
# returns an empty list. A rejected token gets 401 or 403. Requested from inside the
# api container, so the check works wherever this script runs (job container or host).
check_url="http://localhost:8000/manage/notify/devices?username=rotate-manage-token-check"
tmp=.env.rotate.tmp

log() { echo "rotate-manage-token: $*"; }

cd "$DATAHUB_DIR"
[ -f .env ] || { log ".env not found in $DATAHUB_DIR"; exit 1; }

# Were the *.ports.yml overrides used? Same switch the config UI reads.
expose=$(sed -n 's/^ENERGO__COMPOSE_EXPOSE_PORTS=//p' .env | tail -n 1 | tr -d "\"'" | tr '[:upper:]' '[:lower:]')
case "$expose" in
    true | 1 | t | yes | y) ports=true ;;
    *) ports=false ;;
esac

# Same compose files the stack was started with, otherwise recreating a service
# would drop the port bindings of the *.ports.yml override.
dc_services() {
    if [ "$ports" = true ]; then
        docker compose --project-directory "$DATAHUB_DIR" -f datahub-services.yml -f datahub-services.ports.yml "$@"
    else
        docker compose --project-directory "$DATAHUB_DIR" -f datahub-services.yml "$@"
    fi
}

dc_core() {
    if [ "$ports" = true ]; then
        docker compose --project-directory "$DATAHUB_DIR" -f datahub-core.yml -f datahub-core.ports.yml "$@"
    else
        docker compose --project-directory "$DATAHUB_DIR" -f datahub-core.yml "$@"
    fi
}

# HTTP status of the check request made with token $1 (000 = no answer). The
# header goes through stdin so the token does not show up in any process list.
status_with_token() {
    printf 'Authorization: Token %s\n' "$1" |
        dc_services exec -T api curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H @- "$check_url" 2>/dev/null || true
}

recreate_all() {
    dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" api &&
        dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" auditor notifier &&
        dc_core up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" config
}

written=false
finished=false

on_exit() {
    rc=$?
    rm -f "$tmp"
    if [ "$finished" = true ] || [ "$written" = false ]; then
        exit "$rc"
    fi
    set +e
    log "FAILED (rc=$rc), restoring the previous token from $backup"
    if cp -p "$backup" .env && recreate_all; then
        log "rollback done, services run with the previous token"
    else
        log "ROLLBACK FAILED, check api, auditor, notifier and config by hand"
    fi
    exit 1
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Current value, without optional quotes. Empty means compose falls back to the
# default in the compose files, which is therefore what api accepts right now.
old=$(sed -n "s/^${key}=//p" .env | tail -n 1)
old=${old#\"}; old=${old%\"}; old=${old#\'}; old=${old%\'}
old_effective=${old:-secretmanagetoken}

new=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
case "$new" in
    *[!0-9a-f]* | "") log "failed to generate a token"; exit 1 ;;
esac
[ "${#new}" -eq 64 ] || { log "failed to generate a token"; exit 1; }

mkdir -p config-backups
backup="config-backups/.env.backup.$(date +%Y%m%d_%H%M%S)"
cp -p .env "$backup"
log "saved .env as $backup"

# Write next to .env and rename, so .env is never half-written. cp -p first keeps
# the owner and mode of the original.
cp -p .env "$tmp"
if grep -q "^${key}=" .env; then
    sed "s/^${key}=.*/${key}=${new}/" .env >"$tmp"
else
    {
        cat .env
        [ -z "$(tail -c 1 .env)" ] || echo
        echo "${key}=${new}"
    } >"$tmp"
fi
mv "$tmp" .env
written=true
log "wrote new token to .env"

log "stopping auditor and notifier"
dc_services stop auditor notifier

log "recreating api"
dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" api

log "checking that api accepts the new token"
attempt=1
while :; do
    code=$(status_with_token "$new")
    [ "$code" = 200 ] && break
    if [ "$attempt" -ge 5 ]; then
        log "api answered ${code:-nothing} to the new token"
        exit 1
    fi
    attempt=$((attempt + 1))
    sleep 2
done

code=$(status_with_token "$old_effective")
case "$code" in
    401 | 403) ;;
    *) log "api answered ${code:-nothing} to the old token, expected 401 or 403"; exit 1 ;;
esac

log "starting auditor and notifier"
dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" auditor notifier

log "recreating config"
dc_core up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" config

finished=true
log "done"
