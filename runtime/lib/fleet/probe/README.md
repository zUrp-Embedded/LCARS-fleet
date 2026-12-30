# Fleet.Probe — domain card

**Date**: 2026-11-22
**Last revised**: 2026-12-20
**Status**: active — the probe list of this human's fleet, its door for the deck, its order entry point, its enrollment codes
**Referenced by**: `Fleet.MCP.PodTools.Delegation.Probes` (`probe_list`, `probe_order`), `Fleet.API.ControlRouter` (`lcars probe`, `lcars probe enroll`)

The machines of the LAN outside the fleet (the probes) call the seat's deck like a runner; the deck
checks their token and hands the call to this runtime, which keeps the list and the orders. The
call stays open until an order arrives or its wait runs out: it is the announcement, the status and
the order channel at once.

A new probe has no token: it presents to the deck, instead, a 4-digit code the human obtained by
`lcars probe enroll`. The code is held by this runtime; the deck relays the exchange here, and this
runtime — under its human — mints the token through the authority's `probe-token.sock`.

**This file is a map, not the contract.** Each module owns its contract in its own `@moduledoc` —
read those (`h Fleet.Probe`, then `h Fleet.Probe.<Module>`). Nothing here is restated, only pointed at.

## Modules

- `Fleet.Probe` — facade: `enqueue/4` (deposit an order, naming its giver — the architects' `probe_order`, the human's `lcars probe`), `list/0` (what `GET /api/probes` serves) and `enroll/0` (issue a code — `lcars probe enroll`)
- `Fleet.Probe.Registry` — GenServer: the list in memory, expiry on read, the open calls waiting for an order
- `Fleet.Probe.Enrollment` — GenServer: the enrollment codes in memory (single use, 15 min, expiry on read), their exchange for a minted token
- `Fleet.Probe.TokenDoor` — client of the authority's `probe-token.sock`: one name out, one token back
- `Fleet.Probe.Door` — `Plug.Router` on `probe.sock`: `POST /poll`, the probe's call as the deck relays it; `POST /enroll/{check,redeem,void}`, the exchange of a code
- `Fleet.Probe.Syncthing` — the Syncthing folder and peers each probe receives in the answer to its call: the other probes of the list, the human's devices, from the fleet's configuration (`LCARS_PROBE_SYNCTHING_DOSSIER`, `LCARS_PROBE_SYNCTHING_APPAREILS`)
- `Fleet.Probe.Master` — the master of the fleet's probes each probe receives in the answer to its call: the one live probe of the list that declares the role (the oldest taking), and the URL of the file depot it serves
- `Fleet.Probe.Application` — supervisor: the registry, the codes, and the door's `Fleet.EventRouter.UnixListener`

## Config & deps

- **No port.** The door listens on `/run/lcars/console/<human>/probe.sock`, beside `deck.sock`,
  derived from the human who runs the BEAM (`Application.socket/0`), mode `0660` in the
  `2710 <human>:lcars-console` directory.
- Knob `:lcars_fleet, :probe_start_listener` (default `true`; `false` in `:test`). `:probe_registry`
  points `list/0`/`enqueue/4` at another registry, `:probe_enrollment` points `enroll/0` at other
  codes (tests). `:probe_token_socket` (default `/run/lcars/authority/probe-token.sock`, `0660
  lcars-authority:fleet` in `deploy/system.manifest`) is where the token is minted.
- Deps: the facade's `use Boundary` declaration (`lib/fleet/probe.ex`).
