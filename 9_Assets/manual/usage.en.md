## 1. Access

| Access | Address | Use |
|---|---|---|
| Dashboard | `http://<address>:20999` | consoles, state of the fleet, documentation |
| Forge | `http://<address>:21000` | tickets, pull requests, CI |
| SSH, container with `--bench` | `ssh captain@<address> -p 2222` | the same terminal, without a browser |

The installer displays the actual ports.

## 2. Commands

| Command | Effect |
|---|---|
| `fleet start` | starts the fleet |
| `fleet status` | shows its state and its agents |
| `fleet stop` | stops it; the work resumes at the next start |
| `fleet restart` | stops it and starts it again |
| `lcars list` | lists the live agents |
| `lcars attach <agent>` | opens an agent's terminal; Ctrl-b then d to leave it |

## 3. First project

1. In the dashboard, group `Fleet`, open `starfleet`, the front-desk agent.
2. Ask for a project: a name, and what it must do. An existing repository is imported in the same way.
3. Choose a card among those it presents. It sets the judges and the CI.
4. The project's architect appears in the dashboard. Open it and dictate your first request.

## 4. Requesting work

A useful request contains four things.

| Item | Example |
|---|---|
| Result | "The `export` command produces a CSV file." |
| Reason | "The customer's spreadsheet does not read JSON." |
| Completion criterion | "A file of 10,000 lines opens without error." |
| Limit | "The existing JSON format is not touched." |

A ticket carries a single result. The architect writes the ticket and tells you its number.

## 5. States of a ticket

The state is read in the labels of the issue, on the forge.

| Label | Meaning | To do |
|---|---|---|
| `lcars-in-flight` | an agent is working | nothing |
| `wait/ci` | the CI is running | nothing |
| `wait/depends` | another ticket must finish first | nothing |
| `wait/capacity`, `wait/role` | too many tickets, or agent busy | nothing |
| `stage/review` | the judges are examining | nothing |
| `lcars-awaits-arch` | a decision is expected | talk to the architect |
| `lcars-awaits-toolchain` | a tool is to be installed | approve or refuse the request |
| `stage/merged` | delivered | review it if you wish |
| `stage/explored` | exploration finished, kept on its branch | read the result note |
| `stage/retired` | abandoned or replaced | nothing |

The judges' opinions are reviews of the pull request. You can add your own.

## 6. When the fleet stops on a ticket

| Cause | What the architect does |
|---|---|
| The ticket cannot be executed | it rewrites it, or asks you a question |
| Two reworks without agreement | it decides, or asks you |
| The CI fails for an external reason | it runs it again |

The other tickets continue.

## 7. Troubleshooting

| Symptom | Probable cause | Remedy |
|---|---|---|
| `fleet start` refuses, or no agent answers | Claude login absent or expired | `CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login`, then `fleet restart` |
| `fleet start` refuses the account | you are the administrator | log in as `captain` |
| A ticket does not start | blocking ticket, or capacity reached | read the `wait/…` label |
| The CI does not start | no runner registered | Actions page of the forge |
| The dashboard does not answer | container stopped | `deploy/container status` |

| Diagnosis | Command |
|---|---|
| Container | `deploy/container status`: 0 healthy, 1 degraded, 2 down |
| Container log | `deploy/container logs` |
| Installation in the system | `deploy/workstation doctor`, through `sudo` |
| Warnings and errors of the fleet | file `~/.lcars/log/fleet.log` |

The `deploy/…` commands are run from the [installation](setup.en.md) directory, § 6.

## 8. Known defects

| Ref. | Defect | Workaround |
|---|---|---|
| E1 | v0.9-beta8: `lcars catalogue install` fails | fixed in the repository code; the shipped catalogues do not depend on it |
| E2 | the agents can reach the internet and the local network | trusted network, dedicated machine |

The full list is in the "Errata" section of the [README](../../README.md).

## 9. Reference

An installed fleet serves its own documentation, built from its code: `Doc` in the dashboard. It lists the
commands, the agents' tools and the cards of your version. Its reference pages are in French.
