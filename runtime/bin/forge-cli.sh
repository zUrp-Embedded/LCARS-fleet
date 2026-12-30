#!/usr/bin/env bash
# PROTO-V1 — the SINGLE call surface for talking to an external forge (GitHub / GitLab)
#
# THE AUTH IS NOT OURS. No token is read, stored, passed as an argument or written to a config: the
# auth is the official CLI's own store, outside our process. If something ever needs a token to
# work, that something does not happen here.
#
# No `git push`, no clone, no rewrite either — this file TALKS to the forge, `lcars publish run` and
# `lcars contribute run` MOVE git objects. The first can be exercised read-only against a real forge, the second cannot.
#
# USAGE:
#   forge-cli.sh <verb> --host github|gitlab --dest-host HOST --repo OWNER/NAME [verb args]
#
# VERBS:
#   auth-ok                                   0 = present and authenticated ON THIS HOST
#                                             1 = present but not logged in - 4 = NOT INSTALLED
#   repo-exists                               0 = present · 1 = absent · 2 = undecidable (rights)
#   repo-create      --visibility public|private
#   default-branch                            prints the repository's default branch
#   whoami                                    prints « login<TAB>id<TAB>name<TAB>address<TAB>source »
#                                             of the account the CLI is logged into ON THIS HOST,
#                                             the address per the account's settings (name may be
#                                             empty) · 3 = cannot say · 4 = settings unreadable
#   release-find     --tag T                  0 + url = the release exists · 1 = absent · 3 = failed
#   release-create   --tag T --title X --notes-file F
#                                             creates the release ON AN EXISTING TAG (never creates
#                                             the tag: `publish run` pushed it) ; prints its url
#   release-url      --tag T                  prints the web "new release" url (no CLI needed)
#   pr-find          --head B --base X [--head-repo OWNER/NAME]
#                                             the OPEN PR/MR from that branch of that repository (the
#                                             target repository by default, --repo) to the base:
#                                             0 + url = it exists · 1 = absent · 3 = failed
#   pr-create        --head B --base X [--head-repo OWNER/NAME] --title T --body-file F
#                                             opens it, from a branch ALREADY pushed (nothing else
#                                             than the PR/MR is created) ; prints its url
#   fork-of          --target OWNER/NAME      is --repo a fork of the target, at any depth?
#                                             0 = yes · 1 = no · 3 = cannot read (either repository,
#                                             or one of the chain, a 404 included: `repo-exists`
#                                             answers for existence)
#   fork-create      [--fork-name N] [--namespace NS]
#                                             forks --repo, clones nothing ; prints the fork's full
#                                             name AS THE FORGE GIVES IT, which the caller compares
#                                             with the one it asked for. Asynchronous on both forges:
#                                             the git objects may not be there yet
#   fork-link        --target OWNER/NAME      GitLab: records --repo, an existing copy, as a fork of
#                                             the target ; prints --repo. GitHub: 5, it has no such thing
#   branch-state     --branch B               0 + « head=<sha> », « protected=true|false »,
#                                             « default=true|false », one per line, in this order
#                                             1 = no such branch · 3 = failed (an unreadable REPOSITORY
#                                             is a failure, not an absent branch)
#   branch-rules     --branch B               the rules of --repo that cover the NAME B, whether the
#                                             branch exists or not: 0 + one « rule=<the rule, named> »
#                                             per rule that covers it, then one « unread=<a form> »
#                                             per form of protection this forge does not expose for a
#                                             name ; nothing at all = read, and nothing covers it ·
#                                             3 = failed (a 404 included: never « no rule »)
#                                             GitHub: the active rulesets that apply to the name
#                                             (`rules/branches`), « unread » the classic protection
#                                             rules by pattern. GitLab: the protected branches of the
#                                             project, wildcards matched as GitLab does (`*` = anything)
#   proof-publish    --dir D --title T        public project snippet on GitLab (on --repo), public
#                                             gist on GitHub, one file per file of D under its name ;
#                                             prints its url. D holds non-empty UTF-8 regular files
#                                             only, anything else is refused before any call
#   proof-find       --dir D --title T        a snippet of --repo (GitLab) or a gist (GitHub) of the
#                                             authenticated account titled T that holds exactly D's
#                                             files, each with D's content (line ends and surrounding
#                                             blanks aside): 0 + its url · 1 = none · 3 = failed. What
#                                             a relaunch finds instead of publishing again
#   comment-target   --on issue|pr --number N the issue, or the PR/MR, a comment would go on:
#                                             0 + « state=open|closed|merged|locked » and
#                                             « locked=true|false », one per line · 1 = no such issue
#                                             or PR/MR · 3 = failed (an unreadable REPOSITORY included)
#   comment-find     --on issue|pr --number N --body-file F
#                                             a comment of the authenticated account there whose body
#                                             is F's (line ends and surrounding blanks aside):
#                                             0 + its url · 1 = none · 3 = failed
#   comment-create   --on issue|pr --number N --body-file F
#                                             posts F's text, byte for byte, as a comment there ;
#                                             prints its url
#   rights                                    the rights of the authenticated account on --repo, as
#                                             the forge states them: one JSON object on one line
#                                             (fields below `cmd_rights`) · 3 = cannot say
#   pr-view          --number N               0 + one « key=value » per line, in this order:
#                                             state=open|closed|merged|locked
#                                             conflict=true|false|unknown
#                                             ci=success|failure|pending|none|unavailable
#                                             commit=<sha>, repeated, the oldest first, parents
#                                             before their children ; or the single line
#                                             commits=unavailable when the forge gives no parents to
#                                             establish that order
#                                             1 = no such PR/MR · 3 = failed
#
# EXIT CODES:
#   0   the verb answered
#   1   usage / unknown host / missing dependency / the answer of a verb that says « absent » or « no »
#   2   `repo-exists`: undecidable (the repo may be there, without the right to see it)
#   3   the CLI FAILED — to be distinguished from "answered empty"
#   4   `auth-ok`: the CLI is NOT INSTALLED — distinct from "installed but logged out", because the
#       two need different gestures ("install it" vs "log in")
#   5   this forge does not have this capability (`fork-link` on GitHub)
#   64  usage refused by `fork-of`, `branch-state`, `branch-rules`, `pr-view`, `proof-find`,
#       `comment-target` or `comment-find`, whose 1 is an answer the caller acts on — or, for
#       `branch-rules`, whose caller reads any failure but a usage as « cannot say »
#
# The verbs of a contribution answer 3, not 1, when their CLI is not installed: it is a failure of
# the CLI, and `fork-of`, `branch-state`, `pr-view` would otherwise read it as « no » or « absent ».

set -euo pipefail

# A CLI that hangs on a prompt inside a tty-less BEAM never fails: it blocks. The two forges read
# the same intent through two different variables.
export GIT_TERMINAL_PROMPT=0
export GH_PROMPT_DISABLED=1
export GLAB_NO_PROMPT=1

VERB="${1:-}"; [[ -n "$VERB" ]] || { echo "forge-cli: verbe requis" >&2; exit 1; }
shift

USAGE_RC=1
case "$VERB" in fork-of|branch-state|branch-rules|pr-view|proof-find|comment-target|comment-find) USAGE_RC=64 ;; esac

HOST="" ; DEST_HOST="" ; REPO="" ; TITLE="" ; VISIBILITY="" ; TAG="" ; NOTES_FILE=""
HEAD="" ; HEAD_REPO="" ; BASE="" ; BODY_FILE=""
TARGET="" ; FORK_NAME="" ; NAMESPACE="" ; BRANCH="" ; PROOF_DIR="" ; NUMBER="" ; ON=""

