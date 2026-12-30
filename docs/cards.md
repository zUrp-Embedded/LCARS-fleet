# Cards

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`, `docs/architecture.md`, `docs/configuration.md`, `docs/roles.md`

English · [Français](cards.fr.md)

## 1. Definition

A card is a YAML file that sets the path of a ticket: the steps, the judges, the CI, the number of
reworks. The controller applies it as written.

Location: `workflow/workflow_maps/` in a catalogue. A catalogue is a directory: roles, cards, prompts. The
one in this repository is `runtime/priv/catalogue/`, named `fleet`.

The installer also lays down `embedded` (`catalogues/embedded/`), for microcontrollers. It has the same
cards, except `brief-gate`.

## 2. Shipped cards

| Card | Steps | Jury | CI | Delivery | Chosen by |
|---|---|---|---|---|---|
| `brief-gate` | scoper, engineer | qualifier, reviewer | required | merge into `main` | project or ticket |
| `code` | scoper, engineer | qualifier, reviewer | required | merge into `main` | project or ticket |
| `doc` | scribe | none (1) | required | merge into `main` | ticket |
| `exploration` | engineer | none | ignored | branch kept, no PR (2) | ticket |
| `ressources` | scribe | none | ignored | merge into the workshop (3) | ticket |
| `workshop-direct` | scribe | none | ignored | merge into the workshop | ticket |

(1) Replaced by a bound measured by the machine. By default: `README*`, `*.md` and `docs/**`, 400 lines and
20 files at most.

(2) A result note is required: `explorations/issue-<n>.md`.

(3) Compares the code with schematics and datasheets. A report is required under `constats/`.

`brief-gate` and `code` have the same steps and the same rules. `brief-gate` is the default card of the
`fleet` catalogue.

## 3. Passage rules

| Rule | Effect |
|---|---|
| Refusal by the scoper | the ticket returns to the architect; nothing is produced |
| Red CI | the producer reworks; the jury is not summoned |
| CI queued or running | the ticket waits; it returns to the architect if no runner serves it |
| Refusal by a judge | the producer reworks |
| All judges approve, but one of their findings is of severity `block_at` or higher | no direct merge: the `gatekeeper` approves or sends back to the producer; if it cannot settle, the ticket goes to the architect |
| Reworks used up | the ticket returns to the architect |
| All judges agree, CI green | merge |

Execution budget of a ticket: number of steps × (`max_rework_rounds` + 1).

## 4. Format

```yaml
kind: WorkflowMap
metadata:
  name: my-card
  description: "What the card does."
  presentation: "What the human reads when choosing."
spec:
  jury: [reviewer]          # []: no judge
  ci: required              # required | ignore
  verdict_policy:
    block_at: important     # minor | important
  max_rework_rounds: 2
  steps:
    build:
      role: engineer
      needs: []
      inputs:
        - ticket.body
```

| Key | Required | Values | Default |
|---|---|---|---|
| `spec.jury` | yes | list of roles, may be empty | – |
| `spec.ci` | yes | `required`, `ignore` | – |
| `spec.max_rework_rounds` | yes | integer ≥ 0 | – |
| `spec.verdict_policy.block_at` | with a jury | `minor`, `important` (4) | – |
| `spec.delivery` | no | `pr`, `branch` | `pr` |
| `spec.merge` | no | `judged`, `forced_within_bound` | `judged` |
| `metadata.scope` | no | `project`, `ticket` | derived from the steps |
| `metadata.choice_only` | no | `true`, `false` | `false` |

(4) The schema accepts `critical`. Startup refuses it on a card that has a jury.

`choice_only: true`: the card is used only when the architect names it on a ticket.

Full schema: `runtime/priv/workflow/schema/workflow-map.json`.

## 5. Choosing a card

- **For a project**: key `pipeline_default` of its `.lcars.json`, set at its creation. `starfleet` can
  revise it, for tickets to come.
- **For a ticket**: the architect names it when opening the ticket.

A card whose jury is smaller than the project's does not merge into `main`: the branch protection waits
for the approvals of the project's jury. Exception: `doc`.
