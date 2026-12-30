# Fleet.Project — domain card

**Date**: 2026-09-04
**Last revised**: 2026-12-06
**Status**: active — project lifecycle: what a PROJECT is, outside the step rail that drives it
**Referenced by**: —

Onboarding verbs (create / import / adopt / deposit / open / close / delete, card revision, CI rail
reset), the per-project architect, the engraved criticality declaration, the structural roles a
catalogue resolves, and the realignment of the three local faces after a merge.

**This file is a map, not the contract.** Each module owns its contract in its own `@moduledoc` —
read those (`h Fleet.Project.Onboard` in IEx, or `lib/`). Nothing here is restated, only pointed at.

## Modules

- `Fleet.Project` — facade, boundary anchor; explains why the cluster is one domain and why the
  `:mcp_project_onboard` seam is a TEST seam (`Fleet.MCP` has the compile dep)
- `Fleet.Project.Onboard` — the seam surface: re-exports the 13 verbs the
  `Delegation.ProjectOnboard` behaviour names plus the `eval_*` doors a shell script names; the
  common admission (`admit/3`, `required_org/1`, `catalogue_not_installed/1`); `repo_url/2`, a
  repository's forge URL from configuration (never a face's origin)
- `Fleet.Project.Onboard.Create` — `onboard/2` (creates the repo) and `import/2` (adopts a repo
  already in a catalogue org), with compensation on both exits
- `Fleet.Project.Onboard.Adopt` — `adopt_project/2`: publishes a disk-only project, per-face
  classification (built vs pre-existing) drives the compensation
