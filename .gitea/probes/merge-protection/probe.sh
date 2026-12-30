#!/usr/bin/env bash
# Sonde à blanc de la protection de `main` : ce que Gitea fait d'un merge demandé par l'API comme le
# pilote le demande (`Fleet.Forge.Client.Merge.do_merge`, corps {"do": "merge"}), sous la règle que
# pose l'onboarding (`Fleet.Project.Onboard.Faces.protect_main`) et sous ses variantes.
#
# USAGE  probe.sh <répertoire de travail de forge.sh>
#   Chaque mesure imprime une ligne `MESURE|<id>|<compte>|<corps>|<code>|<message>|merged=<bool>`.
#
# ⚠ LA SEULE FORGE APPELÉE EST CELLE QUE forge.sh A MONTÉE DANS LE JOB. L'URL est une constante,
# sans variable d'environnement qui la déplacerait : rien ici n'atteint la forge de production.
set -euo pipefail

readonly FORGE="http://127.0.0.1:3000"
W="${1:?répertoire de travail de forge.sh}"
ADMIN_PASSWORD="$(cat "$W/password")"
PASSWORD="probe-user-pass-1234"
ORG=probe
declare -A TOK

# règle de faces.ex:226-238, mot pour mot, avec required_approvals = 2 (un jury brief-gate)
FACES_RULE='{"rule_name":"main","required_approvals":2,"dismiss_stale_approvals":true,"block_on_rejected_reviews":true,"enable_push":false,"enable_status_check":true,"status_check_contexts":["CI / *"]}'

CODE=""
BODY=""
call() { # compte méthode chemin [json]
  local args=(-sS -o "$W/body" -w '%{http_code}' -X "$2" -H "Authorization: token ${TOK[$1]}" -H 'Content-Type: application/json')
  [[ -z "${4:-}" ]] || args+=(--data "$4")
  CODE="$(curl "${args[@]}" "$FORGE/api/v1$3")"
  BODY="$(cat "$W/body")"
}
must() { # comme call, l'échec d'une mise en place arrête la sonde
  call "$@"
  [[ "$CODE" == 2* ]] || { echo "ÉCHEC mise en place : $2 $3 → $CODE $BODY" >&2; exit 1; }
}

token_for() { # compte mot-de-passe
  TOK[$1]="$(curl -fsS -u "$1:$2" -H 'Content-Type: application/json' -X POST \
    --data '{"name":"probe","scopes":["all"]}' "$FORGE/api/v1/users/$1/tokens" | jq -r .sha1)"
}

echo "=== version : $(curl -fsS "$FORGE/api/v1/version")"
token_for siteadmin "$ADMIN_PASSWORD"

# les comptes, à l'image de la recette (runtime/services/forge-recipe/forge.tf) : aucun site-admin
#   chief     = le compte qui fusionne (system_chief), team `writers` (write)
#   engineer  = l'auteur de la PR, team `writers`
#   rev1 rev2 = deux juges, team `judges` (write) — leurs approbations comptent
#   starfleet = propriétaire de l'org (team Owners) : admin du dépôt, pas de la forge
for u in chief engineer rev1 rev2 starfleet; do
  must siteadmin POST /admin/users "{\"username\":\"$u\",\"email\":\"$u@probe.local\",\"password\":\"$PASSWORD\",\"must_change_password\":false}"
  token_for "$u" "$PASSWORD"
done

must siteadmin POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"public\"}"
UNITS='["repo.code","repo.issues","repo.ext_issues","repo.wiki","repo.ext_wiki","repo.pulls","repo.releases","repo.projects","repo.packages","repo.actions"]'
team() { # nom permission membres...
  local name=$1 perm=$2; shift 2
  must siteadmin POST "/orgs/$ORG/teams" "{\"name\":\"$name\",\"permission\":\"$perm\",\"includes_all_repositories\":true,\"can_create_org_repo\":false,\"units\":$UNITS}"
  local id; id="$(jq -r .id <<<"$BODY")"
  for m in "$@"; do must siteadmin PUT "/teams/$id/members/$m"; done
}
team writers write chief engineer
team judges write rev1 rev2
must siteadmin GET "/orgs/$ORG/teams"
OWNERS="$(jq -r '.[] | select(.name=="Owners") | .id' <<<"$BODY")"
must siteadmin PUT "/teams/$OWNERS/members/starfleet"