while [[ $# -gt 0 ]]; do
  # `$2` of an option given last would die on `set -u` with 1.
  [[ $# -ge 2 ]] || { echo "forge-cli: option inconnue ou sans valeur: $1" >&2; exit "$USAGE_RC"; }
  case "$1" in
    --host)       HOST="$2"; shift 2 ;;
    --dest-host)  DEST_HOST="$2"; shift 2 ;;
    --repo)       REPO="$2"; shift 2 ;;
    --title)      TITLE="$2"; shift 2 ;;
    --visibility) VISIBILITY="$2"; shift 2 ;;
    --tag)        TAG="$2"; shift 2 ;;
    --notes-file) NOTES_FILE="$2"; shift 2 ;;
    --head)       HEAD="$2"; shift 2 ;;
    --head-repo)  HEAD_REPO="$2"; shift 2 ;;
    --base)       BASE="$2"; shift 2 ;;
    --body-file)  BODY_FILE="$2"; shift 2 ;;
    --target)     TARGET="$2"; shift 2 ;;
    --fork-name)  FORK_NAME="$2"; shift 2 ;;
    --namespace)  NAMESPACE="$2"; shift 2 ;;
    --branch)     BRANCH="$2"; shift 2 ;;
    --dir)        PROOF_DIR="$2"; shift 2 ;;
    --number)     NUMBER="$2"; shift 2 ;;
    --on)         ON="$2"; shift 2 ;;
    *) echo "forge-cli: option inconnue: $1" >&2; exit "$USAGE_RC" ;;
  esac
done

[[ -n "$HOST" && -n "$REPO" ]] || { echo "forge-cli: --host et --repo sont requis" >&2; exit "$USAGE_RC"; }

case "$HOST" in
  github) CLI="gh";   [[ -n "$DEST_HOST" ]] || DEST_HOST="github.com" ;;
  gitlab) CLI="glab"; [[ -n "$DEST_HOST" ]] || DEST_HOST="gitlab.com" ;;
  *) echo "forge-cli: --host inconnu: '$HOST' (github|gitlab)" >&2; exit "$USAGE_RC" ;;
esac

# HOST QUALIFICATION — the point of this whole file.
GH_REPO="$DEST_HOST/$REPO"
export GITLAB_HOST="$DEST_HOST"

need_cli() { # need_cli [exit code, 1 by default]
  command -v "$CLI" >/dev/null 2>&1 || {
    echo "forge-cli: $CLI absent — ce verbe l'exige (« $CLI auth login » apres installation)" >&2
    exit "${1:-1}"; }
}

cmd_auth_ok() {
  command -v "$CLI" >/dev/null 2>&1 || return 4
  "$CLI" auth status --hostname "$DEST_HOST" >/dev/null 2>&1
}

cmd_repo_exists() {
  need_cli
  # ⚠ `out="$(cmd)" ; rc=$?` EST FAUX SOUS `set -e` : l'affectation dont la substitution echoue
  # declenche errexit AVANT que `rc=$?` ne tourne. Le cas « absent » passerait vert PAR ACCIDENT, en
  # recevant d'errexit le code que sa propre logique aurait rendu. `|| rc=$?` met la commande en
  # contexte de condition, ou errexit ne s'applique pas.
  local out rc=0
  case "$HOST" in
    github) out="$(gh repo view "$GH_REPO" --json name 2>&1)" || rc=$? ;;
    gitlab) out="$(glab repo view "$REPO" 2>&1)" || rc=$? ;;
  esac
  [[ "$rc" == 0 ]] && return 0
  # Both forges' vocabulary for "this repository does not exist".
  if grep -qiE "could not resolve|not found|404|does not exist" <<<"$out"; then
    return 1
  fi
  echo "forge-cli: existence de $DEST_HOST/$REPO INDECIDABLE — $(head -1 <<<"$out")" >&2
  return 2
}

cmd_repo_create() {
  need_cli
  [[ "$VISIBILITY" == public || "$VISIBILITY" == private ]] \
    || { echo "forge-cli: --visibility public|private requis" >&2; exit 1; }
  case "$HOST" in
    github) gh   repo create "$GH_REPO" "--$VISIBILITY" ;;
    gitlab) glab repo create "$REPO"    "--$VISIBILITY" ;;
  esac
}

cmd_default_branch() {
  need_cli
  case "$HOST" in
    github) gh repo view "$GH_REPO" --json defaultBranchRef --jq '.defaultBranchRef.name // empty' ;;
    gitlab) glab repo view "$REPO" -F json 2>/dev/null \
              | python3 -c 'import sys,json;d=json.load(sys.stdin);print(d.get("default_branch") or "")' ;;
  esac
}

# THE ACCOUNT THE CLI IS LOGGED INTO, ON THIS HOST, AND THE ADDRESS ITS OWN SETTINGS GIVE: the
# identity a publication goes out under is read from the account, never typed nor chosen here
# (⚖ capitaine, 2026-10-05 : « LCARS n'a pas à choisir », as git tooling like GitHub Desktop does):
#   github — the primary address when the user made it public, else the noreply address the user's
#            « Keep my email addresses private » setting stands for (`/user/emails`, scope user:email);
#   gitlab — the commit email the user chose, else the public email, else the noreply address.
# « login<TAB>id<TAB>name<TAB>address<TAB>source ». Exit 3 when the CLI cannot say (logged out,
# network), exit 4 when the GitHub token lacks the user:email scope — and nothing printed: an empty
# answer would read as an account without an address.
cmd_whoami() {
  need_cli
  local out emails=""
  case "$HOST" in
    github) out="$(gh api --hostname "$DEST_HOST" user 2>&1)" \
              || { echo "forge-cli: gh api user a ECHOUE — $(head -1 <<<"$out")" >&2; exit 3; }
            # per_page=100, the API's maximum: the default page (30) could leave the primary out.
            emails="$(gh api --hostname "$DEST_HOST" 'user/emails?per_page=100' 2>&1)" \
              || { echo "forge-cli: gh api user/emails a ECHOUE ($(head -1 <<<"$emails")) — le réglage de visibilité de ton adresse ne se lit pas. Cause probable : un token sans le scope user:email (« gh auth refresh -h $DEST_HOST -s user:email »)" >&2; exit 4; } ;;
    gitlab) out="$(glab api user 2>&1)" \
              || { echo "forge-cli: glab api user a ECHOUE — $(head -1 <<<"$out")" >&2; exit 3; } ;;
  esac
  LCARS_EMAILS="$emails" python3 -c 'import json,os,sys
host, dest = sys.argv[1], sys.argv[2].split(":")[0]
d=json.loads(sys.stdin.read())
login=d.get("login") or d.get("username") or ""
uid=d.get("id")
clean=lambda s: (s or "").replace("\t"," ").replace("\n"," ").strip()
name=clean(d.get("name"))
if not login or not isinstance(uid,int): sys.exit(3)
if host == "github":
    rows=json.loads(os.environ["LCARS_EMAILS"])
    primary=next((r for r in rows if isinstance(r,dict) and r.get("primary")), None)
    if primary is None: sys.exit(3)
    if primary.get("visibility") == "public" and clean(primary.get("email")):
        addr, src = clean(primary["email"]), "github:primary-public"
    else:
        addr, src = "%d+%s@users.noreply.%s" % (uid, login, dest), "github:noreply"
else:
    if clean(d.get("commit_email")):
        addr, src = clean(d["commit_email"]), "gitlab:commit_email"
    elif clean(d.get("public_email")):
        addr, src = clean(d["public_email"]), "gitlab:public_email"
    else:
        addr, src = "%d-%s@users.noreply.%s" % (uid, login, dest), "gitlab:noreply"
