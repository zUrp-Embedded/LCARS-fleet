#!/usr/bin/env bash
# Sonde à blanc du ticket 210 : dans une reprise (la PR est déjà ouverte), le `ci_trial` d'un
# producteur peut-il ne lancer qu'UN run de `ci.yml` sur sa nouvelle tête — le run `pull_request`
# que le push crée de lui-même, attendu au lieu d'en dispatcher un second — et ce run pose-t-il
# des statuts `CI / *` qui passent la protection de `main`, sans toucher la PR ?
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
REPO=rework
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
(cd "$W/runner" && "$BIN" register --no-interactive --instance "$FORGE" --token "$RTOKEN" --name probe --labels probe-host:host >/dev/null)
(cd "$W/runner" && exec "$BIN" daemon >"$W/runner.log" 2>&1) &
echo "runner : enregistré (label probe-host:host), journal $W/runner.log"

# ── le dépôt : le ci.yml du gabarit réduit à un job, rouge quand `red.txt` existe ───────────────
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
      - run: "! curl -fsS -o /dev/null http://127.0.0.1:3000/api/v1/repos/probe/rework/contents/red.txt?ref=${GITHUB_SHA}"
'
must siteadmin POST "/orgs/$ORG/repos" "{\"name\":\"$REPO\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":false}"
must siteadmin POST "/repos/$ORG/$REPO/contents/.gitea/workflows/ci.yml" "{\"content\":\"$(b64 "$CI_YML")\",\"message\":\"ci\",\"branch\":\"main\"}"
must siteadmin POST "/repos/$ORG/$REPO/branch_protections" "$FACES_RULE"
must siteadmin GET "/repos/$ORG/$REPO/branch_protections/main"
echo "RÈGLE|$REPO|$(jq -c '{required_approvals,dismiss_stale_approvals,block_on_rejected_reviews,enable_push,enable_status_check,status_check_contexts}' <<<"$BODY")"

# ── outils de mesure ─────────────────────────────────────────────────────────────────────────────
BR=work
SHA=""
commit() { # message fichier contenu — un commit de l'engineer sur sa branche (un push)
  must engineer POST "/repos/$ORG/$REPO/contents/$2" "{\"content\":\"$(b64 "$3")\",\"message\":\"$1\",\"branch\":\"$BR\"}"
  SHA="$(jq -r .commit.sha <<<"$BODY")"
}
uncommit() { # message fichier — le retire de la branche
  must engineer GET "/repos/$ORG/$REPO/contents/$2?ref=$BR"
  local blob; blob="$(jq -r .sha <<<"$BODY")"
  must engineer DELETE "/repos/$ORG/$REPO/contents/$2" "{\"message\":\"$1\",\"branch\":\"$BR\",\"sha\":\"$blob\"}"
  SHA="$(jq -r .commit.sha <<<"$BODY")"
}
runs_of() { # sha → « id:event:status:conclusion » séparés par des virgules
  must siteadmin GET "/repos/$ORG/$REPO/actions/runs?head_sha=$1&limit=50"
  jq -r '[.workflow_runs[] | "\(.id):\(.event):\(.status):\(.conclusion // "-")"] | join(",")' <<<"$BODY"
}
contexts_of() { # sha → « contexte=état » séparés par des virgules
  must siteadmin GET "/repos/$ORG/$REPO/commits/$1/statuses?limit=50"
  jq -r '[.[] | "\(.context)=\(.status)"] | unique | join(",")' <<<"$BODY"
}
await_done() { # id → conclusion une fois `completed` (ou ÉCHEC après 6 min)
  for _ in $(seq 1 180); do
    must siteadmin GET "/repos/$ORG/$REPO/actions/runs/$1"
    [[ "$(jq -r .status <<<"$BODY")" == completed ]] && { jq -r .conclusion <<<"$BODY"; return 0; }
    sleep 2
  done
  echo "ÉCHEC: run $1 jamais terminé en 6 min" >&2
  tail -40 "$W/runner.log" >&2 || true
  exit 1
}

