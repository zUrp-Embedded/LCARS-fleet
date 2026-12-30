<!-- zurp-readme-header:begin — paste this block once, never again: the poster and the badges update themselves at each build of the site — do not edit it -->
<div align="center">

<a href="https://zurp-embedded.github.io/lcars-fleet/"><img src="9_Assets/deck.png" alt="zUrp Embedded product preview" width="800"></a>

![status](https://img.shields.io/endpoint?url=https%3A%2F%2Fzurp-embedded.github.io%2Fbrand%2Fstatus%2Flcars-fleet.json)
![software licence](https://zurp-embedded.github.io/brand/badges/lcars-fleet/software.svg)
![hardware licence](https://zurp-embedded.github.io/brand/badges/lcars-fleet/hardware.svg)

</div>

<!-- zurp-readme-header:end -->

# LCARS-fleet

**Contrôleur de flotte d'agents de codage, mono-machine, à état externe**

[English](README.md) · Français

`Elixir 1.20 / OTP 27` · `x86_64, aarch64` · `AGPL-3.0`

## 1. Description

LCARS-fleet lance des agents Claude Code, leur distribue des tickets et contrôle ce qu'ils livrent.
L'entrée est une issue Gitea. La sortie est une pull request fusionnée, ou un ticket rendu à l'humain.

L'état du travail est stocké sur la forge : issues, labels, pull requests, reviews. Après une coupure,
le contrôleur relit la forge et continue.

Un agent qui produit ou qui juge tourne dans un bac à sable, sans jeton de forge. Il ne pousse pas et ne
fusionne pas : le contrôleur le fait à sa place, après les contrôles que fixe la carte du ticket. Une
carte est un fichier : les étapes, les juges, la CI.

Ce dépôt contient le code. Pour essayer LCARS-fleet sans le lire :
[zurp-embedded.github.io/lcars-fleet](https://zurp-embedded.github.io/lcars-fleet/).

## 2. Schéma-bloc

```
                 ┌───────────────────── LCARS-fleet ─────────────────────┐
                 │                                                       │
 ┌─────────┐     │  ┌─────────┐      ┌─────────┐      ┌───────────────┐  │
 │  FORGE  │◄────┼─►│  PILOT  │─────►│ SPAWNER │─────►│ POD  (bwrap)  │  │
 │  Gitea  │     │  │ scrute, │      │ lance,  │      │  Claude Code  │  │
 │  + CI   │     │  │ décide  │      │ arrête  │      │  1 rôle       │  │
 └─────────┘     │  └─────────┘      └─────────┘      └───┬───────┬───┘  │
      ▲          │                                        │       │      │
      │          │  ┌─────────┐    socket AF_UNIX, 1/pod  │       │      │
      └──────────┼──┤   MCP   │◄──────────────────────────┘       │      │
                 │  └─────────┘                                   ▼      │
 ┌─────────┐     │  ┌─────────┐                            ┌──────────┐  │
 │ HUMAIN  │◄────┼─►│  DECK   │                            │  PROXY   ├──┼──► réseau
 └─────────┘     │  └─────────┘                            └──────────┘  │
                 └───────────────────────────────────────────────────────┘
```

## 3. Séquence d'un ticket

Carte `brief-gate`, celle d'un projet qui n'en déclare aucune.

```
 issue ──► SCOPER ──► ENGINEER ──► PR ──► CI + QUALIFIER + REVIEWER ──► fusion
             │                      ▲                  │
             │ refus                └── reprise ≤ 2 ───┤ refus
             ▼                                         ▼ au-delà
         ARCHITECT                                 ARCHITECT ──► humain
```

Cette carte demande la CI verte et l'accord de tous les juges. Les autres : [docs/cards.fr.md](docs/cards.fr.md).

## 4. Caractéristiques

| Paramètre | Min | Typ | Max | Unité | Note |
|---|---:|---:|---:|---|---|
| Mémoire vive de la machine | 1536 | 3072 | – | Mo | (1) |
| Espace disque libre à l'installation | 2048 | 5120 | – | Mo | (1) |
| Période de scrutation de la forge | 27 | 30 | 33 | s | (2) |
| Tickets en vol, par projet | 1 | 5 | 15 | – | (3) |
| Pods simultanés, par fleet | – | – | 128 | – | (4) |
| Reprises avant arbitrage, cartes livrées | – | – | 2 | – | |
| Durée d'un ticket livré | 0,5 | 3,3 | 19 | h | (5) |
| Consommation par ticket | – | n.c. | – | jetons | (6) |

(1) Seuils de l'installeur : refus sous Min (mode système), avertissement sous Typ. Agents et builds de projet non compris.<br>
(2) Forge joignable. La période s'allonge après une erreur.<br>
(3) Par humain. Réglage : `fleet start --max-fan N`, ou la déclaration du projet.<br>
(4) Fusible. La limite utile est celle de la machine et du compte Anthropic.<br>
(5) De l'ouverture de l'issue à sa fermeture, attentes comprises. 10e, 50e et 90e centiles de 599 tickets de 4 projets, relevés le 30/12/2026 sur une machine.<br>
(6) n.c. : non caractérisé.

## 5. Interfaces

| Interface | Support | Défaut | Sens |
|---|---|---|---|
| Deck | HTTP | port 20999 | humain ↔ fleet |
| Forge du banc | HTTP | port 21000 | humain, fleet ↔ Gitea |
| SSH, mode conteneur | TCP | port 2222 | humain → conteneur |
| Outils des agents | MCP sur AF_UNIX | 1 socket par pod | pod ↔ fleet |
| Commande | `fleet`, `lcars` | – | humain → fleet |

## 6. Plan du dépôt

| Chemin | Contenu |
|---|---|
| `runtime/lib/` | le contrôleur, en Elixir |
| `runtime/bin/` | les lanceurs et les commandes `fleet` et `lcars` |
| `runtime/priv/catalogue/` | les rôles, les cartes et les prompts du catalogue `fleet` |
| `runtime/priv/catalogue-system/` | les rôles du système, communs à tous les catalogues |
| `runtime/services/` | le deck et les services système |
| `runtime/test/` | la suite de tests |
| `deploy/`, `install.sh` | l'installeur |
| `catalogues/` | les autres catalogues : `embedded` (microcontrôleurs), `web-demo` (exemple) |
| `probe/` | l'agent d'une machine distante du réseau local |

Commencer la lecture par [`runtime/lib/fleet/pilot/`](runtime/lib/fleet/pilot/) : c'est la boucle principale.

## 7. Compiler et tester

```bash
cd runtime
mix deps.get
mix compile --warnings-as-errors
mix test
```

`mix gate` joue le contrôle complet. Prérequis et suite de la CI : [docs/building.fr.md](docs/building.fr.md).

## 8. Errata

| Réf. | Défaut | Contournement |
|---|---|---|
| E1 | Le proxy ne filtre rien pour les rôles livrés : leur profil déclare `network: open`. Un agent peut joindre internet, le réseau local et les ports de la machine. | Déclarer `network: egress` et `egress_hosts` dans le profil du rôle : [docs/isolation.fr.md](docs/isolation.fr.md). |
| E2 | Le banc (`--bench`) utilise des mots de passe fixes et publics. | Ne pas l'exposer hors du réseau local. |
| E3 | L'installeur publié n'existe qu'en x86_64. | Sur aarch64, installer depuis un clone : [docs/building.fr.md](docs/building.fr.md). |
| E4 | L'architecte du projet `lcars-fleet`, que l'installeur crée, tourne hors du bac à sable, avec les droits du compte. | Installer sur une machine dédiée : [docs/isolation.fr.md](docs/isolation.fr.md). |

## 9. Documents associés

| Document | Contenu |
|---|---|
| [docs/architecture.fr.md](docs/architecture.fr.md) | les blocs, leurs dépendances, l'état sur la forge, la reprise |
| [docs/roles.fr.md](docs/roles.fr.md) | chaque rôle : droits, outils, durée de vie |
| [docs/cards.fr.md](docs/cards.fr.md) | les parcours d'un ticket, et comment en écrire un |
| [docs/isolation.fr.md](docs/isolation.fr.md) | le bac à sable, les identifiants, le réseau |
| [docs/configuration.fr.md](docs/configuration.fr.md) | les variables et les fichiers de réglage |
| [docs/building.fr.md](docs/building.fr.md) | la chaîne d'outils, les tests, la CI |

## 10. Licence

AGPL-3.0 : [`LICENSE`](LICENSE). Code et méthodes repris de tiers :
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md). Historique : [`CHANGELOG.md`](CHANGELOG.md).

<!-- zurp-readme-footer:begin — paste this block once, at the end of the README, never again: the plate and the signature update themselves at each build of the site — do not edit it -->
<p align="center"><a href="https://zurp-embedded.github.io/"><img src="https://zurp-embedded.github.io/brand/zurp-plate.webp" alt="zUrp Embedded corporate logotype" width="400"></a></p>

<p align="center"><img src="https://zurp-embedded.github.io/brand/signature.png" alt="zUrp Embedded signature" width="400"></p>

<p align="center"><a href="https://zurp-embedded.github.io/">Website</a> · <a href="https://github.com/zUrp-Embedded">GitHub organisation</a></p>
<!-- zurp-readme-footer:end -->
