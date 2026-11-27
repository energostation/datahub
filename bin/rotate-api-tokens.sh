#!/bin/sh
# Rotate the data-api tokens in .env. Both are replaced in the same run:
#   ENERGO__DATA_API__MANAGE_API_TOKEN  (MANAGE_API_TOKEN in api, auditor and config)
#   ENERGO__DATA_API__NOTIFY_API_TOKEN  (NOTIFY_API_TOKEN in api and notifier)
#
# Runs as the `rotate-api-tokens` job (datahub-services.yml, `jobs` profile), see
# docs/scheduler.md. Containers read the tokens only at start, so every holder is
# recreated, in an order that loses no data:
#   1. lock .env (flock on .env.lock, shared with the config app), back it up to
#      config-backups/
#   2. generate two new tokens (64 hex chars each), different from each other and
#      from both old ones, write them to .env if its key set did not change, unlock
#   3. stop auditor + notifier: their MQTT sessions are persistent, so messages queue
#      in the broker instead of hitting the api while it restarts or with an old
#      token (a failed api call = dropped message)
#   4. recreate api and wait until it is healthy
#   5. check that api accepts the new tokens and rejects the old ones
#   6. check that .env still holds the new tokens
#   7. start auditor + notifier, recreate config (core project)
# If any step fails after .env was changed, the rotated keys in the current .env are
# set back to their old values (under the lock, so config app saves made meanwhile
# are kept), the same services are recreated with the old tokens and the script exits
# non-zero.
# Token values are never printed and never put on a command line.
#
# .env lock contract (the config app does the same): every read-modify-write of .env
# holds an exclusive flock(2) on .env.lock, next to .env, from the read to the final
# rename, and writes .env atomically (temp file in the same directory, then rename).
# This script holds it only while it reads and writes .env, never while services
# restart, so the config UI waits at most a moment.
set -eu

: "${DATAHUB_DIR:?DATAHUB_DIR is not set}"
: "${WAIT_TIMEOUT:=120}"
# Seconds to wait for the .env lock before giving up.
: "${LOCK_TIMEOUT:=60}"

# Rotated tokens, as <container variable>=<compose default>. The .env key is
# ${prefix}<variable>. The default is what the api accepts while .env lacks the key
# (or has it empty), so it must match datahub-services.yml.
prefix=ENERGO__DATA_API__
tokens="MANAGE_API_TOKEN=secretmanagetoken NOTIFY_API_TOKEN=secretnotifytoken"

# Checks are requested from inside the api container, so they work wherever this
# script runs (job container or host). A rejected token gets 401 or 403.
# Accepts the manage and notify tokens; an unknown username gives an empty list.
devices_url="http://localhost:8000/manage/notify/devices?username=rotate-api-tokens-check"
# Accepts only the notify token (manage gets 403). Provider 0 never exists, so the
# notify token gets 404 and no secret is ever returned.
reveal_url="http://localhost:8000/manage/notify/providers/0/reveal"
tmp=.env.rotate.tmp
lock=.env.lock

log() { echo "rotate-api-tokens: $*"; }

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

# Value of key $1 in env file $2 (default .env), without optional quotes.
env_value() {
    v=$(sed -n "s/^$1=//p" "${2:-.env}" | tail -n 1)
    v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
    printf '%s' "$v"
}

# Sorted keys of env file $1.
env_keys() {
    sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$1" | sort -u
}

# Old and new token values live in the shell variables old_<variable> and
# new_<variable>; the names come only from $tokens. `get new MANAGE_API_TOKEN`.
get() { eval "printf '%s' \"\${$1_$2}\""; }
put() { eval "$1_$2=\$3"; }

# 64 hex chars from 32 random bytes.
new_token() {
    hex=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
    case "$hex" in
        *[!0-9a-f]* | "") return 1 ;;
    esac
    [ "${#hex}" -eq 64 ] || return 1
    printf '%s' "$hex"
}

# HTTP status of a request to $2 with token $1 (000 = no answer). The header goes
# through stdin so the token does not show up in any process list; the body is
# discarded.
status_with_token() {
    printf 'Authorization: Token %s\n' "$1" |
        dc_services exec -T api curl -s -o /dev/null -w '%{http_code}' --max-time 10 -H @- "$2" 2>/dev/null || true
}

