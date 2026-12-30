#!/usr/bin/env bats
# bats file_tags=integration
# témoins de la garde du cache apt des jobs (apt-cache-guard.sh) — le cache et l'amont simulés par deux serveurs HTTP locaux, la garde jouée entière

load ../refute

GARDE="$BATS_TEST_DIRNAME/../../docker/apt-cache-guard.sh"
DOUBLE="$BATS_TEST_DIRNAME/../support/forge_double.py"

# double_http <nom> — un serveur HTTP local sous $BATS_TEST_TMPDIR/<nom> : ses routes dans routes, ses
# requêtes dans requests.jsonl. Le cache reçoit les requêtes en proxy : leur chemin est l'URL entière.
double_http() {
  local d="$BATS_TEST_TMPDIR/$1" _
  mkdir -p "$d"; : > "$d/routes"; : > "$d/requests.jsonl"
  # fd 3 fermé : bats attend la fin de tout processus qui garde son descripteur
  python3 "$DOUBLE" "$d" 3>&- &
  echo $! >> "$BATS_TEST_TMPDIR/a-tuer"
  for _ in $(seq 1 50); do [[ -s "$d/port" ]] && break; sleep 0.1; done
  [[ -s "$d/port" ]] || { echo "double $1 : pas de port" >&2; return 1; }
}

setup() {
  : > "$BATS_TEST_TMPDIR/a-tuer"
  double_http cache
  double_http amont
  CACHE="http://127.0.0.1:$(cat "$BATS_TEST_TMPDIR/cache/port")"
  URL="http://127.0.0.1:$(cat "$BATS_TEST_TMPDIR/amont/port")/ubuntu/dists/noble/InRelease"
  # le cache simulé : chaque lancement note son pid, puis il vit jusqu'à ce qu'on l'arrête
  LANCEMENTS="$BATS_TEST_TMPDIR/lancements"; : > "$LANCEMENTS"
  FAUX_CACHE="$BATS_TEST_TMPDIR/faux-cache"
  printf '#!/usr/bin/env bash\necho "$$" >> %q\nexec sleep 300\n' "$LANCEMENTS" > "$FAUX_CACHE"
  chmod +x "$FAUX_CACHE"
  # docker espion : la garde ne touche ni au runner ni à son daemon — tout appel est noté
  BINDIR="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BINDIR"
  export DOCKER_APPELS="$BATS_TEST_TMPDIR/docker-appels"; : > "$DOCKER_APPELS"
  printf '#!/usr/bin/env bash\necho "$*" >> "$DOCKER_APPELS"\nexit 0\n' > "$BINDIR/docker"
  chmod +x "$BINDIR/docker"
  export PATH="$BINDIR:$PATH"
  SORTIE="$BATS_TEST_TMPDIR/garde.log"
  GARDE_PID=""
}

teardown() {
  [[ -z "$GARDE_PID" ]] || kill "$GARDE_PID" 2>/dev/null || true
  [[ -z "$GARDE_PID" ]] || wait "$GARDE_PID" 2>/dev/null || true
  local p
  while read -r p; do kill "$p" 2>/dev/null || true; done < <(cat "$BATS_TEST_TMPDIR/a-tuer" "$LANCEMENTS" 2>/dev/null)
}

# garde_en_fond [VAR=valeur…] — la garde du faux cache, un contrôle par seconde, en arrière-plan. Son
# répertoire de listes est absent : ces cas jouent les 5xx, et un apt-cacher-ng du poste n'y entre pas
# (les listes rangées : apt-cache-guard_lists.bats)
garde_en_fond() {
  env LCARS_APT_CACHE_RUNNER="lcars-runner (lcars-runner-act-1)" LCARS_APT_CACHE_GUARD_URLS="$URL" \
      LCARS_APT_CACHE_DIR="$BATS_TEST_TMPDIR/aucun-cache" \
      LCARS_APT_CACHE_PROXY="$CACHE" LCARS_APT_CACHE_GUARD_EVERY=1 LCARS_APT_CACHE_GUARD_TIMEOUT=2 \
      LCARS_APT_CACHE_GUARD_PAUSE=300 "$@" bash "$GARDE" "$FAUX_CACHE" > "$SORTIE" 2>&1 3>&- &
  GARDE_PID=$!
}

