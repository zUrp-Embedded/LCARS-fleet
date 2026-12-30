#!/usr/bin/env bash
# Banc du run quotidien de `main` (ticket 219) : le `ci.yml` du gabarit de projet, tel quel sauf ce
# qu'un banc doit changer, tourne-t-il par `schedule:` sur la pointe de `main`, saute-t-il la suite
# sur un commit dont le vert est acquis, et la rejoue-t-il sur un commit rouge ?
#
# USAGE  probe.sh <répertoire de travail de forge.sh>      (forge montée avec FORGE_ACTIONS=true)
#   Pose un runner éphémère (act_runner, mode hôte) sur la forge du job, pousse le gabarit sur
#   `main` d'un dépôt neuf, puis lit les runs `schedule` qui viennent. Chaque mesure imprime une
#   ligne `MESURE|<id>|…`, chaque run lu une ligne `RUN|<id>|<commit>|<conclusion>|<décision>|…`.
#
# Ce que le banc change au gabarit, et rien d'autre : le `cron:` à chaque minute, `runs-on:` sur le
# label du runner éphémère et sans `container:` (pas de docker dans le job), la posture de la carte
# expansée, et une ligne à la fin du step de test qui le rend rouge quand le fichier `ROUGE` existe.
#
# ⚠ LA SEULE FORGE APPELÉE EST CELLE QUE forge.sh A MONTÉE DANS LE JOB. L'URL est une constante.
# Les seuls autres hôtes touchés sont ceux de l'image (forge.sh), dl.gitea.com (le binaire du
# runner, vérifié par la somme que publie le même dépôt) et ce que résout `actions/checkout`.
set -euo pipefail

readonly FORGE="http://127.0.0.1:3000"
W="${1:?répertoire de travail de forge.sh}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$HERE/../../../runtime/priv/catalogue/project_template/main/.gitea/workflows/ci.yml"
ADMIN_PASSWORD="$(cat "$W/password")"
ORG=probe
REPO=daily
RUNNER_VERSION=0.2.11
TOK=""

CODE=""
BODY=""
call() { # méthode chemin [json]
  local args=(-sS -o "$W/body" -w '%{http_code}' -X "$1" -H "Authorization: token $TOK" -H 'Content-Type: application/json')
  [[ -z "${3:-}" ]] || args+=(--data "$3")
  CODE="$(curl "${args[@]}" "$FORGE/api/v1$2")"
  BODY="$(cat "$W/body")"
}
must() {
  call "$@"
  [[ "$CODE" == 2* ]] || { echo "ÉCHEC mise en place : $1 $2 → $CODE $BODY" >&2; exit 1; }
}
b64() { base64 -w0 <"$1"; }

echo "=== version : $(curl -fsS "$FORGE/api/v1/version")"
TOK="$(curl -fsS -u "siteadmin:$ADMIN_PASSWORD" -H 'Content-Type: application/json' -X POST \
  --data '{"name":"probe","scopes":["all"]}' "$FORGE/api/v1/users/siteadmin/tokens" | jq -r .sha1)"
must POST /orgs "{\"username\":\"$ORG\",\"visibility\":\"public\"}"
must POST "/orgs/$ORG/repos" "{\"name\":\"$REPO\",\"auto_init\":true,\"default_branch\":\"main\",\"private\":false}"

# ── le runner : act_runner en mode hôte, enregistré sur la forge du job ─────────────────────────
BIN="$W/act_runner"
URL="https://dl.gitea.com/act_runner/$RUNNER_VERSION/act_runner-$RUNNER_VERSION-linux-amd64"
curl -fsSL -o "$BIN" "$URL"
want="$(curl -fsSL "$URL.sha256" | cut -d' ' -f1)"
got="$(sha256sum "$BIN" | cut -d' ' -f1)"
[[ -n "$want" && "$want" == "$got" ]] || { echo "ÉCHEC: act_runner $RUNNER_VERSION, somme $got ≠ publiée $want" >&2; exit 1; }
chmod +x "$BIN"
R="$W/rootfs"
RTOKEN="$(chroot --userspec=1000:1000 "$R" /usr/bin/env -i HOME=/var/lib/gitea USER=git GITEA_WORK_DIR=/var/lib/gitea PATH=/usr/local/bin:/usr/bin:/bin \
  /usr/local/bin/gitea actions generate-runner-token --config /etc/gitea/app.ini 2>/dev/null | tail -1)"
