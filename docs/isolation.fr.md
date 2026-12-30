# Isolation

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`, `docs/roles.fr.md`, `9_Assets/manual/overview.fr.md`

[English](isolation.md) · Français

## 1. Principe

Un pod est un processus Claude Code lancé par bubblewrap (`bwrap`) sous le compte de l'humain. Il ne
voit que ce qui est monté. Source : `runtime/bin/bwrap_launch.sh`.

Deux agents tournent hors du bac à sable, avec les droits du compte de l'humain :

| Agent | Lancement |
|---|---|
| `admiral` | par l'humain seul : `lcars admiral` |
| l'architecte du projet `lcars-fleet` | par le contrôleur, au démarrage de la fleet (1) |

(1) L'installeur crée ce projet : c'est le code de la fleet elle-même. Son architecte agit sans demander de
permission. Les autres architectes sont dans le bac à sable.

La suite de cette page décrit le bac à sable.

## 2. Espaces de noms et environnement

| Paramètre | Valeur |
|---|---|
| Espaces de noms | tous séparés (`--unshare-all`), réseau compris |
| Fin du lanceur | le pod meurt avec lui (`--die-with-parent`) |
| Environnement | vidé (`--clearenv`), puis reconstruit variable par variable |
| Configuration git de l'hôte | aucune |

## 3. Système de fichiers

| Chemin dans le pod | Accès | Contenu |
|---|---|---|
| `/usr`, `/sys` | lecture | système de l'hôte |
| `/etc` | lecture, fichiers choisis | DNS, certificats, comptes, fuseau |
| `/home`, `/tmp` | vide, en mémoire | – |
| dossier personnel du pod | écriture | propre au pod |
| copie de travail du projet | écriture | clone propre au pod |
| `~/issues` | lecture | ordre de mission |
| autre face du projet | lecture | l'atelier pour un ticket de code, le code pour un ticket d'atelier (2) |
| faces du projet, pour l'architecte | atelier en écriture ; code et registre en lecture | les clones de la machine |
| `/home/projects`, `/home/projects.workshop` | lecture, pour `starfleet` | tous les projets |
| `~/.claude/.credentials.json` | écriture | login Claude des pods (3) |
| magasin d'outils | lecture ; son dossier `cache` en écriture | compilateurs et caches communs aux pods |
| sockets du pod | écriture | MCP, tmux, sortie réseau |

(2) Copie figée au lancement du pod. Les faces sont définies dans [architecture](architecture.fr.md), § 6.

(3) Un seul fichier pour tous les pods, distinct du login de l'humain (`~/.claude-pods`). Claude Code
le rafraîchit sur place.

## 4. Réseau

Le pod n'a aucune interface vers l'extérieur. Il sort par un proxy `CONNECT`, un par pod, atteint par
une socket. Une requête HTTP hors tunnel est refusée (501).

| `metadata.network` du profil | Hôtes joignables |
|---|---|
| `vendor-only` | ceux du fournisseur, listés dans `claude_launch.egress` |
| `egress` | les mêmes, plus `egress_hosts` du profil et les hôtes déclarés avec les outils installés |
| `open` | tous |

**Tous les rôles livrés sont en `open`.** Le proxy se connecte depuis le réseau de l'hôte : un pod en
`open` atteint internet, le réseau local et les ports ouverts sur la machine.

## 5. Accès à la forge

| Ressource | Disponible dans le pod |
|---|---|
| Jeton de la forge | non |
| Pousser, ouvrir une PR, fusionner | non : le contrôleur le fait |
| Lire un ticket, la CI | par les outils MCP du rôle |

Un service séparé détient les jetons, sous un autre compte Unix. Le contrôleur les lui
demande sur une socket locale, qui identifie l'appelant par son compte Unix.

## 6. Contrôle d'une livraison

Avant toute poussée, le contrôleur vérifie les commits du pod :

- identité de l'auteur ;
- clés et mots de passe dans le contenu et les messages ;
- fichiers de secrets, par leur nom : `.env`, `*.pem`, `*.key`, `id_rsa*`, `.netrc` ;
- chemins interdits : `.lcars.json`, consignes d'agent (`CLAUDE.md` hors racine, `CLAUDE.local.md`,
  `.claude`) ;
- descendance de la branche de base.

Source : `runtime/lib/fleet/workflow/deliverable_gate.ex`.

## 7. Limites

| Réf. | Limite |
|---|---|
| L1 | Un pod peut lire le login Claude qu'il utilise. En `open`, rien n'empêche techniquement de l'envoyer. |
| L2 | En `open`, un pod atteint les services de la machine et du réseau local qui ne demandent pas de mot de passe. |
| L3 | Les pods tournent sous le compte de l'humain, pas sous un compte à part. |
| L4 | Le contrôle des secrets cherche des motifs connus. Un secret d'une autre forme passe. |
| L5 | Le bac à sable suppose un noyau sain. Il ne protège pas d'une faille du noyau. |
| L6 | Les deux agents du § 1 n'ont pas ces barrières. Ils lisent et écrivent tout ce que le compte peut lire et écrire. |

Conséquence : installer LCARS-fleet sur une machine ou une distribution dédiée, sur un réseau de
confiance.