# attendre <description> <commande…> — jusqu'à 20 s que la commande réussisse
attendre() {
  local quoi="$1" _; shift
  for _ in $(seq 1 100); do "$@" && return 0; sleep 0.2; done
  echo "attendu en vain (20 s) : $quoi" >&2
  echo "--- sortie de la garde :" >&2; cat "$SORTIE" >&2
  return 1
}
lignes_au_moins() { [ "$(wc -l < "$2")" -ge "$1" ]; }
sortie_porte() { grep -qF -- "$1" "$SORTIE"; }
# un processus fini mais pas encore attendu par son parent reste un zombie : il compte pour mort
mort() { local s; s="$(ps -o stat= -p "$1" 2>/dev/null)" || return 0; [[ "$s" == Z* ]]; }
vivant() { refute mort "$1"; }
lancement() { sed -n "${1}p" "$LANCEMENTS"; }

# ⚖ 2026-11-10 : le cache a répondu 500 aux InRelease d'Ubuntu pendant 9 h 30, que l'amont servait en
# direct, conteneur `Up` ; `docker restart` l'a levé. Rien ne passait de lui-même sur le runner : la
# garde est le processus 1 du conteneur du cache, elle se déclenche seule, à chaque contrôle.
@test "cache en erreur (5xx, l'amont sert en direct) : relancé par sa garde sans humain, une trace qui nomme runner, requête et codes, le runner intact" {
  # le déclencheur : la garde est le processus 1 de l'image du cache, et apt-cacher-ng son enfant
  grep -qxF 'COPY apt-cache-guard.sh /usr/local/lib/lcars/apt-cache-guard.sh' "$BATS_TEST_DIRNAME/../../docker/apt-cache.Dockerfile"
  grep -qxF 'CMD ["bash", "/usr/local/lib/lcars/apt-cache-guard.sh", "/usr/sbin/apt-cacher-ng", "-c", "/etc/apt-cacher-ng", "ForeGround=1"]' "$BATS_TEST_DIRNAME/../../docker/apt-cache.Dockerfile"
  echo "GET http://* 500 Remote or cache error" > "$BATS_TEST_TMPDIR/cache/routes"
  echo "GET /ubuntu/* 200 InRelease" > "$BATS_TEST_TMPDIR/amont/routes"
  garde_en_fond
  attendre "la relance" sortie_porte "cache relancé"
  # la trace : la date, le runner, la requête en échec, le code du cache et celui de l'amont
  grep -qE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z lcars-apt-cache, runner lcars-runner \(lcars-runner-act-1\) : GET $URL → 500 par le cache, 200 en direct — cache relancé\$" "$SORTIE"
  # la détection : la requête est passée par le cache, en proxy, puis par l'amont en direct
  grep -qF "\"path\": \"$URL\"" "$BATS_TEST_TMPDIR/cache/requests.jsonl"
  grep -qF '"path": "/ubuntu/dists/noble/InRelease"' "$BATS_TEST_TMPDIR/amont/requests.jsonl"
  # la remise en service : le cache d'avant arrêté, un cache neuf lancé
  attendre "le second lancement" lignes_au_moins 2 "$LANCEMENTS"
  attendre "l'arrêt du premier cache" mort "$(lancement 1)"
  # le runner intact : ni recréé, ni réenrôlé, ni resemé — la garde ne parle à aucun docker
  [ ! -s "$DOCKER_APPELS" ]
}

@test "cache en erreur encore après sa relance : arrêté, son port fermé — l'apt des jobs va en direct ; une trace qui le dit" {
  echo "GET http://* 500 Remote or cache error" > "$BATS_TEST_TMPDIR/cache/routes"
  echo "GET /ubuntu/* 200 InRelease" > "$BATS_TEST_TMPDIR/amont/routes"
  garde_en_fond
  attendre "l'arrêt" sortie_porte "cache arrêté"
  grep -qE " : GET $URL → 500 par le cache, 200 en direct — en faute encore après sa relance : cache arrêté, l'apt des jobs va en direct ; relancé dans 300 s\$" "$SORTIE"
  # contourné : plus aucun cache vivant, la garde vivante, qui le relancera après sa pause
  [ "$(wc -l < "$LANCEMENTS")" -eq 2 ]
  attendre "l'arrêt du cache relancé" mort "$(lancement 2)"
  vivant "$GARDE_PID"
  [ ! -s "$DOCKER_APPELS" ]
}

