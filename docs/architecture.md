# Architecture

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`, `docs/isolation.md`

English · [Français](architecture.fr.md)

## 1. Overview

LCARS-fleet is a single Erlang/OTP application, written in Elixir. It runs under the account of the
human who starts it: one fleet per human, several humans possible per machine.

Its blocks have declared dependencies, checked at compile time. A dependency goes down the table, never
up. The full table is generated:
[`runtime/lib/fleet/README.md`](../runtime/lib/fleet/README.md).

## 2. Blocks

| Block | Function | Source, under `runtime/lib/fleet/` |
|---|---|---|
| Observation | state displayed by the deck | `observation/` |
| API | the human's local orders (start a pod, probes), on a socket | `api/` |
| Admiral | start of the permanent pods, shutdown, monitoring, tool requests | `admiral/` |
| Pilot | main loop: polls the forge, dispatches, concludes | `pilot/` |
| MCP | tools served to the agents | `mcp/` |
| Project | creation, import and settings of a project | `project/` |
| Forge | HTTP client of the forge | `forge/` |
| Workflow | cards, passage rules, check of a delivery | `workflow/` |
| Spawner | life of a pod, from start to stop | `spawner/` |
| Probe | registry of the remote machines | `probe/` |
| TaskQueue | mandates waiting or in progress | `task_queue/` |
| SPBuilder | composition of a role's prompt | `sp_builder/` |
| Credentials | identities and token requests | `credentials/` |
| CapProfile | reading of the role profiles | `cap_profile/` |

A probe is a machine on the local network where one agent runs, outside the fleet. Each directory has a
`README.md` that lists its modules. The contract of a module is its `@moduledoc`.

## 3. Main loop

At each period, the Pilot:

1. lists the repositories of the managed organisations, one per installed catalogue;
2. reads the open issues and pull requests assigned to the fleet's human;
3. sets aside those that wait: blocking ticket open, capacity reached, CI running, human;
4. sets the `lcars-in-flight` lock on the issue, then starts the pod of the step.

When the pod returns its result, the Pilot checks the delivery and writes the result on the forge,
without waiting for the next period.

A webhook from the forge can bring a pass forward. It is not required: without it, the next period does
the work.

## 4. Life of a delivery

| Step | Actor | Trace |
|---|---|---|
| Work order handed to the pod | controller, over MCP | – |
| Local commits | producer agent | local repository of the pod |
| Check: identity, secrets, forbidden paths, ancestor | controller | comment on refusal |
| Push of branch `lcars/issue-<n>-<role>` and opening of the PR | controller | branch, PR |
| CI | runner of the forge | commit status |
| Judgement | one pod per judge | review, signed by the role's account |
| Merge and marking | controller, under the `chief` and `gatekeeper` accounts | merge commit, label `stage/merged` |

CI, judgement and merge depend on the [card](cards.md). A new push voids the approvals: the jury decides
again.

## 5. State on the forge

| Label | Meaning |
|---|---|
| `wfmap/<card>` | card followed by the ticket |
| `stage/<step>` | current step |
| `stage/review` | delivery before the jury |
| `stage/merged` | finished, delivered |
| `stage/explored` | finished, kept on its branch, not merged |
| `stage/retired` | abandoned or replaced |
| `lcars-in-flight` | a pod is working on the ticket |
| `lcars-awaits-arch` | decision expected from the architect or the human |
| `lcars-awaits-arch-redirect` | with the previous one: work order refused, to be rewritten |
| `lcars-awaits-toolchain` | installation of a tool, to be approved by the administrator |
| `wait/capacity`, `wait/role`, `wait/ci`, `wait/depends`, `wait/criterion`, `wait/draining`, `wait/merge`, `wait/route` | reason for a wait |
| `destination/workshop` | workshop ticket (§ 6) |

## 6. Faces of a project

A project has three branches with no common history, each in its own local clone.

| Face | Branch | Local path | Content | Written by |
|---|---|---|---|---|
| code | `main` | `/home/projects/<project>` | what is delivered | pull requests |
| workshop | `workshop` | `/home/projects.workshop/<project>` | plans, notes, backlog | architect, scribe, human |
| ledger | `ops` | `/home/projects.ops/<project>` | work orders, verdicts, provenance | controller only |

## 7. Recovery

| Outage | Behaviour |
|---|---|
| A pod dies | the step is started again, or the ticket goes to the architect |
| The fleet stops during a ticket | at startup, it reads the forge again and restarts the step |
| An agent's result could not be written on the forge | it is kept in `~/.lcars/completion-outbox` and replayed |
| The forge does not answer | polling slows down, then resumes |
| An incident repeats | an issue is opened for the administrator, in the `lcars/_ops` repository |

## 8. Vendor dependency

Claude Code is the only supported vendor. Its command is built by `runtime/bin/claude_launch.sh`, its hosts
are listed in `runtime/bin/claude_launch.egress`.
