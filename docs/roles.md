# Roles

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`

English · [Français](roles.fr.md)

## 1. Definition

A role is defined by a YAML file, the profile: what the agent can call, where it runs, for how long, with
which model. A pod runs a single role.

| Location | Content |
|---|---|
| `runtime/priv/catalogue-system/cap_profile/cap-profiles/` | system roles |
| `runtime/priv/catalogue/cap_profile/cap-profiles/` | roles of the `fleet` catalogue |
| `catalogues/embedded/cap_profile/cap-profiles/` | the same roles, for the `embedded` catalogue |

## 2. System roles

| Role | Function | Lifetime | Talks to |
|---|---|---|---|
| `starfleet` | front desk: creates, imports, opens and closes projects | permanent | human, fleet |
| `architect` | one per project: frames the request, opens the tickets, arbitrates | that of the project | human, fleet |
| `gatekeeper` | settles a judgement that the rule does not settle | one mandate | fleet |
| `chief` | resolves a merge conflict that the controller and the producer did not resolve | one mandate | fleet |
| `admiral` | repairs the machine, outside the sandbox | one session, opened by the human | human |

## 3. Roles of the `fleet` catalogue

| Role | Function | Type | Lifetime |
|---|---|---|---|
| `scoper` | judges the work order before any production | judge | one mandate |
| `engineer` | produces code | producer | that of the ticket, reworks included |
| `scribe` | produces documentation | producer | that of the ticket, reworks included |
| `qualifier` | judges the evidence: tests, measurements | judge | one mandate |
| `reviewer` | judges conformity to the request | judge | one mandate |

## 4. Common characteristics

| Parameter | Value |
|---|---|
| Model | `opus`, effort `high`, for all shipped roles |
| Containment | `bwrap`, except `admiral` and the architect of the `lcars-fleet` project (see [isolation](isolation.md), § 1) |
| Network | `open` (see [isolation](isolation.md), § 4) |
| Response time limit | 1800 s for `engineer`, `scribe` and `chief`; 300 s otherwise |
| Pods of one role on one repository | 15 at most |

A judge can read, execute and write in its working copy. Nothing it writes there is delivered.

## 5. Tools per role

All pods have `get_work_item` and `submit_result`. The rest is declared per role.

| Role | Controller tools |
|---|---|
| `starfleet` | projects, catalogues, tickets and CI of the whole fleet (read, comment, re-run), organisations, emergency stop |
| `architect` | tickets and dependencies of its project, arbitration, CI, publication, contributions, probes, `toolchain_request` |
| `engineer` | `ci_trial`, reading the CI, `toolchain_request` |
| `qualifier`, `reviewer` | `run_probe`, `ci_results`, reading the CI |
| `scoper`, `scribe`, `gatekeeper`, `chief`, `admiral` | none in addition |

The exact list is the `allowedTools` key of the profile. The tools are described in
`runtime/lib/fleet/mcp/pod_tools.ex`.

## 6. Identity on the forge

Each role that signs has its own account on the forge: `system_<role>` or `<catalogue>_<role>`.
`starfleet` and `admiral` have none. The controller writes under a system account, `system_starfleet`. It merges under the `chief` account and closes the ticket
under the `gatekeeper` account, without starting a pod.

A producer's commits carry the human as author, and the role in `Co-authored-by`.

## 7. Adding a role

1. Write its profile in a catalogue. Schema: `runtime/priv/cap_profile/schema/cap-profile.json`.
2. Write its prompt in the `sp_builder/` of the same catalogue.
3. Name it in a [card](cards.md).
4. Check, from `runtime/`: `mix lcars.catalogue.verify <catalogue directory>`.

Startup refuses an invalid catalogue and names the cause. A commented catalogue, written to be copied:
[`catalogues/web-demo/`](../catalogues/web-demo/).
