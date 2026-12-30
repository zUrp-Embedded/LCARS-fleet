# Fleet.Workflow — domain card

**Date**: 2026-07-11
**Last revised**: 2026-11-21
**Status**: active — domain card (contracts live in the `@moduledoc`s)
**Referenced by**: —

workflow_map / gate / delivery lib (work layer, near-pure): parse+validate workflow-map
YAML, evaluate gates, publish deliverables. No RAM engine — the supervisor is empty
(orchestration lives on the forge-driven rail); trends toward lib-only.

**This file is a map, not the contract.** Each module owns its contract in its own
`@moduledoc` — read those (`h Fleet.Workflow.Loader` in IEx, or `lib/`). Nothing here
is restated, only pointed at.

## Modules
- `Fleet.Workflow.Loader` — `load!/2`: parse the workflow-map YAML, schema-validate (the envelope), normalize, then graph-, outputs- and rule-validate — fail-loud
- `Fleet.Workflow.GraphValidator` — `validate/1`: pure graph linter for the inter-step invariants the JSON schema cannot express
- `Fleet.Workflow.Gate` — the `evaluate/3` gate-evaluation behaviour (vendor-extensible)
- `Fleet.Workflow.Gates` — the MVP `Gate` impl; pure, dispatches by type, fail-closed total
- `Fleet.Workflow.Gates.Predicate` — `eval?/2`: pure evaluator of rule-strings against self-reported `outputs`, fail-closed; `terms/1`, `read_term/1`: how a rule is read
- `Fleet.Workflow.GateRules` — `check/2`: a `hard`/`terminal` gate rule cites only system facts its step produces, refused at load otherwise
- `Fleet.Workflow.GateBrief` — `build/1`: pure markdown brief the gatekeeper pulls via MCP to judge a gate
- `Fleet.Workflow.GateDecision` — `decisions/0`: single authority for the gatekeeper decision vocabulary (mirrored by `gate-decision.json`)
- `Fleet.Workflow.Deliverable` — publication of a pod's native-git deliverable (a producer's workspace, the architect's workshop face), judged and pushed from an engine quarantine
- `Fleet.Workflow.ForgeNote` — the workshop scratchpad's notes: one system commit on the forge's tip, built in a quarantine and pushed alone
- `Fleet.Workflow.DeliverableGate` — `verify/4`: mechanical world-side gate (base ancestor, identity, secrets, paths held off limits by the caller) before push
- `Fleet.Workflow.Git` — system-side git publication mechanism (add → commit → [push]), fail-closed
- `Fleet.Workflow.BriefArtifact` — physical brief in ops (`briefs/` worker / `gate-briefs/` judge, plain names, identity = introducing commit)
- `Fleet.Workflow.OpsObject` — the ONE commit-an-object-into-ops mechanic (write → commit → best-effort push)
- `Fleet.Workflow.OpsObjectSync` — per-node serializer in front of `OpsObject`: the ops worktree gate (one git transaction at a time per node).
- `Fleet.Workflow.BriefTemplate` — calibration-template renderer (`priv/catalogue/workflow/brief_templates/`, F-23: prose is data)
- `Fleet.Workflow.Provenance` — the provenance triplet assembly (brief_sha + base_sha + deliverable)
- `Fleet.Workflow.Provenance.Verifier` — deterministic triplet verifier, the non-LLM wall (+ `mix lcars.provenance.verify`)
- `Fleet.Workflow.CardRoles` — does every role a catalogue's cards NAME exist in that catalogue?
- `Fleet.Workflow.CatalogueGuards` — the `validate_*!` family: jury roles are judges, step roles resolve in the card's catalogue and never judge themselves, the default card loads, a catalogue without a doc rail is told so. Played at rail boot and by the standalone verifier.
- `Fleet.Workflow.StepOutputs` — the SYSTEM's own facts about a step's declared `outputs`, judged on the commit the pod delivers (a view taken in an engine quarantine)
- `Fleet.Workflow.Pinning` — what an agent EMITS on the forge: a short body on the surface, the full text committed and cited
- `Fleet.Workflow.CardChoice` — an architect's per-ticket card choice: which cards are choosable, its record in ops, its proof at admission

Related, NOT this domain: `Fleet.GitRef` (`valid?/1`, git ref-name validation) — a foundation
boundary at `lib/fleet/git_ref.ex`, reachable from any domain.

## Config & deps
- Knobs `:workflow_workflow_maps_root`, `:workflow_schema_path` — read by `Loader` (opts override for async tests); the first is set by `runtime.exs` from `LCARS_WORKFLOW_MAPS_ROOT`.
- Knobs `:workflow_git_push_timeout_ms`, `:workflow_git_local_timeout_ms` — read by `Git`.
- Test seams: `:workflow_git_push_runner` (`Git`), `:workflow_deliverable_gate_git_runner` and `:workflow_deliverable_gate_patch_writer` (`DeliverableGate`, the latter writing the content scan's patch file), `:workflow_ops_sync_call_timeout` / `:workflow_ops_sync_drain_timeout` (`OpsObjectSync`). `OpsObjectSync` is started by `Fleet.Pilot.Application` under `:pilot_start_ops_object_sync`.
- Deps: the facade's `use Boundary` declaration (`lib/fleet/workflow.ex`).