# Ce que fait le système (Fleet.MCP.PodTools.CiTrial sur une reprise), rejoué en shell :
# 1. la PR ouverte dont la TÊTE est la branche de livraison (`/pulls?state=open`, `head.ref`) ;
# 2. le run `pull_request` de `ci.yml` sur le sha publié, attendu — aucun dispatch.
open_pr_for_head() { # branche → numéro, ou vide
  must chief GET "/repos/$ORG/$REPO/pulls?state=open&limit=50"
  jq -r --arg b "$1" '[.[] | select(.head.ref == $b)][0].number // empty' <<<"$BODY"
}
# appelée dans $(…) : le délai d'apparition passe par un fichier, pas par une variable du sous-shell
appeared() { cat "$W/appeared"; }
pr_run_of() { # sha → id du run `pull_request` de ci.yml (plus récent), attendu jusqu'à 60 s
  local id="" t0; t0="$(date +%s%N)"
  for _ in $(seq 1 60); do
    must chief GET "/repos/$ORG/$REPO/actions/runs?head_sha=$1&event=pull_request&limit=50"
    id="$(jq -r --arg x "$1" '[.workflow_runs[] | select(.head_sha==$x and ((.path | split("@")[0] | split("/") | last) == "ci.yml"))] | max_by(.id) | .id // empty' <<<"$BODY")"
    [[ -n "$id" ]] && { echo "$(( ($(date +%s%N) - t0) / 1000000 ))" >"$W/appeared"; echo "$id"; return 0; }
    sleep 1
  done
  echo "-" >"$W/appeared"
  echo ""
}
approve() {
  must rev1 POST "/repos/$ORG/$REPO/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
  must rev2 POST "/repos/$ORG/$REPO/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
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
merge() { # id
  call chief POST "/repos/$ORG/$REPO/pulls/$PR/merge" '{"do":"merge"}'
  local code=$CODE msg
  msg="$(jq -r '.message // empty' <<<"$BODY" 2>/dev/null || printf '%s' "$BODY")"
  must siteadmin GET "/repos/$ORG/$REPO/pulls/$PR"
  echo "MESURE|$1|chief|{\"do\":\"merge\"}|$code|${msg//$'\n'/ }|merged=$(jq -r .merged <<<"$BODY")"
}

# ── R0 — la PR existe : la livraison d'un premier tour ──────────────────────────────────────────
echo "=== R0 : la PR est ouverte"
must engineer POST "/repos/$ORG/$REPO/contents/work.txt" "{\"content\":\"$(b64 "tour 1")\",\"message\":\"tour 1\",\"branch\":\"main\",\"new_branch\":\"$BR\"}"
A="$(jq -r .commit.sha <<<"$BODY")"
TITLE="probe rework"
must engineer POST "/repos/$ORG/$REPO/pulls" "{\"head\":\"$BR\",\"base\":\"main\",\"title\":\"$TITLE\"}"
PR="$(jq -r .number <<<"$BODY")"
RUN="$(pr_run_of "$A")"
[[ -n "$RUN" ]] || { echo "ÉCHEC: aucun run pull_request à l'ouverture" >&2; exit 1; }
echo "MESURE|R0-ouverture|pr=$PR|run=$RUN|conclusion=$(await_done "$RUN")"

# ── M1 — témoin : le chemin d'aujourd'hui, push puis dispatch → deux runs sur le même sha ───────
echo "=== M1 : aujourd'hui, l'essai d'une reprise double la CI"
commit "tour 2" work-2.txt "tour 2"
B="$SHA"
must chief POST "/repos/$ORG/$REPO/actions/workflows/ci.yml/dispatches?return_run_details=true" "{\"ref\":\"$BR\",\"inputs\":{}}"
DISPATCHED="$(jq -r .workflow_run_id <<<"$BODY")"
await_done "$DISPATCHED" >/dev/null
PRRUN="$(pr_run_of "$B")"
[[ -n "$PRRUN" ]] && await_done "$PRRUN" >/dev/null
echo "MESURE|M1-runs-du-sha|$B|[$(runs_of "$B")]"

# ── M2 — le run `pull_request` d'un push sur une PR ouverte : ce que l'essai attend ─────────────
echo "=== M2 : le push d'une reprise crée le run de la PR — ses champs"
commit "tour 3 (rouge)" red.txt "rouge"
D="$SHA"
FOUND="$(open_pr_for_head "$BR")"
echo "MESURE|M2-pr-de-la-tête|branche=$BR|pr=$FOUND|attendue=$PR"
RUN="$(pr_run_of "$D")"
[[ -n "$RUN" ]] || { echo "ÉCHEC: aucun run pull_request sur $D en 60 s" >&2; exit 1; }
echo "MESURE|M2-apparition|run=$RUN|ms_après_le_push=$(appeared)"
must chief GET "/repos/$ORG/$REPO/actions/runs/$RUN"
echo "MESURE|M2-champs-du-run|$(jq -c '{id,event,path,head_sha,head_branch,status}' <<<"$BODY")"
echo "MESURE|M2-statuts-pendant-le-run|[$(contexts_of "$D")]"

# ── M3 — un essai rouge est la CI rouge de la PR : aucun contrôle perdu ─────────────────────────
echo "=== M3 : l'essai rouge d'une reprise"
echo "MESURE|M3-conclusion|run=$RUN|$(await_done "$RUN")"
echo "MESURE|M3-runs-du-sha|$D|[$(runs_of "$D")]"
echo "MESURE|M3-statuts|[$(contexts_of "$D")]"
approve
await_mergeable
merge M3-merge-sur-rouge

# ── M4 — le chemin du ticket : la reprise corrige, l'essai vert est le seul run, merge ──────────
echo "=== M4 : l'essai vert d'une reprise, un seul run, la PR intacte"
uncommit "tour 4 (corrigé)" red.txt
C="$SHA"
[[ "$(open_pr_for_head "$BR")" == "$PR" ]] || { echo "ÉCHEC: la PR de la tête n'est pas retrouvée" >&2; exit 1; }
RUN="$(pr_run_of "$C")"
[[ -n "$RUN" ]] || { echo "ÉCHEC: aucun run pull_request sur $C en 60 s" >&2; exit 1; }
echo "MESURE|M4-essai|run=$RUN|ms_après_le_push=$(appeared)|conclusion=$(await_done "$RUN")"
sleep 20 # le temps qu'un run de plus, s'il devait venir, soit créé
echo "MESURE|M4-runs-du-sha|$C|[$(runs_of "$C")]"
echo "MESURE|M4-statuts|[$(contexts_of "$C")]"
must siteadmin GET "/repos/$ORG/$REPO/pulls/$PR"
echo "MESURE|M4-pr-intacte|titre=$(jq -r .title <<<"$BODY")|attendu=$TITLE|tête=$(jq -r .head.sha <<<"$BODY")"
approve
await_mergeable
merge M4-merge
echo "MESURE|M4-runs-après-merge|$C|[$(runs_of "$C")]"

echo "=== fin de la sonde"