print("%s\t%d\t%s\t%s\t%s" % (login, uid, name, addr, src))' "$HOST" "$DEST_HOST" <<<"$out" \
    || { echo "forge-cli: reponse de $CLI api user illisible (ni login, ni id, ni adresse principale)" >&2; exit 3; }
}

# A release is asked for by its tag; « absent » and « the CLI failed » are two answers, because
# the caller creates it on the first and stops on the second.
cmd_release_find() {
  need_cli
  [[ -n "$TAG" ]] || { echo "forge-cli: --tag requis" >&2; exit 1; }
  local out rc=0
  case "$HOST" in
    github) out="$(gh release view "$TAG" --repo "$GH_REPO" --json url -q .url 2>&1)" || rc=$? ;;
    gitlab) out="$(glab release view "$TAG" --repo "$REPO" 2>&1)" || rc=$? ;;
  esac
  if [[ "$rc" -eq 0 ]]; then
    printf '%s\n' "$(tail -n 1 <<<"$out")"
    return 0
  fi
  if grep -qiE 'not found|404' <<<"$out"; then return 1; fi
  echo "forge-cli: release view a ECHOUE — $(head -1 <<<"$out")" >&2
  exit 3
}

# On an EXISTING tag only: the tag is pushed with the published commit, atomically, and a release that created
# its own tag from some branch would publish something else under the same name.
cmd_release_create() {
  need_cli
  [[ -n "$TAG" && -n "$TITLE" && -r "$NOTES_FILE" ]] \
    || { echo "forge-cli: --tag --title --notes-file (lisible) requis" >&2; exit 1; }
  local out
  case "$HOST" in
    github)
      out="$(gh release create "$TAG" --repo "$GH_REPO" --verify-tag --title "$TITLE" \
               --notes-file "$NOTES_FILE" 2>&1)" \
        || { echo "forge-cli: release create a ECHOUE — $(head -1 <<<"$out")" >&2; exit 3; }
      ;;
    gitlab)
      # glab has no --verify-tag: a missing tag would be CREATED from the default branch. The tag
      # is asked for first, and its absence is a refusal.
      glab api "projects/${REPO//\//%2F}/repository/tags/$TAG" >/dev/null 2>&1 \
        || { echo "forge-cli: le tag $TAG est ABSENT de $REPO — la release n'est pas creee (elle creerait le tag ailleurs)" >&2; exit 3; }
      out="$(glab release create "$TAG" --repo "$REPO" --name "$TITLE" \
               --notes-file "$NOTES_FILE" 2>&1)" \
        || { echo "forge-cli: release create a ECHOUE — $(head -1 <<<"$out")" >&2; exit 3; }
      ;;
  esac
  printf '%s\n' "$(tail -n 1 <<<"$out")"
}

cmd_release_url() {
  [[ -n "$TAG" ]] || { echo "forge-cli: --tag requis" >&2; exit 1; }
  case "$HOST" in
    github) printf 'https://%s/%s/releases/new?tag=%s' "$DEST_HOST" "$REPO" "$TAG" ;;
    gitlab) printf 'https://%s/%s/-/releases/new?tag_name=%s' "$DEST_HOST" "$REPO" "$TAG" ;;
  esac
}

# Encoded for a GitLab API path or query: a project path or a branch name carries « / », « # », « + ».
_uri_encode() { python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1],safe=""))' "$1"; }

# A PR/MR is the pair (head repository, branch) -> base. A branch name alone is NOT it: `gh pr list
# --head` answers for every fork that has a branch of that name, and GitLab's source_branch likewise
# — somebody else's `patch-1` would be reported as ours, and ours never created. « Absent » and « the
# CLI failed » are two answers, because the caller creates on the first and stops on the second.
cmd_pr_find() {
  need_cli
  [[ -n "$HEAD" && -n "$BASE" ]] || { echo "forge-cli: --head et --base requis" >&2; exit 1; }
  local out err rc=0 head_repo="${HEAD_REPO:-$REPO}" url=""
  err="$(mktemp)"
  case "$HOST" in
    github)
      out="$(gh pr list --repo "$GH_REPO" --head "$HEAD" --base "$BASE" --state open --limit 100 \
               --json url,isCrossRepository,headRepositoryOwner 2>"$err")" || rc=$?
      if [[ "$rc" -ne 0 ]]; then
        echo "forge-cli: gh pr list a ECHOUE — $(head -1 "$err")" >&2; rm -f "$err"; exit 3
      fi
      url="$(python3 -c 'import json,sys
same, owner = sys.argv[1] == "same", sys.argv[2].lower()
for pr in json.loads(sys.stdin.read()):
    cross = pr.get("isCrossRepository")
    who = ((pr.get("headRepositoryOwner") or {}).get("login") or "").lower()
    if (same and not cross) or (not same and cross and who == owner):
        print(pr["url"]); break' "$([[ "${head_repo,,}" == "${REPO,,}" ]] && echo same || echo fork)" "${head_repo%%/*}" <<<"$out")" \
        || { echo "forge-cli: reponse de gh pr list illisible" >&2; rm -f "$err"; exit 3; }
      ;;
    gitlab)
      # `glab api`: its own auth store, as `whoami` — the id of the head project is what tells two
      # forks apart, and `glab mr list` has no filter for it.
      local project
      project="$(glab api "projects/$(_uri_encode "$head_repo")" 2>"$err")" || rc=$?
      if [[ "$rc" -ne 0 ]]; then
        echo "forge-cli: glab api projects/$head_repo a ECHOUE — $(head -1 "$err")" >&2; rm -f "$err"; exit 3
      fi
      out="$(glab api "projects/$(_uri_encode "$REPO")/merge_requests?state=opened&source_branch=$(_uri_encode "$HEAD")&target_branch=$(_uri_encode "$BASE")&per_page=100" 2>"$err")" || rc=$?
      if [[ "$rc" -ne 0 ]]; then
        echo "forge-cli: glab api merge_requests a ECHOUE — $(head -1 "$err")" >&2; rm -f "$err"; exit 3
      fi
      url="$(LCARS_PROJECT="$project" python3 -c 'import json,os,sys
pid = json.loads(os.environ["LCARS_PROJECT"])["id"]
for mr in json.loads(sys.stdin.read()):
    if mr.get("source_project_id") == pid:
        print(mr["web_url"]); break' <<<"$out")" \
        || { echo "forge-cli: reponse de glab api illisible" >&2; rm -f "$err"; exit 3; }
      ;;
  esac
  rm -f "$err"
  [[ -n "$url" ]] || return 1
  printf '%s\n' "$url"
}

