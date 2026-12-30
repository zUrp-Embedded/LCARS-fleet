# Protection de `main` et merge sans approbation — réponses mesurées sur Gitea 1.26.1

**Date** : 2026-11-01
**Dernière révision** : 2026-11-02
**Statut** : mesuré — réponses du ticket 13 (run 3590) et du ticket 24 (run 3798)
**Référencé par** : `.gitea/workflows/trial-merge-protection.yml`

## La sonde

- `.gitea/workflows/trial-merge-protection.yml` : l'essai, joué par `ci_trial` avec
  `workflow: "trial-merge-protection.yml"`. Il se déclenche seulement par `workflow_dispatch`, et son
  nom ne commence pas par `CI` : il ne produit aucun statut `CI / *`.
- `forge.sh` : récupère l'image **`gitea/gitea:1.26.1-rootless@sha256:4c4256497e2e…99f62`**. Le script
  lit ce digest dans `deploy/docker/forge-compose.yml`, sans le recopier. Il télécharge l'image depuis
  Docker Hub, vérifie le sha256 de chaque objet, déplie le rootfs (manifeste linux/amd64
  `sha256:d671880e8fd3…85443`) et lance son binaire en chroot sous l'uid 1000 de l'image. Il n'y a
  donc **aucune différence d'image** avec le déploiement. Seule la configuration change : un
  `app.ini` minimal en sqlite, écrit par la sonde. Le binaire se présente ainsi :
  `gitea version 1.26.1 built with go1.26.2 : bindata, timetzdata, sqlite, sqlite_unlock_notify`.
- `probe.sh` : crée les comptes, l'org, les teams et les dépôts, puis mesure. La seule forge qu'il
  appelle est `readonly FORGE="http://127.0.0.1:3000"`, l'instance que `forge.sh` monte dans le job.
  Aucune variable ne peut changer cette URL. Les seuls autres hôtes contactés sont `auth.docker.io`
  et `registry-1.docker.io`, pour récupérer l'image, et ce sont des registres, pas des forges.
- Comptes de la forge éphémère, construits sur le modèle de `runtime/services/forge-recipe/forge.tf` :

  | compte | rôle simulé | droits mesurés (`GET /repos/…` → `permissions`) |
  |---|---|---|
  | `chief` | `system_chief`, qui fusionne (team `writers`, write) | `admin:false, push:true` |
  | `engineer` | auteur de la PR (team `writers`) | `admin:false, push:true` |
  | `rev1`, `rev2` | deux juges (team `judges`, write) | `admin:false, push:true` |
  | `starfleet` | propriétaire de l'org (team `Owners`), pas site-admin | `admin:true` (admin du dépôt) |
  | `siteadmin` | site-admin de la forge | `admin:true` |

- Pour chaque dépôt, la règle est relue après sa pose (lignes `RÈGLE|…` du journal). Le dépôt `faces`
  porte la règle de `runtime/lib/fleet/project/onboard/faces.ex:226-238` mot pour mot, avec
  `required_approvals: 2`. La CI verte est un statut `success` de contexte
  `CI / gates (pull_request)`. Chaque mesure utilise une PR neuve, qui touche son propre fichier sur
  sa propre branche. La sonde n'appelle le merge qu'une fois que la PR rend `mergeable: true`.

**Runs** : 3590 (essai `trial-merge-protection.yml`) sur la tête `732afe609` (les mesures des Q1 à Q4) ; 3798 sur la tête `ff027ce41` (les mesures du ticket 24). Les rejeux sont listés à la fin.

## Q1 — merge sans approbation, CI verte

**Le compte qui fusionne** (**lu**) : le pilote fusionne sous le jeton du rôle
`conflict_resolver_role()` (`runtime/lib/fleet/pilot/merge_and_promote.ex:72-76`,
`runtime/lib/fleet/forge/client.ex:1195-1196`). Ce rôle est `chief` dans le catalogue système
(`runtime/priv/catalogue-system/cap_profile/cap-profiles/chief.yaml:90`), soit le compte
`system_chief`. Ce compte n'est pas site-admin (`runtime/services/forge-recipe/forge.tf:131`). Il est
membre de la team `writers` (`forge.tf:360`, `:380-385`), qui a l'accès `write`
(`forge.tf:236`) avec `include_all_repositories = true` (`forge.tf:338`). Il est donc **writer, pas
admin**, sur un dépôt de projet onboardé. Ce niveau est lu dans la recette ; la sonde ne l'a pas
mesuré sur la forge de production.

**Mesuré** (run 3590), avec le corps `{"do":"merge"}` du pilote
(`runtime/lib/fleet/forge/client/merge.ex:30-32`) :

