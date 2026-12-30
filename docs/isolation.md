# Isolation

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`, `docs/roles.md`, `9_Assets/manual/overview.en.md`

English · [Français](isolation.fr.md)

## 1. Principle

A pod is a Claude Code process started by bubblewrap (`bwrap`) under the human's account. It sees only
what is mounted. Source: `runtime/bin/bwrap_launch.sh`.

Two agents run outside the sandbox, with the rights of the human's account:

| Agent | Started by |
|---|---|
| `admiral` | the human only: `lcars admiral` |
| the architect of the `lcars-fleet` project | the controller, when the fleet starts (1) |

(1) The installer creates this project: it is the code of the fleet itself. Its architect acts without
asking for permission. The other architects are in the sandbox.

The rest of this page describes the sandbox.

## 2. Namespaces and environment

| Parameter | Value |
|---|---|
| Namespaces | all separate (`--unshare-all`), network included |
| End of the launcher | the pod dies with it (`--die-with-parent`) |
| Environment | cleared (`--clearenv`), then rebuilt variable by variable |
| Git configuration of the host | none |

## 3. File system

| Path in the pod | Access | Content |
|---|---|---|
| `/usr`, `/sys` | read | host system |
| `/etc` | read, selected files | DNS, certificates, accounts, time zone |
| `/home`, `/tmp` | empty, in memory | – |
| home directory of the pod | write | private to the pod |
| working copy of the project | write | clone private to the pod |
| `~/issues` | read | work order |
| other face of the project | read | the workshop for a code ticket, the code for a workshop ticket (2) |
| faces of the project, for the architect | workshop in write; code and ledger in read | the clones of the machine |
| `/home/projects`, `/home/projects.workshop` | read, for `starfleet` | all projects |
| `~/.claude/.credentials.json` | write | Claude login of the pods (3) |
| tool store | read; its `cache` directory in write | compilers and caches shared by the pods |
| sockets of the pod | write | MCP, tmux, network exit |

(2) Copy frozen when the pod starts. The faces are defined in [architecture](architecture.md), § 6.

(3) A single file for all pods, separate from the human's login (`~/.claude-pods`). Claude Code refreshes
it in place.

## 4. Network

The pod has no interface to the outside. It leaves through a `CONNECT` proxy, one per pod, reached over a
socket. An HTTP request outside a tunnel is refused (501).

| `metadata.network` of the profile | Reachable hosts |
|---|---|
| `vendor-only` | those of the vendor, listed in `claude_launch.egress` |
| `egress` | the same, plus the profile's `egress_hosts` and the hosts declared with the installed tools |
| `open` | all |

**All shipped roles are `open`.** The proxy connects from the host's network: an `open` pod reaches the
internet, the local network and the open ports of the machine.

## 5. Access to the forge

| Resource | Available in the pod |
|---|---|
| Forge token | no |
| Push, open a PR, merge | no: the controller does it |
| Read a ticket, the CI | through the role's MCP tools |

A separate service holds the tokens, under another Unix account. The controller requests them over a local
socket, which identifies the caller by its Unix account.

## 6. Check of a delivery

Before any push, the controller checks the pod's commits:

- identity of the author;
- keys and passwords in the content and the messages;
- secret files, by name: `.env`, `*.pem`, `*.key`, `id_rsa*`, `.netrc`;
- forbidden paths: `.lcars.json`, agent instructions (`CLAUDE.md` outside the root, `CLAUDE.local.md`,
  `.claude`);
- descent from the base branch.

Source: `runtime/lib/fleet/workflow/deliverable_gate.ex`.

## 7. Limits

| Ref. | Limit |
|---|---|
| L1 | A pod can read the Claude login it uses. In `open`, nothing technically prevents it from sending it. |
| L2 | In `open`, a pod reaches the services of the machine and of the local network that ask for no password. |
| L3 | The pods run under the human's account, not under a separate account. |
| L4 | The secret check looks for known patterns. A secret of another form passes. |
| L5 | The sandbox assumes a sound kernel. It does not protect against a kernel flaw. |
| L6 | The two agents of § 1 do not have these barriers. They read and write all that the account can read and write. |

Consequence: install LCARS-fleet on a dedicated machine or distribution, on a trusted network.
