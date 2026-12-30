#!/usr/bin/env bash
# Sonde à blanc de l'annulation d'un run d'Actions (ticket 471) : ce que Gitea offre, à un
# propriétaire d'org SANS site-admin et aux scopes du compte système
# (runtime/services/provision-role-tokens.sh, SYSTEM_SCOPES), pour arrêter un run encore en file
# sur une branche d'essai `lcars/trial-<N>-<rôle>` — et ce que devient ce run quand sa branche est
# supprimée.
#
# USAGE  probe.sh <répertoire de travail de forge.sh>   (forge.sh lancé avec FORGE_ACTIONS=true)
#   Chaque mesure imprime une ligne `MESURE|<id>|<compte>|<méthode> <chemin>|<code>|<corps abrégé>`.
#
# ⚠ LA SEULE FORGE APPELÉE EST CELLE QUE forge.sh A MONTÉE DANS LE JOB. L'URL est une constante.
set -euo pipefail

readonly FORGE="http://127.0.0.1:3000"
W="${1:?répertoire de travail de forge.sh}"
ADMIN_PASSWORD="$(cat "$W/password")"
PASSWORD="probe-user-pass-1234"
ORG=probe
REPO=trials
declare -A TOK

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
token_for() { # compte mot-de-passe scopes-json
  TOK[$1]="$(curl -fsS -u "$1:$2" -H 'Content-Type: application/json' -X POST \
    --data "{\"name\":\"probe\",\"scopes\":$3}" "$FORGE/api/v1/users/$1/tokens" | jq -r .sha1)"
}
measure() { # id compte méthode chemin [json]
  call "$2" "$3" "$4" "${5:-}"
  echo "MESURE|$1|$2|$3 $4|$CODE|$(printf '%s' "$BODY" | head -c 800 | tr '\n' ' ')"
}
run_state() { # id-de-mesure run
  call siteadmin GET "/repos/$ORG/$REPO/actions/runs/$2"
  echo "ÉTAT|$1|run $2|$CODE|$(jq -c '{status, conclusion, head_branch, event}' <<<"$BODY" 2>/dev/null || printf '%s' "$BODY" | head -c 300)"
  call siteadmin GET "/repos/$ORG/$REPO/actions/runs/$2/jobs"
  echo "ÉTAT|$1|jobs de $2|$CODE|$(jq -c '[.jobs[]? | {id, status, conclusion}]' <<<"$BODY" 2>/dev/null || printf '%s' "$BODY" | head -c 300)"
}
# Un essai : la branche `lcars/trial-<n>-engineer` créée depuis main, le workflow dispatché dessus.
# Son job vise un label qu'aucun runner ne sert : le run reste en file.
trial_run() { # n → RUN
  must starfleet POST "/repos/$ORG/$REPO/branches" "{\"new_branch_name\":\"lcars/trial-$1-engineer\",\"old_branch_name\":\"main\"}"
  must starfleet POST "/repos/$ORG/$REPO/actions/workflows/trial-probe.yml/dispatches?return_run_details=true" \
    "{\"ref\":\"lcars/trial-$1-engineer\",\"inputs\":{},\"return_run_details\":true}"
  RUN="$(jq -r '.workflow_run_id // .id // empty' <<<"$BODY")"
  if [[ -z "$RUN" ]]; then
    for _ in $(seq 1 30); do
      call siteadmin GET "/repos/$ORG/$REPO/actions/runs?branch=lcars/trial-$1-engineer"
      RUN="$(jq -r '.workflow_runs[0].id // empty' <<<"$BODY")"
      [[ -n "$RUN" ]] && break
      sleep 1
    done
  fi
  [[ -n "$RUN" ]] || { echo "ÉCHEC mise en place : aucun run sur lcars/trial-$1-engineer" >&2; exit 1; }
  echo "ESSAI|lcars/trial-$1-engineer|run $RUN"
}

echo "=== version : $(curl -fsS "$FORGE/api/v1/version")"
token_for siteadmin "$ADMIN_PASSWORD" '["all"]'