| compte | code | message | fusionnée |
|---|---|---|---|
| `chief` (write) | **405** | `Does not have enough approvals` | non |
| `starfleet` (admin du dépôt) | 405 | `Does not have enough approvals` | non |
| `siteadmin` | 405 | `Does not have enough approvals` | non |

Avec `{"do":"merge"}`, la forge **refuse** le merge, quel que soit le compte. Pendant ces refus, la PR
continue de rendre `mergeable: true`. Témoin positif (mesure `Q3-control`, run 3590) : avec deux
approbations et la CI verte, `chief` obtient `200` et la PR est fusionnée. La règle laisse donc passer
un merge normal, et c'est bien l'absence d'approbation qui le bloque.

## Q2 — les leviers (zéro approbation, CI verte)

Tout est **mesuré** (run 3590).

| levier | compte | code | message | fusionnée |
|---|---|---|---|---|
| `force_merge: true` dans le corps | `chief` (write) | 405 | `Does not have enough approvals` | non |
| `force_merge: true` | `starfleet` (admin du dépôt) | **200** | — | **oui** |
| `force_merge: true` | `siteadmin` | **200** | — | **oui** |
| règle + `block_admin_merge_override: true`, `force_merge: true` | `chief` | 405 | `Does not have enough approvals` | non |
| idem | `starfleet` | 405 | `Does not have enough approvals` | non |
| idem | `siteadmin` | 405 | `Does not have enough approvals` | non |
| règle avec `required_approvals: 0`, `{"do":"merge"}` | `chief` (write) | **200** | — | **oui** |
| règle avec `required_approvals: 0`, **sans statut CI** | `chief` | 405 | `Not all required status checks successful` | non |
| règle + `enable_merge_whitelist: true`, `merge_whitelist_usernames: ["chief"]` | `chief` | 405 | `Does not have enough approvals` | non |

Ce que ces mesures établissent :

- **`force_merge`** n'ouvre le merge qu'à un compte **admin du dépôt**, que ce soit par la propriété
  de l'org ou par le statut de site-admin. Pour un writer, comme `chief` aujourd'hui, il ne change
  rien. Le client de la fleet n'envoie jamais ce champ (`merge.ex:30-32`).
- **`block_admin_merge_override: true`** (option de la règle, à `false` par défaut et à `false` sous
  la règle de l'onboarding) annule `force_merge` pour **tous** les comptes, site-admin compris.
- **`required_approvals: 0`** suffit pour qu'un writer fusionne sans approbation, sans aucun droit
  particulier. La règle de statut continue alors de s'appliquer : sans `CI / *` vert, le merge reste
  refusé.
- La **liste blanche de merge** dit qui a le droit de fusionner. Elle ne dispense pas des
  approbations.
- `@protectable_fields` (`runtime/lib/fleet/forge/client/repo.ex:524`) ne contient ni
  `block_admin_merge_override` ni `enable_merge_whitelist`. Le client ne sait pas poser ces options
  aujourd'hui (**lu**).

## Q3 — statut CI absent, deux approbations

Avec `enable_status_check: true` et `status_check_contexts: ["CI / *"]`, mesuré au run 3590 avec
`chief` et `{"do":"merge"}` :

| statuts sur la tête | code | message | fusionnée |
|---|---|---|---|
| **aucun** | **405** | `Not all required status checks successful` | non |
| seulement `probe / x` (success) | **405** | `Not all required status checks successful` | non |
| `CI / gates (pull_request)` (success), le témoin | 200 | — | oui |

L'absence de statut **bloque** le merge, et un statut d'un autre nom aussi. Le glob exige au moins un
statut qui correspond à `CI / *`.

## Q4 — ce que le pilote fait d'un refus pour approbations insuffisantes

Tout est **lu** dans le code de lcars-fleet. Le cas suivi est celui de Q1 : `405`, message
`Does not have enough approvals`, et `mergeable: true` mesuré pendant le refus.

1. `runtime/lib/fleet/forge/client/merge.ex:37` : la branche du 405. La relecture
   `still_unmergeable?` (`merge.ex:44`, `:73`) ne trouve pas `mergeable: false`, donc la réponse
   n'est pas `{:merge_blocked, …}` (`merge.ex:53`). Le code passe à `do_merge_retry` (`merge.ex:92`).
   Le message ne contient pas « try again later » (`merge.ex:93`), donc il n'y a pas de reprise : le
   refus est journalisé comme « DEFINITIVE » et rendu tel quel, `{:error, {:http, 405, body}}`
   (`merge.ex:119`).
2. `runtime/lib/fleet/pilot/merge_and_promote.ex:494` emballe ce retour en `{:error, {:merge, reason}}`.
3. Le chemin d'une carte sans jury passe par `review_lifecycle.ex:125-128` (`:no_jury`, jury vide,
   puis `promote_or_route`), puis `review_lifecycle.ex:181-182`, qui appelle
   `Remediation.route_merge_failure`.