repo() { # nom règle-json
  must siteadmin POST "/orgs/$ORG/repos" "{\"name\":\"$1\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":false}"
  must siteadmin POST "/repos/$ORG/$1/branch_protections" "$2"
  must siteadmin GET "/repos/$ORG/$1/branch_protections/main"
  echo "RÈGLE|$1|$(jq -c '{required_approvals,dismiss_stale_approvals,block_on_rejected_reviews,enable_push,enable_status_check,status_check_contexts,enable_merge_whitelist,merge_whitelist_usernames,block_admin_merge_override}' <<<"$BODY")"
}

PR=""
SHA=""
pr() { # dépôt branche — une PR d'engineer, une branche et un fichier qui lui sont propres
  local content; content="$(printf 'probe %s\n' "$2" | base64 -w0)"
  must engineer POST "/repos/$ORG/$1/contents/$2.txt" "{\"content\":\"$content\",\"message\":\"probe $2\",\"branch\":\"main\",\"new_branch\":\"$2\"}"
  must engineer POST "/repos/$ORG/$1/pulls" "{\"head\":\"$2\",\"base\":\"main\",\"title\":\"probe $2\"}"
  PR="$(jq -r .number <<<"$BODY")"
  SHA="$(jq -r .head.sha <<<"$BODY")"
  # le calcul de mergeabilité est asynchrone : on mesure la protection, pas ce calcul
  for _ in $(seq 1 60); do
    must siteadmin GET "/repos/$ORG/$1/pulls/$PR"
    [[ "$(jq -r .mergeable <<<"$BODY")" == true ]] && return 0
    sleep 1
  done
  echo "ÉCHEC mise en place : $1#$PR jamais mergeable" >&2
  exit 1
}
status() { # dépôt contexte
  must siteadmin POST "/repos/$ORG/$1/statuses/$SHA" "{\"state\":\"success\",\"context\":\"$2\",\"description\":\"probe\",\"target_url\":\"$FORGE/\"}"
}
approve() { # dépôt
  must rev1 POST "/repos/$ORG/$1/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
  must rev2 POST "/repos/$ORG/$1/pulls/$PR/reviews" '{"event":"APPROVED","body":"probe"}'
}
merge() { # id dépôt compte corps-json
  call "$3" POST "/repos/$ORG/$2/pulls/$PR/merge" "$4"
  local code=$CODE msg
  msg="$(jq -r '.message // empty' <<<"$BODY" 2>/dev/null || printf '%s' "$BODY")"
  [[ -n "$msg" ]] || msg="$BODY"
  must siteadmin GET "/repos/$ORG/$2/pulls/$PR"
  echo "MESURE|$1|$3|$4|$code|${msg//$'\n'/ }|merged=$(jq -r .merged <<<"$BODY")|mergeable=$(jq -r .mergeable <<<"$BODY")"
}

CI="CI / gates (pull_request)"
M='{"do":"merge"}'
F='{"do":"merge","force_merge":true}'

echo "=== la règle de l'onboarding"
repo faces "$FACES_RULE"
for u in chief engineer rev1 starfleet siteadmin; do
  must "$u" GET "/repos/$ORG/faces"
  echo "DROITS|faces|$u|$(jq -c .permissions <<<"$BODY")"
done

# Q1 — zéro approbation, CI verte : le merge du pilote, puis le même par les comptes plus forts
pr faces q1; status faces "$CI"
merge Q1-chief faces chief "$M"
merge Q1-owner faces starfleet "$M"
merge Q1-siteadmin faces siteadmin "$M"

# Q2 — force_merge, compte par compte
pr faces q2-force-chief; status faces "$CI"
merge Q2-force-chief faces chief "$F"
pr faces q2-force-owner; status faces "$CI"
merge Q2-force-owner faces starfleet "$F"
pr faces q2-force-siteadmin; status faces "$CI"
merge Q2-force-siteadmin faces siteadmin "$F"

