#!/usr/bin/env bash
# Sonde à blanc du ticket 25 : un run vert de `ci.yml` lancé par workflow_dispatch (le `ci_trial`
# de la fleet) sur le sha de la tête tient-il lieu de la CI de la PR, sous la protection de `main`
# que pose l'onboarding, sans que la PR rejoue cette CI ?
#
# USAGE  probe.sh <répertoire de travail de forge.sh>      (forge montée avec FORGE_ACTIONS=true)
#   Pose un runner éphémère (act_runner, mode hôte) sur la forge du job, puis mesure. Chaque
#   mesure imprime une ligne `MESURE|<id>|…`.
#
# ⚠ LA SEULE FORGE APPELÉE EST CELLE QUE forge.sh A MONTÉE DANS LE JOB. L'URL est une constante.
# Les seuls autres hôtes touchés sont ceux de l'image (forge.sh) et dl.gitea.com (le binaire du
# runner, vérifié par la somme que publie le même dépôt).
set -euo pipefail

readonly FORGE="http://127.0.0.1:3000"
W="${1:?répertoire de travail de forge.sh}"
ADMIN_PASSWORD="$(cat "$W/password")"
PASSWORD="probe-user-pass-1234"
ORG=probe
REPO=proof
RUNNER_VERSION=0.2.11
declare -A TOK

# règle de faces.ex (protect_main), mot pour mot, avec required_approvals = 2
FACES_RULE='{"rule_name":"main","required_approvals":2,"dismiss_stale_approvals":true,"block_on_rejected_reviews":true,"enable_push":false,"enable_status_check":true,"status_check_contexts":["CI / *"]}'

CODE=""
BODY=""
call() { # compte méthode chemin [json]
  local args=(-sS -o "$W/body" -w '%{http_code}' -X "$2" -H "Authorization: token ${TOK[$1]}" -H 'Content-Type: application/json')
  [[ -z "${4:-}" ]] || args+=(--data "$4")
  CODE="$(curl "${args[@]}" "$FORGE/api/v1$3")"
  BODY="$(cat "$W/body")"
}
must() {
  call "$@"
  [[ "$CODE" == 2* ]] || { echo "ÉCHEC mise en place : $2 $3 → $CODE $BODY" >&2; exit 1; }
}
token_for() { # compte mot-de-passe
  TOK[$1]="$(curl -fsS -u "$1:$2" -H 'Content-Type: application/json' -X POST \
    --data '{"name":"probe","scopes":["all"]}' "$FORGE/api/v1/users/$1/tokens" | jq -r .sha1)"
}
b64() { printf '%s' "$1" | base64 -w0; }

echo "=== version : $(curl -fsS "$FORGE/api/v1/version")"
token_for siteadmin "$ADMIN_PASSWORD"
for u in chief engineer rev1 rev2; do
  must siteadmin POST /admin/users "{\"username\":\"$u\",\"email\":\"$u@probe.local\",\"password\":\"$PASSWORD\",\"must_change_password\":false}"
  token_for "$u" "$PASSWORD"
done
must siteadmin POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"public\"}"
UNITS='["repo.code","repo.issues","repo.pulls","repo.releases","repo.actions"]'
team() { # nom permission membres...
  local name=$1 perm=$2; shift 2
  must siteadmin POST "/orgs/$ORG/teams" "{\"name\":\"$name\",\"permission\":\"$perm\",\"includes_all_repositories\":true,\"can_create_org_repo\":false,\"units\":$UNITS}"
  local id; id="$(jq -r .id <<<"$BODY")"
  for m in "$@"; do must siteadmin PUT "/teams/$id/members/$m"; done
}
team writers write chief engineer
team judges write rev1 rev2