- `Fleet.Project.Onboard.Import` — `import_external/3` (GitHub, GitLab, hosts of the human's forge pool; adoption gate),
  `import_deposit/3` (a human's personal space → a catalogue org), `deposit_candidates/2`
- `Fleet.Project.Onboard.Lifecycle` — `open`, `list_projects`, `list_stoppable_issues`,
  `close_project` (parked marker issue = the closed state), `delete_project` (proof-based removal)
- `Fleet.Project.Onboard.Card` — `revise_card/2` and `reset_ci_rail/2` through a system-only
  protection lift on `main`
- `Fleet.Project.Onboard.Migration` — `migrate/3` (forge transfer + local repoint),
  `reconcile/2` and its release doors `eval_migrate/2`, `eval_reconcile/1`,
  `reconcile_main_protection/2`
- `Fleet.Project.Onboard.Faces` — the three local faces (`code`, `ops`, `workshop`) and their git
  gestures; `protect_main/2` and `main_status_check_contexts/0` (the `CI / *` glob authority)
- `Fleet.Project.Onboard.FaceCmd` — Git in one face, the sandbox (`Fleet.PodRepo.FaceGit`) for the
  workshop face, chosen by the caller who knows which face it holds
- `Fleet.Project.Onboard.Repo` — what onboarding asks the FORGE: org, repo, labels, URL, origin;
  the forge seams `repo_mod/1`, `files_mod/1`
- `Fleet.Project.Onboard.Refute` — refuses to treat a catalogue's STORE as a project
- `Fleet.Project.Onboard.Scaffold` — projection of `priv/catalogue/project_template` (own
  catalogue first, bundled fallback announced); CI workflows added or reset
- `Fleet.Project.Declaration` — single owner of `<project>/.lcars.json` (`declaration`):
  written at onboarding, read at the workflow-map burn; `declarable_card/3`; `doc_bound/2`, the
  project's doc bound (below)
- `Fleet.Project.Org` — an organisation of projects as GitHub shows it: the meta-project is the
  project whose upstream is `<org>.github.io` and that carries the human's charter, its members
  those whose upstream is in the org (the site among them); the human declares only `owns`; the
  org is led by starfleet (`lead_pod_id/0`). `declared/2`, `chartered/2`, `all/1`, `org_of/2`,
  `membership/3`, and `off_limits/3`, what a pod's delivery in a member may not touch; inert while
  `:project_org_enabled` is off
- `Fleet.Project.Roles` — the structural roles RESOLVED by capability (producer, gatekeeper,
  conflict resolver, project delegate), the card's jury / CI policy / verdict policy
- `Fleet.Project.Architect` — pod-id authority of the per-project architect, idempotent
  `ensure/2`, cheap `ensure_alive/2` for the poller's keeper pass (the architect of an org's site is an architect like any other: the org is led by starfleet); every architect also mounts the fleet's exchange folder read-write when one is declared (`LCARS_ARCHITECT_EXCHANGE_DIR`, refused and logged when it would overlap a mount the pod has)
- `Fleet.Project.WorktreeSync` — post-merge realignment of the face clones, serialized face by
  face (one queue and one task per face: a slow face holds back no other; a refresh already waiting
  absorbs the next ones) (reset on `code`, a merge of the forge's head on the writer faces, run in
  the face's sandbox, `Fleet.PodRepo.FaceGit`); `fetch_issue_refs/3`
- `Fleet.Project.GitOps` — bounded `Shell.git` adapter: forge auth in env, commit identity,
  typed failures
- `Fleet.Project.Incidents` — producer of `project.card_failed` / `project.declaration_invalid`
  on the bus (downward, never an upward seam)
- `Fleet.Project.ReadCopy` — what a read copy in the workshop face is made of: a staging that
  ignores itself, a measured archive, links removed, instruction material quarantined, a size bound
- `Fleet.Project.UpstreamSnapshot` — a ref of the project's upstream under `ref/<ref>/`
  (`upstream_snapshot`, the fleet operator's)
- `Fleet.Project.ExplorationSnapshot` — the kept branch of a closed exploration under
  `explored/<branch>/`, with its journal since its base (`exploration_snapshot`, the architect's):
  read from the forge into an engine quarantine, out of the face's history

## The doc bound (`doc_bound` in `.lcars.json`)

The `doc` card (`priv/catalogue/workflow/workflow_maps/doc.yaml`, `merge: forced_within_bound`)
merges a scribe's prose on the code face WITHOUT a jury. What bounds it is not a reader but the
project's own declaration, judged by the machine on the real diff:

```json
"doc_bound": {"paths": ["README.md", "docs/**"], "max_lines": 400, "max_files": 20}
```

- `paths` (required, nonempty): globs over repository-relative paths, the syntax of
  `Fleet.Workflow.StepOutputs` (`*` and `?` within a segment, `**` across, `[...]` a class). Every
  changed path — added, modified, removed, both sides of a move — must match one.
- `max_lines` (required, ≥ 1): lines added plus lines removed by the diff base → head. A binary
  file counts no line.
- `max_files` (optional, ≥ 1): changed paths.

The schema (`priv/cap_profile/schema/declaration.json`) closes the block. There is NO default,
for any key: a project without the key is a project without the doc card — `issue_create`
refuses `card: doc` before any write (`card_bound_missing`), and a declaration without the key
reads exactly as before. A card revision carries the bound like the org block
(`Onboard.Card`); only the project's human writes it, outside the rail: every delivery touching
the root `.lcars.json` is refused (`Fleet.Workflow.DeliverableGate`).

Refused whatever `paths` says — the HARD FLOOR (`Fleet.Workflow.DocBound.floor?/1`): the root
`.lcars.json`, anything under `.gitea/`, the harness instruction files (`CLAUDE.md`,
`CLAUDE.local.md`, at any depth) and anything under `.claude`.

Where it is judged (`Fleet.Workflow.DocBound`):

1. AT THE DELIVERY — the step gate's system fact `diff_within_bound`: the scribe's commit is
   fetched into an engine quarantine and diffed against the forge's `main` there
   (`DocBound.view/4`, taken by `Fleet.Pilot.StepRunConsumer` off the singleton). Outside: a
   bounded rework (`max_rework_rounds: 2`), the remedy — the path, or the measured size against
   the permitted one — carried to the scribe's next order.
2. AT THE MERGE (`Fleet.Pilot.StepDispatcher.ReviewLifecycle.DocMerge`), on the head merged: its
   CI by `CiGate` (red → rework; pending or absent → bounded wait, then escalation), the bound read
   again, the head's diff measured in the project's code clone, the head read again. Any failure
   escalates to the architect (`lcars-awaits-arch`, a comment naming the cause); none sends a
   merge request.

Then the merge is forced: under the pilot's own account — the system account, owner of the org,
hence admin of the repository — with `force_merge` and the verified head as `head_commit_id`
(`Fleet.Pilot.MergeAndPromote`, `:forced_merge`). Every other card keeps the merge rail's identity
and the body `{"do": "merge"}`. The window between the runtime's last read of the head and the
merge is closed by the forge: Gitea 1.26.1 compares `head_commit_id` with the PR's head and refuses
a stale one — `409 head out of date`, nothing merged (measure Q7, probe run 3798,
`.gitea/probes/merge-protection/REPONSES.md`). That refusal is escalated as such
(`doc_head_refused_by_forge`), not routed as a git conflict, though the PR then reads
`mergeable: false` while the forge recomputes. The same run measured that `force_merge` by the
repository admin also skips the `CI / *` status rule (Q5): the CI check before forcing is the
runtime's, and nothing on the forge stands in for it.

## Config & deps
- Knobs `:lcars_fleet, :pilot_producer_role`, `:pilot_gatekeeper_role`,
  `:pilot_conflict_resolver_role`, `:pilot_project_delegate_role` — overrides read by `Roles`
  before capability resolution (they keep their `pilot_` prefix: renaming a key at the edge of a
  move is how an operator's env file stops being read).
- Knob `:lcars_fleet, :project_org_enabled` (default false; `LCARS_ORG` in fleet.env) — read by
  `Org`: off, every org reader answers `:none`. `:project_org_owned_paths` (default false;
  `LCARS_ORG_OWNED_PATHS`) — read by `Org.off_limits/3`: off, nothing is held.
- Forge access: `:lcars_fleet, :pilot_forge` (`base_url`), read by `Onboard.Repo.repo_url/2` and
  by the forge client the verbs call.
- Opts seams (tests): `:forge_repo`, `:forge_files`, `:forge_users`, `:forge_issues`,
  `:ensure_labels` (forge), `:spawner`, `:forge_client`, `:loader` (`Architect`),
  `:ensure_architect`, `:incident_fun`, `:sync_showcase`, `:url_gate`, `:forges_dir`, and the face roots
  `:code_root` / `:ops_root` / `:workshop_root` (defaults from `Fleet.Layout`).
- Deps: the facade's `use Boundary` declaration (`lib/fleet/project.ex`).
