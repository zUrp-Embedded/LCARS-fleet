# Configuration

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`

English · [Français](configuration.fr.md)

## 1. Files

| File | Scope | Content |
|---|---|---|
| `/etc/lcars/services.env` | machine | written by the installer in system mode; absent from the container |
| `~/.lcars/fleet.env` | human | settings of their fleet; overrides the previous one |
| `~/.lcars/forge.d/<name>.env` | human | profile of a forge; overrides the previous two |
| `<project>/.lcars.json` | project | declaration of the project |

The variables are read at startup: `fleet restart` after a change. Commented template:
[`runtime/etc/fleet.env.template`](../runtime/etc/fleet.env.template).

## 2. Main variables

| Variable | Default | Effect |
|---|---|---|
| `FORGE_BASE_URL` | – | address of the forge; required |
| `LCARS_PILOT_POLL_INTERVAL_MS` | 30000 | polling period |
| `LCARS_CATALOGUE_ROOT` | shipped catalogue | catalogue to use |
| `LCARS_PROBE_MAX_WAIT_MS` | 1200000 | maximum wait of `run_probe`, a judge's test trial |
| `LCARS_ARCHITECT_EXCHANGE_DIR` | – | directory mounted in write mode for each architect |
| `LCARS_TRANSCRIPT_ARCHIVE_ROOT` | `~/.lcars/transcripts` | conversations of the finished pods |
| `LCARS_TRANSCRIPT_ARCHIVE_MAX` | 500 | number of pods kept |
| `LCARS_LOG_LEVEL` | `info` | console level: `debug`, `info`, `warning`, `error` |
| `LCARS_LOG_FILE` | `~/.lcars/log/fleet.log` | log of warnings and errors; empty, no file |
| `LCARS_FLEET_WEBHOOKS` | `false` | listening for the forge's webhooks (1) |
| `LCARS_WEBHOOK_BIND_HOST` | `127.0.0.1` | listening address of the webhooks |
| `LCARS_ALLOW_DELETE_PROJECT` | `false` | arms the `delete_project` tool, which erases repository and clones |

(1) Also needs `LCARS_FLEET_WEBHOOK_PORT` and `LCARS_WEBHOOK_SECRET_PATH`, the secret set on the Gitea side.

## 3. Start options

| Command | Effect |
|---|---|
| `fleet start --max-fan N` | tickets in flight per project, from 1 to 15 (default 5) |
| `fleet start --debug` | shows in Claude Desktop the pods that are normally hidden, until the stop |
| `fleet forge <name>` | changes forge, permanently, at the next start |
| `LCARS_FORGE=<name> fleet start` | changes forge for this start |

## 4. Declaration of a project

`.lcars.json`, at the root of the `main` branch. An agent's delivery cannot modify it.

| Key | Type | Effect |
|---|---|---|
| `pipeline_default` | text | [card](cards.md) of the project |
| `max_fan` | 1 to 15 | tickets in flight; overrides `--max-fan` |
| `doc_bound` | object | paths and size allowed to the `doc` card |
| `upstream` | URL | public repository of origin or destination |
| `declared_at`, `declared_by`, `justification` | text | trace of the choice |

`pipeline_default` and the three trace keys are required.

Schema: `runtime/priv/cap_profile/schema/declaration.json`.

## 5. Ports

| Service | Port | Installer option |
|---|---|---|
| Deck | 20999 | `--port-deck` |
| Bench forge | 21000 | `--port-forge` |
| SSH of the container | 2222 | `--port-ssh` |

The controller's API and the agents' tools have no port: they listen on local sockets. In a container, the
ports are published on `127.0.0.1`; with `--bench`, on all interfaces. In system mode, the deck and the
bench forge listen on all interfaces.

## 6. State files

| Path | Content | Can be erased |
|---|---|---|
| `~/.lcars/completion-outbox` | results not yet written on the forge | no |
| `~/.lcars/log` | logs | yes |
| `~/.lcars/transcripts` | archived conversations | yes |
| `~/.lcars/kits` | downloaded versions | yes, except the one used for the installation |
| `~/pods` | directories and working copies of the pods | with the fleet stopped; conversations and unpushed commits are lost |
