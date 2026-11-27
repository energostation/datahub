# Scheduled jobs

Cron-like jobs are run by the `scheduler` service (`datahub-services.yml`, `base` profile).
It uses the `data-cron` image, built from the separate `data-cron` repository:
[supercronic](https://github.com/aptible/supercronic) with the docker CLI. For every
line in `scheduler/crontab` it starts a one-shot compose service from the `jobs` profile:

```
supercronic ──(schedule)──> run-job <service> ──> docker compose run --rm --no-deps <service>
```

A job is an ordinary compose service, so it gets the same `.env` interpolation, networks and
volumes as everything else. Its logs go to Loki (label `energo.logs=true`), like any other container.

## Files

| Path | Purpose |
|---|---|
| `scheduler/crontab` | Schedules. Watched with inotify, so edits apply without a restart |
| `db/backup.sh` | Script of the `backup` job |
| `bin/rotate-api-tokens.sh` | Script of the `rotate-api-tokens` job |

## Configuration (`.env`)

| Variable | Default | Description |
|---|---|---|
| `ENERGO__TZ` | `Europe/Prague` | Stack time zone, set in the config UI. The scheduler gets it as `TZ` and evaluates the crontab in it |
| `ENERGO__SCHEDULER__HOST_DIR` | `/srv/datahub` | Absolute host path of the project. Must match where the repo really is (see below) |
| `ENERGO__BACKUP__DIR` | `./backups` | Where backups are written (host path) |
| `ENERGO__BACKUP__RETENTION_DAYS` | `14` | Backup directories older than this are deleted after each run, `0` = keep all |

The scheduler talks to the host docker daemon, so relative bind mounts in job services
(`./db/backup.sh`) must resolve to *host* paths. To make that work, the project is mounted
into the scheduler at the same path it has on the host. If you run the stack from somewhere
other than `/srv/datahub` (e.g. a development checkout), set `ENERGO__SCHEDULER__HOST_DIR=$PWD`.

## Crontab syntax

Standard 5-field cron (`min hour dom month dow`). A 6th or 7th field adds seconds or years
(`*/15 * * * * * *` = every 15 s). Shortcuts such as `@hourly` and `@daily` also work.

```cron
30 2 * * *     run-job backup              # every day at 02:30
*/10 * * * *   run-job cleanup --dry-run   # extra args are passed to the service command
0 6 * * 1-5    run-job report              # weekdays at 06:00
```

If the previous run of a job is still going, the next one is skipped (supercronic's default).
Runs missed while the scheduler was down are **not** caught up.

## Adding a job

1. Add a service to `datahub-services.yml` with `profiles: [jobs]` and `restart: "no"`:
   ```yaml
     cleanup:
       image: *data-api   # anchors from `x-images` at the top of the file
       restart: "no"
       command: cleanup_old_records
       networks: [energo]
       labels: ["energo.logs=true"]
       profiles: [jobs]
   ```
   `--profile jobs` is never passed to `up`, so the service is not started with the stack.
2. Add a line to `scheduler/crontab`.

## Running a job manually

```shell
docker exec energo-scheduler run-job backup
# or directly, without the scheduler
docker compose -f datahub-services.yml run --rm --no-deps backup
```

Validate the crontab:

```shell
docker exec energo-scheduler supercronic -test /etc/scheduler/crontab
```

## Monitoring

Supercronic exposes Prometheus metrics on `scheduler:9746`, which Prometheus scrapes as job
`scheduler`. Useful series:

- `supercronic_executions{command=...}` and `supercronic_failed_executions{command=...}`: run and failure counters per crontab line
- `supercronic_deadline_exceeded`: a run was still going when the next one was due (so the next one was skipped)

An alert on `increase(supercronic_failed_executions[1d]) > 0` catches failed jobs.

The provisioned Grafana dashboard **Scheduler (cron jobs)** (`grafana/provisioning/dashboards/json/scheduler.json`,
uid `scheduler`) shows run, failure and skip counts per job, run durations, jobs running now, and the logs of
the scheduler and the job containers. Supercronic creates a series only on the first matching event and resets
all counters when it restarts or reloads the crontab, so a job shows up there only after it has run once.

## Backup job

`backup` (daily at 02:30) writes `backups/<UTC timestamp>/` containing:

- `globals.sql`: roles and grants (`pg_dumpall --globals-only`)
- `<database>.dump`: one custom-format `pg_dump` per database

pg_dump prints "circular foreign-key constraints" warnings for TimescaleDB catalog tables
(`hypertable`, `chunk`, `continuous_agg`). These are expected and harmless.

Restoring a database:

```shell
psql -U postgres -f globals.sql postgres                      # roles, once per cluster
createdb -U postgres logger                                   # if it does not exist
psql -U postgres -d logger -c "SELECT timescaledb_pre_restore();"
pg_restore -U postgres -d logger --no-owner logger.dump
psql -U postgres -d logger -c "SELECT timescaledb_post_restore();"
```

Backups are stored on the same host as the database. Copy them off the machine for real disaster recovery.

## Prune push devices job

`prune-push-devices` (daily at 03:00) runs the data-api management command `prune_push_devices`, which
deletes every push device (FCM token) whose `last_seen_at` is older than 270 days, matching FCM's
inactivity expiry. It prints `Deleted <n> push device(s) not seen for <N> days`. Dead tokens are usually
removed sooner through `/manage/notify/devices/invalidate`; this job catches the rest.

- Use `--days N` to change the threshold: `run-job prune-push-devices prune_push_devices --days 180`.
- It is safe while the api is running. A device that re-registers during the prune is simply recreated.

## Rotate API tokens job

`rotate-api-tokens` (quarterly, 04:00 on 1 Jan/Apr/Jul/Oct) replaces both data-api tokens in `.env` in the same run,
each with a new random token (64 hex characters), and recreates every container that holds one:

| `.env` key | Container variable | Held by |
|---|---|---|
| `ENERGO__DATA_API__MANAGE_API_TOKEN` | `MANAGE_API_TOKEN` | `api`, `auditor`, `config` (as `DATA_API_TOKEN`) |
| `ENERGO__DATA_API__NOTIFY_API_TOKEN` | `NOTIFY_API_TOKEN` | `api`, `notifier` |

The script is `bin/rotate-api-tokens.sh`. Containers read the tokens only when they start, so the order matters:

1. The job takes the `.env` lock (see [The .env lock](#the-env-lock) below) and copies `.env` to
   `config-backups/.env.backup.<timestamp>`. If it cannot get the lock within 60 s, it aborts and nothing changes.
2. Two new tokens are generated. The job aborts unless they differ from each other (data-api refuses to start when
   the two tokens are equal) and from both old ones. They are written to a temporary file, which replaces `.env` only
   if it has the same keys as the backup (plus a rotated key that was missing). Otherwise something changed `.env`
   without the lock, and the job aborts without touching it. Then the job releases the lock.
3. `auditor` and `notifier` are stopped. Their MQTT sessions are persistent, so messages wait in the broker.
   Left running, they would call the api while it restarts or with an old token, and drop the message.
4. `api` is recreated and the job waits until it is healthy.
5. The job checks, from inside the api container, that the api accepts the new tokens and rejects the old ones:
   - `GET /manage/notify/devices`: new manage token 200, old manage token 401 or 403.
   - `GET /manage/notify/providers/0/reveal`: new notify token 404, old notify token 401 or 403, new manage token 403
     (reveal is for the notify token only). Provider 0 never exists, so no secret is ever returned.
6. The job reads `.env` again and checks that it still holds both new tokens. Config UI saves keep them (they read
   `.env` under the lock), so this only fails if something wrote `.env` without the lock.
7. `auditor` and `notifier` start again and process the queued messages. `config` (core project) is recreated.
   Only the `config` container is touched, not traefik, so HTTPS stays up.

The whole run takes well under a minute. Calls to `/manage/` made with an old token fail from step 4 on, so
nothing outside the stack should keep its own copy of either token.

If any step fails after `.env` was written, the job takes the lock again and sets the two token keys in the current
`.env` back to their old values (a key it had appended is removed again). Everything else in `.env` stays, so settings
saved in the config UI during the run are kept; the backup is not copied over `.env`. Then it recreates the same
services with the previous tokens and exits non-zero, which shows up as a failed run on the Scheduler dashboard.
If even that fails, its log says `ROLLBACK FAILED`; then fix things by hand, starting with `.env` (the backup is
named in the log) and `api`.

If the run is interrupted (host reboot, job container killed), the rollback does not run. `.env` then already holds
the new tokens while `auditor` and `notifier` stay stopped (`restart: unless-stopped` does not bring back a stopped
container). Recover by running the usual `docker compose … up -d` for both projects, with the same files and
profiles you start the stack with (see [Running](running.md)). It recreates every container whose configuration
changed, so `api`, `auditor`, `notifier` and `config` all start with the new tokens.

- Rotate now: `docker exec energo-scheduler run-job rotate-api-tokens`, or straight from the host:
  `DATAHUB_DIR=$PWD ./bin/rotate-api-tokens.sh` (needs access to the docker daemon).
- Token values are never printed. The checks send the token to `curl` through stdin and discard the response body.
- When `ENERGO__COMPOSE_EXPOSE_PORTS=true` in `.env`, the job includes the `*.ports.yml` overrides, so port bindings survive.
- Services are recreated from the image tags currently in the compose files. A tag bumped in the file but not yet
  deployed gets deployed by the rotation (and is pulled if missing).
- The job mounts the project from the host, so `ENERGO__SCHEDULER__HOST_DIR` must be right (see above). If it is not,
  the job fails with `…/bin/rotate-api-tokens.sh not found` and changes nothing.
- The job needs the project mounted read-write and the docker socket.
- `config-backups/` keeps every old `.env`, so it holds old secrets. It is not committed; clean it up as you see fit.
- `LOCK_TIMEOUT` (seconds, default 60) and `WAIT_TIMEOUT` (seconds per `--wait`, default 120) can be set in the job's
  environment to change how long it waits for the `.env` lock and for services to become healthy.
- If the notify token may have leaked, rotating it is not enough: it can reveal every notify provider's secrets, so
  also rotate the provider credentials themselves (FCM service account, SMTP password, webhook secret, email API key)
  and update the providers.

### The .env lock

The job and the config app both rewrite `.env`, so they share a lock: an exclusive `flock` on `.env.lock`, next to
`.env` (the config containers see the same file under `/srv/datahub`). Every read-modify-write of `.env` holds it from
the read to the final rename, and `.env` is always replaced atomically: written to a temporary file in the same
directory (`.env.rotate.tmp` for the job, `.env.<random>.tmp` for the config app), then renamed over `.env`, keeping
its mode and owner.

- The job holds the lock only while it reads and writes `.env` (a fraction of a second, twice at most: the rotation
  and a rollback), never while services restart or during the token checks. It waits up to 60 s for it.
- The config app (settings save, admin save, migrations, `make_env.py`) waits up to 30 s, then fails the save with an
  error; it never writes without the lock.
- Whoever runs first creates `.env.lock`. The job gives it the owner and mode of `.env`, so the config app, which does
  not run as root, can open it too.
- `.env.lock` and the temporary files are in `.gitignore`.