# Fail unless a request to $3 with token $2 gets one of the codes in $4 (space
# separated). Retries a few times while the api settles. $1 describes the check.
expect() {
    attempt=1
    while :; do
        code=$(status_with_token "$2" "$3")
        case " $4 " in
            *" $code "*)
                log "ok: $1 -> $code"
                return 0
                ;;
        esac
        if [ "$attempt" -ge 5 ]; then
            log "check failed: $1 -> ${code:-no answer}, expected $4"
            exit 1
        fi
        attempt=$((attempt + 1))
        sleep 2
    done
}

recreate_all() {
    dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" api &&
        dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" auditor notifier &&
        dc_core up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" config
}

# Take the exclusive lock on .env.lock on fd 9, waiting up to $LOCK_TIMEOUT seconds.
# Busybox flock has no timeout option, so poll with -n. A new lock file gets the
# owner and mode of .env, so the config app (not root) can open it as well; this
# side opens it read-only, which is enough for flock(2).
locked=false
lock_env() {
    if [ ! -e "$lock" ]; then
        (umask 077 && : >>"$lock") || return 1
        chown "$(stat -c %u:%g .env)" "$lock" 2>/dev/null || true
        chmod "$(stat -c %a .env)" "$lock" 2>/dev/null || true
    fi
    [ -r "$lock" ] || return 1
    exec 9<"$lock"
    waited=0
    until flock -n 9; do
        if [ "$waited" -ge "$LOCK_TIMEOUT" ]; then
            exec 9<&-
            return 1
        fi
        [ "$waited" -gt 0 ] || log "waiting for the .env lock (held by the config app?)"
        sleep 1
        waited=$((waited + 1))
    done
    locked=true
}

unlock_env() {
    if [ "$locked" = true ]; then
        flock -u 9 || true
        exec 9<&-
        locked=false
    fi
}

# Set the rotated keys in the CURRENT .env back to their values from before the run
# and drop a key the run appended. Everything else stays, so settings the config app
# saved during the run survive. Same lock and temp-file write as the rotation.
restore_old_tokens() {
    lock_env || { log "could not lock .env within ${LOCK_TIMEOUT}s"; return 1; }
    restored=0
    { cp -p .env "$tmp" && old_lines <.env >"$tmp" && append_old && mv "$tmp" .env; } || restored=1
    unlock_env
    rm -f "$tmp"
    return "$restored"
}

# stdin to stdout with each rotated key set back to its old raw value, or dropped
# if the key was not in .env before the run.
old_lines() {
    while IFS= read -r line || [ -n "$line" ]; do
        for t in $tokens; do
            var=${t%%=*}
            case "$line" in
                "$prefix$var"=*)
                    [ "$(get had "$var")" = yes ] || continue 2
                    line="$prefix$var=$(get raw "$var")"
                    ;;
            esac
        done
        printf '%s\n' "$line"
    done
}

# Append a rotated key that was in .env before the run but is missing now.
append_old() {
    for t in $tokens; do
        var=${t%%=*}
        [ "$(get had "$var")" = yes ] || continue
        grep -q "^$prefix$var=" "$tmp" && continue
        printf '%s=%s\n' "$prefix$var" "$(get raw "$var")" >>"$tmp" || return 1
    done
}

written=false
finished=false

