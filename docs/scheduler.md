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
| `bin/rotate-manage-token.sh` | Script of the `rotate-manage-token` job |

## Configuration (`.env`)

| Variable | Default | Description |
|---|---|---|
| `ENERGO__SCHEDULER__TZ` | `UTC` | Time zone the crontab is evaluated in, e.g. `Europe/Prague` |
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
       image: test-dcreg.icool.cloud/data-api:vX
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
- The service uses the data-api image. Bump its tag together with the `api` service.

## Rotate manage token job

`rotate-manage-token` (quarterly, 04:00 on 1 Jan/Apr/Jul/Oct) replaces `ENERGO__DATA_API__MANAGE_API_TOKEN`
in `.env` with a new random token (64 hex characters) and recreates every container that holds it.
The script is `bin/rotate-manage-token.sh`. Containers read the token only when they start, so the order matters:

1. `.env` is copied to `config-backups/.env.backup.<timestamp>`, then the new token is written.
2. `auditor` and `notifier` are stopped. Their MQTT sessions are persistent, so messages wait in the broker.
   Left running, they would call the api with the old token, get 401 and drop the message.
3. `api` is recreated and the job waits until it is healthy.
4. The job checks that the api accepts the new token and rejects the old one.
5. `auditor` and `notifier` start again and process the queued messages. `config` (core project) is recreated.
   Only the `config` container is touched, not traefik, so HTTPS stays up.

The whole run takes well under a minute. Calls to `/manage/` made with the old token fail from step 3 on, so
nothing outside the stack should keep its own copy of the token.

If any step fails, the job puts the backed-up `.env` back, recreates the same services with the previous
token and exits non-zero, which shows up as a failed run on the Scheduler dashboard. If even that fails, its log
says `ROLLBACK FAILED`; then fix things by hand, starting with `api`.

- Rotate now: `docker exec energo-scheduler run-job rotate-manage-token`, or straight from the host:
  `DATAHUB_DIR=$PWD ./bin/rotate-manage-token.sh` (needs access to the docker daemon).
- The token checks in step 4 run inside the api container (`docker compose exec api curl …`), so they work from
  the host as well as from the job container.
- When `ENERGO__COMPOSE_EXPOSE_PORTS=true` in `.env`, the job includes the `*.ports.yml` overrides, so port bindings survive.
- Services are recreated from the image tags currently in the compose files. A tag bumped in the file but not yet
  deployed gets deployed by the rotation (and is pulled if missing).
- The job mounts the project from the host, so `ENERGO__SCHEDULER__HOST_DIR` must be right (see above). If it is not,
  the job fails with `…/bin/rotate-manage-token.sh not found` and changes nothing.
- The job needs the project mounted read-write and the docker socket. It uses the data-cron image; bump its tag
  together with the `scheduler` service.
- `config-backups/` keeps every old `.env`, so it holds old secrets. It is not committed; clean it up as you see fit.