# From a branch already pushed: neither CLI pushes here, nor forks, nor creates the branch.
cmd_pr_create() {
  need_cli
  [[ -n "$HEAD" && -n "$BASE" && -n "$TITLE" && -r "$BODY_FILE" ]] \
    || { echo "forge-cli: --head --base --title --body-file (lisible) requis" >&2; exit 1; }
  local out url
  case "$HOST" in
    github)
      # `--no-maintainer-edit` stays out: without it, `gh pr create` lets the maintainers push to the
      # head branch of a PR from a fork, which is what a contribution wants.
      local head="$HEAD"
      [[ -z "$HEAD_REPO" ]] || head="${HEAD_REPO%%/*}:$HEAD"
      out="$(gh pr create --repo "$GH_REPO" --base "$BASE" --head "$head" --title "$TITLE" \
               --body-file "$BODY_FILE" 2>&1 </dev/null)" \
        || { echo "forge-cli: gh pr create a ECHOUE — $(head -1 <<<"$out")" >&2; exit 3; }
      ;;
    gitlab)
      # `glab api`, not `glab mr create`: measured on glab 1.53 (a real glab over a simulated forge),
      # `mr create --repo` dies outside a git repository (« fatal: not a git repository »), and a
      # worker has none; and it leaves the text in a recovery file under ~/.config on failure. Same
      # auth store as `whoami`, no token here. A MR is posted on its SOURCE project, a fork naming its
      # target by id (`--field`: a JSON integer). `--field name=@file` reads the description from the
      # file as it is, whatever it holds; the texts are `--raw-field`, which interprets nothing (a
      # title may start with @). `squash=false` because a series arrives commit by commit: left out,
      # the MR takes the project's squash setting.
      local head_repo="${HEAD_REPO:-$REPO}" target resp
      target="$(glab api "projects/$(_uri_encode "$REPO")" 2>&1 </dev/null)" \
        || { echo "forge-cli: glab api projects/$REPO a ECHOUE — $(head -1 <<<"$target")" >&2; exit 3; }
      target="$(python3 -c 'import json,sys;print(json.loads(sys.stdin.read())["id"])' <<<"$target")" \
        || { echo "forge-cli: reponse de glab api illisible (projet $REPO)" >&2; exit 3; }
      resp="$(glab api --method POST "projects/$(_uri_encode "$head_repo")/merge_requests" \
                --raw-field "source_branch=$HEAD" --raw-field "target_branch=$BASE" \
                --field "target_project_id=$target" --field squash=false --raw-field "title=$TITLE" \
                --field "description=@$BODY_FILE" 2>&1 </dev/null)" \
        || { echo "forge-cli: glab api merge_requests (creation) a ECHOUE — $(head -1 <<<"$resp")" >&2; exit 3; }
      out="$(python3 -c 'import json,sys;print(json.loads(sys.stdin.read())["web_url"])' <<<"$resp")" \
        || { echo "forge-cli: glab n'a pas rendu d'url — $(tail -n 1 <<<"$resp")" >&2; exit 3; }
      ;;
  esac
  url="$(awk '/^https?:\/\// {u = $1} END {print u}' <<<"$out")"
  [[ -n "$url" ]] || { echo "forge-cli: $CLI n'a pas rendu d'url — $(tail -n 1 <<<"$out")" >&2; exit 3; }
  printf '%s\n' "$url"
}

# ─── The verbs of a contribution to a third party ───────────────────────────────────────────────
#
# They run from a worker: outside any git repository, without a terminal, stdin closed. Hence the
# API of each CLI, which needs neither (`glab mr create --repo` dies there), and `</dev/null` on every
# call. Stdout and stderr stay apart: on an HTTP error both CLIs write the body on the first and the
# reason on the second.
_capture() { # sets API_BODY and API_ERR
  local errf rc=0
  errf="$(mktemp)"
  API_BODY="$("$@" 2>"$errf" </dev/null)" || rc=$?
  API_ERR="$(cat "$errf")"
  rm -f "$errf"
  return "$rc"
}

_api() {
  case "$HOST" in
    github) _capture gh api --hostname "$DEST_HOST" "$@" ;;
    gitlab) _capture glab api "$@" ;;
  esac
}

_failed() { echo "forge-cli: $CLI $1 a ECHOUE — $(head -1 <<<"$API_ERR")" >&2; exit 3; }
_unreadable() { echo "forge-cli: reponse de $CLI illisible ($1)" >&2; exit 3; }

# Both CLIs write « (HTTP 404) » on stderr, measured on gh 2.46 and glab 1.53. The bare number would
# also match a branch called 404 named in a network error, and read a failure as « absent ».
_is_404() { grep -q 'HTTP 404' <<<"$API_ERR"; }

# Every JSON document of stdin: `--paginate` writes one per page, and a caller feeds several answers.
_PY_DOCS='import json,sys
def docs():
    text, at, out, dec = sys.stdin.read(), 0, [], json.JSONDecoder()
    while True:
        while at < len(text) and text[at].isspace(): at += 1
        if at == len(text): return out
        doc, at = dec.raw_decode(text, at)
        out.append(doc)
'

# A non-empty string or an integer of a JSON object, or a non-zero exit.
_json_field() { # _json_field <field> <<<json
  python3 -c "$_PY_DOCS"'
v = docs()[0][sys.argv[1]]
if isinstance(v, bool) or not (isinstance(v, int) or (isinstance(v, str) and v)): sys.exit(1)
print(v)' "$1" 2>/dev/null
}

# Compared by id, not by name: the id survives a rename, and tells two homonyms apart. The chain of
# parents is walked, on both forges: a fork of a fork can open a MR on its grandparent, and GitHub's
# `source` gives only the root of the network, not what lies between. Each answer is a word because an
# uncaught Python error also exits 1, which here would mean « not a fork ».
cmd_fork_of() {
  need_cli 3
  [[ -n "$TARGET" ]] || { echo "forge-cli: --target requis" >&2; exit "$USAGE_RC"; }
  local prefix=repos at="$REPO" target_id step _depth verdict="deep"
  if [[ "$HOST" == gitlab ]]; then
    prefix=projects
    at="$(_uri_encode "$REPO")"
    _api "$prefix/$(_uri_encode "$TARGET")" || _failed "api projects/$TARGET"
  else
    _api "$prefix/$TARGET" || _failed "api repos/$TARGET"
  fi
  target_id="$(_json_field id <<<"$API_BODY")" || _unreadable "depot $TARGET"
  for _depth in {1..16}; do
    _api "$prefix/$at" || _failed "api $prefix/$at"
    step="$(python3 -c "$_PY_DOCS"'
host, target = sys.argv[1], int(sys.argv[2])
repo = docs()[0]
if not isinstance(repo["id"], int): sys.exit(1)
if host == "github":
    parent, seen, up = repo.get("parent"), [repo.get("parent"), repo.get("source")], "full_name"
    # a fork answered without its parent says nothing about its network
    if not parent and repo.get("fork"): sys.exit(1)
else:
    parent, seen, up = repo.get("forked_from_project"), [repo.get("forked_from_project")], "id"
if not parent: print("no")
elif target in [(s or {}).get("id") for s in seen]: print("yes")
elif not parent[up]: sys.exit(1)
else: print("up %s" % parent[up])' "$HOST" "$target_id" <<<"$API_BODY" 2>/dev/null)" || _unreadable "reseau de forks de $at"
    case "$step" in
      "up "*) at="${step#up }" ;;
      *) verdict="$step"; break ;;
    esac
  done
  case "$verdict" in
    yes) return 0 ;;
    no)  return 1 ;;
    *)   _unreadable "reseau de forks de $REPO" ;;
  esac
}

# Deciding WHEN to fork belongs to the caller: a fork is a public act, seen by the third party.
cmd_fork_create() {
  need_cli 3
  local args=(--method POST) name
  case "$HOST" in
    github)
      [[ -z "$FORK_NAME" ]] || args+=(--raw-field "name=$FORK_NAME")
      [[ -z "$NAMESPACE" ]] || args+=(--raw-field "organization=$NAMESPACE")
      _api "repos/$REPO/forks" "${args[@]}" || _failed "api repos/$REPO/forks"
      name="$(_json_field full_name <<<"$API_BODY")" || _unreadable "fork de $REPO"
      ;;
    gitlab)
      # The path is what the full name is made of, the name only what is displayed.
      [[ -z "$FORK_NAME" ]] || args+=(--raw-field "name=$FORK_NAME" --raw-field "path=$FORK_NAME")
      [[ -z "$NAMESPACE" ]] || args+=(--raw-field "namespace_path=$NAMESPACE")
      _api "projects/$(_uri_encode "$REPO")/fork" "${args[@]}" || _failed "api projects/$REPO/fork"
      name="$(_json_field path_with_namespace <<<"$API_BODY")" || _unreadable "fork de $REPO"
      ;;
  esac
  printf '%s\n' "$name"
}