4. `runtime/lib/fleet/pilot/step_dispatcher/review_lifecycle/remediation.ex:446` relit la PR et la
   classe avec `Fleet.Pilot.MergeOutcome.classify`. `mergeable: true` donne **`:policy`**
   (`runtime/lib/fleet/pilot/merge_outcome.ex:24`).
5. `:policy` mène à `reconverge_policy` (`remediation.ex:212-213`), qui lit la CI de la tête. La CI
   est verte, donc ni `:failure` (`:460`) ni `:pending` (`:467`) ne s'applique, et le code passe à
   `reconverge_rerequest` (`:472-473`).
6. `rerequested_juror` (`remediation.ex:518-521`) cherche un juré parmi les comptes redemandés en
   revue. Le jury est celui de la carte (`issue_card_jury_of`), et il est **vide** pour une carte sans
   juge, donc le résultat est `{:ok, nil}`. Il en sort une **escalade à l'architecte**,
   `ArchEscalation.escalate_merge_blocked(…, :policy, {:policy, :no_rerequest})`
   (`remediation.ex:496-502`).
7. `runtime/lib/fleet/pilot/step_dispatcher/arch_escalation.ex:105-125` : un commentaire « Merge
   bloqué » est posé sous un marqueur dédupliqué, et le ticket reçoit `lcars-awaits-arch`. Il **sort
   du dispatch** tant que ce label est posé.

Résultat : il n'y a **ni rework ni boucle**. Le ticket part en **escalade** et attend l'architecte.
Sous la règle actuelle, une carte doc sans juge aboutirait donc à une PR approuvée par personne, que
la forge refuse, et à un ticket qui attend un humain.

## Une option, sans la livrer

D'après Q2, il y a deux voies. La première, `required_approvals: 0` sur la règle, laisse `chief`
fusionner tel qu'il est, mais elle vaut pour tout le dépôt : le jury ne serait plus exigé que par le
runtime. La seconde, `force_merge` dans le corps du merge, garde la règle mais demande que le compte
qui fusionne soit admin du dépôt, et `block_admin_merge_override` doit rester à `false`.

## Ticket 24 — la carte doc : merge forcé par l'admin du dépôt

La sonde porte trois mesures de plus, à la suite des 18 existantes (inchangées, dans le même
ordre). Leur corps est celui que le runtime envoie sur le chemin de la carte doc
(`runtime/lib/fleet/forge/client.ex`, `merge_pr/3` avec `force_merge` et `head_commit_id`) :
`{"do":"merge","force_merge":true,"head_commit_id":"<tête>"}`. Toutes sont sous la règle de
l'onboarding (dépôt `faces`, `required_approvals: 2`), avec **zéro approbation**.

**Mesuré** au run **3798** (essai `trial-merge-protection.yml`, `ci_trial`, conclusion `success`),
sur la tête `ff027ce41` : la sonde du ticket 24 (`45ef53cca`) fusionnée avec `main` (`6956bc80a`).
Même image, même binaire (`gitea version 1.26.1 built with go1.26.2-X:jsonv2`), mêmes droits
(`chief`, `engineer`, `rev1` : `admin:false, push:true` ; `starfleet`, `siteadmin` : `admin:true`).

### Q5 — `force_merge` sans aucun statut `CI / *`

| mesure | compte | corps | code | message | fusionnée |
|---|---|---|---|---|---|
| `Q5-force-noci-owner` | `starfleet` (admin du dépôt) | `{"do":"merge","force_merge":true}` | **200** | — | **oui** |
| `Q5-force-noci-chief` | `chief` (write) | idem | 405 | `Not all required status checks successful` | non |

Le passe-droit admin saute **aussi** la règle de statut : un admin du dépôt fusionne une PR sans
approbation **et sans aucune CI**. Pour un writer, le statut manquant reste le premier refus. Le
runtime ne s'en remet donc pas à la forge pour la CI : `DocMerge.preflight` lit lui-même la CI de
la tête (`CiGate`, forcé `:required`) et n'envoie aucune requête de merge hors du vert.

### Q6 — le scénario du runtime, sur une même PR

CI verte (`CI / gates (pull_request)` en `success`), zéro approbation, corps épinglé à la tête
`4e68b190bbd4…` :

