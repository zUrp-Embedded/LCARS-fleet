# Activité du runner lisible par le compte système — réponses mesurées sur Gitea 1.26.1

**Date** : 2026-11-02
**Dernière révision** : 2026-11-02
**Statut** : mesuré — réponses du ticket 38 (run 3870)
**Référencé par** : `Fleet.Forge.Client.Actions.org_jobs/3`, le moduledoc de `Fleet.Pilot.StepDispatcher.ReviewLifecycle.CiGate`

## La sonde

- `probe.sh` (ce dossier) : sur la forge éphémère que monte `.gitea/probes/merge-protection/forge.sh`
  avec `FORGE_ACTIONS=true` — l'image du déploiement, lue par son digest dans
  `deploy/docker/forge-compose.yml` —, il crée un compte `starfleet` **sans site-admin**, owner de
  l'org `probe` (team Owners), dont le jeton porte les scopes du compte système
  (`SYSTEM_SCOPES` de `runtime/services/provision-role-tokens.sh` :
  `write:repository,write:issue,write:organization,write:user`). Deux dépôts de l'org reçoivent un
  workflow sur un label qu'aucun runner ne sert : leurs jobs restent `queued`.
- L'essai qui l'a joué (retiré après usage) : un job `runs-on: lcars-ci`, `container: ubuntu:26.04`,
  qui installe `curl jq`, lance `FORGE_ACTIONS=true bash .gitea/probes/merge-protection/forge.sh
  /opt/probe-forge` puis `bash .gitea/probes/runner-activity/probe.sh /opt/probe-forge`.

## Les réponses

| Lecture, par le compte système | Code | Ce qu'elle rend |
|---|---|---|
| `GET /orgs/probe/actions/jobs` | 200 | `{"jobs": [...], "total_count": 2}` — les jobs des **deux** dépôts |
| `…/jobs?status=queued` | 200 | les 2 jobs en file |
| `…/jobs?status=in_progress` | 200 | `{"jobs": [], "total_count": 0}` |
| `…/jobs?status=completed` | 200 | `{"jobs": [], "total_count": 0}` |
| `…/jobs?status=running` | 400 | `Invalid status running` |
| `GET /admin/actions/jobs`, `/admin/actions/runners` | 403 | `required=[read:admin]` |
| `GET /user/actions/jobs` | 200 | vide : les dépôts **du compte**, pas ceux de ses orgs |
| `GET /orgs/probe/actions/runners`, `/repos/…/actions/runners` | 200 | vide — la forge éphémère n'a aucun runner : ce qu'elles diraient d'un runner global n'est pas mesuré |

Un job porte `status`, `started_at`, `completed_at`, `runner_id`, `runner_name`, `labels`, `run_id`,
`head_sha`, `url`. **Un job jamais démarré lit `started_at: "1970-01-01T00:00:00Z"`** et
`runner_id: 0`. La liste de l'org est rendue dans l'ordre des ids croissants sur cette forge sqlite
(job 1 puis 2), alors que celle des runs l'est en décroissant : aucun ordre n'est promis par le
schéma.

## Ce qu'on en tire

- La seule lecture de l'activité du runner ouverte au compte système est celle **de l'org** : la
  liste de toute la forge demande `read:admin`, que ce compte n'a pas et ne doit pas avoir.
- `in_progress` dit « un job en cours » ; `completed` + `started_at` dit « un job démarré dans la
  fenêtre ». Les deux sont lisibles : la règle « file bloquée » de `CiGate` les emploie toutes deux.
- Faute d'ordre promis, la porte lit la première **et** la dernière page des jobs `completed`.
