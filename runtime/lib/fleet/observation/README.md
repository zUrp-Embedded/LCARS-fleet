# Fleet.Observation — domain card

**Date**: 2026-06-10
**Last revised**: 2026-12-03
**Status**: active — read-only observation deck (surface)
**Referenced by**: —

Read / observability frontier (surface): serves an LCARS observation deck on a per-human
unix socket. Read-only, no-auth, intra-release — it observes the fleet, mutates nothing (it depends
DOWN on the core; nothing in the core depends on it, and it never touches the admiral domain).

**This file is a map, not the contract.** Each module owns its contract in its own
`@moduledoc` — read those (`h Fleet.Observation.Deck` in IEx, or `lib/`). Nothing here is
restated, only pointed at.

## Modules

- `Fleet.Observation.Deck` — `Plug.Router` CONTROLLER: routing + role-catalogue derivation + live snapshots; hands the data to the view
- `Fleet.Observation.Deck.View` — PURE HTML rendering (inline HTML/CSS/JS template); reads no source itself
- `Fleet.Observation.ReadModel` — GenServer + ETS, the single Bus subscriber; projects the `%Fleet.Event{}` stream, read via `projection/0` (direct ETS, never a third party's GenServer state)
- `Fleet.Observation.Costs` — GenServer + ETS, the projects' costs (`/api/costs`): reads each project's `ops` cost records from the forge, read-only, at its cadence; the route reads the table, never the process. `Costs.Record` reads one untrusted record, `Costs.Aggregate` sums a project
- `Fleet.Observation.UsageHistory` — GenServer + ETS: one reading a minute of every pod's status line cost and of the tokens its transcripts took (`UsageHistory.Tokens`, read by offsets, never estimated), kept as two fixed rings (300 × 1 min, 336 × 30 min) in one state file with `k`, the points of the weekly quota per dollar measured on its passages, served by `GET /api/usage-history` with `bars`: what the deck's bars draw — the tokens by default, or the bars in % of the weekly quota (in $ until `k` is known)
- `Fleet.Observation.Application` — supervisor + the deck's unix-socket listener (`Fleet.EventRouter.UnixListener` on `deck_socket/0`; gated in `:test`)

## Config & deps

- **Aucune molette de port** (6-072/6-098) : le deck n'a pas d'adresse. Il écoute sur
  `/run/lcars/console/<humain>/deck.sock`, chemin **dérivé** de l'humain qui lance le BEAM
  (`Application.deck_socket/0`) et jamais déclaré. Pas de `LCARS_OBSERVATION_PORT`, pas de
  `:observation_http_port`, pas même en option : une variable obligatoire dont la valeur ne sert à
  rien bloque un démarrage sans rien configurer.
- Knobs `:lcars_fleet, :observation_start_listener` / `:observation_start_readmodel` / `:observation_start_usage_history` / `:observation_start_costs` (default `true`; `false` in `:test`) — hermetic-test gates. `:observation_usage_history_path` and `:observation_usage_history_ms` place and pace the usage history. `:observation_usage_history_bars` (`LCARS_USAGE_BARS` in `~/.lcars/fleet.env`, read at start: `tokens`, the default, or `quota`) is THE setting of the deck's bars: `quota` brings back the bars in % of the weekly quota (in $ until calibrated) exactly as before; the cases keep dollars and tokens whatever it says, and the page has no control for it. `:observation_costs_interval_ms` — the cost cache's cadence (`Fleet.Observation.Costs`).
- No bind address: the deck has no IP to bind (`LCARS_BIND_HOST` concerns the event router's webhook listener, not this domain).
- Deps: the facade's `use Boundary` declaration (`lib/fleet/observation.ex`) — this card points at it and does not copy it. A dependency list transcribed here goes stale the day an edge moves, and nothing goes red: boundary compiles the real one.
