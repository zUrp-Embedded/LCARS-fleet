# Cartes

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`, `docs/architecture.fr.md`, `docs/configuration.fr.md`, `docs/roles.fr.md`

[English](cards.md) · Français

## 1. Définition

Une carte est un fichier YAML qui fixe le parcours d'un ticket : les étapes, les juges, la CI, le
nombre de reprises. Le contrôleur l'applique telle quelle.

Emplacement : `workflow/workflow_maps/` dans un catalogue. Un catalogue est un dossier : rôles, cartes,
prompts. Celui du dépôt est `runtime/priv/catalogue/`, nommé `fleet`.

L'installeur pose aussi `embedded` (`catalogues/embedded/`), pour les microcontrôleurs. Il a les mêmes
cartes, sauf `brief-gate`.

## 2. Cartes livrées

| Carte | Étapes | Jury | CI | Livraison | Choisie par |
|---|---|---|---|---|---|
| `brief-gate` | scoper, engineer | qualifier, reviewer | exigée | fusion dans `main` | projet ou ticket |
| `code` | scoper, engineer | qualifier, reviewer | exigée | fusion dans `main` | projet ou ticket |
| `doc` | scribe | aucun (1) | exigée | fusion dans `main` | ticket |
| `exploration` | engineer | aucun | ignorée | branche conservée, sans PR (2) | ticket |
| `ressources` | scribe | aucun | ignorée | fusion dans l'atelier (3) | ticket |
| `workshop-direct` | scribe | aucun | ignorée | fusion dans l'atelier | ticket |

(1) Remplacé par une borne mesurée par la machine. Par défaut : `README*`, `*.md` et `docs/**`, 400 lignes
et 20 fichiers au plus.

(2) Une note de résultat est exigée : `explorations/issue-<n>.md`.

(3) Compare le code aux schémas et aux fiches techniques. Un constat est exigé sous `constats/`.

`brief-gate` et `code` ont les mêmes étapes et les mêmes règles. `brief-gate` est la carte par défaut du
catalogue `fleet`.

## 3. Règles de passage

| Règle | Effet |
|---|---|
| Refus du scoper | le ticket revient à l'architecte ; rien n'est produit |
| CI rouge | le producteur reprend ; le jury n'est pas convoqué |
| CI en file ou en cours | le ticket attend ; il revient à l'architecte si aucun runner ne la sert |
| Refus d'un juge | le producteur reprend |
| Tous les juges approuvent, mais un de leurs constats est de gravité `block_at` ou plus | pas de fusion directe : le `gatekeeper` approuve ou renvoie au producteur ; s'il ne peut pas trancher, le ticket va à l'architecte |
| Reprises épuisées | le ticket revient à l'architecte |
| Tous les juges d'accord, CI verte | fusion |

Budget d'exécution d'un ticket : nombre d'étapes × (`max_rework_rounds` + 1).

## 4. Format

```yaml
kind: WorkflowMap
metadata:
  name: ma-carte
  description: "Ce que fait la carte."
  presentation: "Ce que l'humain lit au moment de choisir."
spec:
  jury: [reviewer]          # [] : aucun juge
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

| Clé | Obligatoire | Valeurs | Défaut |
|---|---|---|---|
| `spec.jury` | oui | liste de rôles, vide permise | – |
| `spec.ci` | oui | `required`, `ignore` | – |
| `spec.max_rework_rounds` | oui | entier ≥ 0 | – |
| `spec.verdict_policy.block_at` | avec un jury | `minor`, `important` (4) | – |
| `spec.delivery` | non | `pr`, `branch` | `pr` |
| `spec.merge` | non | `judged`, `forced_within_bound` | `judged` |
| `metadata.scope` | non | `project`, `ticket` | déduit des étapes |
| `metadata.choice_only` | non | `true`, `false` | `false` |

(4) Le schéma admet `critical`. Le démarrage le refuse sur une carte qui a un jury.

`choice_only: true` : la carte ne sert que si l'architecte la nomme sur un ticket.

Schéma complet : `runtime/priv/workflow/schema/workflow-map.json`.

## 5. Choisir une carte

- **Pour un projet** : clé `pipeline_default` de son `.lcars.json`, posée à sa création. Elle se révise par
  `starfleet`, pour les tickets à venir.
- **Pour un ticket** : l'architecte la nomme en ouvrant le ticket.

Une carte dont le jury est plus petit que celui du projet ne fusionne pas dans `main` : la protection
de la branche attend les approbations du jury du projet. Exception : `doc`.
