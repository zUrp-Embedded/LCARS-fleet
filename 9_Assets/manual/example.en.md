## 1. Purpose

A real ticket, from the request to the merged pull request. Project: starminator. Date: 2026-12-29.
Card: `code`.

The request, as the user typed it to the architect of the project, in French:

> on ajoute la licence GLPv3-or-later, et le README indique uniquement "blazing fast livestacking" sous
> starminator. on vire "installation usage etc"

In English: "we add the GPLv3-or-later licence, and the README says only 'blazing fast livestacking' under
starminator. we drop 'installation usage etc'".

## 2. Timing diagram

```
minutes     0     1     2     3     4     5
            |-----|-----|-----|-----|-----|
YOU         #
ARCHITECT   #######
SCOPER                 #####
ENGINEER                     ######
QUALIFIER                          ###
REVIEWER                              ##
MERGE                                    #
```

The user acted once, at the start. The rest was done without them.

## 3. Sequence

| Time | Actor | Action |
|---|---|---|
| 0:00 | you | the request |
| 1:07 | architect | opens ticket 19 |
| 1:52 | scoper | checks the ticket before any work |
| 2:51 | engineer | starts |
| 3:44 | fleet | pushes the branch, opens pull request 20 |
| 3:52 | qualifier | checks the evidence |
| 4:25 | reviewer | checks conformity to the request |
| 4:56 | fleet | merges |
| 5:02 | fleet | closes the ticket |

## 4. The ticket

The architect read the repository, then translated the request. Summary of the ticket:

| Item | Content |
|---|---|
| What | add the GPL-3.0-or-later licence; reduce the README to the title and the sentence |
| Why | the repository is public without a licence; two sections of the README are empty |
| Done when | `LICENSE` is the official text to the byte, `NOTICE` declares "version 3 or later", the README holds only the title and the sentence |
| Limit | no other file changes |

Each criterion is checked by a command or by reading. For the licence: the checksum of the file must be that
of the text published by the Free Software Foundation.

## 5. What the check found

The scoper accepted the ticket, with one correction. The architect stated that the text of the GPL, alone,
does not grant later versions. Section 14 of the licence says something else: if the project specifies no
version, everyone chooses the one they want. The declaration is still needed, for another reason.

The engineer checked the correction in the text, then followed it. The requested result did not change. The
reason written in the commit is correct.

## 6. What you see on the forge

| Where | What |
|---|---|
| Ticket 19 | its label goes through `stage/brief-review`, `stage/build`, `stage/review`, `stage/merged` |
| Ticket 19 | the opinion of the scoper, then the note of the engineer |
| Pull request 20 | three files: `LICENSE`, `NOTICE`, `README.md` |
| Pull request 20 | two reviews, signed `qualifier` and `reviewer` |

Your forge is private. Here, the project is also published on GitHub:
[the public commit](https://github.com/zUrp-SoftWorks/starminator/commit/95d699a0999d391a85b1b11bc18e689294e00b37).

## 7. What changes on another ticket

This ticket is short: three files, no code, no test to run.

| Case | Difference |
|---|---|
| Ordinary ticket | 3.3 h median, waits included |
| The project has tests | the CI runs them before the judges, and must be green |
| A judge refuses | the engineer reworks, twice at most |
| Still no agreement | the architect decides, or asks you |
| The ticket is too vague | the scoper returns it to the architect, nothing is produced |

Next: [installation](setup.en.md), then [usage](usage.en.md).