# ── le runner : act_runner en mode hôte, enregistré sur la forge du job ─────────────────────────
BIN="$W/act_runner"
URL="https://dl.gitea.com/act_runner/$RUNNER_VERSION/act_runner-$RUNNER_VERSION-linux-amd64"
curl -fsSL -o "$BIN" "$URL"
want="$(curl -fsSL "$URL.sha256" | cut -d' ' -f1)"
got="$(sha256sum "$BIN" | cut -d' ' -f1)"
[[ -n "$want" && "$want" == "$got" ]] || { echo "ÉCHEC: act_runner $RUNNER_VERSION, somme $got ≠ publiée $want" >&2; exit 1; }
chmod +x "$BIN"
echo "runner : act_runner $RUNNER_VERSION (sha256 $got)"
R="$W/rootfs"
RTOKEN="$(chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/var/lib/gitea USER=git GITEA_WORK_DIR=/var/lib/gitea PATH=/usr/local/bin:/usr/bin:/bin \
  /usr/local/bin/gitea actions generate-runner-token --config /etc/gitea/app.ini 2>/dev/null | tail -1)"
mkdir -p "$W/runner"
# sans fichier de config : les labels sont ceux de l'enregistrement (`.runner`), aucun ne demande docker
(cd "$W/runner" && "$BIN" register --no-interactive --instance "$FORGE" --token "$RTOKEN" --name probe --labels probe-host:host >/dev/null)
(cd "$W/runner" && exec "$BIN" daemon >"$W/runner.log" 2>&1) &
echo "runner : enregistré (label probe-host:host), journal $W/runner.log"

# ── le dépôt : le ci.yml du gabarit réduit à un job, puis la règle de l'onboarding ──────────────
CI_YML='name: CI
on:
  push:
    branches: [main]
  pull_request:
  workflow_dispatch:
jobs:
  gates:
    runs-on: probe-host
    steps:
      - run: echo "ci sur ${GITHUB_SHA} (${GITHUB_EVENT_NAME})"
'
must siteadmin POST "/orgs/$ORG/repos" "{\"name\":\"$REPO\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":false}"
must siteadmin POST "/repos/$ORG/$REPO/contents/.gitea/workflows/ci.yml" "{\"content\":\"$(b64 "$CI_YML")\",\"message\":\"ci\",\"branch\":\"main\"}"
must siteadmin POST "/repos/$ORG/$REPO/branch_protections" "$FACES_RULE"
must siteadmin GET "/repos/$ORG/$REPO/branch_protections/main"
echo "RÈGLE|$REPO|$(jq -c '{required_approvals,dismiss_stale_approvals,block_on_rejected_reviews,enable_push,enable_status_check,status_check_contexts,block_admin_merge_override}' <<<"$BODY")"

