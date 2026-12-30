# L'essai `ci_trial` d'une reprise est le run de la PR — réponses mesurées sur Gitea 1.26.1

**Date** : 2026-11-15
**Dernière révision** : 2026-11-15
**Statut** : mesuré — preuve du critère 1 du ticket 210
**Référencé par** : `runtime/lib/fleet/pilot/ci-d-une-pr.md`, `runtime/lib/fleet/mcp/pod_tools/ci_trial.ex`

## La sonde

- `probe.sh` (ce répertoire), jouée par un essai `ci_trial` à blanc (job `probe` de
  `trial-210-rework.yml`, retiré de la livraison — le workflow de « Rejouer » ci-dessous). La forge est celle de `../merge-protection/forge.sh`,
  avec `FORGE_ACTIONS=true` : l'image du déploiement prise par son digest
  (`gitea/gitea:1.26.1-rootless@sha256:4c425649…`), Actions avec ses réglages par défaut.
- Un runner éphémère, `act_runner` 0.2.11 de `dl.gitea.com` en mode hôte (label `probe-host:host`),
  vérifié par la somme publiée à côté (`sha256 7a5e8337…6dacf90c`).
- Le dépôt `probe/rework` porte un `ci.yml` nommé `CI`, déclenché par `push` (main), `pull_request`
  et `workflow_dispatch`, un job `gates` rouge quand le commit porte `red.txt`. Sur `main`, la règle
  de `Faces.protect_main` mot pour mot, `required_approvals: 2` (ligne `RÈGLE|rework|…` du journal).
- Comptes à l'image de la recette : `chief` (writer, fusionne, lit au nom du système), `engineer`
  (auteur de la PR et des commits), `rev1`, `rev2` (juges).
- Ce que fait le système (`Fleet.MCP.PodTools.CiTrial` sur une reprise) est rejoué en shell : la PR
  ouverte dont la tête est la branche (`/pulls?state=open`, `head.ref`), puis le plus récent run
  `pull_request` de `ci.yml` sur le sha publié (`TrialProof.pr_run/2` : même filtre), attendu — aucun
  dispatch.

**Run** : **5419** (essai `trial-210-rework.yml`, job `probe`) sur la tête `7cf1d0418`.

## R0 — la PR est ouverte

Une branche `work`, une PR `#1` vers `main` : son run `pull_request` (run 1) est vert. C'est l'état
d'une reprise : le producteur revient sur une PR qui existe.

## M1 — témoin : le chemin d'avant, un push puis un dispatch

| mesure | résultat |
|---|---|
| runs du sha `959ec5b8` après un commit sur `work` et un `workflow_dispatch` de `ci.yml` sur `work` | `[4:pull_request:completed:success, 3:workflow_dispatch:completed:success]` |

Deux CI complètes sur le même commit : le doublon du ticket (en production, les paires 5318/5319,
5358/5359, et 5408/5411 le même jour).

## M2 — le push d'une reprise crée le run de la PR, et ce que l'essai en lit

| mesure | résultat |
|---|---|
| PR ouverte dont la tête est `work` | `#1` (celle de R0) |
| run `pull_request` de `ci.yml` sur le sha poussé | run 5, trouvé ≈ 1 s après le push (horodatages du journal : `M1` clos à 21:41:52.28, PR relue à 21:41:52.92, run trouvé à 21:41:54.01) |
| champs du run | `event: pull_request`, `path: ci.yml@refs/pull/1/head`, `head_sha` = le sha poussé, **`head_branch: null`**, `status: queued` |
| statuts du sha pendant le run | `CI / gates (pull_request)=pending` |

- Le run se retrouve par `head_sha` et `event=pull_request`, et son fichier se lit dans `path`
  avant le `@` : c'est la règle de `TrialProof.pr_run/2`.
- **`head_branch` est vide pour un run de PR** (comme en production : run 5411, `branch: null`) : la
  reprise d'un tel run par `run_id` se vérifie sur la tête de la PR ouverte du pod, jamais sur la
  branche du run.

## M3 — un essai rouge est la CI rouge de la PR : aucun contrôle perdu

| mesure | résultat |
|---|---|
| conclusion du run 5 | `failure` |
| runs du sha | `[5:pull_request:completed:failure]` — le seul |
| statuts du sha | `CI / gates (pull_request)=failure` (après `pending`) |
| deux approbations, merge `{"do":"merge"}` par `chief` | **`405 Not all required status checks successful`**, non fusionnée |

## M4 — le chemin du ticket : la reprise corrige, l'essai vert est le seul run

| mesure | résultat |
|---|---|
| run `pull_request` de `ci.yml` sur le sha corrigé `b445bff8` | run 6, `success` |
| runs du sha, 20 s après la fin | `[6:pull_request:completed:success]` — **le seul** |
| statuts du sha | `CI / gates (pull_request)=success` (après `pending`), posés par Gitea lui-même |
| la PR | titre `probe rework`, inchangé ; tête `b445bff8` |
| deux approbations, merge `{"do":"merge"}` par `chief` | **`200`, fusionnée** |
| runs du sha après le merge | `[6:pull_request:completed:success]` |

- **Critère 1** : sur la nouvelle tête d'une PR ouverte, un seul run de `ci.yml`, et la PR porte des
  statuts `CI / *` en `success` qui passent la protection de `main`, inchangée. Ces statuts sont ceux
  que Gitea pose pour son propre run : aucun statut posé par le système, aucun identifiant nouveau.
- Rien de la PR n'est modifié : pas de titre à rendre, rien qui survive à la reprise.

## Ce que la sonde ne mesure pas

- Le délai d'apparition (`secondes_après_le_push` des lignes `M2-apparition` et `M4-essai`) est sorti
  **vide** du run 5419 : il était posé dans une variable du sous-shell `$(…)`. `probe.sh` l'écrit
  depuis dans un fichier (`ms_après_le_push`), sans nouveau run ; le délai ci-dessus vient des
  horodatages du journal du run 5419.

- Le code Elixir lui-même n'est pas joué contre cette forge : sa logique est couverte par les tests
  ExUnit contre un double (`describe "a rework — …"` de `test/fleet/mcp/pod_tools/ci_trial_test.exs`,
  `pr_run/2` dans `test/fleet/forge/trial_proof_test.exs`, la porte dans `ci_gate_test.exs`) ; la
  sonde prouve ce que la forge fait du push et ce que le système en lit.
- Le délai d'apparition du run sous charge : ici une forge vide le crée en une seconde environ. Le
  système le cherche 90 s par défaut avant de se replier sur le dispatch d'avant.

## Rejouer

Un essai `ci_trial` à blanc, `on: workflow_dispatch` seul, dans un job `runs-on: lcars-ci`,
`container: ubuntu:26.04` : installer `nodejs git ca-certificates curl jq`, `actions/checkout@v4`,
puis `FORGE_ACTIONS=true bash .gitea/probes/merge-protection/forge.sh /opt/probe-forge` et
`bash .gitea/probes/ci-trial-rework/probe.sh /opt/probe-forge`. Les lignes `MESURE|…` du journal se
comparent à celles ci-dessus.