mkdir -p "$W/runner"
(cd "$W/runner" && "$BIN" register --no-interactive --instance "$FORGE" --token "$RTOKEN" --name probe --labels probe-host:host >/dev/null)
(cd "$W/runner" && exec "$BIN" daemon >"$W/runner.log" 2>&1) &
echo "runner : act_runner $RUNNER_VERSION (sha256 $got), label probe-host:host"

# ── le gabarit, adapté au banc ──────────────────────────────────────────────────────────────────
python3 -I - "$TEMPLATE" "$W/ci.yml" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
def once(old, new):
    global s
    if s.count(old) != 1:
        sys.exit("ÉCHEC: motif du gabarit absent ou multiple : %r" % old)
    s = s.replace(old, new)
once('    - cron: "17 2 * * *"\n', '    - cron: "* * * * *"\n')
once("    runs-on: shell\n    container: catthehacker/ubuntu:act-latest\n", "    runs-on: probe-host\n")
s = s.replace("${CI_STANCE}", "banc du ticket 219")
once('          echo "⚠ Ce vert ne prouve RIEN du code."\n',
     '          echo "⚠ Ce vert ne prouve RIEN du code."\n'
     '          echo "BANC: la suite du banc joue sur ${GITHUB_SHA}"\n'
     '          if [ -e ROUGE ]; then echo "BANC: ROUGE posé, la suite échoue"; exit 1; fi\n')
open(dst, "w", encoding="utf-8").write(s)
PY
echo "MESURE|gabarit|$(sha256sum "$TEMPLATE" | cut -c1-12)|banc=$(sha256sum "$W/ci.yml" | cut -c1-12)"
diff -u "$TEMPLATE" "$W/ci.yml" | sed 's/^/DIFF|/' || true

must POST "/repos/$ORG/$REPO/contents/.gitea/workflows/ci.yml" "{\"content\":\"$(b64 "$W/ci.yml")\",\"message\":\"ci du gabarit\",\"branch\":\"main\"}"
X="$(jq -r .commit.sha <<<"$BODY")"
echo "MESURE|commit-X|$X|le gabarit sur main"