echo "=== le schéma : toutes les routes d'un run, et tout ce qui nomme cancel/abort/stop"
curl -fsS "$FORGE/swagger.v1.json" -o "$W/swagger.json"
jq -r '.paths | to_entries[] | select(.key | test("actions/(runs|jobs|tasks)")) | "\(.key) \(.value | keys | join(","))"' "$W/swagger.json" | sed 's/^/ROUTE|/'
jq -r '.paths | to_entries[] | select((.key | test("cancel|abort|stop"; "i")) or ([.value[] | .operationId? // "" | test("cancel|abort|stop"; "i")] | any)) | "\(.key) \(.value | keys | join(","))"' "$W/swagger.json" | sed 's/^/CANCEL|/'
echo "CANCEL|fin"

# starfleet = le compte système : propriétaire de l'org (team Owners), aucun site-admin, ses scopes
SYSTEM_SCOPES='["write:repository","write:issue","write:organization","write:user"]'
must siteadmin POST /admin/users "{\"username\":\"starfleet\",\"email\":\"starfleet@probe.local\",\"password\":\"$PASSWORD\",\"must_change_password\":false}"
token_for starfleet "$PASSWORD" "$SYSTEM_SCOPES"
must siteadmin POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"public\"}"
must siteadmin GET "/orgs/$ORG/teams"
OWNERS="$(jq -r '.[] | select(.name=="Owners") | .id' <<<"$BODY")"
must siteadmin PUT "/teams/$OWNERS/members/starfleet"

WF="$(printf 'name: trial probe\non:\n  workflow_dispatch:\njobs:\n  probe:\n    runs-on: personne\n    steps:\n      - run: true\n' | base64 -w0)"
must siteadmin POST "/orgs/$ORG/repos" "{\"name\":\"$REPO\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":true}"
must siteadmin POST "/repos/$ORG/$REPO/contents/.gitea/workflows/trial-probe.yml" "{\"content\":\"$WF\",\"message\":\"trial\",\"branch\":\"main\"}"

echo "=== M1 : annuler un run en file, par l'API, compte système"
trial_run 1
R1="$RUN"
run_state m1-avant "$R1"
measure m1-cancel starfleet POST "/repos/$ORG/$REPO/actions/runs/$R1/cancel" '{}'
measure m1-cancel-siteadmin siteadmin POST "/repos/$ORG/$REPO/actions/runs/$R1/cancel" '{}'
call siteadmin GET "/repos/$ORG/$REPO/actions/runs/$R1/jobs"
J1="$(jq -r '.jobs[0].id // empty' <<<"$BODY")"
measure m1-job-cancel starfleet POST "/repos/$ORG/$REPO/actions/jobs/${J1:-0}/cancel" '{}'
measure m1-patch-status starfleet PATCH "/repos/$ORG/$REPO/actions/runs/$R1" '{"status":"cancelled"}'
run_state m1-apres "$R1"

echo "=== M2 : supprimer un run en file"
measure m2-delete starfleet DELETE "/repos/$ORG/$REPO/actions/runs/$R1"
run_state m2-apres "$R1"

echo "=== M3 : supprimer la branche d'un essai en file — que devient son run ?"
trial_run 2
R2="$RUN"
run_state m3-avant "$R2"
measure m3-delete-branch starfleet DELETE "/repos/$ORG/$REPO/branches/lcars%2Ftrial-2-engineer"
sleep 5
run_state m3-apres-5s "$R2"
sleep 25
run_state m3-apres-30s "$R2"
measure m3-delete-run starfleet DELETE "/repos/$ORG/$REPO/actions/runs/$R2"
run_state m3-apres-delete "$R2"

echo "=== M4 : la page web d'annulation, au jeton (route de l'interface, hors API)"
call starfleet GET "/repos/$ORG/$REPO"
C="$(curl -sS -o "$W/body" -w '%{http_code}' -X POST -H "Authorization: token ${TOK[starfleet]}" "$FORGE/$ORG/$REPO/actions/runs/$R2/cancel")"
echo "MESURE|m4-web-cancel|starfleet|POST /$ORG/$REPO/actions/runs/$R2/cancel (web)|$C|$(head -c 300 "$W/body" | tr '\n' ' ')"

echo "=== fin de la sonde"
