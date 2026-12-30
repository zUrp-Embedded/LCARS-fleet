# Annuler un run d'Actions — réponses mesurées sur Gitea 1.26.1

**Date** : 2026-12-02
**Dernière révision** : 2026-12-02
**Statut** : mesuré — preuve du critère 2 du ticket 471 (run 7875)
**Référencé par** : `runtime/lib/fleet/forge/trial_branches.ex`, `runtime/lib/fleet/forge/README.md`

## La sonde

- `probe.sh` (ce dossier) : sur la forge éphémère que monte `.gitea/probes/merge-protection/forge.sh`
  avec `FORGE_ACTIONS=true` — l'image du déploiement, lue par son digest dans
  `deploy/docker/forge-compose.yml` (`gitea/gitea:1.26.1-rootless`). Le journal de la forge dit
  `Gitea version: 1.26.1`.
- Un compte `starfleet` **sans site-admin**, owner de l'org `probe` (team Owners), aux scopes du
  compte système (`SYSTEM_SCOPES` de `runtime/services/provision-role-tokens.sh`) ; `siteadmin` en
  témoin.
- Le dépôt `probe/trials` porte `trial-probe.yml`, `on: workflow_dispatch` seul, un job
  `runs-on: personne` : aucun runner ne sert ce label, ses runs restent `queued`. Un « essai » est
  une branche `lcars/trial-<n>-engineer` créée depuis `main`, le workflow dispatché dessus — le
  geste de `ci_trial`.
- L'essai qui l'a jouée (retiré après usage) : `trial-471-cancel.yml`, un job `runs-on: lcars-ci`,
  `container: ubuntu:26.04`, qui installe `curl jq`, lance
  `FORGE_ACTIONS=true bash .gitea/probes/merge-protection/forge.sh /opt/probe-forge` puis
  `bash .gitea/probes/run-cancel/probe.sh /opt/probe-forge`.

## Le schéma

`/swagger.v1.json` de la forge : **aucune route** dont le chemin ou l'`operationId` nomme
`cancel`, `abort` ou `stop` sous Actions. Les seules qui sortent de ce filtre sont
`…/issues/{index}/stopwatch/{delete,start,stop}`, `/user/stopwatches` et `…/pulls/{index}/merge`.
Sur un run, le schéma n'offre que :

| Route | Méthodes |
|---|---|
| `/repos/{owner}/{repo}/actions/runs/{run}` | `get`, `delete` |
| `…/actions/runs/{run}/artifacts` | `get` |
| `…/actions/runs/{run}/jobs` | `get` |
| `…/actions/runs/{run}/jobs/{job_id}/rerun` | `post` |
| `…/actions/runs/{run}/rerun` | `post` |
| `…/actions/runs/{run}/rerun-failed-jobs` | `post` |

## Les réponses

Le run 1 (`lcars/trial-1-engineer`) est `queued`, son job 1 `queued`.

| Mesure | Compte | Requête | Code | Réponse | Le run après |
|---|---|---|---|---|---|
| M1 | starfleet | `POST /repos/probe/trials/actions/runs/1/cancel` | 404 | `404 page not found` | `queued` |
| M1 | siteadmin | `POST /repos/probe/trials/actions/runs/1/cancel` | 404 | `404 page not found` | `queued` |
| M1 | starfleet | `POST /repos/probe/trials/actions/jobs/1/cancel` | 404 | `404 page not found` | `queued` |
| M1 | starfleet | `PATCH /repos/probe/trials/actions/runs/1` `{"status":"cancelled"}` | 405 | vide | `queued` |
| M2 | starfleet | `DELETE /repos/probe/trials/actions/runs/1` | 400 | `{"message":"this workflow run is not done"}` | `queued` |

Le run 2 (`lcars/trial-2-engineer`) est `queued`, son job 2 `queued`.

| Mesure | Compte | Requête | Code | Le run après |
|---|---|---|---|---|
| M3 | starfleet | `DELETE /repos/probe/trials/branches/lcars%2Ftrial-2-engineer` | 204 | `queued` à +5 s, `queued` à +30 s, `head_branch` toujours `lcars/trial-2-engineer` |
| M3 | starfleet | `DELETE /repos/probe/trials/actions/runs/2` | 400 `this workflow run is not done` | `queued` |
| M4 | starfleet | `POST /probe/trials/actions/runs/2/cancel` (route de l'interface web, au jeton) | 404 `Not found.` | `queued` |

## Ce qu'on en tire

- **Gitea 1.26.1 n'a pas d'API pour annuler un run**, ni pour un owner d'org ni pour un
  site-admin : pas de route `cancel`, pas de `PATCH`, et la suppression refuse un run qui n'est
  pas fini. Le bouton « Annuler » de l'interface est une route web à session et CSRF, fermée à un
  jeton.
- **Supprimer la branche n'annule pas son run** : il reste `queued`, et prendra le runner quand son
  tour viendra. Ce que fait son checkout sur une branche disparue n'est pas mesuré ici (aucun
  runner dans la sonde).
- Donc `Fleet.Forge.TrialBranches` supprime les branches d'essai d'un ticket clos ou retiré et
  **nomme** les runs encore en file ou en cours dessus (id, phase, branche) : le retrait les rend
  dans `runs_not_cancelled`, les clôtures du pilote les journalisent. Un humain les annule depuis
  leur page. Quand la forge aura une annulation, c'est là qu'elle se branche, avant la suppression.