cmd_fork_link() {
  [[ -n "$TARGET" ]] || { echo "forge-cli: --target requis" >&2; exit 1; }
  if [[ "$HOST" == github ]]; then
    echo "forge-cli: fork-link NON DISPONIBLE sur GitHub — un depot existant ne se convertit pas en fork, seul fork-create en fait un" >&2
    exit 5
  fi
  need_cli 3
  _api "projects/$(_uri_encode "$TARGET")" || _failed "api projects/$TARGET"
  local target_id
  target_id="$(_json_field id <<<"$API_BODY")" || _unreadable "projet $TARGET"
  _api "projects/$(_uri_encode "$REPO")/fork/$target_id" --method POST || _failed "api projects/$REPO/fork/$target_id"
  printf '%s\n' "$REPO"
}

# The repository is read first, and not only for its default branch: both forges answer 404 for a
# branch of a repository they cannot show, and « absent » would have the caller push.
cmd_branch_state() {
  need_cli 3
  [[ -n "$BRANCH" ]] || { echo "forge-cli: --branch requis" >&2; exit "$USAGE_RC"; }
  local repo out encoded
  encoded="$(_uri_encode "$BRANCH")"
  case "$HOST" in
    github)
      _api "repos/$REPO" || _failed "api repos/$REPO"
      repo="$API_BODY"
      _api "repos/$REPO/branches/$encoded" || { _is_404 && return 1; _failed "api repos/$REPO/branches/$encoded"; }
      ;;
    gitlab)
      _api "projects/$(_uri_encode "$REPO")" || _failed "api projects/$REPO"
      repo="$API_BODY"
      _api "projects/$(_uri_encode "$REPO")/repository/branches/$encoded" \
        || { _is_404 && return 1; _failed "api projects/$REPO/repository/branches/$encoded"; }
      ;;
  esac
  # `protected` is read strictly: a missing one read as false would let the caller push on it.
  out="$(printf '%s\n%s\n' "$repo" "$API_BODY" | python3 -c "$_PY_DOCS"'
repo, branch = docs()
head = branch["commit"]["sha" if sys.argv[1] == "github" else "id"]
protected = branch["protected"]
if not head or not isinstance(head, str) or not isinstance(protected, bool): sys.exit(1)
print("head=%s" % head)
print("protected=%s" % str(protected).lower())
print("default=%s" % str(repo["default_branch"] == sys.argv[2]).lower())' "$HOST" "$BRANCH" 2>/dev/null)" \
    || _unreadable "branche $BRANCH de $REPO"
  printf '%s\n' "$out"
}

# THE RULES THAT COVER A NAME, for a branch about to be created: `branch-state` reads the protection of
# a branch that exists, this reads what would protect it once created. Read-only, both forges. Every
# answer that is not a full read is 3 — a 404 too: « no rule » would let the caller push. What a forge
# does not expose for a name is said (« unread= »), never left out: its absence would read as « read,
# nothing covers it ».
#   github — `GET repos/{o}/{r}/rules/branches/{b}`: the active rules of every ruleset (the
#            repository's, its organization's) that apply to that name, the branch existing or not;
#            each rule is named by its ruleset and its type. The classic branch protection rules by
#            pattern have no such read for a name: « unread ».
#   gitlab — `GET projects/:id/protected_branches`: the protected branches of the project, a name or a
#            wildcard pattern each, matched here as GitLab matches them (`*` stands for any characters,
#            `/` included; the rest is literal, the whole name must match).
cmd_branch_rules() {
  need_cli 3
  [[ -n "$BRANCH" ]] || { echo "forge-cli: --branch requis" >&2; exit "$USAGE_RC"; }
  local out
  case "$HOST" in
    github)
      _api "repos/$REPO/rules/branches/$(_uri_encode "$BRANCH")?per_page=100" --paginate \
        || _failed "api repos/$REPO/rules/branches/$BRANCH"
      ;;
    gitlab)
      _api "projects/$(_uri_encode "$REPO")/protected_branches?per_page=100" --paginate \
        || _failed "api projects/$REPO/protected_branches"
      ;;
  esac
  out="$(python3 -c "$_PY_DOCS"'
import re
host, branch = sys.argv[1], sys.argv[2]
rows = []
for d in docs():
    if not isinstance(d, list): sys.exit(1)
    rows += d
if not all(isinstance(r, dict) for r in rows): sys.exit(1)
clean = lambda s: str(s).replace("\n", " ").replace("\r", " ").strip()
if host == "github":
    sets = {}
    for r in rows:
        if not isinstance(r.get("type"), str) or not r["type"]: sys.exit(1)
        key = (clean(r.get("ruleset_source_type") or "?"), clean(r.get("ruleset_source") or "?"), clean("?" if r.get("ruleset_id") is None else r["ruleset_id"]))
        sets.setdefault(key, [])
        if r["type"] not in sets[key]: sets[key].append(clean(r["type"]))
    for (kind, source, rid), types in sorted(sets.items()):
        print("rule=le ruleset %s de %s (%s) : %s" % (rid, source, kind, ", ".join(types)))
    print("unread=les protections classiques par motif (branch protection rules)")
else:
    for r in rows:
        name = r.get("name")
        if not isinstance(name, str) or not name: sys.exit(1)
        if re.fullmatch(".*".join(re.escape(p) for p in name.split("*")), branch, re.S):
            print("rule=la branche protégée « %s »%s" % (clean(name), " (héritée du groupe)" if r.get("inherited") is True else ""))' \
    "$HOST" "$BRANCH" <<<"$API_BODY" 2>/dev/null)" || _unreadable "regles de $REPO pour la branche $BRANCH"
  [[ -z "$out" ]] || printf '%s\n' "$out"
}

# THE RIGHTS OF THE AUTHENTICATED ACCOUNT ON --repo, as the forge states them: what the
# capabilities of a correspondent are deduced from (`lcars contribute link`), and what the launch of
# a send measures again. Named fields only, never the whole answer — GitLab hands a project's
# runners token to its maintainers in it. One JSON object on one line:
#   github — {"forge","repo","permissions":{"admin","maintain","push","triage","pull"},"archived",
#            "visibility","owner_type","has_issues","scopes"}: `permissions` of `GET repos/{o}/{r}`,
#            the account's; `scopes`, the OAuth scopes of gh's token (`X-OAuth-Scopes` of `GET
#            user`), null when the forge does not state them (a fine-grained token);
#   gitlab — {"forge","repo","access_level","archived","visibility","issues_access_level",
#            "merge_requests_access_level","snippets_access_level"}: `access_level` is the account's
#            effective level on the project, inherited ones included (`members/all/:user_id`), 0
#            when it is no member — a 404 there, once the project itself answered.
# Exit 3 when it cannot say: the repository unreadable, a call that fails, an answer without its
# permissions (an anonymous CLI gets the repository without them).
cmd_rights() {
  need_cli 3
  local repo user member="" out
  case "$HOST" in
    github)
      _api "repos/$REPO" || _failed "api repos/$REPO"
      repo="$API_BODY"
      _api --include user || _failed "api user"
      user="$API_BODY"
      ;;
    gitlab)
      _api "projects/$(_uri_encode "$REPO")" || _failed "api projects/$REPO"
      repo="$API_BODY"
      _api user || _failed "api user"
      local uid
      uid="$(_json_field id <<<"$API_BODY")" || _unreadable "compte connecte"
      if _api "projects/$(_uri_encode "$REPO")/members/all/$uid"; then
        member="$API_BODY"
      elif _is_404; then
        member='{"access_level":0}'
      else
        _failed "api projects/$REPO/members/all/$uid"
      fi
      ;;
  esac
  out="$(LCARS_REPO="$repo" LCARS_USER="${user:-}" LCARS_MEMBER="$member" python3 -c 'import json,os,re,sys
