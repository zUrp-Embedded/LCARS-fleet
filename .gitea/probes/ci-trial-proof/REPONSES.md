# L'essai `ci_trial` vert tient lieu de la CI de la PR — réponses mesurées sur Gitea 1.26.1

**Date** : 2026-11-02
**Dernière révision** : 2026-11-02
**Statut** : mesuré — preuve des critères 2 et 4 du ticket 25, et de l'équivalence du § 6
**Référencé par** : `runtime/lib/fleet/pilot/ci-d-une-pr.md`, `runtime/lib/fleet/forge/trial_proof.ex`

## La sonde

- `probe.sh` (ce répertoire), jouée par un essai `ci_trial` à blanc (`trial-25-proof.yml`, job
  `forge`, retiré de la livraison). La forge est celle de `../merge-protection/forge.sh` : l'image
  du déploiement prise par son digest, ici avec `FORGE_ACTIONS=true` (Actions allumé, réglages par
  défaut, comme `deploy/docker/forge-compose.yml`, qui ne touche pas `SKIP_WORKFLOW_STRINGS`).
- Un runner éphémère, `act_runner` 0.2.11 de `dl.gitea.com` en mode hôte (label `probe-host:host`),
  vérifié par la somme publiée à côté (`sha256 7a5e8337…6dacf90c`). Aucun docker : le job ne fait
  qu'un `echo`.
- Le dépôt `probe/proof` porte un `ci.yml` nommé `CI`, déclenché par `push` (main), `pull_request`
  et `workflow_dispatch`, un job `gates` — la forme du gabarit. Sur `main`, la règle de
  `Faces.protect_main` mot pour mot, `required_approvals: 2` (ligne `RÈGLE|proof|…` du journal).
- Comptes à l'image de la recette : `chief` (writer, fusionne et pose les statuts au nom du
  système), `engineer` (auteur des PR), `rev1`, `rev2` (juges). Ce que fait le système
  (`Fleet.Forge.TrialProof`) est rejoué en shell à l'étape M2 : même règle de reconnaissance, même
  contexte de statut.

**Run** : **3746** (essai `trial-25-proof.yml`, job `forge`) sur la tête `c14f964d3`.

## M1 — pour un `pull_request`, Gitea joue le `ci.yml` de la tête

`main` porte le job `gates` ; la branche `headwf` le renomme `head-gates`, puis une PR est ouverte.

| mesure | résultat |
|---|---|
| jobs du run `pull_request` créé | `head-gates` (celui de la tête, pas `gates` de la base) |
| statuts posés par ce run | `CI / head-gates (pull_request)` : `pending`, puis `success` |

L'équivalence du § 6 du ticket tient : un run de `ci.yml` sur le sha de la tête joue le même fichier
que le run de la PR. Le contexte d'un statut d'Actions est `<nom du workflow> / <job> (<événement>)`.

## M2 — le chemin du ticket : essai vert, statut posé, PR sans run, merge

| étape | mesure |
|---|---|
| `workflow_dispatch` de `ci.yml` sur `work` (sha `7b6c6ef3`) | run 4, `path: ci.yml@refs/heads/work`, `event: workflow_dispatch`, `conclusion: success` |
| statuts du sha après l'essai | **aucun** (un run dispatché ne pose rien) |
| le système reconnaît le run et pose `CI / gates (workflow_dispatch)` `success` | `201`, signé `chief` (writer) |
| PR ouverte sous le titre `probe work [skip ci]`, 20 s d'attente | **0** run `pull_request` |
| titre rendu (`PATCH`, `probe work`), 20 s d'attente | **0** run `pull_request` |
| deux approbations, merge `{"do":"merge"}` par `chief` | **`200`, fusionnée** |
| runs du sha de la tête | `[4:workflow_dispatch:completed:success]` — le seul |
| statuts du sha de la tête | `CI / gates (workflow_dispatch)=success` |

- **Critère 2** : le merge passe la protection de `main`, inchangée, sur le seul statut que le
  système a posé à partir du run de l'essai.
- **Critère 4** : la liste des runs du sha de la tête ne porte que l'essai. Le run `pull_request`
  n'a jamais été créé : il n'a pas occupé le runner. L'édition du titre n'en a pas créé non plus.

## M3 — témoin : le titre seul ne passe pas la protection

PR ouverte sous `[skip ci]` (0 run `pull_request`), deux approbations, **aucun** statut posé :
merge `405 Not all required status checks successful`, non fusionnée. Le skip n'ouvre rien : seul un
statut `CI / *` vert passe, et le système ne le pose que d'un run vert reconnu.

## M4 — témoin : la tête qui bouge rejoue la CI

PR ouverte sous `[skip ci]`, titre rendu, puis un commit poussé sur la branche : le run
`pull_request` de la nouvelle tête est créé (run 6, `completed:success`). Un commit ajouté après
l'essai n'a pas de preuve, et la PR joue sa CI comme avant.

## Ce que la sonde ne mesure pas

- Le compte qui pose les statuts en production est celui des `forge_opts` du pilote ; la sonde le
  simule par `chief`, writer comme les comptes système de la recette. Le droit mesuré est celui
  d'un writer : poser un statut demande l'écriture sur le dépôt.
- Le code Elixir lui-même n'est pas joué contre cette forge : sa logique est couverte par les tests
  ExUnit contre un double (`test/fleet/forge/trial_proof_test.exs`, `ci_gate_test.exs`,
  `step_run_completer_trial_proof_test.exs`) ; la sonde prouve ce que la forge fait de ses appels.

## Rejouer

Un essai `ci_trial` à blanc, `on: workflow_dispatch` seul, dans un job `runs-on: lcars-ci`,
`container: ubuntu:26.04` : installer `nodejs git ca-certificates curl jq`, `actions/checkout@v4`,
puis `FORGE_ACTIONS=true bash .gitea/probes/merge-protection/forge.sh /opt/probe-forge` et
`bash .gitea/probes/ci-trial-proof/probe.sh /opt/probe-forge`. Les lignes `MESURE|…` du journal se
comparent à celles ci-dessus.
