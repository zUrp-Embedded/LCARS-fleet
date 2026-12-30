# Compiler et tester

**Date** : 2026-12-30
**Dernière révision** : 2026-12-30
**Statut** : actif
**Référencé par** : `README.fr.md`, `9_Assets/manual/setup.fr.md`

[English](building.md) · Français

## 1. Outils

| Outil | Version | Usage |
|---|---|---|
| Erlang/OTP | 27 | exécution |
| Elixir | 1.20.4 (minimum 1.18) | compilation |
| Node | 24.20.0 | construction de la documentation servie par le deck |
| Python | 3 | services, tests |
| bubblewrap, tmux, socat, git, jq | celles d'Ubuntu 26.04 | exécution, tests |
| bats, shellcheck | celles d'Ubuntu 26.04 | tests |

Elixir et Node sont épinglés dans `deploy/installer-constants.env`. Erlang vient des paquets d'Ubuntu.

## 2. Compiler

```bash
cd runtime
mix deps.get
mix compile --warnings-as-errors
MIX_ENV=prod mix release      # _build/prod/rel/lcars_fleet, Erlang compris
```

`--warnings-as-errors` couvre aussi les dépendances entre blocs : un appel interdit ne compile pas.

## 3. Tester

| Commande, depuis `runtime/` | Portée |
|---|---|
| `mix test` | tests Elixir |
| `mix test test/fleet/pilot/poller_test.exs` | un fichier |
| `mix gate` | contrôle complet |

`mix gate` joue, dans l'ordre : format, compilation, credo, tests Elixir avec couverture, tests shell et
Python, contrats entre modules, table des dépendances, dialyzer, sobelow. Il s'arrête au premier échec.

L'installeur a ses propres tests : `deploy/gate.sh`.

Les tests se jouent sous un compte sans privilège : certains vérifient un refus que root ne verrait pas.

## 4. CI

La CI tourne sur Gitea Actions : `.gitea/workflows/ci.yml`. Elle joue `deploy/gate.sh`, puis `mix gate`.
Sur une pull request, elle ne joue que les suites que le changement peut casser, d'après
`.gitea/ci/portees`. Sur `main`, elle joue tout.

| Paramètre | Min | Typ | Max | Unité | Conditions |
|---|---:|---:|---:|---|---|
| Durée d'un run réussi sur `main` | 50 | 68 | 120 | min | 59 runs, un runner ; Max est la limite du job |

Pour rejouer la suite, ou quelques fichiers :

```bash
bash .gitea/ci/suite.sh
bash .gitea/ci/suite.sh runtime/test/fleet/pilot/poller_test.exs
```

Ces commandes supposent les outils posés et un compte sans privilège. La préparation du runner
(`.gitea/ci/prepare.sh`) demande root et un conteneur privilégié : les tests montent de vrais bacs à sable.

## 5. Installer depuis un clone

```bash
git clone https://github.com/zUrp-Embedded/LCARS-fleet.git
cd LCARS-fleet
bash install.sh --workstation --bench
```

L'installeur pose la chaîne Elixir, compile et installe. Prérequis et options :
[installation](../9_Assets/manual/setup.fr.md).

Le clone doit suivre une branche distante et ne porter aucune modification : l'installeur le met à jour
avant de commencer, et refuse sinon. Sur une machine Linux hors WSL, ajouter `LCARS_ALLOW_ANY_HOST=1`
devant `bash`.

En mode conteneur, l'image doit exister avant l'installation : `deploy/container build` la construit
depuis un arbre commité, après avoir joué toute la suite.

## 6. Produire une version

`deploy/pack.sh` joue les deux contrôles, puis produit l'archive d'installation et l'image.
`deploy/pack.sh --publish` publie la release. Détail : [`deploy/README.md`](../deploy/README.md).

## 7. Règles du dépôt

| Règle | Vérifiée par |
|---|---|
| Une dépendance entre blocs est déclarée | compilateur |
| Un document porte sa date sous son titre ; le code n'a pas d'en-tête | `runtime/git-hooks/pre-commit` |
| Un contrat entre modules est tenu | `mix lcars.contracts.check` |

Le code et ses commentaires sont en anglais et en français.