host, name = sys.argv[1], sys.argv[2]
repo = json.loads(os.environ["LCARS_REPO"])
def flag(d, k, required=True):
    v = d.get(k)
    if isinstance(v, bool): return v
    if v is None and not required: return None
    sys.exit(1)
def word(d, k):
    v = d.get(k)
    return v if isinstance(v, str) and v else None
if host == "github":
    p = repo["permissions"]
    perms = {k: flag(p, k, k in ("admin", "push", "pull")) for k in ("admin", "maintain", "push", "triage", "pull")}
    head = re.split(r"\r?\n\r?\n", os.environ["LCARS_USER"], maxsplit=1)[0]
    scopes = None
    for line in head.splitlines()[1:]:
        k, _, v = line.partition(":")
        if k.strip().lower() == "x-oauth-scopes":
            scopes = sorted(s.strip() for s in v.split(",") if s.strip())
    out = {"forge": "github", "repo": name, "permissions": perms, "archived": flag(repo, "archived"),
           "visibility": word(repo, "visibility") or ("private" if repo.get("private") else "public"),
           "owner_type": word(repo.get("owner") or {}, "type"), "has_issues": flag(repo, "has_issues", False),
           "scopes": scopes}
else:
    level = json.loads(os.environ["LCARS_MEMBER"])["access_level"]
    if isinstance(level, bool) or not isinstance(level, int): sys.exit(1)
    out = {"forge": "gitlab", "repo": name, "access_level": level, "archived": flag(repo, "archived"),
           "visibility": word(repo, "visibility")}
    for k in ("issues_access_level", "merge_requests_access_level", "snippets_access_level"):
        out[k] = word(repo, k)
print(json.dumps(out, sort_keys=True))' "$HOST" "$REPO" 2>/dev/null)" \
    || _unreadable "droits du compte sur $REPO"
  printf '%s\n' "$out"
}

# JSON through --input, never multipart: `glab api --form` does not exist, and the token stays in the
# CLI's store. The files travel byte for byte, line ends included: the proof usually carries its own
# SHA256SUMS. A subdirectory has no place in a gist, a symlink could publish what lies outside D, and
# both forges refuse a blank file: all refused here, none dropped in silence.
#
# THE FILES OF D, as one JSON object {name: text}, or a refusal naming the file, exit <code>: the
# same limits for the verb that publishes them and for the one that finds them published.
_PROOF_FILES_PY='import json,os,sys
root, code = sys.argv[1], int(sys.argv[2])
def refuse(msg):
    sys.stderr.write("forge-cli: " + msg + ", rien n est publie\n"); sys.exit(code)
files = {}
for name in sorted(os.listdir(root)):
    path = os.path.join(root, name)
    if os.path.islink(path) or not os.path.isfile(path):
        refuse("%s n est pas un fichier ordinaire" % name)
    try:
        with open(path, encoding="utf-8", newline="") as f: text = f.read()
    except UnicodeDecodeError:
        refuse("%s n est pas du texte UTF-8" % name)
    if not text.strip():
        refuse("%s est vide" % name)
    files[name] = text
if not files:
    refuse("%s est vide" % root)
json.dump(files, sys.stdout)'

# Two texts are the same once their line ends and surrounding blanks are set aside: what a forge
# may normalise in a body it stores, and nothing else.
_SAME_TEXT_PY='def same(a, b):
    norm = lambda s: (s or "").replace("\r\n", "\n").strip()
    return norm(a) == norm(b)
'

_PROOF_BODY=''
cmd_proof_publish() {
  need_cli 3
  [[ -n "$TITLE" && -d "$PROOF_DIR" ]] || { echo "forge-cli: --title et --dir (repertoire) requis" >&2; exit 1; }
  _PROOF_BODY="$(mktemp)"
  trap 'rm -f "$_PROOF_BODY"' EXIT
  local files
  files="$(python3 -c "$_PROOF_FILES_PY" "$PROOF_DIR" 1)" || exit 1
  python3 -c 'import json,sys
host, title = sys.argv[1:3]
files = json.loads(sys.stdin.read())
if host == "github":
    body = {"description": title, "public": True, "files": {n: {"content": t} for n, t in files.items()}}
else:
    body = {"title": title, "visibility": "public", "files": [{"file_path": n, "content": t} for n, t in files.items()]}
json.dump(body, sys.stdout)' "$HOST" "$TITLE" <<<"$files" >"$_PROOF_BODY" || exit 1
  local args=(--method POST --input "$_PROOF_BODY" --header "Content-Type: application/json") url
  case "$HOST" in
    github)
      _api gists "${args[@]}" || _failed "api gists"
      url="$(_json_field html_url <<<"$API_BODY")" || _unreadable "gist sans url"
      ;;
    gitlab)
      _api "projects/$(_uri_encode "$REPO")/snippets" "${args[@]}" || _failed "api projects/$REPO/snippets"
      url="$(_json_field web_url <<<"$API_BODY")" || _unreadable "snippet sans url"
      ;;
  esac
  printf '%s\n' "$url"
}

# WHAT A RELAUNCH FINDS INSTEAD OF PUBLISHING AGAIN: no mark is laid in what leaves, the publication
# is recognised by what it is — the account's own, the title, the very names, the very contents. A
# candidate whose content the forge does not hand whole (a gist file it truncates) is no answer: 3,
# never « none », which would publish a second time.
#   github — the gists of the account (`GET gists` lists only those), then each candidate whole;
#   gitlab — the snippets of --repo the account authored, then each file of a candidate, raw.
cmd_proof_find() {
  need_cli 3
  [[ -n "$TITLE" && -d "$PROOF_DIR" ]] || { echo "forge-cli: --title et --dir (repertoire) requis" >&2; exit "$USAGE_RC"; }
  local files candidates id url ref name project
  files="$(python3 -c "$_PROOF_FILES_PY" "$PROOF_DIR" "$USAGE_RC")" || exit "$USAGE_RC"
  case "$HOST" in
    github)
      _api "gists?per_page=100" --paginate || _failed "api gists"
      candidates="$(LCARS_FILES="$files" python3 -c "$_PY_DOCS"'
import os
names, title = sorted(json.loads(os.environ["LCARS_FILES"])), sys.argv[1]
for page in docs():
    for g in page:
        if g.get("description") == title and sorted((g.get("files") or {}).keys()) == names:
            print(g["id"])' "$TITLE" <<<"$API_BODY" 2>/dev/null)" || _unreadable "liste des gists"
      while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        _api "gists/$id" || _failed "api gists/$id"
        url="$(LCARS_FILES="$files" python3 -c "$_PY_DOCS$_SAME_TEXT_PY"'
import os
want, g = json.loads(os.environ["LCARS_FILES"]), docs()[0]
have = g["files"]
if any(f.get("truncated") for f in have.values()): sys.exit(2)
if sorted(have) == sorted(want) and all(same(have[n]["content"], t) for n, t in want.items()):
    print(g["html_url"])' <<<"$API_BODY" 2>/dev/null)" \
          || { echo "forge-cli: le gist $id est tronqué ou illisible — on ne dit pas qu'il est absent" >&2; exit 3; }
        if [[ -n "$url" ]]; then printf '%s\n' "$url"; return 0; fi
      done <<<"$candidates"
      ;;
    gitlab)
      project="projects/$(_uri_encode "$REPO")"
      _api user || _failed "api user"
      local uid
      uid="$(_json_field id <<<"$API_BODY")" || _unreadable "compte connecte"
      _api "$project/snippets?per_page=100" --paginate || _failed "api $project/snippets"
      # « id<TAB>ref<TAB>url » per candidate: the ref of its files, read in their raw url.
      candidates="$(LCARS_FILES="$files" python3 -c "$_PY_DOCS"'
