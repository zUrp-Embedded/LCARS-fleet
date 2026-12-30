# Fleet.MCP — domain card

**Date**: 2026-07-13
**Last revised**: 2026-12-22
**Status**: active — pod-facing MCP server, per-pod AF_UNIX socket (vendor boundary)
**Referenced by**: —

LCARS MCP server — vendor boundary `mcp_*`: wraps the `ex_mcp` SDK behind an
opaque contract and exposes the runtime's MCP tools to the pods over one AF_UNIX socket
per pod (identity IS the channel), system-side, outside bwrap.

**This file is a map, not the contract.** Each module owns its contract in its own
`@moduledoc` — read those (`h Fleet.MCP.PodTools` in IEx, or `lib/`). Nothing here is
restated, only pointed at.

## Modules
- `Fleet.MCP.PodTools` — pod-facing TOOL layer: the `deftool` schemas + `handle_tool_call/3` routing table (wrapped behind `use ExMCP.Server`); the domain entry point for the pod RPCs
  - `Fleet.MCP.PodTools.WorkItems` — work-item drive, every pod (`get_work_item` / `submit_result`)
  - `Fleet.MCP.PodTools.Probe` — `run_probe`: the judge ASKS for a measurement, never gets access; the rail executes, reads, returns a FACT
    - `Probe.SuiteOutput` — beside the facts of a `relevant`, never among them: what the suite printed at the measure, cut where it names what failed, marked untrusted (none from a copy of the workflow that does not seal, with the reason)
  - `Fleet.MCP.PodTools.RunWait` — how `run_probe` and `ci_trial` wait for a forge run within one call: the rhythm of their reads, the forge's silences absorbed and counted, `pending` at the call's deadline
  - `Fleet.MCP.PodTools.ProjectPublish` — ASYNC worker behind the `project_publish` tool
  - `Fleet.MCP.PodTools.ProjectContribute` — ASYNC worker behind the `project_contribute`, `project_comment`, `project_series` and `project_fork` tools, and the outcome `contribute_info` reads
    - `ProjectContribute.Sas` — the sas of every send to a third party, on our forge, under the architect's account: time 1 (`open/2`, through the release door `Fleet.Application.ContributeSas`: the destination frozen and shown), the captain's yes on a precise head (`decide/3`), time 2 (`step/2`: the destination checked, the sort's steps each noted before the next, the refusal, the failure retried from the first step not noted), one record per (project, correspondent, sort, target), the durable trace and what `contribute_info` shows of each sas
      - `Sas.Kind` — the behaviour of a sort of send: its steps, its pinned head, one step at the third party
      - `Sas.Code` — the sort `"code"`: J pushed on the external branch, then its pull request, by `lcars contribute envoyer --etape`
      - `Sas.Comment` — the sort `"comment"`: the head of the sas (`commentaire.md`, `pieces/`) — its attachments published first, then the comment with their link, each found again rather than made twice, by `lcars contribute envoyer-commentaire --etape`
      - `Sas.Series` — the sort `"series"`: B and a series re-signed at the launch, its head pinned — pushed in one block, fast-forward, on its place (a designated branch, a new branch at the target, a new branch in the correspondent's fork), then its PR/MR opened or found and read back, by `lcars contribute envoyer-serie --etape`
      - `Sas.Fork` — the sort `"fork"`: the head of the sas (`fork.json`) — the fork of the correspondent's target created, or a copy linked as a fork (GitLab), found again rather than made twice; the wait for it, bounded; then the correspondent pushing into it, the system's write, by `lcars contribute envoyer-fork --etape`
  - `Fleet.MCP.PodTools.PodResolver` — the "identity of a pod" seam: ONE key, ONE default, ONE contract
  - `Fleet.MCP.PodTools.Delegation` — the delegation channels, architect only (the `issue_*`, `project_*`, `dependency_*`, `deposit_*`, `forge_*` verbs, `escalation_list`, `scratch`, `toolchain_request`, `card_list`, `catalogue_list`) + the `require_architect` gate. Sub-modules, one per channel:
    - `Delegation.Gate` — the authorization base of the channels, and the resolution of what an authorized pod may touch
    - `Delegation.Issues` — DELEGATION / TRACKING / READ: placing a ticket for the poller, reading back what happened; and the org's MANDATES in member projects (`create_mandate/4`, `org_get_issue/3`, `org_comment_issue/4`, `org_retire_issue/4`, behind `:mcp_org_mandates`; the CAMPAIGNS that group them, `open_campaign/3`, `campaign_status/2`, `close_campaign/2`, behind `:pilot_org_campaigns`)
    - `Delegation.IssuePR` — finding the PR that belongs to an issue; refusing a gesture whose target state is wrong
    - `Delegation.Retirement` — taking a delegated ticket OUT: retired, superseded, or swept away
    - `Delegation.PrRework` — `pr_rework`: the architect sends a PR whose ticket awaits it back to its producer, with an instruction — archived in ops (`Fleet.Workflow.ArchReworkInstruction`), then shown by one order comment on the PR, served by the pilot's PR path (`ReviewLifecycle.ArchRework`), which reads the instruction in ops, never on the thread
    - `Delegation.Arbitrate` — `issue_arbitrate`: the architect's decision on a ticket that awaits it, archived in ops by the system (author: the architect's account) and shown on the ticket; every worker dispatched on the ticket afterwards receives it in its order (`Fleet.Workflow.Arbitration`). Refused on an escalation of the brief's judge, whose answer is a rewritten brief (`supersedes`)
    - `Delegation.Mandates` — who may retire, replace or rewire an org mandate: the org's lead (starfleet), never the member's architect (`:pilot_org_mandate_routing`)
    - `Delegation.Dependencies` / `DependencyForge` — the dependency edges between delegated tickets, and the behaviour of the forge ops that write and read them
    - `Delegation.Escalations` / `EscalationForge` — the architect's inbox (tickets a producer handed back), and its inspectable forge seam
    - `Delegation.Portfolio` — ONBOARDING: what it takes for a project to exist on this machine
    - `Delegation.Deposits` — a project published as a deposit others can install
    - `Delegation.ReadyRoom` / `ReadyRoomForge` — `ready_room_send`: a PUBLISHED file of the architect's workshop, read on the forge, carried to the authority service's ready-room door (`ready-room.sock`), which writes it into ANOTHER project's ready room
    - `Delegation.Explorations` — `exploration_snapshot`: the architect reads the kept branch of a closed exploration of its project (`issue_status`: `explored`), named by its ticket or its branch; the system lays a read copy in its workshop face, out of the face's history (`Fleet.Project.ExplorationSnapshot`) — the architect alone reads it
    - `Delegation.Workshop` / `Scratchpad` — the `workshop` face on disk, published through the gate from an engine quarantine, and the architect's running notes, committed on the forge then followed by the face
    - `Delegation.Toolchain` — a pod asks for a change to the fleet's own tooling, from inside the work
    - `Delegation.ForgeWriter` — the surface that writes CONTENT on the forge: branch, file, pull request
    - `Delegation.Render` — what the channels put in the map they hand back to the pod
    - `Delegation.ForgeClient` / `ProjectOnboard` — behaviours = contracts of the `:mcp_forge_client` / `:mcp_project_onboard` seams (defaults `Fleet.Forge.Client` / `Fleet.Project.Onboard`, both compile deps of mcp; the seam is an injection point for tests)
- `Fleet.MCP.Idempotency` — single-flight coordinator for MCP mutations: concurrent calls with one logical key collapse into one execution
- `Fleet.MCP.ProbeRuns` — the probe runs a timed-out `run_probe` left in flight: the next identical call resumes that run instead of dispatching a twin
- `Fleet.MCP.PodSocketAcceptor` — one AF_UNIX socket acceptor per pod (identity IS the channel; each connection served in its own Task); a `tools/call` is refused before dispatch when the tool is off the pod's surface or its arguments violate the `deftool` `inputSchema`
- `Fleet.MCP.PodSocketSupervisor` — DynamicSupervisor of the acceptors + the spawner-facing seam API (`ensure_pod_socket` / `release_pod_socket`, paths)
- `Fleet.MCP.SasWarden` — time 2 of a contribution, every minute on `Fleet.PeriodicCheck`: each recorded sas read, J sent on the captain's yes (`ProjectContribute.Sas.tick/1`)
- `Fleet.MCP.SocketWarden` — periodic reconciler of the per-pod socket footprints (acceptor/listener/Registry/file) against the live pods (2-tick grace), on `Fleet.PeriodicCheck`
- `Fleet.MCP.Server` — boot guard: refuses `start_link` on the pod side (`:forbidden_in_pod`)
- `Fleet.MCP.Supervisor` — domain supervision (`:one_for_one`); also starts the inline `PodSocketRegistry` (Registry) + `ConnectionTaskSupervisor` (Task.Supervisor); `pod_facing_status/0` = LIVE readiness probe consumed by `Fleet.API.Readiness`

## Config & deps
- **COMPILE-TIME** `:lcars_fleet, :mcp_socket_idle_timeout_ms` (300_000) and `:mcp_max_conns_per_pod` (8) — the two protection ceilings of `PodSocketAcceptor`, and the ONLY `Application.compile_env` of the whole `lib/`. Frozen into the compiled module: a runtime `put_env` is ignored, silently. No env var exposes them. The acceptor's listen queue is derived from the second, never set beside it. Listed here BECAUSE they look like the knobs below and are not — `compile_env` buys the module-attribute use and the release boot check, which is why they stay frozen.
- Knob `:lcars_fleet, :mcp_sock_base` — read by `PodSocketSupervisor`, set by `runtime.exs` from `LCARS_FLEET_MCP_SOCK_BASE`.
- Knob `:lcars_fleet, :mcp_boot_environment` — read by `Server` (`:pod` → boot refusal).
- Seams `:lcars_fleet, :mcp_pod_resolver` / `:mcp_forge_client` / `:mcp_project_onboard` / `:mcp_pod_reaper` — read by the `Delegation` family (module injection for tests; the forge and project targets are compile deps). The org of an onboarded project is the `catalogue` argument (`Delegation.Gate.resolve_org/1`), never a knob.
- Other seams: `:mcp_probe_forge_client` (`Probe`), `:forge_actions` (shared with two pilot modules, unprefixed on purpose — `Probe` says why), `:mcp_tool_handler` (`PodSocketAcceptor`), `:mcp_brief_ops_root`, `:mcp_workshop_root` (delegation roots for tests), `:mcp_exploration_snapshotter` (`Delegation.Explorations`, the copy of an exploration's branch).
- Knob `:mcp_single_flight_wait_ms` — read by `PodSocketAcceptor`, passed to `Idempotency.run/3` as `:wait_ms`: how long a duplicate mutation waits on its identical call before its expiry answer (unset: `Idempotency`'s default, 180 s). No env var exposes it; tests shorten it.
- Knobs `:mcp_start_socket_warden` and `:mcp_start_sas_warden` (`Supervisor`), `:mcp_allow_delete_project` (`Portfolio`, `=== true` arms the irreversible verb), `:toolchain_auto_merge` (`Toolchain`).
- Deps: the facade's `use Boundary` declaration (`lib/fleet/mcp.ex`).