# ── outils de mesure ─────────────────────────────────────────────────────────────────────────────
SHA=""
branch_with_file() { # branche [fichier] — une branche d'engineer, un fichier qui lui est propre
  local f="${2:-$1.txt}"
  must engineer POST "/repos/$ORG/$REPO/contents/$f" "{\"content\":\"$(b64 "probe $1")\",\"message\":\"probe $1\",\"branch\":\"main\",\"new_branch\":\"$1\"}"
  SHA="$(jq -r .commit.sha <<<"$BODY")"
}
runs_of() { # sha → « id:event:status:conclusion » séparés par des virgules
  must siteadmin GET "/repos/$ORG/$REPO/actions/runs?head_sha=$1&limit=50"
  jq -r '[.workflow_runs[] | "\(.id):\(.event):\(.status):\(.conclusion // "-")"] | join(",")' <<<"$BODY"
}
pr_runs() { # sha → nombre de runs `pull_request`
  must siteadmin GET "/repos/$ORG/$REPO/actions/runs?head_sha=$1&limit=50"
  jq '[.workflow_runs[] | select(.event=="pull_request")] | length' <<<"$BODY"
}
await_run() { # sha event → id du run une fois `completed` (ou ÉCHEC après 6 min)
  local id=""
  for _ in $(seq 1 180); do
    must siteadmin GET "/repos/$ORG/$REPO/actions/runs?head_sha=$1&event=$2&limit=5"
    id="$(jq -r '[.workflow_runs[] | select(.status=="completed")][0].id // empty' <<<"$BODY")"
    [[ -n "$id" ]] && { echo "$id"; return 0; }
    sleep 2
  done
  echo "ÉCHEC: aucun run $2 terminé sur $1 en 6 min" >&2
  tail -40 "$W/runner.log" >&2 || true
  exit 1
}
contexts_of() { # sha → « contexte=état » séparés par des virgules
  must siteadmin GET "/repos/$ORG/$REPO/commits/$1/statuses?limit=50"
  jq -r '[.[] | "\(.context)=\(.status)"] | unique | join(",")' <<<"$BODY"
}
PR=""
open_pr() { # branche titre
  must engineer POST "/repos/$ORG/$REPO/pulls" "{\"head\":\"$1\",\"base\":\"main\",\"title\":\"$2\"}"
  PR="$(jq -r .number <<<"$BODY")"
}
await_mergeable() {
  for _ in $(seq 1 60); do
    must siteadmin GET "/repos/$ORG/$REPO/pulls/$PR"
    [[ "$(jq -r .mergeable <<<"$BODY")" == true ]] && return 0
    sleep 1
  done
  echo "ÉCHEC mise en place : #$PR jamais mergeable" >&2
  exit 1
}
approve() {
  must rev1 POST "/repos/$ORG/$REPO/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
  must rev2 POST "/repos/$ORG/$REPO/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
}
merge() { # id
  call chief POST "/repos/$ORG/$REPO/pulls/$PR/merge" '{"do":"merge"}'
  local code=$CODE msg
  msg="$(jq -r '.message // empty' <<<"$BODY" 2>/dev/null || printf '%s' "$BODY")"
  must siteadmin GET "/repos/$ORG/$REPO/pulls/$PR"
  echo "MESURE|$1|chief|{\"do\":\"merge\"}|$code|${msg//$'\n'/ }|merged=$(jq -r .merged <<<"$BODY")"
}
QUIET=20 # secondes laissées à la forge pour créer un run qu'elle créerait

# ── M1 — pour un `pull_request`, Gitea joue-t-il le ci.yml de la TÊTE ? ─────────────────────────
echo "=== M1 : le workflow de la tête"
branch_with_file headwf
HEAD_YML="${CI_YML//gates:/head-gates:}"
must engineer GET "/repos/$ORG/$REPO/contents/.gitea/workflows/ci.yml?ref=headwf"
BLOB="$(jq -r .sha <<<"$BODY")"
must engineer PUT "/repos/$ORG/$REPO/contents/.gitea/workflows/ci.yml" "{\"content\":\"$(b64 "$HEAD_YML")\",\"message\":\"job renommé sur la tête\",\"branch\":\"headwf\",\"sha\":\"$BLOB\"}"
SHA="$(jq -r .commit.sha <<<"$BODY")"
open_pr headwf "probe head workflow"
RUN="$(await_run "$SHA" pull_request)"
must siteadmin GET "/repos/$ORG/$REPO/actions/runs/$RUN/jobs"
echo "MESURE|M1-head-workflow|run=$RUN|jobs=$(jq -r '[.jobs[].name] | join(",")' <<<"$BODY")|base=gates|tête=head-gates"
echo "MESURE|M1-statuts-pull_request|$(contexts_of "$SHA")"

# ── M2 — le chemin du ticket : essai vert, statut posé par le système, PR sans run, merge ───────
echo "=== M2 : un essai vert sur la tête tient lieu de la CI de la PR"
branch_with_file work
X="$SHA"
must chief POST "/repos/$ORG/$REPO/actions/workflows/ci.yml/dispatches?return_run_details=true" '{"ref":"work","inputs":{}}'
DISPATCHED="$(jq -r .workflow_run_id <<<"$BODY")"
RUN="$(await_run "$X" workflow_dispatch)"
must siteadmin GET "/repos/$ORG/$REPO/actions/runs/$RUN"
echo "MESURE|M2-essai|run=$RUN|dispatch=$DISPATCHED|path=$(jq -r .path <<<"$BODY")|event=$(jq -r .event <<<"$BODY")|conclusion=$(jq -r .conclusion <<<"$BODY")|head_sha=$(jq -r .head_sha <<<"$BODY")"
echo "MESURE|M2-statuts-après-essai|[$(contexts_of "$X")]"