import os, re
names, title, uid = sorted(json.loads(os.environ["LCARS_FILES"])), sys.argv[1], int(sys.argv[2])
for page in docs():
    for s in page:
        if s.get("title") != title or (s.get("author") or {}).get("id") != uid: continue
        listed = s.get("files")
        if not isinstance(listed, list): sys.exit(1)
        if sorted(f["path"] for f in listed) != names: continue
        refs = {m.group(1) for m in (re.search(r"/raw/([^/]+)/", f.get("raw_url") or "") for f in listed) if m}
        if len(refs) != 1: sys.exit(1)
        print("%s\t%s\t%s" % (s["id"], refs.pop(), s["web_url"]))' "$TITLE" "$uid" <<<"$API_BODY" 2>/dev/null)" \
        || _unreadable "liste des snippets de $REPO"
      while IFS=$'\t' read -r id ref url; do
        [[ -n "$id" ]] || continue
        local found=1
        while IFS= read -r name; do
          _api "$project/snippets/$id/files/$(_uri_encode "$ref")/$(_uri_encode "$name")/raw" \
            || _failed "api $project/snippets/$id/files"
          LCARS_FILES="$files" python3 -c "$_SAME_TEXT_PY"'
import json,os,sys
sys.exit(0 if same(sys.stdin.read(), json.loads(os.environ["LCARS_FILES"])[sys.argv[1]]) else 1)' "$name" <<<"$API_BODY" \
            || { found=0; break; }
        done < <(python3 -c 'import json,sys;print("\n".join(sorted(json.loads(sys.stdin.read()))))' <<<"$files")
        if [[ "$found" == 1 ]]; then printf '%s\n' "$url"; return 0; fi
      done <<<"$candidates"
      ;;
  esac
  return 1
}

# ─── A comment on an issue or a PR/MR ──────────────────────────────────────────────────────────
#
# GitHub: a PR's conversation is its issue's (`issues/N/comments` for both), and `issues/N` answers
# for a PR as well — a number named as an issue that is a PR is no issue. GitLab: an issue and a MR
# are two things, each with its notes; a note carries no url, it is the thread's with `#note_<id>`.
_thread_args() {
  [[ "$ON" == issue || "$ON" == pr ]] || { echo "forge-cli: --on issue|pr requis" >&2; exit "$USAGE_RC"; }
  [[ "$NUMBER" =~ ^[1-9][0-9]{0,9}$ ]] || { echo "forge-cli: --number <entier> requis" >&2; exit "$USAGE_RC"; }
  case "$HOST:$ON" in
    github:issue) THREAD="repos/$REPO/issues/$NUMBER" ;;
    github:pr)    THREAD="repos/$REPO/pulls/$NUMBER" ;;
    gitlab:issue) THREAD="projects/$(_uri_encode "$REPO")/issues/$NUMBER" ;;
    gitlab:pr)    THREAD="projects/$(_uri_encode "$REPO")/merge_requests/$NUMBER" ;;
  esac
  case "$HOST" in
    github) NOTES="repos/$REPO/issues/$NUMBER/comments" ;;
    gitlab) NOTES="$THREAD/notes" ;;
  esac
}

# The thread, read: THREAD_BODY, or 1 when it does not exist (once the repository answered, as for a
# branch: both forges answer 404 for what they cannot show), or 3.
_thread_read() {
  local repo_path="repos/$REPO"
  [[ "$HOST" == github ]] || repo_path="projects/$(_uri_encode "$REPO")"
  _api "$repo_path" || _failed "api $repo_path"
  _api "$THREAD" || { _is_404 && return 1; _failed "api $THREAD"; }
  THREAD_BODY="$API_BODY"
  if [[ "$HOST:$ON" == github:issue ]] && python3 -c "$_PY_DOCS"'
sys.exit(0 if "pull_request" in docs()[0] else 1)' <<<"$THREAD_BODY" 2>/dev/null; then
    echo "forge-cli: #$NUMBER de $REPO est une PR, pas une issue" >&2
    return 1
  fi
  return 0
}

cmd_comment_target() {
  need_cli 3
  _thread_args
  _thread_read || return 1
  local out
  out="$(python3 -c "$_PY_DOCS"'
host, t = sys.argv[1], docs()[0]
state, locked = t["state"], t.get("locked", t.get("discussion_locked"))
if host == "github" and t.get("merged") is True: state = "merged"
state = {"opened": "open", "open": "open", "closed": "closed", "merged": "merged", "locked": "locked"}[state]
print("state=%s" % state)
print("locked=%s" % ("true" if locked is True else "false"))' "$HOST" <<<"$THREAD_BODY" 2>/dev/null)" \
    || _unreadable "$THREAD"
  printf '%s\n' "$out"
}

cmd_comment_find() {
  need_cli 3
  _thread_args
  [[ -r "$BODY_FILE" ]] || { echo "forge-cli: --body-file (lisible) requis" >&2; exit "$USAGE_RC"; }
  local me thread_url="" url
  _api user || _failed "api user"
  case "$HOST" in
    github) me="$(_json_field login <<<"$API_BODY")" || _unreadable "compte connecte" ;;
    gitlab) me="$(_json_field id <<<"$API_BODY")" || _unreadable "compte connecte"
            # The note's url is the thread's: read first, a thread gone is a failure here.
            _api "$THREAD" || _failed "api $THREAD"
            thread_url="$(_json_field web_url <<<"$API_BODY")" || _unreadable "$THREAD sans url" ;;
  esac
  _api "$NOTES?per_page=100" --paginate || _failed "api $NOTES"
  url="$(python3 -c "$_PY_DOCS$_SAME_TEXT_PY"'
host, me, body_file, thread_url = sys.argv[1:5]
body = open(body_file, encoding="utf-8", newline="").read()
for page in docs():
    for c in page:
        if host == "github":
            if ((c.get("user") or {}).get("login") or "").lower() == me.lower() and same(c.get("body"), body):
                print(c["html_url"]); sys.exit(0)
        elif not c.get("system") and str((c.get("author") or {}).get("id")) == me and same(c.get("body"), body):
            print("%s#note_%s" % (thread_url, c["id"])); sys.exit(0)' "$HOST" "$me" "$BODY_FILE" "$thread_url" <<<"$API_BODY" 2>/dev/null)" \
    || _unreadable "commentaires de $THREAD"
  [[ -n "$url" ]] || return 1
  printf '%s\n' "$url"
}

# The text as it is, in a JSON body: no `--field`, which would read a value that starts with @ as a
# file. Nothing else than the comment is created.
_COMMENT_BODY=''
cmd_comment_create() {
  need_cli 3
  _thread_args
  [[ -r "$BODY_FILE" ]] || { echo "forge-cli: --body-file (lisible) requis" >&2; exit 1; }
  _COMMENT_BODY="$(mktemp)"
  trap 'rm -f "$_COMMENT_BODY"' EXIT
  python3 -c 'import json,sys
text = open(sys.argv[1], encoding="utf-8", newline="").read()
if not text.strip(): sys.exit("forge-cli: le commentaire est vide, rien n est poste")
json.dump({"body": text}, sys.stdout)' "$BODY_FILE" >"$_COMMENT_BODY" || exit 1
  local args=(--method POST --input "$_COMMENT_BODY" --header "Content-Type: application/json") url thread_url id
  case "$HOST" in
    github)
      _api "$NOTES" "${args[@]}" || _failed "api $NOTES"
      url="$(_json_field html_url <<<"$API_BODY")" || _unreadable "commentaire sans url"
      ;;
    gitlab)
      _api "$THREAD" || _failed "api $THREAD"
      thread_url="$(_json_field web_url <<<"$API_BODY")" || _unreadable "$THREAD sans url"
      _api "$NOTES" "${args[@]}" || _failed "api $NOTES"
      id="$(_json_field id <<<"$API_BODY")" || _unreadable "note sans id"
      url="$thread_url#note_$id"
      ;;
  esac
  printf '%s\n' "$url"
}

