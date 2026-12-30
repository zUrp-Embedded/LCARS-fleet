# Configuration

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`

[English](configuration.md) · Français

## 1. Fichiers

| Fichier | Portée | Contenu |
|---|---|---|
| `/etc/lcars/services.env` | machine | écrit par l'installeur en mode système ; absent du conteneur |
| `~/.lcars/fleet.env` | humain | réglages de sa fleet ; prime sur le précédent |
| `~/.lcars/forge.d/<nom>.env` | humain | profil d'une forge ; prime sur les deux précédents |
| `<projet>/.lcars.json` | projet | déclaration du projet |

Les variables sont lues au démarrage : `fleet restart` après un changement. Modèle commenté :
[`runtime/etc/fleet.env.template`](../runtime/etc/fleet.env.template).

## 2. Variables principales

| Variable | Défaut | Effet |
|---|---|---|
| `FORGE_BASE_URL` | – | adresse de la forge ; obligatoire |
| `LCARS_PILOT_POLL_INTERVAL_MS` | 30000 | période de scrutation |
| `LCARS_CATALOGUE_ROOT` | catalogue livré | catalogue à employer |
| `LCARS_PROBE_MAX_WAIT_MS` | 1200000 | attente maximale de `run_probe`, l'essai de tests d'un juge |
| `LCARS_ARCHITECT_EXCHANGE_DIR` | – | dossier monté en écriture chez chaque architecte |
| `LCARS_TRANSCRIPT_ARCHIVE_ROOT` | `~/.lcars/transcripts` | conversations des pods terminés |
| `LCARS_TRANSCRIPT_ARCHIVE_MAX` | 500 | nombre de pods gardés |
| `LCARS_LOG_LEVEL` | `info` | niveau de la console : `debug`, `info`, `warning`, `error` |
| `LCARS_LOG_FILE` | `~/.lcars/log/fleet.log` | journal des avertissements et des erreurs ; vide, aucun fichier |
| `LCARS_FLEET_WEBHOOKS` | `false` | écoute des webhooks de la forge (1) |
| `LCARS_WEBHOOK_BIND_HOST` | `127.0.0.1` | adresse d'écoute des webhooks |
| `LCARS_ALLOW_DELETE_PROJECT` | `false` | arme l'outil `delete_project`, qui efface dépôt et clones |

(1) Demande aussi `LCARS_FLEET_WEBHOOK_PORT` et `LCARS_WEBHOOK_SECRET_PATH`, le secret posé côté Gitea.

## 3. Options de lancement

| Commande | Effet |
|---|---|
| `fleet start --max-fan N` | tickets en vol par projet, de 1 à 15 (défaut 5) |
| `fleet start --debug` | montre dans Claude Desktop les pods cachés d'ordinaire, jusqu'à l'arrêt |
| `fleet forge <nom>` | change de forge, de façon durable, au démarrage suivant |
| `LCARS_FORGE=<nom> fleet start` | change de forge pour ce démarrage |

## 4. Déclaration d'un projet

`.lcars.json`, à la racine de la branche `main`. Une livraison d'agent ne peut pas le modifier.

| Clé | Type | Effet |
|---|---|---|
| `pipeline_default` | texte | [carte](cards.fr.md) du projet |
| `max_fan` | 1 à 15 | tickets en vol ; prime sur `--max-fan` |
| `doc_bound` | objet | chemins et taille permis à la carte `doc` |
| `upstream` | URL | dépôt public d'origine ou de destination |
| `declared_at`, `declared_by`, `justification` | texte | trace du choix |

`pipeline_default` et les trois clés de trace sont obligatoires.

Schéma : `runtime/priv/cap_profile/schema/declaration.json`.

## 5. Ports

| Service | Port | Option de l'installeur |
|---|---|---|
| Deck | 20999 | `--port-deck` |
| Forge du banc | 21000 | `--port-forge` |
| SSH du conteneur | 2222 | `--port-ssh` |

L'API du contrôleur et les outils des agents n'ont pas de port : ils écoutent sur des sockets locales.
En conteneur, les ports sont publiés sur `127.0.0.1` ; avec `--bench`, sur toutes les interfaces. En mode
système, le deck et la forge du banc écoutent sur toutes les interfaces.

## 6. Fichiers d'état

| Chemin | Contenu | Peut être effacé |
|---|---|---|
| `~/.lcars/completion-outbox` | résultats pas encore écrits sur la forge | non |
| `~/.lcars/log` | journaux | oui |
| `~/.lcars/transcripts` | conversations archivées | oui |
| `~/.lcars/kits` | versions téléchargées | oui, sauf celle qui a servi à l'installation |
| `~/pods` | dossiers et copies de travail des pods | fleet arrêtée ; conversations et commits non poussés sont perdus |
