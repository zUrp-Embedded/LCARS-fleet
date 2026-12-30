# Building and testing

**Date**: 2026-12-30
**Last revised**: 2026-12-30
**Status**: active
**Referenced by**: `README.md`, `9_Assets/manual/setup.en.md`

English · [Français](building.fr.md)

## 1. Tools

| Tool | Version | Use |
|---|---|---|
| Erlang/OTP | 27 | execution |
| Elixir | 1.20.4 (minimum 1.18) | compilation |
| Node | 24.20.0 | build of the documentation served by the deck |
| Python | 3 | services, tests |
| bubblewrap, tmux, socat, git, jq | those of Ubuntu 26.04 | execution, tests |
| bats, shellcheck | those of Ubuntu 26.04 | tests |

Elixir and Node are pinned in `deploy/installer-constants.env`. Erlang comes from the Ubuntu packages.

## 2. Building

```bash
cd runtime
mix deps.get
mix compile --warnings-as-errors
MIX_ENV=prod mix release      # _build/prod/rel/lcars_fleet, Erlang included
```

`--warnings-as-errors` also covers the dependencies between blocks: a forbidden call does not compile.

## 3. Testing

| Command, from `runtime/` | Scope |
|---|---|
| `mix test` | Elixir tests |
| `mix test test/fleet/pilot/poller_test.exs` | one file |
| `mix gate` | full check |

`mix gate` runs, in this order: format, compilation, credo, Elixir tests with coverage, shell and Python
tests, contracts between modules, dependency table, dialyzer, sobelow. It stops at the first failure.

The installer has its own tests: `deploy/gate.sh`.

The tests run under an unprivileged account: some check a refusal that root would not see.

## 4. CI

The CI runs on Gitea Actions: `.gitea/workflows/ci.yml`. It runs `deploy/gate.sh`, then `mix gate`. On a
pull request, it runs only the suites that the change can break, according to `.gitea/ci/portees`. On
`main`, it runs everything.

| Parameter | Min | Typ | Max | Unit | Conditions |
|---|---:|---:|---:|---|---|
| Duration of a successful run on `main` | 50 | 68 | 120 | min | 59 runs, one runner; Max is the limit of the job |

To run the suite again, or a few files:

```bash
bash .gitea/ci/suite.sh
bash .gitea/ci/suite.sh runtime/test/fleet/pilot/poller_test.exs
```

These commands assume the tools are installed and an unprivileged account. Preparing the runner
(`.gitea/ci/prepare.sh`) requires root and a privileged container: the tests set up real sandboxes.

## 5. Installing from a clone

```bash
git clone https://github.com/zUrp-Embedded/LCARS-fleet.git
cd LCARS-fleet
bash install.sh --workstation --bench
```

The installer lays down the Elixir toolchain, compiles and installs. Prerequisites and options:
[installation](../9_Assets/manual/setup.en.md).

The clone must follow a remote branch and carry no modification: the installer updates it before starting,
and refuses otherwise. On a Linux machine outside WSL, add `LCARS_ALLOW_ANY_HOST=1` before `bash`.

In container mode, the image must exist before the installation: `deploy/container build` builds it from a
committed tree, after running the whole suite.

## 6. Producing a version

`deploy/pack.sh` runs both checks, then produces the installation archive and the image.
`deploy/pack.sh --publish` publishes the release. Details: [`deploy/README.md`](../deploy/README.md).

## 7. Repository rules

| Rule | Checked by |
|---|---|
| A dependency between blocks is declared | compiler |
| A document carries its date under its title; code has no header | `runtime/git-hooks/pre-commit` |
| A contract between modules is held | `mix lcars.contracts.check` |

The code and its comments are in English and in French.