# THE SAME ANSWER FROM BOTH FORGES. The commits come oldest first, the order of the series, and that
# order is ESTABLISHED FROM THEIR PARENTS, not from the listing: neither forge documents it, the two
# differ (GitLab newest first, GitHub oldest first, measured on public MR/PR on 2026-11-06), and a caller
# compares it with its series. Hence `gh api` for the commits: `gh pr view --json commits` has no
# parents. No parents in the answer, `commits=unavailable`: a guess would read as the truth.
# `conflict=unknown` while the forge has not computed it; a merged PR has none, though GitHub stops
# computing it. `ci=none`: nothing ran. `ci=unavailable`: the forge does not say (no head_pipeline in
# the answer, or a status not listed here), which is not a green. A check waiting for a maintainer's
# approval (ACTION_REQUIRED, the first run from a fork) is pending, not a failure of the code.
cmd_pr_view() {
  need_cli 3
  [[ "$NUMBER" =~ ^[0-9]+$ ]] || { echo "forge-cli: --number <entier> requis" >&2; exit "$USAGE_RC"; }
  local answer out
  case "$HOST" in
    github)
      _capture gh pr view "$NUMBER" --repo "$GH_REPO" --json state,mergeable,statusCheckRollup || {
        grep -q 'Could not resolve to a PullRequest' <<<"$API_ERR" && return 1
        _failed "pr view $NUMBER"; }
      answer="$API_BODY"
      _api "repos/$REPO/pulls/$NUMBER/commits?per_page=100" --paginate || _failed "api pulls/$NUMBER/commits"
      answer+=$'\n'"$API_BODY"
      ;;
    gitlab)
      # As for a branch: 404 on the MR says « absent » only once the project answered.
      local project mr
      project="$(_uri_encode "$REPO")"
      _api "projects/$project" || _failed "api projects/$REPO"
      _api "projects/$project/merge_requests/$NUMBER" || { _is_404 && return 1; _failed "api merge_requests/$NUMBER"; }
      mr="$API_BODY"
      _api "projects/$project/merge_requests/$NUMBER/commits?per_page=100" --paginate || _failed "api merge_requests/$NUMBER/commits"
      answer="$mr"$'\n'"$API_BODY"
      ;;
  esac
  out="$(python3 -c "$_PY_DOCS"'
def oldest_first(listed):
    shas = [c[0] for c in listed]
    if not all(isinstance(s, str) and s for s in shas): sys.exit(1)
    if len(shas) < 2: return shas
    if not all(isinstance(c[1], list) for c in listed): return None
    parents = {sha: [p for p in ups if p in shas] for sha, ups in listed}
    out, done = [], set()
    while len(out) < len(shas):
        ready = [s for s in shas if s not in done and all(p in done for p in parents[s])]
        if not ready: return None
        out.append(ready[0]); done.add(ready[0])
    return out
def github(pr, pages):
    state = {"OPEN": "open", "CLOSED": "closed", "MERGED": "merged"}[pr["state"]]
    conflict = {"CONFLICTING": "true", "MERGEABLE": "false", "UNKNOWN": "unknown"}[pr["mergeable"]]
    seen = set()
    for c in pr["statusCheckRollup"] or []:
        if c.get("__typename") == "StatusContext": seen.add(c["state"])
        else: seen.add(c["conclusion"] if c["status"] == "COMPLETED" else "PENDING")
    if seen & {"FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE"}: ci = "failure"
    elif seen - {"PENDING", "EXPECTED", "ACTION_REQUIRED", "STALE", "SUCCESS", "NEUTRAL", "SKIPPED"}: ci = "unavailable"
    elif seen & {"PENDING", "EXPECTED", "ACTION_REQUIRED", "STALE"}: ci = "pending"
    else: ci = "success" if seen else "none"
    listed = [(c["sha"], [p["sha"] for p in c["parents"]] if "parents" in c else None) for page in pages for c in page]
    return state, conflict, ci, oldest_first(listed)
def gitlab(mr, pages):
    state = {"opened": "open", "closed": "closed", "merged": "merged", "locked": "locked"}[mr["state"]]
    computing = mr.get("detailed_merge_status") in ("unchecked", "checking", "preparing") \
        or mr.get("merge_status") in ("unchecked", "checking", "cannot_be_merged_recheck")
    if mr.get("has_conflicts") is True or mr.get("detailed_merge_status") == "conflict": conflict = "true"
    elif computing or mr.get("has_conflicts") is not False: conflict = "unknown"
    else: conflict = "false"
    if "head_pipeline" not in mr: ci = "unavailable"
    elif mr["head_pipeline"] is None: ci = "none"
    else:
        status = mr["head_pipeline"]["status"]
        ci = "success" if status == "success" \
            else "failure" if status in ("failed", "canceled", "canceling") \
            else "none" if status == "skipped" \
            else "pending" if status in ("created", "waiting_for_resource", "waiting_for_callback", "preparing", "pending", "running", "scheduled", "manual") \
            else "unavailable"
    listed = [(c["id"], c.get("parent_ids")) for page in pages for c in page]
    return state, conflict, ci, oldest_first(listed[::-1])
found = docs()
state, conflict, ci, shas = (github if sys.argv[1] == "github" else gitlab)(found[0], found[1:])
if state == "merged": conflict = "false"
print("state=%s\nconflict=%s\nci=%s" % (state, conflict, ci))
if shas is None: print("commits=unavailable")
else:
    for s in shas: print("commit=%s" % s)' "$HOST" <<<"$answer" 2>/dev/null)" \
    || _unreadable "PR/MR $NUMBER de $REPO"
  printf '%s\n' "$out"
}

case "$VERB" in
  auth-ok)        cmd_auth_ok ;;
  repo-exists)    cmd_repo_exists ;;
  repo-create)    cmd_repo_create ;;
  default-branch) cmd_default_branch ;;
  whoami)         cmd_whoami ;;
  release-find)   cmd_release_find ;;
  release-create) cmd_release_create ;;
  release-url)    cmd_release_url ;;
  pr-find)        cmd_pr_find ;;
  pr-create)      cmd_pr_create ;;
  fork-of)        cmd_fork_of ;;
  fork-create)    cmd_fork_create ;;
  fork-link)      cmd_fork_link ;;
  branch-state)   cmd_branch_state ;;
  branch-rules)   cmd_branch_rules ;;
  proof-publish)  cmd_proof_publish ;;
  proof-find)     cmd_proof_find ;;
  comment-target) cmd_comment_target ;;
  comment-find)   cmd_comment_find ;;
  comment-create) cmd_comment_create ;;
  pr-view)        cmd_pr_view ;;
  rights)         cmd_rights ;;
  *) echo "forge-cli: verbe inconnu '$VERB' (auth-ok|repo-exists|repo-create|default-branch|whoami|release-find|release-create|release-url|pr-find|pr-create|fork-of|fork-create|fork-link|branch-state|branch-rules|proof-publish|proof-find|comment-target|comment-find|comment-create|pr-view|rights)" >&2; exit 1 ;;
esac
