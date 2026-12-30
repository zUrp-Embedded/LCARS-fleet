# Architecture

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`, `docs/isolation.fr.md`

[English](architecture.md) · Français

## 1. Vue d'ensemble

LCARS-fleet est une application Erlang/OTP unique, écrite en Elixir. Elle tourne sous le compte de
l'humain qui la lance : une fleet par humain, plusieurs humains possibles par machine.

Ses blocs ont des dépendances déclarées, vérifiées à la compilation. Une dépendance va vers le bas du
tableau, jamais vers le haut. La table complète est générée :
[`runtime/lib/fleet/README.md`](../runtime/lib/fleet/README.md).

## 2. Blocs

| Bloc | Fonction | Source, sous `runtime/lib/fleet/` |
|---|---|---|
| Observation | état affiché par le deck | `observation/` |
| API | ordres locaux de l'humain (lancer un pod, probes), sur socket | `api/` |
| Admiral | lancement des pods permanents, arrêt, surveillance, demandes d'outils | `admiral/` |
| Pilot | boucle principale : scrute la forge, distribue, conclut | `pilot/` |
| MCP | outils servis aux agents | `mcp/` |
| Project | création, import et réglage d'un projet | `project/` |
| Forge | client HTTP de la forge | `forge/` |
| Workflow | cartes, règles de passage, contrôle d'une livraison | `workflow/` |
| Spawner | vie d'un pod, du lancement à l'arrêt | `spawner/` |
| Probe | registre des machines distantes | `probe/` |
| TaskQueue | mandats en attente ou en cours | `task_queue/` |
| SPBuilder | composition du prompt d'un rôle | `sp_builder/` |
| Credentials | identités et demande de jetons | `credentials/` |
| CapProfile | lecture des profils de rôle | `cap_profile/` |

Une probe est une machine du réseau local où tourne un agent, hors de la fleet. Chaque dossier porte un
`README.md` qui liste ses modules. Le contrat d'un module est son `@moduledoc`.

## 3. Boucle principale

À chaque période, le Pilot :

1. liste les dépôts des organisations gérées, une par catalogue installé ;
2. lit les issues et les pull requests ouvertes, assignées à l'humain de la fleet ;
3. écarte celles qui attendent : ticket bloquant ouvert, capacité atteinte, CI en cours, humain ;
4. pose le verrou `lcars-in-flight` sur l'issue, puis lance le pod de l'étape.

Quand le pod rend son résultat, le Pilot contrôle la livraison et écrit le résultat sur la forge, sans
attendre la période suivante.

Un webhook de la forge peut avancer un passage. Il n'est pas nécessaire : sans lui, la période suivante
fait le travail.

## 4. Vie d'une livraison

| Étape | Acteur | Trace |
|---|---|---|
| Ordre de mission remis au pod | contrôleur, par MCP | – |
| Commits locaux | agent producteur | dépôt local du pod |
| Contrôle : identité, secrets, chemins interdits, ancêtre | contrôleur | commentaire en cas de refus |
| Poussée de la branche `lcars/issue-<n>-<rôle>` et ouverture de la PR | contrôleur | branche, PR |
| CI | runner de la forge | statut du commit |
| Jugement | un pod par juge | review, signée par le compte du rôle |
| Fusion et marquage | contrôleur, sous les comptes `chief` et `gatekeeper` | commit de fusion, label `stage/merged` |

CI, jugement et fusion dépendent de la [carte](cards.fr.md). Un nouveau push périme les approbations : le
jury se prononce de nouveau.

## 5. État sur la forge

| Label | Signification |
|---|---|
| `wfmap/<carte>` | carte suivie par le ticket |
| `stage/<étape>` | étape en cours |
| `stage/review` | livraison devant le jury |
| `stage/merged` | terminé, livré |
| `stage/explored` | terminé, conservé sur sa branche, non fusionné |
| `stage/retired` | abandonné ou remplacé |
| `lcars-in-flight` | un pod travaille sur le ticket |
| `lcars-awaits-arch` | décision attendue de l'architecte ou de l'humain |
| `lcars-awaits-arch-redirect` | avec le précédent : ordre de mission refusé, à réécrire |
| `lcars-awaits-toolchain` | installation d'un outil à approuver par l'administrateur |
| `wait/capacity`, `wait/role`, `wait/ci`, `wait/depends`, `wait/criterion`, `wait/draining`, `wait/merge`, `wait/route` | raison d'une attente |
| `destination/workshop` | ticket d'atelier (§ 6) |

## 6. Faces d'un projet

Un projet a trois branches sans historique commun, chacune dans son clone local.

| Face | Branche | Chemin local | Contenu | Écrite par |
|---|---|---|---|---|
| code | `main` | `/home/projects/<projet>` | ce qui est livré | pull requests |
| atelier | `workshop` | `/home/projects.workshop/<projet>` | plans, notes, backlog | architecte, scribe, humain |
| registre | `ops` | `/home/projects.ops/<projet>` | ordres de mission, verdicts, provenance | contrôleur seul |

## 7. Reprise

| Coupure | Comportement |
|---|---|
| Un pod meurt | l'étape est relancée, ou le ticket passe à l'architecte |
| La fleet s'arrête pendant un ticket | au démarrage, elle relit la forge et relance l'étape |
| Un résultat d'agent n'a pas pu être écrit sur la forge | il est gardé dans `~/.lcars/completion-outbox` et rejoué |
| La forge ne répond pas | la scrutation s'espace, puis reprend |
| Un incident se répète | une issue est ouverte pour l'administrateur, dans le dépôt `lcars/_ops` |

## 8. Dépendance au fournisseur

Claude Code est le seul fournisseur pris en charge. Sa commande est construite par
`runtime/bin/claude_launch.sh`, ses hôtes sont listés dans `runtime/bin/claude_launch.egress`.
