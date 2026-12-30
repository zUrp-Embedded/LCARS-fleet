# Fleet.Pilot — domain card

**Date**: 2026-05-26
**Last revised**: 2026-12-09
**Status**: active — forge driver (client of the core)
**Referenced by**: —

Self-orchestration of Gitea issues (forge driver, `:pilot_step_dispatch?` off by default).
A **client of the core**, not the core: the forge IS the state machine (the route label engraved
on the issue), and this domain reacts to it — it discovers the fleet-org repos (`list_org_repos`, WS3),
spawns the current step's role, drives the PR review lifecycle, and escalates to the human
(architect) when a PR can no longer advance on its own.

**This file is a map, not the contract.** Each module owns its contract in its own
`@moduledoc` — read those (`h Fleet.Pilot.StepDispatcher` in IEx, or `lib/`). Nothing here is
restated, only pointed at.

## Modules

**Reactor & dispatch**
- `Fleet.Pilot.Poller` — the reactor: discovers org repos each tick, reads the route, dispatches the step's role. Sub-modules `Poller.{Backoff, Lease, Reconciliation, Admission, ReviewVisibility, MergedReview}` = tick timing / the admission ceiling, per human on each repo (`max_fan`, ENGAGED/QUEUED) / orphan-lock reconciliation / THE passage point of the two dispatch rails (issues and pulls) / the review ticket whose fleet PR the human-scoped listing misses (with no assignee: its interrupted review handoff resumed — the card's missing jurors requested, the build stopwatch stopped, then assigned to the human —, escalated when that keeps failing; escalated when another human has it) / the review ticket left open after its fleet PR was merged (converged to `stage/merged` and closed, without the seal comment).
- `Fleet.Pilot.PollerTelemetry` — the poller's telemetry, attached (BL-6-40).
- `Fleet.Pilot.StepDispatcher` — `decide/1` (pure gate) + `dispatch_issue/2` / `dispatch_review/2`. Sub-modules `{ProjectResolver, ArchEscalation, Spawn}` + `ReviewLifecycle{, .Ctx, .RoleDispatch, .ArchRework, .Remediation, .Remediation.ConflictLadder, .CiGate, .VerdictException}` (the PR review lifecycle; `Ctx` = the review context struct built once in `dispatch_review/2`; `CiGate` = the CI verdict as a PRE-CONDITION of summoning the jury; `VerdictException` = one gatekeeper arbitration pass on a gray zone, before a human; `ArchRework` = the architect's order to send a PR back to its producer (`pr_rework`), served by the PR path before anything else, through the ordinary PR rework; `ConflictLadder` = the four rungs of a merge conflict, engine → producer → chief → arch, entered from `Remediation.route_merge_failure/4` only; its budgets belong to each conflict, read from pass markers that record the base they integrate).
- The CI path of a PR, and when a green `ci_trial` run stands for it (statuses posted by the system, duplicate run skipped): `ci-d-une-pr.md`, beside this card.
- `Fleet.Pilot.BriefBuilder` — the authority on brief FORMAT (worker / judge / rework / conflict).
- `Fleet.Pilot.PodReaper` — the one reader of `:pilot_spawner` for a pod's end: the sealed producer (from `MergeAndPromote`), the ingested judge (from `StepRunCompleter`), every pod of a DEAD ticket (the `:mcp_pod_reaper` seam MCP injects).

**Step-run completion**
- `Fleet.Pilot.StepRunConsumer` — Bus consumer of step-run end (`pod.completed`). Sub-modules `{Verdict, GateEngine, GatekeeperEscalation, TerminalEscalation, TerminalEscalation.Seams, StepRunBuild, BriefRedirect}` (`Seams` = the completer and notification dependencies an escalation carries; `BriefRedirect` = the cap on a brief lineage's redirects before the human decides). A judge whose ENVELOPE is invalid is refused live at `submit_result` (MCP); what still reaches the consumer invalid freezes to the architect.
- `Fleet.Pilot.StepRunCompleter` — PR-native completion orchestrator (`complete_pr/2`). Sub-modules `{Texts, Emissions, Attestations}` (`Attestations` = the proofs engraved in git beside the forge writes: provenance triplet, machine verdict — pushed to the ops face, never through the forge API; the engravers return `:ok` by contract).
- `Fleet.Pilot.CompletionOutbox` — durable journal of the step_run completions still owed to the forge (6-127).
- `Fleet.Pilot.DeliveryUnavailable` — the engine could not take a pod's delivery (to view it or to publish it): logged transient or persistent, said on the issue by kind only, never billed to the pod.
- `Fleet.Pilot.MergeAndPromote` — the SINGLE merge seal (`merge_and_promote/7`), shared by both merge points; its walls (the org's held paths, provenance) refuse before any write.
- `Fleet.Pilot.OffLimits` — what a pod's work on a ticket may not change: the paths the org of a member holds, outside a mandate of the org (`:project_org_owned_paths`); read at delivery and at the seal.
- `Fleet.Pilot.ConflictProbe` / `ConflictApply` / `ConflictReport` — the tier-0 conflict rail: impure probe preserving raw blob bytes, write path re-checking every file in a worktree of an engine quarantine (the PR's branches read from the forge, no face touched), and the diagnosis rendered for a human on the PR.

**Forge and project — other domains, driven from here**
- `Fleet.Forge` (`lib/fleet/forge/`, own card): the client and the wire protocol. The pilot DRIVES it and declares it as a dep; `Req` lives only there, so "one HTTP exit" is compiled, not a convention.
- `Fleet.Project` (`lib/fleet/project/`, own card): onboarding, card, roles, declaration, architect, worktrees. Imperative and called on demand — the opposite nature of this reactive rail.
- `Fleet.Pilot.MergeOutcome` — pure structural classification of a merge failure. Stays: it reads a forge failure to decide what the PILOT does next.

**Incidents & wake**
- `Fleet.Pilot.IncidentConsumer` — Bus consumer of every `action: incident` event of the routing table (seven types, four sources) → `IncidentRegistry`.
- `Fleet.Pilot.IncidentRegistry` — persistent cross-session incident memory (GenServer + WAL + forge sync). Sub-modules `Store` (the durable magasin: WAL + forge file, one encoder, one merge) and `Escalation` (the sysadmin issue).
- `Fleet.Pilot.ArchWake` — SINGLE authority for waking a project's architect on an `lcars-awaits-arch` escalation: the ordered offer-then-wake pair, shared by both rails. With `:pilot_org_mandate_routing` on (`LCARS_ORG_ROUTING`), an org MANDATE wakes the org's lead instead — the fleet operator, `Org.lead_pod_id/0` (`owner/2`, also read by `StepRunConsumer` on a judge's abandon; `:pilot_arch_wake_issue_reader` reads the body, test seam).
- `Fleet.Pilot.OrgCampaigns` — Bus consumer of mandate arrivals (`step.unlocked` delivered): said on the org's campaign ticket, told to the org's lead, and when every mandate issued so far has landed (its lead closes it); started with the rail only while `:pilot_org_campaigns` is on (`LCARS_ORG_CAMPAIGNS`).
- `Fleet.Pilot.ArchFeed` — Bus consumer appending one short line per fleet milestone into the PROJECT's architect pod (`<arch pod_dir>/fleet.feed`).
- `Fleet.Pilot.MainCiWatch` — periodic reader of the last finished `ci.yml` run on each project's `main`: a red is told once to the architect (feed line + « info » wake), a return to green lands in the feed only.
- `Fleet.Pilot.ArchMail` — periodic watch of the architects' mail (`<exchange>/courrier/<project slug>/`, the folder `LCARS_ARCHITECT_EXCHANGE_DIR` declares): a new file is told once to the project's architect (feed line + « info » wake naming its absolute path and sender), what was told kept in a state file outside the shared folder; the folder's root is kept in each architect's feed. Started with the rail only when the folder is declared.
- `Fleet.Pilot.VendorProbe` — plays `claude_probe.sh` against the binary the pods launch, at boot and on each new version of it: a red is told once per (version, exit) to the architect of `lcars-fleet` (feed line + « info » wake), a green is one log line.
- `Fleet.Pilot.PodFeed` — the feed FILE primitive shared by both (name, `HH:MM` stamp, 200-line bound). The format has one owner; the log prefix stays with each facade's rail.
- `Fleet.Pilot.WakeRecovery` — hardening of `Spawner.wake_pod/1` (re-roll / escalate).

**Primitives (single-authority utils)**
- `Fleet.Pilot.Application` — supervisor; `step_status/0` exposes rail liveness (consumed by the api domain's readiness). The catalogue guards it plays at rail boot are `Fleet.Workflow.CatalogueGuards` (+ `Fleet.Project.Roles.validate_structural_roles!/0`), re-exported here so the wall `boot.verifier_covers_rail` reads one sequence.
- `Fleet.PodId` — FOUNDATION, not this domain: the pod_id format is read by Spawner and Project, which sit below Pilot
- `Fleet.Pilot.Offload` / `IssueId` / `WorkflowMapNav` — supervised Bus offload, id formats, workflow-map nav (`Fleet.Forge.WriteSpacing`, the inter-write spacing, is the forge's). `Fleet.Opts` (foundation) — the opt idioms.

## A PR juror's escalation

A PR juror (any juror of the card's jury, completing with intent `:reviewed`) that decides
`escalate_user`, `halt_wait_input` or `abandon` says the producer has nothing to correct. The
runtime does not turn it into a review:

- `StepRunBuild` routes these decisions (`Verdict.escalation_decision?/1`) to `:escalated_verdict`
  instead of a `:review_event`; `halt_invalid` keeps its own `:invalid_verdict` path.
- `StepRunCompleter` posts no review. It archives the juror's verdict in ops
  (`verdicts/issue-<n>-<role>.md`, pinned even when short) and its findings, then `await_arch`
  posts on the issue the escalation comment — the juror, its decision, its verdict and the
  citation — signed `[step_run:<role>:await:<decision>]`, adds `lcars-awaits-arch`, and lifts
  the issue's and the PR's `lcars-in-flight`. The architect's mandate points at
  `escalation_list`, which returns that comment.
- No merge while it waits: the poller skips every PR whose issue carries `lcars-awaits-arch`;
  the juror, with no review on the head, stays pending for `Jury.review_outcome/5`; and the
  forge's protection asks one approval per juror (`Project.Onboard.Faces`).
- A shared jury: the escalation wins over a `redirect`. A pending juror is dispatched before any
  rework, so a `redirect` already posted by the other juror sends no rework while this one
  judges, and none while the issue waits.

**Resumption** (unchanged by this path). The architect's `submit_result` on the mandate drains
`lcars-awaits-arch` (`StepRunConsumer`). Unless it retired (`issue_retire`) or superseded the
ticket, the PR is dispatched again on the next tick: the escalating juror, still without a review
on the PR's head, is pending and re-convoked on that same head (`ReviewLifecycle`). No judge's
rework leaves before its new verdict; only the CI gate (`CiGate`, played before a pending juror)
sends a red head back to its producer first. Lifting the wait always re-runs that juror: to stop
it, the architect retires or supersedes the ticket.

## Config & deps

- Boot: `:pilot_step_dispatch?` (default `false`; `LCARS_PILOT_STEP=true` starts the step rail — fail-loud on the forge `base_url`, the single required config). The full knob catalogue lives in `config/runtime.exs` + `etc/fleet.env.template` (the SSoT); each knob is read by the module named in its own `@moduledoc`.
- Deps (all descending): the truth is the `use Boundary` of `lib/fleet/pilot.ex` — notably workflow (workflow-map nav + gate briefs), spawner, credentials, cap_profile, task_queue, event_router. Upward runtime seams (config-injected, NOT compile deps): `:mcp_pod_reaper` (mcp → `Fleet.Pilot.PodReaper`), and readiness probed by api. `:mcp_forge_client` / `:mcp_project_onboard` are not upward: their targets `Fleet.Forge` and `Fleet.Project` sit below mcp.
- Not core: the core can be driven manually OR by pilot afterwards — decoupled by design.
