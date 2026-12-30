<!-- zurp-readme-header:begin — paste this block once, never again: the poster and the badges update themselves at each build of the site — do not edit it -->
<div align="center">

<a href="https://zurp-embedded.github.io/lcars-fleet/"><img src="9_Assets/deck.png" alt="zUrp Embedded product preview" width="800"></a>

![status](https://img.shields.io/endpoint?url=https%3A%2F%2Fzurp-embedded.github.io%2Fbrand%2Fstatus%2Flcars-fleet.json)
![software licence](https://zurp-embedded.github.io/brand/badges/lcars-fleet/software.svg)
![hardware licence](https://zurp-embedded.github.io/brand/badges/lcars-fleet/hardware.svg)

</div>

<!-- zurp-readme-header:end -->

# LCARS-fleet

**Fleet controller for coding agents, single machine, external state**

English · [Français](README.fr.md)

`Elixir 1.20 / OTP 27` · `x86_64, aarch64` · `AGPL-3.0`

## 1. Description

LCARS-fleet starts Claude Code agents, hands them tickets and checks what they deliver.
The input is a Gitea issue. The output is a merged pull request, or a ticket returned to the human.

The state of the work is stored on the forge: issues, labels, pull requests, reviews. After an outage,
the controller reads the forge again and continues.

An agent that produces or judges runs in a sandbox, without a forge token. It does not push and does not
merge: the controller does so in its place, after the checks set by the ticket's card. A card is a file:
the steps, the judges, the CI.

This repository holds the code. To try LCARS-fleet without reading it:
[zurp-embedded.github.io/lcars-fleet](https://zurp-embedded.github.io/lcars-fleet/).

## 2. Block diagram

```
                 ┌───────────────────── LCARS-fleet ─────────────────────┐
                 │                                                       │
 ┌─────────┐     │  ┌─────────┐      ┌─────────┐      ┌───────────────┐  │
 │  FORGE  │◄────┼─►│  PILOT  │─────►│ SPAWNER │─────►│ POD  (bwrap)  │  │
 │  Gitea  │     │  │ polls,  │      │ starts, │      │  Claude Code  │  │
 │  + CI   │     │  │ decides │      │ stops   │      │  1 role       │  │
 └─────────┘     │  └─────────┘      └─────────┘      └───┬───────┬───┘  │
      ▲          │                                        │       │      │
      │          │  ┌─────────┐    AF_UNIX socket, 1/pod  │       │      │
      └──────────┼──┤   MCP   │◄──────────────────────────┘       │      │
                 │  └─────────┘                                   ▼      │
 ┌─────────┐     │  ┌─────────┐                            ┌──────────┐  │
 │ HUMAN   │◄────┼─►│  DECK   │                            │  PROXY   ├──┼──► network
 └─────────┘     │  └─────────┘                            └──────────┘  │
                 └───────────────────────────────────────────────────────┘
```

## 3. Sequence of a ticket

Card `brief-gate`, the one used by a project that declares none.

```
 issue ──► SCOPER ──► ENGINEER ──► PR ──► CI + QUALIFIER + REVIEWER ──► merge
             │                      ▲                  │
             │ reject               └── rework ≤ 2 ────┤ reject
             ▼                                         ▼ beyond
         ARCHITECT                                 ARCHITECT ──► human
```

This card requires green CI and the approval of every judge. The others: [docs/cards.md](docs/cards.md).

## 4. Characteristics

| Parameter | Min | Typ | Max | Unit | Note |
|---|---:|---:|---:|---|---|
| Machine RAM | 1536 | 3072 | – | MB | (1) |
| Free disk space at installation | 2048 | 5120 | – | MB | (1) |
| Forge polling period | 27 | 30 | 33 | s | (2) |
| Tickets in flight, per project | 1 | 5 | 15 | – | (3) |
| Simultaneous pods, per fleet | – | – | 128 | – | (4) |
| Reworks before arbitration, shipped cards | – | – | 2 | – | |
| Duration of a delivered ticket | 0.5 | 3.3 | 19 | h | (5) |
| Consumption per ticket | – | n.c. | – | tokens | (6) |

(1) Installer thresholds: refusal below Min (system mode), warning below Typ. Agents and project builds not included.<br>
(2) Forge reachable. The period grows after an error.<br>
(3) Per human. Setting: `fleet start --max-fan N`, or the project's declaration.<br>
(4) Fuse. The useful limit is that of the machine and of the Anthropic account.<br>
(5) From issue opening to issue closing, waits included. 10th, 50th and 90th percentiles of 599 tickets from 4 projects, read on 2026-12-30 on one machine.<br>
(6) n.c.: not characterized.

## 5. Interfaces

| Interface | Medium | Default | Direction |
|---|---|---|---|
| Deck | HTTP | port 20999 | human ↔ fleet |
| Bench forge | HTTP | port 21000 | human, fleet ↔ Gitea |
| SSH, container mode | TCP | port 2222 | human → container |
| Agent tools | MCP over AF_UNIX | 1 socket per pod | pod ↔ fleet |
| Command | `fleet`, `lcars` | – | human → fleet |

## 6. Repository map

| Path | Content |
|---|---|
| `runtime/lib/` | the controller, in Elixir |
| `runtime/bin/` | the launchers and the `fleet` and `lcars` commands |
| `runtime/priv/catalogue/` | the roles, cards and prompts of the `fleet` catalogue |
| `runtime/priv/catalogue-system/` | the system roles, common to all catalogues |
| `runtime/services/` | the deck and the system services |
| `runtime/test/` | the test suite |
| `deploy/`, `install.sh` | the installer |
| `catalogues/` | the other catalogues: `embedded` (microcontrollers), `web-demo` (example) |
| `probe/` | the agent of a remote machine on the local network |

Start reading at [`runtime/lib/fleet/pilot/`](runtime/lib/fleet/pilot/): it is the main loop.

## 7. Build and test

```bash
cd runtime
mix deps.get
mix compile --warnings-as-errors
mix test
```

`mix gate` runs the full check. Prerequisites and CI suite: [docs/building.md](docs/building.md).

## 8. Errata

| Ref. | Defect | Workaround |
|---|---|---|
| E1 | The proxy filters nothing for the shipped roles: their profile declares `network: open`. An agent can reach the internet, the local network and the ports of the machine. | Declare `network: egress` and `egress_hosts` in the role's profile: [docs/isolation.md](docs/isolation.md). |
| E2 | The bench (`--bench`) uses fixed, public passwords. | Do not expose it outside the local network. |
| E3 | The published installer exists for x86_64 only. | On aarch64, install from a clone: [docs/building.md](docs/building.md). |
| E4 | The architect of the `lcars-fleet` project, which the installer creates, runs outside the sandbox, with the rights of the account. | Install on a dedicated machine: [docs/isolation.md](docs/isolation.md). |

## 9. Related documents

| Document | Content |
|---|---|
| [docs/architecture.md](docs/architecture.md) | the blocks, their dependencies, state on the forge, recovery |
| [docs/roles.md](docs/roles.md) | each role: rights, tools, lifetime |
| [docs/cards.md](docs/cards.md) | the paths of a ticket, and how to write one |
| [docs/isolation.md](docs/isolation.md) | the sandbox, the credentials, the network |
| [docs/configuration.md](docs/configuration.md) | the variables and the settings files |
| [docs/building.md](docs/building.md) | the toolchain, the tests, the CI |

## 10. License

AGPL-3.0: [`LICENSE`](LICENSE). Code and methods taken from third parties:
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). History: [`CHANGELOG.md`](CHANGELOG.md).

<!-- zurp-readme-footer:begin — paste this block once, at the end of the README, never again: the plate and the signature update themselves at each build of the site — do not edit it -->
<p align="center"><a href="https://zurp-embedded.github.io/"><img src="https://zurp-embedded.github.io/brand/zurp-plate.webp" alt="zUrp Embedded corporate logotype" width="400"></a></p>

<p align="center"><img src="https://zurp-embedded.github.io/brand/signature.png" alt="zUrp Embedded signature" width="400"></p>

<p align="center"><a href="https://zurp-embedded.github.io/">Website</a> · <a href="https://github.com/zUrp-Embedded">GitHub organisation</a></p>
<!-- zurp-readme-footer:end -->