# ── lecture ─────────────────────────────────────────────────────────────────────────────────────
declare -A SEEN
log_of() { # run → texte des logs de ses jobs
  local jobs id
  must GET "/repos/$ORG/$REPO/actions/runs/$1/jobs"
  jobs="$(jq -r '.jobs[].id' <<<"$BODY")"
  for id in $jobs; do
    curl -sS -H "Authorization: token $TOK" "$FORGE/api/v1/repos/$ORG/$REPO/actions/jobs/$id/logs" || true
  done
}
# Lit les runs terminés pas encore vus, imprime une ligne RUN par run, et rend le nombre de runs
# `schedule` terminés sur le commit $1.
report() {
  local id hs ev st cc log decision why played
  must GET "/repos/$ORG/$REPO/actions/runs?branch=main&limit=50"
  while IFS='|' read -r id hs ev st cc; do
    [[ -n "$id" && "$st" == completed && -z "${SEEN[$id]:-}" ]] || continue
    SEEN[$id]=1
    log="$(log_of "$id")"
    if grep -q "Déjà vert : " <<<"$log"; then decision=saute; else decision=joue; fi
    why="$(grep -Eo 'Déjà vert.*' <<<"$log" | head -1 | tr -d '\r' | cut -c1-260)"
    played="$(grep -c 'BANC: la suite du banc joue' <<<"$log" || true)"
    echo "RUN|$id|${hs:0:12}|$ev|$cc|$decision|suite_jouée=$played|$why"
    printf '%s\n' "$log" >"$W/run-$id.log"
  done < <(jq -r '.workflow_runs | sort_by(.id)[] | "\(.id)|\(.head_sha)|\(.event)|\(.status)|\(.conclusion // "-")"' <<<"$BODY")
}
count_on() { # commit → runs `schedule` terminés sur lui
  must GET "/repos/$ORG/$REPO/actions/runs?branch=main&limit=50"
  jq --arg s "$1" '[.workflow_runs[] | select(.head_sha==$s and .event=="schedule" and .status=="completed")] | length' <<<"$BODY"
}
await_runs() { # commit nombre → attend autant de runs `schedule` terminés sur ce commit (12 min)
  for _ in $(seq 1 144); do
    report "$1"
    [[ "$(count_on "$1")" -ge "$2" ]] && return 0
    sleep 5
  done
  echo "ÉCHEC: moins de $2 run(s) schedule terminé(s) sur $1 en 12 min" >&2
  must GET "/repos/$ORG/$REPO/actions/runs?limit=50"
  jq -c '[.workflow_runs[] | {id, event, status, conclusion, head_sha}]' <<<"$BODY" >&2
  tail -40 "$W/runner.log" >&2 || true
  exit 1
}
last_finished() { # le verdict que lit MainCiWatch : le dernier run terminé de ci.yml sur main
  must GET "/repos/$ORG/$REPO/actions/runs?branch=main&limit=50"
  jq -r '[.workflow_runs[] | select(.status=="completed" and ((.path | split("@")[0] | split("/") | last) == "ci.yml"))] | max_by(.id) | "\(.id)|\(.head_sha[0:12])|\(.event)|\(.conclusion)"' <<<"$BODY"
}

# ── A — commit vert : un run qui joue, puis des runs qui ne rejouent pas ──────────────────────
echo "=== A : $X, vert"
await_runs "$X" 3
echo "MESURE|A-verdict-lu|$(last_finished)"

# ── B — commit rouge : chaque run rejoue la suite ─────────────────────────────────────────────
echo "=== B : ROUGE posé"
must POST "/repos/$ORG/$REPO/contents/ROUGE" "{\"content\":\"$(printf rouge | base64 -w0)\",\"message\":\"rouge\",\"branch\":\"main\"}"
Y="$(jq -r .commit.sha <<<"$BODY")"
echo "MESURE|commit-Y|$Y|ROUGE sur main"
await_runs "$Y" 3
echo "MESURE|B-verdict-lu|$(last_finished)"

# ── C — commit corrigé : la suite rejoue, puis le vert acquis ne rejoue plus ─────────────────
echo "=== C : ROUGE retiré"
must GET "/repos/$ORG/$REPO/contents/ROUGE?ref=main"
BLOB="$(jq -r .sha <<<"$BODY")"
must DELETE "/repos/$ORG/$REPO/contents/ROUGE" "{\"sha\":\"$BLOB\",\"message\":\"vert\",\"branch\":\"main\"}"
Z="$(jq -r .commit.sha <<<"$BODY")"
echo "MESURE|commit-Z|$Z|ROUGE retiré"
await_runs "$Z" 3
echo "MESURE|C-verdict-lu|$(last_finished)"

# un merge sur main ne lance aucun run : aucun run d'un autre déclencheur que schedule
must GET "/repos/$ORG/$REPO/actions/runs?limit=50"
echo "MESURE|déclencheurs|$(jq -r '[.workflow_runs[].event] | group_by(.) | map("\(.[0])=\(length)") | join(",")' <<<"$BODY")"
for f in "$W"/run-*.log; do
  id="${f##*/run-}"; id="${id%.log}"
  grep -E "Déjà vert|BANC:" "$f" | head -3 | sed "s/^/LOG|$id|/" | cut -c1-300
done
echo "=== fin du banc"