| mesure | compte | code | message | fusionnée |
|---|---|---|---|---|
| `Q6-doc-chief` | `chief` (write, le compte `system_chief`) | 405 | `Does not have enough approvals` | non |
| `Q6-doc-owner` | `starfleet` (propriétaire de l'org, admin du dépôt) | **200** | — | **oui** |

C'est le mécanisme du critère 6 contre la vraie forge : le même corps, refusé au compte qui
fusionne aujourd'hui, fusionne sous le compte propriétaire de l'org — celui des `forge_opts` du
pilote, sous lequel `Fleet.Pilot.MergeAndPromote` envoie le merge forcé. `head_commit_id` égal à la
tête n'empêche pas le merge.

### Q7 — la tête a bougé après la vérification

Une PR, puis un second commit poussé sur sa branche (`TÊTE|Q7|ancienne=d34fd8db129f…|nouvelle=af2ce08d14c3…`),
puis la CI verte posée sur la nouvelle tête :

| mesure | compte | `head_commit_id` | code | message | fusionnée | `mergeable` après |
|---|---|---|---|---|---|---|
| `Q7-stale-owner` | `starfleet` | l'**ancienne** tête | **409** | `head out of date` | non | `false` |
| `Q7-fresh-owner` | `starfleet` | la nouvelle tête | 405 | `Please try again later` | non | `false` |

- **La fenêtre est fermée par la forge** : `head_commit_id` nommant une tête qui n'est plus celle
  de la PR est refusé (409), rien n'est fusionné, même sous `force_merge` et pour l'admin. La tête
  fusionnée est donc celle que le runtime a vérifiée, ou rien.
- Après ce refus, la PR rend `mergeable: false` : la forge recalcule la mergeabilité. Le routage
  générique d'un échec de merge (`Remediation.route_merge_failure`, `MergeOutcome.classify`)
  l'aurait pris pour un **conflit git** et envoyé à l'échelle de conflit. Le runtime a été adapté :
  sur le chemin forcé, un 409 du merge est escaladé à l'architecte comme tête refusée par la forge
  (`doc_head_refused_by_forge`, `review_lifecycle.ex`, `route_promotion/4`), sans seconde requête.
- `Q7-fresh-owner` **ne mesure pas** l'acceptation d'une tête à jour : la forge recalculait encore
  (`Please try again later`, `mergeable: false` 40 ms après le 409). Le témoin positif d'un
  `head_commit_id` à jour est `Q6-doc-owner` (200, fusionnée). Sur ce message, le client du runtime
  relit `mergeable` avant de reprendre (`runtime/lib/fleet/forge/client/merge.ex`) ; il ne fusionne
  rien de plus que la tête épinglée.

### Les 18 mesures existantes au run 3798

Identiques à celles du run 3590, ligne pour ligne (code, message, `merged`, `mergeable`), et les
quatre règles relues (`RÈGLE|faces|…`, `noadmin`, `zero`, `mergewl`) identiques aussi :

| mesure | code | message | merged |
|---|---|---|---|
| `Q1-chief`, `Q1-owner`, `Q1-siteadmin` | 405 | `Does not have enough approvals` | false |
| `Q2-force-chief` | 405 | `Does not have enough approvals` | false |
| `Q2-force-owner`, `Q2-force-siteadmin` | 200 | — | true |
| `Q3-none-chief`, `Q3-other-chief` | 405 | `Not all required status checks successful` | false |
| `Q3-control-chief` | 200 | — | true |
| `Q2-bam-force-chief`, `Q2-bam-force-owner`, `Q2-bam-force-siteadmin` | 405 | `Does not have enough approvals` | false |
| `Q2-zero-chief` | 200 | — | true |
| `Q2-zero-noci-chief` | 405 | `Not all required status checks successful` | false |
| `Q2-mergewl-chief` | 405 | `Does not have enough approvals` | false |

Toutes rendent `mergeable=true`.

## Rejeux

| run | tête | résultat |
|---|---|---|
| 3590 | `732afe609` | mesures ci-dessus |
| 3592 | `b5fda78a4` (même sonde, ce document en plus) | 18 mesures identiques à celles du run 3590, ligne pour ligne (code, message, `merged`, `mergeable`) |
| 3624 | `c120f455b` (sonde finale : deux gardes `${…:?}` sur ses `rm -rf`, demandées par shellcheck) | 18 mesures identiques |
| 3798 | `ff027ce41` (sonde du ticket 24 : Q5, Q6, Q7 ajoutées ; `main` fusionnée) | 18 mesures identiques ; Q5, Q6, Q7 ci-dessus |