@test "cache sain (200) : rien n'est relancé ni contourné, rien n'est écrit" {
  echo "GET http://* 200 InRelease" > "$BATS_TEST_TMPDIR/cache/routes"
  echo "GET /ubuntu/* 200 InRelease" > "$BATS_TEST_TMPDIR/amont/routes"
  garde_en_fond
  attendre "trois contrôles" lignes_au_moins 3 "$BATS_TEST_TMPDIR/cache/requests.jsonl"
  [ "$(wc -l < "$LANCEMENTS")" -eq 1 ]
  vivant "$(lancement 1)"
  [ ! -s "$SORTIE" ]
  # un cache qui répond ne fait pas consulter l'amont
  [ ! -s "$BATS_TEST_TMPDIR/amont/requests.jsonl" ]
  [ ! -s "$DOCKER_APPELS" ]
}

@test "amont en panne (le cache et le direct échouent) : le cache n'est pas relancé, une seule ligne le dit" {
  echo "GET http://* 500 Remote or cache error" > "$BATS_TEST_TMPDIR/cache/routes"
  echo "GET /ubuntu/* 503 Service Unavailable" > "$BATS_TEST_TMPDIR/amont/routes"
  garde_en_fond
  attendre "trois contrôles en direct" lignes_au_moins 3 "$BATS_TEST_TMPDIR/amont/requests.jsonl"
  [ "$(wc -l < "$LANCEMENTS")" -eq 1 ]
  vivant "$(lancement 1)"
  refute grep -qE 'relancé|arrêté' "$SORTIE"
  # dit une fois, pas à chaque contrôle
  [ "$(wc -l < "$SORTIE")" -eq 1 ]
  grep -qF "GET $URL → 500 par le cache, 503 en direct — l'amont échoue aussi, le cache n'est pas en cause : gardé" "$SORTIE"
  [ ! -s "$DOCKER_APPELS" ]
}

@test "un cache qui accepte la connexion sans répondre ne suspend pas la garde : chaque contrôle est borné" {
  local muet="$BATS_TEST_TMPDIR/muet" _
  mkdir -p "$muet"
  # accepte chaque connexion, la garde ouverte, et ne répond jamais
  python3 -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0)); s.listen(64)
open(sys.argv[1] + "/port", "w").write(str(s.getsockname()[1]))
gardees = []
while True:
    c, _ = s.accept(); gardees.append(c)
    open(sys.argv[1] + "/connexions", "a").write("c\n")
' "$muet" 3>&- &
  echo $! >> "$BATS_TEST_TMPDIR/a-tuer"
  for _ in $(seq 1 50); do [[ -s "$muet/port" ]] && break; sleep 0.1; done
  : > "$muet/connexions"
  garde_en_fond LCARS_APT_CACHE_PROXY="http://127.0.0.1:$(cat "$muet/port")" LCARS_APT_CACHE_GUARD_TIMEOUT=1
  attendre "trois contrôles bornés" lignes_au_moins 3 "$muet/connexions"
  # sans réponse n'est pas une erreur 5xx : le cache n'est pas relancé
  [ "$(wc -l < "$LANCEMENTS")" -eq 1 ]
  refute grep -q 'relancé' "$SORTIE"
}

@test "un cache qui meurt de lui-même fait sortir la garde avec son code : docker relance le conteneur (--restart unless-stopped)" {
  printf '#!/usr/bin/env bash\necho "$$" >> %q\nsleep 0.5\nexit 3\n' "$LANCEMENTS" > "$FAUX_CACHE"
  run env LCARS_APT_CACHE_GUARD_EVERY=60 timeout 20 bash "$GARDE" "$FAUX_CACHE" 3>&-
  [ "$status" -eq 3 ]
  [[ "$output" == *"le cache s'est arrêté de lui-même (code 3)"* ]]
}

@test "docker stop (SIGTERM) : la garde arrête le cache et sort aussitôt" {
  echo "GET http://* 200 InRelease" > "$BATS_TEST_TMPDIR/cache/routes"
  garde_en_fond LCARS_APT_CACHE_GUARD_EVERY=60
  attendre "le lancement" lignes_au_moins 1 "$LANCEMENTS"
  kill -TERM "$GARDE_PID"
  attendre "la sortie de la garde" mort "$GARDE_PID"
  attendre "l'arrêt du cache" mort "$(lancement 1)"
  local rc=0; wait "$GARDE_PID" || rc=$?
  GARDE_PID=""
  [ "$rc" -eq 0 ]
}
