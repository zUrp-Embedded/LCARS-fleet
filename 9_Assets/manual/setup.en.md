## 1. Requirements

| Parameter | Min | Recommended | Unit |
|---|---:|---:|---|
| RAM (1) | 1.5 | 3 | GB |
| Free disk (1) | 2 | 5 | GB |
| Architecture | x86_64 | | |

(1) For LCARS-fleet alone. Add what your projects and their CI require. Below the minimum, installation
into the system is refused.

| Item | Condition |
|---|---|
| System | Ubuntu or Debian, native or under WSL 2. WSL 1 is refused |
| Docker | with the compose plugin. On Windows: Docker Desktop, WSL 2 integration enabled (2) |
| Tools | in a container: `git`, `curl`, `jq`. In the system: `curl`, `sudo` |
| Account | Anthropic, with access to Claude Code |

(2) On a dedicated Linux machine, installation into the system lays down Docker if it is missing.

An aarch64 processor requires an [installation from source](../../docs/building.md).

## 2. Choosing the mode

| | Container | System |
|---|---|---|
| Option | none | `--workstation` |
| Root rights | no | yes, once |
| Modifies the machine | no, outside Docker and `~/.lcars` | yes: `/etc`, accounts, packages |
| Removal | one command | the distribution is deleted, or the machine reinstalled |
| For | trying | lasting use, on a dedicated machine |

`--bench` adds a Gitea forge, a CI runner and two trial accounts. Without this option, an existing forge is
required.

For a first trial: container and `--bench`.

## 3. Installation

In a container:

```bash
REPO=https://github.com/zUrp-Embedded/LCARS-fleet
curl -fsSL $REPO/releases/latest/download/install.sh \
  | bash -s -- --bench
```

In the system, under WSL 2:

```bash
REPO=https://github.com/zUrp-Embedded/LCARS-fleet
curl -fsSL $REPO/releases/latest/download/install.sh \
  | bash -s -- --workstation --bench
```

On a dedicated Linux machine, place `LCARS_ALLOW_ANY_HOST=1` before `bash`.

Sequence:

1. The installer downloads its version into `~/.lcars/kits`, then measures the machine.
2. It displays what it will lay down and the ports selected.
3. It waits for Enter. Ctrl+C cancels.
4. It installs, then displays the addresses and the accounts.

In a container with `--bench`, the expected verdict is `banc PRÊT` (bench ready). Any other verdict names
what is missing. The installer refuses an instance already present, and gives the update command.

In the system, running the installer again resumes from the measurement. Under WSL 2, the first
installation ends as follows: `wsl --shutdown` from PowerShell, reopen the distribution, run the installer
again.

The latest packaged version is v0.9-beta8. This manual describes the code of the repository, which is more
recent: a detail may differ. The difference is in the [history](../../CHANGELOG.md).

## 4. Options

| Option | Effect |
|---|---|
| `--check` | measures and displays, installs nothing (1) |
| `--dry-run` | shows the final command, executes nothing (1) |
| `--port-deck N` | port of the dashboard (20999) |
| `--port-forge N` | port of the forge, with `--bench` (21000) |
| `--port-ssh N` | SSH port of the container (2222) |
| `--language CODE` | language of the agents that talk to you (`fr`, `en`) |
| `--forge-project N` | prefix of the Docker projects (`lcars`) |

(1) After `curl`, and if the version is not already in `~/.lcars/kits`: nothing is measured, only the
planned command is displayed.

The full list: `install.sh --help`.

## 5. First power-up

| Account (with `--bench`) | Password | Use |
|---|---|---|
| `captain` | `toto32toto32` | yours |
| `admiral` (1) | `toto123456` | administrator of the forge and of the container |

(1) In the system, there is no `admiral`. The administrator of the forge is the account that ran the
installation, with this password.

These passwords are public. Do not expose the bench outside your network.

1. Open `http://<address>:20999` and log in as `captain`.
2. Open your `Console` and connect Claude Code for the agents (2):

   ```bash
   CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login
   ```

3. Restart the fleet, which `--bench` has already started:

   ```bash
   fleet restart
   fleet status
   ```

(2) Step not needed if the installing account already had a Claude Code login: `--bench` copied it.

Next: [use](usage.en.md).

## 6. Connecting an existing forge

The forge is a Gitea that you administer.

| Variable | Content |
|---|---|
| `FORGE_BASE_URL` | address of the forge, seen from the container |
| `FORGE_PUBLIC_URL` | address of the forge, seen from the browser |
| `FORGE_ADMIN_TOKEN` | token of an administrator account, scope "all" |
| `FORGE_SEED_PASSWORD` | password given to the role accounts at their creation |

In a container, export these four variables, then:

```bash
deploy/container config        # records the four values
deploy/container forge-check   # checks the forge, changes nothing
deploy/container up            # starts the container
deploy/container forge-apply   # creates organisations and accounts
deploy/container up --force-recreate
```

In the system, and for details: [`deploy/README.md`](../../deploy/README.md), section "Une forge fournie"
(in French).

The `deploy/…` commands are run from `~/.lcars/kits/<version>/lcars_install`, or from your clone.

## 7. Update

| Mode | Command |
|---|---|
| Container with `--bench` | `deploy/docker/bench/bench-swap-image.sh --image <image> --forge-project lcars` (1) |
| Container | `deploy/container up`, with `LCARS_IMAGE=<image>` (1) |
| System | run the installer of the new version again |

(1) First, `LCARS_IMAGE=<image> deploy/container pull`. Afterwards, `fleet start`: the fleet is not
restarted. The running agents are stopped, and their step resumes at startup.

The projects and the forge are not touched.

## 8. Removal

Container with `--bench`; the forge and its repositories are destroyed too:

```bash
deploy/docker/bench/bench-down.sh --project lcars --yes
```

Container alone; the forge stays:

```bash
deploy/container reset
```

System: there is no uninstaller. Delete the WSL distribution, or reinstall the machine. Under WSL, first
remove the forge and the runner, which live in Docker Desktop:

```bash
docker compose -p lcars-forge down -v
docker compose -p lcars-runner down -v
```