on_exit() {
    rc=$?
    unlock_env
    rm -f "$tmp"
    if [ "$finished" = true ] || [ "$written" = false ]; then
        exit "$rc"
    fi
    set +e
    log "FAILED (rc=$rc), putting the previous tokens back into .env"
    if restore_old_tokens && recreate_all; then
        log "rollback done, services run with the previous tokens"
    else
        log "ROLLBACK FAILED, check .env, api, auditor, notifier and config by hand (backup: $backup)"
    fi
    exit 1
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# From here to the rename of the temp file over .env, hold the .env lock. Nothing
# has changed yet if it cannot be taken.
lock_env || { log "could not lock .env within ${LOCK_TIMEOUT}s, aborting, nothing changed"; exit 1; }

mkdir -p config-backups
backup="config-backups/.env.backup.$(date +%Y%m%d_%H%M%S)"
cp -p .env "$backup"
log "saved .env as $backup"

# Old values: what the api accepts right now. A missing or empty key means compose
# falls back to the default (${VAR:-default}). Whether the key was there and its raw
# text (quotes included) are kept for the rollback.
for t in $tokens; do
    var=${t%%=*}
    if grep -q "^$prefix$var=" "$backup"; then put had "$var" yes; else put had "$var" no; fi
    put raw "$var" "$(sed -n "s/^$prefix$var=//p" "$backup" | tail -n 1)"
    old=$(env_value "$prefix$var" "$backup")
    put old "$var" "${old:-${t#*=}}"
    new=$(new_token) || { log "failed to generate a token, .env is unchanged"; exit 1; }
    put new "$var" "$new"
done

# The new tokens must differ from each other (data-api refuses to start when the
# manage and notify tokens are equal) and from every old one (or the checks could
# not tell them apart).
for t in $tokens; do
    n=$(get new "${t%%=*}")
    for u in $tokens; do
        [ "$n" != "$(get old "${u%%=*}")" ] || { log "a new token equals an old one, aborting, .env is unchanged"; exit 1; }
        [ "$t" = "$u" ] || [ "$n" != "$(get new "${u%%=*}")" ] || { log "the new tokens are equal, aborting, .env is unchanged"; exit 1; }
    done
done

# Write next to .env and rename, so .env is never half-written. cp -p first keeps
# the owner and mode of the original. Only shell builtins see the tokens. A rotated
# key that is missing from .env is appended.
cp -p .env "$tmp"
while IFS= read -r line || [ -n "$line" ]; do
    for t in $tokens; do
        var=${t%%=*}
        case "$line" in
            "$prefix$var"=*) line="$prefix$var=$(get new "$var")" ;;
        esac
    done
    printf '%s\n' "$line"
done <.env >"$tmp"
for t in $tokens; do
    var=${t%%=*}
    grep -q "^$prefix$var=" "$tmp" || printf '%s=%s\n' "$prefix$var" "$(get new "$var")" >>"$tmp"
done

# Same keys as the backup (plus a rotated key that was missing), or something changed
# .env without the lock since the backup: leave it alone.
expected=$({
    env_keys "$backup"
    for t in $tokens; do echo "$prefix${t%%=*}"; done
} | sort -u)
if [ "$(env_keys "$tmp")" != "$expected" ]; then
    log ".env changed during the rotation (its keys differ from $backup), aborting, .env is unchanged"
    exit 1
fi
mv "$tmp" .env
written=true
unlock_env
log "wrote new tokens to .env"

# TODO(notifier): data-notify subscribes to MQTT before it loads its providers, and
# runs at MQTT_QOS=0 unless set. Queued notifications survive this stop only if the
# broker queues QoS 0 messages for offline persistent sessions and the providers are
# loaded before the queue is processed. Check both (or move the notifier to QoS 1).
log "stopping auditor and notifier"
dc_services stop auditor notifier

log "recreating api"
dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" api

log "checking the tokens"
expect "new manage token on devices" "$(get new MANAGE_API_TOKEN)" "$devices_url" "200"
expect "old manage token on devices" "$(get old MANAGE_API_TOKEN)" "$devices_url" "401 403"
expect "new notify token on reveal" "$(get new NOTIFY_API_TOKEN)" "$reveal_url" "404"
expect "old notify token on reveal" "$(get old NOTIFY_API_TOKEN)" "$reveal_url" "401 403"
expect "new manage token on reveal" "$(get new MANAGE_API_TOKEN)" "$reveal_url" "403"

# Belt and braces: config app saves keep the new tokens (they read .env under the
# lock), so this only fires if something wrote .env without the lock. The notifier
# and config would then start with tokens the api rejects.
for t in $tokens; do
    var=${t%%=*}
    [ "$(env_value "$prefix$var")" = "$(get new "$var")" ] || {
        log "$prefix$var in .env is no longer the new token"
        exit 1
    }
done

log "starting auditor and notifier"
dc_services up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" auditor notifier

log "recreating config"
dc_core up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT" config

finished=true
log "done"