# Ce que fait le système (Fleet.Forge.TrialProof) : le dernier run dispatché de ci.yml sur X, vert,
# puis un statut par job vert, `<nom du workflow> / <job> (workflow_dispatch)`, signé par chief.
must siteadmin GET "/repos/$ORG/$REPO/actions/runs?head_sha=$X&event=workflow_dispatch&limit=50"
PROOF="$(jq -r --arg x "$X" '[.workflow_runs[] | select(.head_sha==$x and ((.path | split("@")[0] | split("/") | last) == "ci.yml"))] | max_by(.id) | select(.status=="completed" and .conclusion=="success") | .id' <<<"$BODY")"
[[ -n "$PROOF" ]] || { echo "ÉCHEC: le run d'essai n'est pas reconnu" >&2; exit 1; }
must siteadmin GET "/repos/$ORG/$REPO/actions/runs/$PROOF/jobs"
for job in $(jq -r '.jobs[] | select(.conclusion=="success") | .name' <<<"$BODY"); do
  call chief POST "/repos/$ORG/$REPO/statuses/$X" "{\"state\":\"success\",\"context\":\"CI / $job (workflow_dispatch)\",\"description\":\"ci_trial : run $PROOF de ci.yml, vert sur ce commit\"}"
  echo "MESURE|M2-statut-posé|chief|CI / $job (workflow_dispatch)|$CODE"
done
open_pr work "probe work [skip ci]"
sleep "$QUIET"
echo "MESURE|M2-pr-ouverte-skip|pr=$PR|runs_pull_request=$(pr_runs "$X")"
must engineer PATCH "/repos/$ORG/$REPO/pulls/$PR" '{"title":"probe work"}'
sleep "$QUIET"
must siteadmin GET "/repos/$ORG/$REPO/pulls/$PR"
echo "MESURE|M2-titre-rendu|titre=$(jq -r .title <<<"$BODY")|runs_pull_request=$(pr_runs "$X")"
approve
await_mergeable
merge M2-merge
echo "MESURE|M2-runs-de-la-tête|$X|[$(runs_of "$X")]"
echo "MESURE|M2-statuts-de-la-tête|[$(contexts_of "$X")]"

# ── M3 — témoin : le titre seul ne passe pas la protection ───────────────────────────────────────
echo "=== M3 : PR ouverte sans run, AUCUN statut posé"
branch_with_file nostatus
open_pr nostatus "probe nostatus [skip ci]"
sleep "$QUIET"
echo "MESURE|M3-runs_pull_request|$(pr_runs "$SHA")"
approve
await_mergeable
merge M3-merge-sans-statut

# ── M4 — témoin : après le titre rendu, un push (rework) rejoue la CI de la PR ──────────────────
echo "=== M4 : la tête bouge après l'essai"
branch_with_file rework
open_pr rework "probe rework [skip ci]"
must engineer PATCH "/repos/$ORG/$REPO/pulls/$PR" '{"title":"probe rework"}'
must engineer POST "/repos/$ORG/$REPO/contents/rework-2.txt" "{\"content\":\"$(b64 "second")\",\"message\":\"rework\",\"branch\":\"rework\"}"
Y="$(jq -r .commit.sha <<<"$BODY")"
RUN="$(await_run "$Y" pull_request)"
echo "MESURE|M4-push-après-titre-rendu|run=$RUN|runs_de_la_nouvelle_tête=[$(runs_of "$Y")]"

echo "=== fin de la sonde"
