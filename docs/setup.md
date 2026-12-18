# Setup

## Prerequisites

### External Docker network

Create the shared Docker bridge network once before any services are started:

```shell
docker network create energo
```

### Environment file

Runtime secrets and settings live in `.env` at the project root (not committed). Copy or create it before starting services.

### SSL certificates

Certificates must be placed in the `ssl/` directory before starting Traefik:

```plain
ssl
├── mqtt
│   ├── server.crt
│   └── server.key
└── proxy
    ├── server.crt
    └── server.key
```

- The **proxy** certificate must be a wildcard covering `*.<DOMAIN_SUFFIX>`.
- The **MQTT** certificate is for `mqtt.<DOMAIN_SUFFIX>`.
- Both services use a custom CA. Clients (e.g. PLCs) must trust that CA.

Client certificates for PLCs are generated and deployed separately via the configurator.

## Initial configuration generation

The `config` profile runs a one-time container that generates the initial `.env` template and certificates:

```shell
export DOMAIN_SUFFIX=docker.localhost
docker compose -f datahub-core.yml --profile=config up
```

This uses the `config-make` container. After it exits, edit the generated `.env` as needed.

## Sentry (optional)

Each in-house Python service can report its errors to Sentry. Set the DSNs on the *Sentry* tab of the config UI, or directly in `.env`. An empty or missing DSN turns Sentry off for that service. Several services may share one DSN: every event carries a `service` tag with the compose service name.

| `.env` key | Service |
|------------|---------|
| `ENERGO__DATA_API__SENTRY_DSN` | `api` (also the `prune-push-devices` job) |
| `ENERGO__DATA_LOGGER__SENTRY_DSN` | `datalogger` |
| `ENERGO__DATA_AUDITOR__SENTRY_DSN` | `auditor` |
| `ENERGO__DATA_NOTIFIER__SENTRY_DSN` | `notifier` |
| `ENERGO__APPS__SENTRY_DSN` | `apps` |
| `ENERGO__CONFIG__SENTRY_DSN` | `config` |

Compose passes each one to its container as `SENTRY_DSN`.

`ENERGO__SENTRY_ENVIRONMENT`, also on the *Sentry* tab, names this installation. Every service gets it as `SENTRY_ENVIRONMENT`, so events from several installations that share a DSN can be told apart. Empty means `production`.

Containers read these variables only at start, so restart the services after a change.
