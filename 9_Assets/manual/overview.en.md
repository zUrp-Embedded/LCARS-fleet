## 1. Function

LCARS-fleet puts Claude Code agents to work on your projects, and checks their work before merging it.

| Item | Value |
|---|---|
| Input | a request, dictated in plain language |
| Output | a merged pull request, or a question put to you |
| Place | your machine, your Gitea forge |
| Agents | Claude Code, on your Anthropic account |

## 2. Difference with a single agent

| A single agent may | Here | Limit |
|---|---|---|
| break a function that worked | the CI runs the tests of the project again before the merge | tests are needed |
| announce a test it did not run | a judge checks the evidence, and can have the tests run again without the change | tests are needed |
| modify what it was not asked to | a judge compares the result with the request | it is a judgement, not a lock |
| forget a decision of a past session | decisions are written in the tickets and the notes of the project | what is not said is not written |

In return, a ticket takes more time and more tokens than a single agent.

## 3. Vocabulary

These words are enough to use LCARS-fleet.

| Word | Meaning |
|---|---|
| Forge | the website, installed at your place, that keeps the code and its history; the equivalent of GitHub |
| Ticket | a piece of work to do, written by the architect from your request |
| Pull request | the finished work, presented for checking before it enters the project |
| CI | the build and the tests, started automatically |
| Runner | the program that runs the CI on your machine |
| Card | the list of checks a ticket goes through |
| Architect | the agent you talk to |

The rest is in [the documentation of the code](../../docs/architecture.md), with no obligation.

## 4. Functional diagram

```
          request                 ticket
 YOU -------------> ARCHITECT -------------> SCOPER
   ^                     ^                     |
   |                     |  refusal            | approval
   |                     +---------------------+
   |                     |                     v
   |                     |  2 reworks       ENGINEER
   |                     |  no agreement       |
   |                     |                     v
   |                     +------------- CI + 2 JUDGES
   |                                           |
   |            merged pull request            | approval
   +-------------------------------------------+
```

| Block | Function |
|---|---|
| Architect | talks with you, writes the tickets, calls you when a decision is needed |
| Scoper | sends back a ticket that is too vague, before any production |
| Engineer | writes the code and its tests |
| CI | runs the project's tests, on the runner of your forge |
| Judges | one checks the evidence, the other conformity to the request |

This path is that of one card. A card sets the steps, the judges and the CI. Others are shipped:
documentation, exploration, working notes. They have no judge. You choose the project's card when it is
created.

## 5. Operating characteristics

| Parameter | Min | Typ | Max | Unit |
|---|---:|---:|---:|---|
| Duration of a delivered ticket (1) | 0.5 | 3.3 | 19 | h |
| Simultaneous tickets per project | 1 | 5 | 15 | |
| Reworks before calling you | | | 2 | |
| Tokens consumed per ticket | | n.c. | | |

(1) From opening to merge, waits included: 10th, 50th and 90th percentiles of 599 tickets from 4 projects,
read on 2026-12-30 on one machine.

n.c.: not characterized. The consumption is charged to your Anthropic account.

## 6. Guarantees

| Property | Mechanism |
|---|---|
| The author does not merge its own work (1) | it has neither a forge token nor the right to push |
| The author does not judge itself | the judges are other agents, under other accounts |
| A judge who disagrees blocks the merge | the approval of every judge of the card is required |
| An outage does not lose the state of a ticket | it is written on the forge |
| The fleet publishes only where you allow it | you link each GitHub or GitLab repository yourself |

(1) Except the architect of the `lcars-fleet` project, the code of the fleet itself: [isolation](../../docs/isolation.md).

## 7. Limiting values

Beyond these, behaviour is not guaranteed.

| Limit | Consequence |
|---|---|
| Machine shared or exposed to the internet | not recommended: trusted network only |
| Machine that holds your personal data | not recommended: prefer a dedicated machine or distribution |
| Project without tests | the CI and the judge of evidence have nothing to measure |
| Request without a completion criterion | the scoper sends it back |

The agents can reach the internet and your local network, and read the Claude login they use.

## 8. What it does not do

- It does not guarantee code without defects. On a card with judges, agents other than the author judged it.
- It works only with Claude Code and Gitea.
- It does not install directly on Windows or macOS. Windows goes through WSL 2.

## 9. Next

- [Example: a real ticket, from start to finish](example.en.md)
- [Installation](setup.en.md)
- [Use](usage.en.md)
- [The code and its documentation](../../README.md)