# Q3 — deux approbations, aucun statut, puis un statut d'un autre nom seulement, puis le témoin
pr faces q3-none; approve faces
merge Q3-none-chief faces chief "$M"
pr faces q3-other; approve faces; status faces "probe / x"
merge Q3-other-chief faces chief "$M"
pr faces q3-control; approve faces; status faces "$CI"
merge Q3-control-chief faces chief "$M"

echo "=== la même règle, passe-droit admin bloqué"
repo noadmin "$(jq -c '. + {block_admin_merge_override: true}' <<<"$FACES_RULE")"
pr noadmin bam-chief; status noadmin "$CI"
merge Q2-bam-force-chief noadmin chief "$F"
pr noadmin bam-owner; status noadmin "$CI"
merge Q2-bam-force-owner noadmin starfleet "$F"
pr noadmin bam-siteadmin; status noadmin "$CI"
merge Q2-bam-force-siteadmin noadmin siteadmin "$F"

echo "=== la même règle, required_approvals = 0"
repo zero "$(jq -c '. + {required_approvals: 0}' <<<"$FACES_RULE")"
pr zero zero-ci; status zero "$CI"
merge Q2-zero-chief zero chief "$M"
pr zero zero-noci
merge Q2-zero-noci-chief zero chief "$M"

echo "=== la même règle, liste blanche de merge = chief"
repo mergewl "$(jq -c '. + {enable_merge_whitelist: true, merge_whitelist_usernames: ["chief"]}' <<<"$FACES_RULE")"
pr mergewl wl-chief; status mergewl "$CI"
merge Q2-mergewl-chief mergewl chief "$M"

# Ticket 24 — la carte doc : le merge forcé du runtime, par le propriétaire de l'org, sans approbation.
# Le corps est celui que le runtime envoie sur ce chemin (`Fleet.Forge.Client.Merge`) : la tête
# vérifiée en `head_commit_id`.
FH() { printf '{"do":"merge","force_merge":true,"head_commit_id":"%s"}' "$1"; }

echo "=== carte doc : force_merge sans aucun statut CI"
# Q5 — zéro approbation, AUCUN statut : le passe-droit admin saute-t-il aussi le contrôle de statut ?
pr faces q5-force-noci-owner
merge Q5-force-noci-owner faces starfleet "$F"
pr faces q5-force-noci-chief
merge Q5-force-noci-chief faces chief "$F"

echo "=== carte doc : le scénario du runtime"
# Q6 — zéro approbation, CI verte : la même PR, refusée à system_chief, puis fusionnée par l'admin
pr faces q6-doc; status faces "$CI"
merge Q6-doc-chief faces chief "$(FH "$SHA")"
merge Q6-doc-owner faces starfleet "$(FH "$SHA")"

# Q7 — la tête a bougé après la vérification : head_commit_id nomme l'ancienne tête
pr faces q7-stale
OLD="$SHA"
content="$(printf 'probe q7-stale bis\n' | base64 -w0)"
must engineer POST "/repos/$ORG/faces/contents/q7-stale-bis.txt" "{\"content\":\"$content\",\"message\":\"probe q7 bis\",\"branch\":\"q7-stale\"}"
for _ in $(seq 1 60); do
  must siteadmin GET "/repos/$ORG/faces/pulls/$PR"
  [[ "$(jq -r .head.sha <<<"$BODY")" != "$OLD" && "$(jq -r .mergeable <<<"$BODY")" == true ]] && break
  sleep 1
done
SHA="$(jq -r .head.sha <<<"$BODY")"
[[ "$SHA" != "$OLD" ]] || { echo "ÉCHEC mise en place : la tête de faces#$PR n'a pas bougé" >&2; exit 1; }
echo "TÊTE|Q7|ancienne=$OLD|nouvelle=$SHA"
status faces "$CI"
merge Q7-stale-owner faces starfleet "$(FH "$OLD")"
merge Q7-fresh-owner faces starfleet "$(FH "$SHA")"

echo "=== fin de la sonde"
