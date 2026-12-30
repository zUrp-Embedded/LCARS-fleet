# lcars-fleet

**Date** : 2026-11-01
**Dernière révision** : 2026-11-01
**Statut** : actif — conventions de ce dépôt lues par la fleet : `## Test` part dans le prompt de chaque pod, `## Test` et `## Harness` sont lues par la sonde de pertinence au SHA livré
**Référencé par** : les pods de la fleet sur lcars-fleet (`Fleet.SPBuilder.RepoSections`), la sonde `test-relevance` (`runtime/lib/fleet/mcp/pod_tools/probe.ex`, `.gitea/workflows/probe-test-relevance.yml`)

## Test

La suite de LCARS ne tourne que sur le runner `lcars-ci` : un job privilégié (bwrap, `unshare -Ur`),
la toolchain de l'installeur posée en root par `.gitea/ci/prepare.sh ci`, puis les portes jouées sous
le compte sans privilège `ci` — elles refusent root. Un pod n'a ni Elixir ni bats : il la joue par
`ci_trial`. La CI (`.gitea/workflows/ci.yml`) joue les deux portes de `.gitea/ci/gates.sh`
(`deploy/gate.sh`, puis `mix gate` : format, compilation, credo, ExUnit, tests hors-mix, contrats,
topologie, dialyzer, sobelow), en ~45 min.

La commande ci-dessous, sans argument, joue ces mêmes portes. Avec des fichiers de test en arguments
— ou dans `LCARS_SUITE_FILES`, la forme que la sonde de pertinence emploie —, elle ne joue que ces
fichiers, chacun par l'exécutant de sa porte (`*_test.exs` de `runtime/test` par `mix test`, `*.bats`
par bats, les tests python comme leur porte) : une preuve ciblée dans un essai, pas un substitut de
la CI.

```
bash .gitea/ci/suite.sh
```

## Harness

```
runtime/test
deploy/tests
runtime/git-hooks/tests
runtime/vendor/token_saver/lcars_tests
.claude/skills/state_of_the_fleet/tests
.gitea/ci
```
