# Rôles

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`

[English](roles.md) · Français

## 1. Définition

Un rôle est défini par un fichier YAML, le profil : ce que l'agent peut appeler, où il tourne, combien
de temps, avec quel modèle. Un pod exécute un seul rôle.

| Emplacement | Contenu |
|---|---|
| `runtime/priv/catalogue-system/cap_profile/cap-profiles/` | rôles du système |
| `runtime/priv/catalogue/cap_profile/cap-profiles/` | rôles du catalogue `fleet` |
| `catalogues/embedded/cap_profile/cap-profiles/` | les mêmes rôles, pour le catalogue `embedded` |

## 2. Rôles du système

| Rôle | Fonction | Durée de vie | Parle à |
|---|---|---|---|
| `starfleet` | accueil : crée, importe, ouvre et ferme les projets | permanente | humain, fleet |
| `architect` | un par projet : cadre la demande, ouvre les tickets, arbitre | celle du projet | humain, fleet |
| `gatekeeper` | tranche un jugement que la règle ne tranche pas | un mandat | fleet |
| `chief` | résout un conflit de fusion que le contrôleur et le producteur n'ont pas résolu | un mandat | fleet |
| `admiral` | répare la machine, hors du bac à sable | une séance, ouverte par l'humain | humain |

## 3. Rôles du catalogue `fleet`

| Rôle | Fonction | Type | Durée de vie |
|---|---|---|---|
| `scoper` | juge l'ordre de mission avant toute production | juge | un mandat |
| `engineer` | produit du code | producteur | celle du ticket, reprises comprises |
| `scribe` | produit de la documentation | producteur | celle du ticket, reprises comprises |
| `qualifier` | juge les preuves : tests, mesures | juge | un mandat |
| `reviewer` | juge la conformité à la demande | juge | un mandat |

## 4. Caractéristiques communes

| Paramètre | Valeur |
|---|---|
| Modèle | `opus`, effort `high`, pour tous les rôles livrés |
| Confinement | `bwrap`, sauf `admiral` et l'architecte du projet `lcars-fleet` (voir [isolation](isolation.fr.md), § 1) |
| Réseau | `open` (voir [isolation](isolation.fr.md), § 4) |
| Délai de réponse | 1800 s pour `engineer`, `scribe` et `chief` ; 300 s sinon |
| Pods d'un même rôle sur un même dépôt | 15 au plus |

Un juge peut lire, exécuter et écrire dans sa copie de travail. Rien de ce qu'il y écrit n'est livré.

## 5. Outils par rôle

Tous les pods ont `get_work_item` et `submit_result`. Le reste est déclaré par rôle.

| Rôle | Outils du contrôleur |
|---|---|
| `starfleet` | projets, catalogues, tickets et CI de toute la fleet (lire, commenter, relancer), organisations, arrêt d'urgence |
| `architect` | tickets et dépendances de son projet, arbitrage, CI, publication, contributions, probes, `toolchain_request` |
| `engineer` | `ci_trial`, lecture de la CI, `toolchain_request` |
| `qualifier`, `reviewer` | `run_probe`, `ci_results`, lecture de la CI |
| `scoper`, `scribe`, `gatekeeper`, `chief`, `admiral` | aucun de plus |

La liste exacte est la clé `allowedTools` du profil. Les outils sont décrits dans
`runtime/lib/fleet/mcp/pod_tools.ex`.

## 6. Identité sur la forge

Chaque rôle qui signe a son compte sur la forge : `system_<rôle>` ou `<catalogue>_<rôle>`. `starfleet` et
`admiral` n'en ont pas. Le contrôleur écrit sous un compte système, `system_starfleet`. Il fusionne sous le compte de `chief` et clôt le ticket sous celui de
`gatekeeper`, sans lancer de pod.

Les commits d'un producteur portent l'humain comme auteur, et le rôle en `Co-authored-by`.

## 7. Ajouter un rôle

1. Écrire son profil dans un catalogue. Schéma : `runtime/priv/cap_profile/schema/cap-profile.json`.
2. Écrire son prompt dans le `sp_builder/` du même catalogue.
3. Le citer dans une [carte](cards.fr.md).
4. Vérifier, depuis `runtime/` : `mix lcars.catalogue.verify <dossier du catalogue>`.

Le démarrage refuse un catalogue invalide et nomme la cause. Un catalogue commenté, écrit pour être
copié : [`catalogues/web-demo/`](../catalogues/web-demo/).
