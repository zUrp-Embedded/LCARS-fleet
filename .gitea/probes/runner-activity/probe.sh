#!/usr/bin/env bash
# Sonde à blanc de la lecture de l'activité du runner (`CiGate`, « file qui ne bouge plus ») : ce que
# Gitea rend, à un propriétaire d'org SANS site-admin et aux scopes du compte système
# (runtime/services/provision-role-tokens.sh, SYSTEM_SCOPES), sur les jobs d'Actions de l'org.
#
# USAGE  probe.sh <répertoire de travail de forge.sh>   (forge.sh lancé avec FORGE_ACTIONS=true)
#   Chaque mesure imprime une ligne `MESURE|<id>|<compte>|<chemin>|<code>|<corps abrégé>`.
#
# ⚠ LA SEULE FORGE APPELÉE EST CELLE QUE forge.sh A MONTÉE DANS LE JOB. L'URL est une constante.
set -euo pipefail

readonly FORGE="http://127.0.0.1:3000"
W="${1:?répertoire de travail de forge.sh}"
ADMIN_PASSWORD="$(cat "$W/password")"
PASSWORD="probe-user-pass-1234"
ORG=probe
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
measure() { # id compte chemin
  call "$2" GET "$3"
  echo "MESURE|$1|$2|$3|$CODE|$(printf '%s' "$BODY" | head -c 1500 | tr '\n' ' ')"
}

echo "=== version : $(curl -fsS "$FORGE/api/v1/version")"
token_for siteadmin "$ADMIN_PASSWORD" '["all"]'

echo "=== le schéma : les routes d'Actions qui listent jobs, runs et runners"
curl -fsS "$FORGE/swagger.v1.json" -o "$W/swagger.json"
jq -r '.paths | keys[] | select(test("actions/(jobs|runs|runners|tasks)"))' "$W/swagger.json" | sed 's/^/ROUTE|/'
for p in '/orgs/{org}/actions/jobs' '/admin/actions/jobs' '/repos/{owner}/{repo}/actions/jobs' '/orgs/{org}/actions/runners' '/repos/{owner}/{repo}/actions/runners'; do
  echo "PARAMS|$p|$(jq -c --arg p "$p" '.paths[$p].get.parameters // "absent" | if type=="array" then map({name,in,type,enum,description}) else . end' "$W/swagger.json")"
done
for d in ActionWorkflowJob ActionWorkflowJobsResponse ActionRunner ActionRunnersResponse; do
  echo "DEF|$d|$(jq -c --arg d "$d" '.definitions[$d].properties // "absent" | if type=="object" then keys else . end' "$W/swagger.json")"
done

# starfleet = le compte système : propriétaire de l'org (team Owners), aucun site-admin, ses scopes
SYSTEM_SCOPES='["write:repository","write:issue","write:organization","write:user"]'
must siteadmin POST /admin/users "{\"username\":\"starfleet\",\"email\":\"starfleet@probe.local\",\"password\":\"$PASSWORD\",\"must_change_password\":false}"
token_for starfleet "$PASSWORD" "$SYSTEM_SCOPES"
must siteadmin POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"public\"}"
must siteadmin GET "/orgs/$ORG/teams"
OWNERS="$(jq -r '.[] | select(.name=="Owners") | .id' <<<"$BODY")"
must siteadmin PUT "/teams/$OWNERS/members/starfleet"

# deux dépôts de l'org, chacun un workflow sur un label qu'aucun runner ne sert : ses jobs restent en file
WF="$(printf 'name: CI\non: [push]\njobs:\n  gates:\n    runs-on: personne\n    steps:\n      - run: true\n' | base64 -w0)"
for r in alpha beta; do
  must siteadmin POST "/orgs/$ORG/repos" "{\"name\":\"$r\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":true}"
  must siteadmin POST "/repos/$ORG/$r/contents/.gitea/workflows/ci.yml" "{\"content\":\"$WF\",\"message\":\"ci\",\"branch\":\"main\"}"
done
for _ in $(seq 1 30); do
  call siteadmin GET "/repos/$ORG/beta/actions/runs"
  [[ "$(jq -r '.total_count // 0' <<<"$BODY" 2>/dev/null)" -ge 1 ]] && break
  sleep 1
done

echo "=== les lectures du compte système"
measure org-jobs starfleet "/orgs/$ORG/actions/jobs?limit=50&page=1"
measure org-jobs-queued starfleet "/orgs/$ORG/actions/jobs?status=queued&limit=50"
measure org-jobs-waiting starfleet "/orgs/$ORG/actions/jobs?status=waiting&limit=50"
measure org-jobs-in-progress starfleet "/orgs/$ORG/actions/jobs?status=in_progress&limit=1"
measure org-jobs-running starfleet "/orgs/$ORG/actions/jobs?status=running&limit=1"
measure org-jobs-completed starfleet "/orgs/$ORG/actions/jobs?status=completed&limit=50"
measure org-jobs-bogus starfleet "/orgs/$ORG/actions/jobs?status=nimporte&limit=1"
measure org-runs starfleet "/orgs/$ORG/actions/runs?limit=5"
measure org-runners starfleet "/orgs/$ORG/actions/runners"
measure repo-jobs starfleet "/repos/$ORG/alpha/actions/jobs?limit=5"
measure repo-runners starfleet "/repos/$ORG/alpha/actions/runners"
measure admin-jobs starfleet "/admin/actions/jobs?limit=1"
measure admin-runners starfleet "/admin/actions/runners"
measure user-jobs starfleet "/user/actions/jobs?limit=1"
echo "=== le site-admin, en témoin"
measure admin-jobs-siteadmin siteadmin "/admin/actions/jobs?status=queued&limit=5"
measure admin-runners-siteadmin siteadmin "/admin/actions/runners"

echo "=== fin de la sonde"
