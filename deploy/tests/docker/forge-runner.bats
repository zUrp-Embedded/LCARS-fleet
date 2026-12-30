#!/usr/bin/env bats
# bats file_tags=integration
# témoins de forge-runner.sh au-delà des labels — jetons par fichier, forge HTTP locale, environnement de compose, compose relu, semis du daemon embarqué, verdicts

load ../refute
load ../support/decor
load ../support/compose

# un PATH qui porte tout celui de la machine sauf python3 : forge-runner lit la forge par jq
setup_file() {
  local d="$BATS_FILE_TMPDIR/sans-python3" dir f n
  local -A vu=()
  local -a dirs liens=()
  mkdir -p "$d"
  IFS=: read -ra dirs <<<"$PATH"
  for dir in "${dirs[@]}"; do
    for f in "$dir"/*; do
      n="${f##*/}"
      [[ -f "$f" && -x "$f" && -z "${vu[$n]:-}" ]] || continue
      case "$n" in python3|python3.*) continue ;; esac
      vu[$n]=1; liens+=("$f")
    done
  done
  ln -s -t "$d" "${liens[@]}"
  export SANS_PYTHON3="$d"
}

setup() {
  decor_pose
  # un arbre dont les constantes portent des valeurs que rien d'autre n'écrit
  local vrai="$BATS_TEST_DIRNAME/../.."
  ARBRE="$BATS_TEST_TMPDIR/arbre"
  mkdir -p "$ARBRE/deploy/docker" "$ARBRE/deploy/lib"
  cp "$vrai/docker/forge-runner.sh" "$vrai/docker/runner-compose.yml" "$vrai/docker/runner-compose.bench.yml" "$vrai/docker/runner-network.yml" "$vrai/docker/apt-cache.Dockerfile" "$vrai/docker/apt-cache-guard.sh" "$ARBRE/deploy/docker/"
  cp "$vrai/lib/provision-lib.sh" "$vrai/lib/docker-endpoint.sh" "$ARBRE/deploy/lib/"
  # ⚖ décision 3 : les faits du produit ne sont pas dans cet arbre — on les lui NOMME.
  export PROV_PRODUCT_FACTS_FILE="$vrai/../runtime/etc/facts.env"
  # ⚖ phase 6 : la lib SOURCE les primitives du produit, que ce bac à sable ne copie pas
  export PROV_PRIMITIVES_SH="$vrai/../runtime/services/lib/primitives.sh"
  CONSTANTES="$ARBRE/deploy/installer-constants.env"
  { grep -vE '^(PROV_FORGE_INTERNAL_URL|PROV_RUNNER_LABELS)=' "$vrai/installer-constants.env"
    printf '%s\n' PROV_FORGE_INTERNAL_URL=http://forge-temoin:3000 PROV_RUNNER_LABELS=shell:docker://alpine:temoin
  } > "$CONSTANTES"
  SRC="$ARBRE/deploy/docker/forge-runner.sh"

  forge_double_start
  FORGE_API="$FORGE_DOUBLE_URL/api/v1"

  BINDIR="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BINDIR"
  export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  export UP_RC="$BATS_TEST_TMPDIR/up_rc";   echo 0 > "$UP_RC"
  export DIND_OUT="$BATS_TEST_TMPDIR/dind"; echo "27.0.0" > "$DIND_OUT"
  export DIND_CHARGE="$BATS_TEST_TMPDIR/dind-charge"
  # les images des labels absentes du daemon de la machine, de celui du runner, et que nul registre ne
  # rend : un tirage réussi retire l'image de la liste de son daemon
  export HOTE_ABSENTES="$BATS_TEST_TMPDIR/hote-absentes" DIND_ABSENTES="$BATS_TEST_TMPDIR/dind-absentes"
  export INTIRABLES="$BATS_TEST_TMPDIR/intirables"
  : > "$HOTE_ABSENTES"; : > "$DIND_ABSENTES"; : > "$INTIRABLES"
  # le cache apt du daemon embarqué : ce que `docker inspect` en rend, son image bâtie ou non, la sonde
  export CACHE_ETAT="$BATS_TEST_TMPDIR/cache-etat" CACHE_IMAGE="$BATS_TEST_TMPDIR/cache-image"
  export CACHE_RECETTE="$BATS_TEST_TMPDIR/cache-recette" SONDE_RC="$BATS_TEST_TMPDIR/sonde-rc"; echo 0 > "$SONDE_RC"
  # l'id que le runner écrit en s'enregistrant ; vide, il ne s'enregistre pas
  export RUNNER_ID="$BATS_TEST_TMPDIR/runner-id"; echo 7 > "$RUNNER_ID"
  # le compose de la pose est relu par compose lui-même, sans daemon, et son rendu JSON gardé ;
  # l'environnement qu'il reçoit est noté, et l'arbre de TMPDIR listé au même instant ; ce que docker cp
  # dépose dans le conteneur est détaré sous PORTE
  export RENDU="$BATS_TEST_TMPDIR/rendu.json" NO_DAEMON="unix://$BATS_TEST_TMPDIR/aucun-daemon.sock"
  export PORTE="$BATS_TEST_TMPDIR/porte-du-conteneur"; mkdir -p "$PORTE"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$TMPDIR"
  REAL_DOCKER="$(command -v docker)"; REAL_CURL="$(command -v curl)"
  export REAL_DOCKER REAL_CURL

  cat > "$BINDIR/dockerstub" <<'EOF'
#!/usr/bin/env bash
echo "DOCKER:$*" >> "$CALLS"
env | grep -E '^LCARS_(FORGE_URL|RUNNER_[A-Z_]+)=' | sort | sed 's/^/ENV:/' >> "$CALLS"
# tire <liste des absentes de ce daemon> <image>
tire() {
  ! grep -qxF "$2" "$INTIRABLES" || exit 1
  { grep -vxF "$2" "$1" || true; } > "$1.n"; mv "$1.n" "$1"; exit 0
}
case "$*" in
  "image inspect "*)                    grep -qxF "${@: -1}" "$HOTE_ABSENTES" && exit 1; exit 0 ;;
  "pull "*)                             tire "$HOTE_ABSENTES" "${@: -1}" ;;
  "exec "*" docker pull "*)             tire "$DIND_ABSENTES" "${@: -1}" ;;
  "compose version --short")            [[ -n "${COMPOSE_VERSION:-}" ]] && echo "$COMPOSE_VERSION"; exit 0 ;;
  # la mémoire de la machine du daemon, en octets ; HOTE_MEMOIRE vide : le daemon ne la rend pas
  "info --format {{.MemTotal}}")        [[ -n "${HOTE_MEMOIRE-24910000000}" ]] && echo "${HOTE_MEMOIRE-24910000000}"; exit 0 ;;
  "compose "*" create")
    grep -rl 'REG-' "$TMPDIR" 2>/dev/null | sed 's/^/FICHIER-A-JETON:/' >> "$CALLS"
    DOCKER_HOST="$NO_DAEMON" "$REAL_DOCKER" "${@:1:$#-1}" config --format json > "$RENDU" 2>&1
    exit "$(cat "$UP_RC")" ;;
  "compose "*" ps -aq act")             echo cid-du-runner; exit 0 ;;
  "compose "*" ps -q act")              echo cid-du-runner; exit 0 ;;
  "cp - cid-du-runner:/data")
    cat > "$PORTE.tar"
    tar -tvf "$PORTE.tar" --numeric-owner > "$PORTE.liste"
    tar -xf "$PORTE.tar" -C "$PORTE"; exit 0 ;;
  "cp - cid-du-runner:/home/rootless")
    cat > "$PORTE-home.tar"
    tar -tvf "$PORTE-home.tar" --numeric-owner > "$PORTE-home.liste"; exit 0 ;;
  "exec cid-du-runner cat /data/.runner") [[ -s "$RUNNER_ID" ]] || exit 1; printf '{"id":%s,"token":"secret-du-runner"}\n' "$(cat "$RUNNER_ID")"; exit 0 ;;
  "exec "*" docker version "*)          cat "$DIND_OUT"; exit 0 ;;
  "exec -i "*" docker load")            : > "$DIND_CHARGE"; exit 0 ;;
  "exec "*" docker inspect -f "*" lcars-apt-cache") cat "$CACHE_ETAT" 2>/dev/null; exit 0 ;;
  "exec "*" docker image inspect -f "*" lcars/apt-cache:"*) [[ -e "$CACHE_IMAGE" ]] && echo sha256:cache; exit 0 ;;
  "exec -i "*" docker build "*)         cat > "$CACHE_RECETTE"; : > "$CACHE_IMAGE"; exit 0 ;;
  "exec "*" docker run --rm "*)         exit "$(cat "$SONDE_RC")" ;;
  # outil-local:9 n'est dans le daemon du runner qu'une fois chargée depuis la machine
  "exec "*" docker image inspect "*)
    ! grep -qxF "${@: -1}" "$DIND_ABSENTES" || exit 0
    [[ " $* " != *" outil-local:9 "* || -e "$DIND_CHARGE" ]] || exit 0; echo sha256:abc; exit 0 ;;
esac
exit 0
EOF
  cat > "$BINDIR/curl" <<'EOF'
#!/usr/bin/env bash
echo "CURL-ARGV:$*" >> "$CALLS"
exec "$REAL_CURL" "$@"
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$BINDIR/sleep"
  chmod 0755 "$BINDIR/dockerstub" "$BINDIR/curl" "$BINDIR/sleep"
  export PATH="$BINDIR:$DECOR_BIN:$SANS_PYTHON3" DOCKER_BIN=dockerstub
  unset LCARS_RUNNER_LABELS

  ADMIN="$BATS_TEST_TMPDIR/admin.token"; printf 'ADMIN-TOK\n' > "$ADMIN"
  REGF="$BATS_TEST_TMPDIR/reg.token"; printf 'REG-FILE\n' > "$REGF"
}

teardown() { forge_double_stop; }

# une route posée par un cas passe devant : la première qui répond sert ; la forge liste un runner
# d'avant hors ligne, et celui que cette pose enregistre (id 7)
routes_nominales() {
  forge_route POST /api/v1/admin/actions/runners/registration-token 200 '{"token":"REG-API"}'
  forge_route GET /api/v1/admin/actions/runners 200 '{"runners":[{"id":1,"status":"offline"},{"id":7}]}'
}

run_runner() {
  run bash "$SRC" --forge-api "$FORGE_API" --admin-token-file "$ADMIN" \
      --network bt-forge_default --project bt-runner --labels "shell:docker://alpine:3.20" "$@"
}

# Relecture hostile, 2026-10-03 : `configs: content` (la capacité du runner) date de compose 2.23.1.
@test "un compose trop ancien pour la config en ligne est refusé avant toute pose, version nommée" {
  routes_nominales
  COMPOSE_VERSION=v2.20.3 run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"docker compose 2.20.3"*"2.23.1"* ]]
  refute grep -q '^DOCKER:compose .* create$' "$CALLS"
}

@test "un compose assez récent passe le contrôle de version" {
  routes_nominales
  COMPOSE_VERSION=2.23.1 run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "un jeton en argv n'est plus accepté : --admin-token et --reg-token sont des options inconnues" {
  run bash "$SRC" --forge-api "$FORGE_API" --admin-token ADMIN-TOK --network n --project p
  [ "$status" -eq 1 ]
  [[ "$output" == *"option inconnue : --admin-token"* ]]
  run_runner --reg-token REG
  [ "$status" -eq 1 ]
  [[ "$output" == *"option inconnue : --reg-token"* ]]
  refute grep -q '^DOCKER:.* up ' "$CALLS"
}

@test "un fichier de jeton admin vide est un refus d'arguments" {
  : > "$ADMIN"
  run_runner
  [ "$status" -eq 1 ]
  [[ "$output" == *"--admin-token-file (non vide) requis"* ]]
}

@test "--reg-token-file : aucun appel à l'API d'enregistrement ; le jeton entre dans le volume du runner, 0600 au compte de l'image, ni dans l'environnement de compose ni dans le conteneur rendu" {
  routes_nominales
  run_runner --reg-token-file "$REGF"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"jeton d'enregistrement fourni (--reg-token-file)"* ]]
  forge_requests '.path' | refute_out 'registration-token'
  [ "$(cat "$PORTE/.jeton-enregistrement")" = REG-FILE ]
  grep -qE '^-rw------- 1000/1000 +8 .* \.jeton-enregistrement$' "$PORTE.liste" || { cat "$PORTE.liste"; return 1; }
  [ "$(jq -r '.services.act.environment.GITEA_RUNNER_REGISTRATION_TOKEN_FILE' "$RENDU")" = /data/.jeton-enregistrement ]
  refute grep -q 'REG-FILE' "$RENDU"
  grep -E '^(ENV|DOCKER):' "$CALLS" | refute_out 'REG-FILE|ADMIN-TOK'
  refute grep -q '^FICHIER-A-JETON:' "$CALLS"
}

@test "le jeton d'enregistrement se retire du volume du runner dès que son enregistrement est lu, après le démarrage" {
  routes_nominales
  run_runner --reg-token-file "$REGF"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local depot demarre retrait
  depot="$(grep -n '^DOCKER:cp - cid-du-runner:/data$' "$CALLS" | cut -d: -f1)"
  demarre="$(grep -n '^DOCKER:compose .* start$' "$CALLS" | cut -d: -f1)"
  retrait="$(grep -n '^DOCKER:exec cid-du-runner rm -f /data/.jeton-enregistrement$' "$CALLS" | cut -d: -f1)"
  [ -n "$depot" ]
  [ -n "$retrait" ]
  [ "$depot" -lt "$demarre" ]
  [ "$demarre" -lt "$retrait" ]
}

@test "sans fichier de jeton d'enregistrement : la forge le mint sur le jeton admin reçu en en-tête, et jq le lit" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(forge_requests 'select(.path == "/api/v1/admin/actions/runners/registration-token") | [.method, .auth]')" = '["POST","token ADMIN-TOK"]' ]
  [ "$(cat "$PORTE/.jeton-enregistrement")" = REG-API ]
  grep '^CURL-ARGV:' "$CALLS" | refute_out 'ADMIN-TOK'
}

@test "sans --instance-url, le runner vise l'adresse interne de la forge écrite dans les constantes" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'ENV:LCARS_FORGE_URL=http://forge-temoin:3000' "$CALLS"
}

@test "le runner se retire puis se pose, chaque fois par un compose qui lit les constantes de l'installeur" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^DOCKER:compose .* -p bt-runner down -v$' "$CALLS"
  grep -q '^DOCKER:compose .* -p bt-runner create$' "$CALLS"
  grep -q '^DOCKER:compose .* -p bt-runner start$' "$CALLS"
  local f
  for f in $(grep -oE '^DOCKER:compose --env-file [^ ]+' "$CALLS" | cut -d' ' -f3); do
    [ "$(readlink -f "$f")" = "$CONSTANTES" ]
  done
}

@test "la pose se relit par compose : adresse de --instance-url, réseau externe de la forge, la config du runner déclarée, aucune copiée" {
  compose_requis
  routes_nominales
  run_runner --instance-url http://host.docker.internal:21000
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.act.environment.GITEA_INSTANCE_URL' "$RENDU")" = http://host.docker.internal:21000 ] || { cat "$RENDU"; return 1; }
  [ "$(jq -c '.networks.default | [.name, .external]' "$RENDU")" = '["bt-forge_default",true]' ]
  # la config du runner est celle que le compose déclare (`configs:`), jamais un fichier copié
  [ "$(jq -r '.services.act.environment.CONFIG_FILE // "absent"' "$RENDU")" \
    = "$(jq -r '.services.act.configs[] | select(.source == "runner") | .target' "$RENDU")" ]
  # deux copies vers le conteneur : le jeton d'enregistrement, et la config du daemon embarqué
  [ "$(grep -c '^DOCKER:cp ' "$CALLS")" -eq 2 ]
  [ "$(tar -tf "$PORTE.tar")" = .jeton-enregistrement ]
}

# Le daemon embarqué puisait dans les mêmes pools que celui de la machine : le réseau d'un job
# (172.18.0.0/16) recouvrait celui de la forge, et l'adresse du cache désignait le job lui-même (beta).
@test "le daemon embarqué prend ses réseaux hors des pools par défaut, config posée au compte de l'image avant le démarrage" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # tout au compte de l'image : un .config à root, le daemon rootless ne le lirait pas
  [ "$(awk '{print $2}' "$PORTE-home.liste" | sort -u)" = 1000/1000 ] || { cat "$PORTE-home.liste"; return 1; }
  grep -qE '^-.* \.config/docker/daemon\.json$' "$PORTE-home.liste" || { cat "$PORTE-home.liste"; return 1; }
  mkdir -p "$PORTE-home"; tar -xf "$PORTE-home.tar" -C "$PORTE-home"
  [ "$(jq -c '."default-address-pools"' "$PORTE-home/.config/docker/daemon.json")" = '[{"base":"198.18.0.0/16","size":24}]' ]
  local copie demarrage
  copie="$(grep -n '^DOCKER:cp - cid-du-runner:/home/rootless$' "$CALLS" | cut -d: -f1)"
  demarrage="$(grep -n '^DOCKER:compose .* start$' "$CALLS" | cut -d: -f1)"
  [ -n "$copie" ]
  [ -n "$demarrage" ]
  [ "$copie" -lt "$demarrage" ]
}

@test "--bench : la surcouche de banc marque le runner et ses volumes ; sans lui, aucun label, même sous un LCARS_BENCH_BASE de l'environnement" {
  compose_requis
  routes_nominales
  run_runner --bench bt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '[.services.act.labels["lcars.bench"]] + [.volumes[].labels["lcars.bench"]]' "$RENDU")" = '["bt","bt","bt","bt"]' ] || { cat "$RENDU"; return 1; }
  grep -q '^DOCKER:compose .* -f [^ ]*/runner-compose.bench.yml -p bt-runner down -v$' "$CALLS"
  : > "$CALLS"
  LCARS_BENCH_BASE=bt run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '[.services.act.labels, (.volumes[] | .labels)] | map(select(. != null))' "$RENDU")" = '[]' ] || { cat "$RENDU"; return 1; }
  refute grep -q 'runner-compose.bench.yml' "$CALLS"
}

# Le volume est monté sur le HOME, qui existe dans l'image : docker le peuple avec son propriétaire.
# Monté sur `.cache/actcache` (absent de l'image), il naissait à root et le runner v4 mourait sur
# « mkdir /home/rootless/.cache/act: permission denied » (banc 2003).
@test "le home du runner (cache des jobs, actions téléchargées) vit sur un volume nommé, monté sur le home" {
  compose_requis
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.act.volumes[] | select(.target == "/home/rootless") | "\(.type):\(.source)"' "$RENDU")" = volume:home ] \
    || { cat "$RENDU"; return 1; }
  # aucun montage sous .cache : il naîtrait à root
  [ "$(jq -r '[.services.act.volumes[] | select(.target | startswith("/home/rootless/.cache"))] | length' "$RENDU")" = 0 ]
}

# ⚖ 2026-11-21 : `latest` sous `pull_policy: always` aurait tiré à la pose suivante la 6.0.1, sortie la
# veille et jamais éprouvée. L'image est épinglée par digest ; un digest ne bouge pas, il se tire s'il manque.
@test "l'image du runner est épinglée par digest, et ne se tire que si elle manque : chaque pose pose la même version" {
  compose_requis
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(jq -r '.services.act.image' "$RENDU")" =~ ^gitea/runner:[0-9]+\.[0-9]+\.[0-9]+-dind-rootless@sha256:[0-9a-f]{64}$ ]] \
    || { cat "$RENDU"; return 1; }
  [ "$(jq -r '.services.act.pull_policy' "$RENDU")" = missing ] || { cat "$RENDU"; return 1; }
}

@test "sans --labels, compose rend les labels des constantes, et un LCARS_RUNNER_LABELS de l'environnement ne les remplace pas" {
  compose_requis
  routes_nominales
  LCARS_RUNNER_LABELS=shell:docker://alpine:environnement run bash "$SRC" --forge-api "$FORGE_API" --admin-token-file "$ADMIN" --network bt-forge_default --project bt-runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.act.environment.GITEA_RUNNER_LABELS' "$RENDU")" = shell:docker://alpine:temoin ] || { cat "$RENDU"; return 1; }
}

@test "--help rend l'usage et les codes de sortie, sans jeton ni appel à la forge ou au daemon" {
  run bash "$SRC" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"USAGE : forge-runner.sh --forge-api"*"--bench"*"EXIT"* ]]
  [ ! -s "$CALLS" ]
}

@test "--verify-repo et --accept-generic sont des options inconnues" {
  run_runner --verify-repo fleet/lcars
  [ "$status" -eq 1 ]
  [[ "$output" == *"option inconnue : --verify-repo"* ]]
  run_runner --accept-generic
  [ "$status" -eq 1 ]
  [[ "$output" == *"option inconnue : --accept-generic"* ]]
  refute grep -q '^DOCKER:compose' "$CALLS"
}

@test "la forge ne rend pas de jeton d'enregistrement : sortie 2, et rien n'est monté" {
  forge_route POST /api/v1/admin/actions/runners/registration-token 403 '{"message":"forbidden"}'
  run_runner
  [ "$status" -eq 2 ]
  [[ "$output" == *"pas rendu de jeton d'enregistrement"* ]]
  refute grep -q '^DOCKER:compose' "$CALLS"
}

@test "compose ne crée pas le runner : sortie 3, dite, et aucun jeton déposé" {
  routes_nominales
  echo 1 > "$UP_RC"
  run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"le runner ne se crée pas"* ]]
  refute grep -q '^DOCKER:cp ' "$CALLS"
}

@test "le daemon embarqué ne répond pas : sortie 3, et aucune image n'est semée" {
  routes_nominales
  : > "$DIND_OUT"
  run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"le daemon embarqué du runner ne rend rien"* ]]
  refute grep -q '^DOCKER:save' "$CALLS"
}

@test "le semis lit les images dans les labels reçus : chacune est demandée au daemon du runner, une absente y est chargée depuis la machine" {
  routes_nominales
  run bash "$SRC" --forge-api "$FORGE_API" --admin-token-file "$ADMIN" --network bt-forge_default --project bt-runner \
    --labels "shell:docker://alpine:3.20,outil:docker://outil-local:9,hote:host"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'DOCKER:exec cid-du-runner docker image inspect -f {{.Id}} alpine:3.20' "$CALLS"
  grep -qx 'DOCKER:exec cid-du-runner docker image inspect -f {{.Id}} outil-local:9' "$CALLS"
  grep -qx 'DOCKER:save outil-local:9' "$CALLS"
  refute grep -q '^DOCKER:save alpine' "$CALLS"
  [[ "$output" == *"image locale semée dans le daemon du runner : outil-local:9"* ]]
  # un label sans image docker:// n'est pas demandé
  refute grep -q 'inspect -f {{.Id}} hote' "$CALLS"
}

@test "la forge liste d'autres runners, pas celui-ci : sortie 3 qui nomme son id, après une liste lue sur le jeton admin" {
  forge_route GET /api/v1/admin/actions/runners 200 '{"runners":[{"id":1,"status":"offline"}]}'
  routes_nominales
  run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"la forge ne liste pas ce runner (id 7)"* ]]
  [ "$(forge_requests 'select(.path == "/api/v1/admin/actions/runners") | .auth' | sort -u)" = '"token ADMIN-TOK"' ]
}

@test "un runner qui ne s'enregistre pas n'écrit pas son état : sortie 3, et la liste de la forge n'est pas lue comme une preuve" {
  : > "$RUNNER_ID"
  routes_nominales
  run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"le runner ne s'est pas enregistré après 60 s (/data/.runner absent)"* ]]
  [[ "$output" != *"enregistré : la forge liste"* ]]
}

@test "la liste des runners refusée au jeton (403) : l'enregistrement lu est dit, non vérifié par la forge, sortie 0" {
  forge_route GET /api/v1/admin/actions/runners 403 '{"message":"forbidden"}'
  routes_nominales
  run_runner
  [ "$status" -eq 0 ]
  [[ "$output" == *"NON VÉRIFIÉ (HTTP 403"*"(id 7)"* ]]
}

# ⚖ capitaine, 2026-10-14 : la config du runner porte la capacité et les caches des jobs. Quand seule elle
# change, le runner est RECRÉÉ : un `down -v` viderait le magasin `dind` — les images des labels et les
# caches des jobs que cette config vient d'ajouter — et le run suivant re-téléchargerait tout.
@test "--reconfigure : le runner est recréé par compose, ni down -v, ni jeton d'enregistrement, ni copie" {
  routes_nominales
  run_runner --reconfigure
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^DOCKER:compose .* -p bt-runner up -d --no-deps --force-recreate act$' "$CALLS"
  refute grep -q -- ' down -v$' "$CALLS"
  refute grep -q '^DOCKER:compose .* create$' "$CALLS"
  refute grep -q '^DOCKER:cp ' "$CALLS"
  forge_requests '.path' | refute_out 'registration-token'
  [[ "$output" == *"runner reconfiguré (projet bt-runner) — enregistrement, images et caches gardés"* ]]
  # la recréation repose aussi le cache : un runner d'avant le cache le reçoit dans le même geste
  grep -qE "^DOCKER:exec cid-du-runner docker run -d --name lcars-apt-cache .* $(image_du_cache)\$" "$CALLS"
  grep -qE '^DOCKER:exec cid-du-runner docker run --rm --network lcars-apt-cache-sonde ' "$CALLS"
  [[ "$output" == *"cache apt des jobs : en ligne"* ]]
}

# ⚖ capitaine, 2026-11-27 : ce qui est en cache ne se retélécharge pas. Le runner joue ses jobs sur son
# daemon embarqué, que --reconfigure garde : une image qui y est n'a rien à faire sur la machine. Les
# constantes nomment la même image pour deux labels (shell, ubuntu-latest) — d'où les labels doublés.
LABELS_DOUBLES="shell:docker://ubuntu-act:latest,dood:docker://docker:cli,ubuntu-latest:docker://ubuntu-act:latest"
tirages() { grep -cE "^DOCKER:(exec [^ ]+ docker )?pull .*$1\$" "$CALLS" || true; }

@test "--reconfigure : une image absente de la machine mais dans le daemon du runner ne se tire nulle part, lue avant la recréation" {
  routes_nominales
  echo ubuntu-act:latest > "$HOTE_ABSENTES"
  run_runner --labels "$LABELS_DOUBLES" --reconfigure
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -qE '^DOCKER:(exec [^ ]+ docker )?pull ' "$CALLS"
  [[ "$output" == *"présente dans le daemon du runner — gardée, pas de tirage : ubuntu-act:latest"* ]]
  [[ "$output" == *"runner reconfiguré (projet bt-runner)"* ]]
  # le runner en place est lu avant d'être recréé : un refus tomberait avant la recréation
  local lu recree
  lu="$(grep -nxF 'DOCKER:exec cid-du-runner docker image inspect -f {{.Id}} ubuntu-act:latest' "$CALLS" | head -n1 | cut -d: -f1)"
  recree="$(grep -n -- '--force-recreate act$' "$CALLS" | head -n1 | cut -d: -f1)"
  [[ -n "$lu" && -n "$recree" && "$lu" -lt "$recree" ]] || { cat "$CALLS"; return 1; }
}

@test "--reconfigure : une image sur la machine et dans le runner ne se tire pas, et le runner n'est pas lu avant sa recréation" {
  routes_nominales
  run_runner --labels "$LABELS_DOUBLES" --reconfigure
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -qE '^DOCKER:(exec [^ ]+ docker )?pull ' "$CALLS"
  local recree
  recree="$(grep -n -- '--force-recreate act$' "$CALLS" | head -n1 | cut -d: -f1)"
  head -n "$recree" "$CALLS" | refute_out 'exec cid-du-runner docker image inspect'
}

@test "--reconfigure : une image absente des deux daemons se tire une fois sur la machine, puis REFUS avant la recréation" {
  routes_nominales
  echo ubuntu-act:latest | tee "$HOTE_ABSENTES" "$DIND_ABSENTES" > "$INTIRABLES"
  run_runner --labels "$LABELS_DOUBLES" --reconfigure
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"REFUS : image(s) introuvable(s)"*"ubuntu-act:latest"* ]]
  [ "$(tirages ubuntu-act:latest)" -eq 1 ] || { cat "$CALLS"; return 1; }
  grep -qx 'DOCKER:pull -q ubuntu-act:latest' "$CALLS"
  refute grep -q -- '--force-recreate' "$CALLS"
}

@test "une image nommée par deux labels se tire au plus une fois par daemon : la machine, puis le runner neuf" {
  routes_nominales
  echo ubuntu-act:latest | tee "$HOTE_ABSENTES" > "$DIND_ABSENTES"
  run_runner --labels "$LABELS_DOUBLES"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -cx 'DOCKER:pull -q ubuntu-act:latest' "$CALLS")" -eq 1 ] || { cat "$CALLS"; return 1; }
  [ "$(grep -cx 'DOCKER:exec cid-du-runner docker pull -q ubuntu-act:latest' "$CALLS")" -eq 1 ] || { cat "$CALLS"; return 1; }
}

# un enregistrement neuf vide le magasin du runner (`down -v`) : ce qu'il y avait ne compte pas
@test "un enregistrement neuf ne lit pas le runner d'avant : une image absente de la machine s'y tire, comme avant" {
  routes_nominales
  echo ubuntu-act:latest > "$HOTE_ABSENTES"
  run_runner --labels "$LABELS_DOUBLES"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"tentative de tirage : ubuntu-act:latest"* ]]
  grep -qx 'DOCKER:pull -q ubuntu-act:latest' "$CALLS"
  local pose
  pose="$(grep -n -- ' down -v$' "$CALLS" | head -n1 | cut -d: -f1)"
  [[ -n "$pose" ]] || { cat "$CALLS"; return 1; }
  head -n "$pose" "$CALLS" | refute_out 'exec cid-du-runner docker image inspect'
}

# ⚖ 2026-10-22 (relecture hostile) : un cache mort sous une config conforme se repose seul — recréer le
# runner pour lui tuait son job en cours, et à chaque passe tant que le cache ne pouvait pas se poser.
@test "--apt-cache : le cache se repose dans le daemon du runner, qui n'est ni recréé, ni réenrôlé, ni resemé" {
  routes_nominales
  run_runner --apt-cache
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qE "^DOCKER:exec cid-du-runner docker run -d --name lcars-apt-cache .* $(image_du_cache)\$" "$CALLS"
  [[ "$output" == *"cache apt des jobs : en ligne"* ]]
  refute grep -q -- '--force-recreate' "$CALLS"
  refute grep -q -- ' down -v$' "$CALLS"
  refute grep -q '^DOCKER:compose .* create$' "$CALLS"
  refute grep -qE '^DOCKER:(pull|save|exec cid-du-runner docker (pull|load))' "$CALLS"
  forge_requests '.path' | refute_out 'registration-token'
}

@test "--apt-cache et --reconfigure ensemble : refus d'arguments" {
  run_runner --apt-cache --reconfigure
  [ "$status" -eq 1 ]
  [[ "$output" == *"--reconfigure ou --apt-cache, pas les deux"* ]]
}


# ⚖ capitaine, 2026-10-15 : le runner des images est un second runner de la même forge — son nom le
# distingue, et il porte une limite de cœurs ; celui du code garde son nom et n'en porte aucune.
@test "--name et --cpus : le nom sur la forge et l'hôte du runner, la limite de cœurs ; sans eux, lcars-runner et aucune limite" {
  compose_requis
  routes_nominales
  run_runner --name lcars-runner-images --cpus 8
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '[.services.act.environment.GITEA_RUNNER_NAME, .services.act.hostname, (.services.act.cpus | tostring)] | join(" ")' "$RENDU")" \
    = "lcars-runner-images lcars-runner-images 8" ] || { cat "$RENDU"; return 1; }
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '[.services.act.environment.GITEA_RUNNER_NAME, .services.act.hostname, (.services.act.cpus // "aucune" | tostring)] | join(" ")' "$RENDU")" \
    = "lcars-runner lcars-runner aucune" ] || { cat "$RENDU"; return 1; }
}

# ⚖ 2026-12-02 : le plafond de mémoire d'un runner n'est pas une constante de la machine où il a été
# écrit — LCARS s'installe ailleurs. Il se tire de la mémoire de la machine du daemon (`docker info`) :
# le quart en réserve au reste de la VM, les trois quarts partagés entre deux runners, soit 3/8, au Mio
# inférieur (le calcul est commenté dans runner-compose.yml). Deux machines, deux plafonds.
@test "le plafond de mémoire du runner se tire de la machine du daemon : 3/8 de sa mémoire, au Mio inférieur, aux deux clés — deux machines, deux plafonds" {
  compose_requis
  local hote attendu vus=() lu
  for hote in 24910000000 8589934592; do
    attendu=$((hote * 3 / 8 / 1048576 * 1048576))
    routes_nominales
    HOTE_MEMOIRE="$hote" run_runner
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    lu="$(jq -r '[.services.act.mem_limit, .services.act.memswap_limit] | map(tostring) | join(" ")' "$RENDU")"
    [ "$lu" = "$attendu $attendu" ] || { echo "machine de $hote octets : « $lu », attendu $attendu aux deux clés"; return 1; }
    [[ "$output" == *"plafond de mémoire du runner : $((attendu / 1048576)) Mio, swap compris"* ]] || { echo "$output"; return 1; }
    vus+=("$attendu")
  done
  [ "${vus[0]}" -ne "${vus[1]}" ]
  # 23,2 Gio : la VM WSL mesurée le 2026-12-02 — 8,7 Gio par runner
  [ "${vus[0]}" -eq $((8908 * 1048576)) ]
  # une valeur de l'environnement de l'appelant n'est pas un plafond : la pose recalcule
  routes_nominales
  HOTE_MEMOIRE=8589934592 LCARS_RUNNER_MEMORY=1 run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.act.mem_limit | tostring' "$RENDU")" = "${vus[1]}" ] || { cat "$RENDU"; return 1; }
}

@test "le daemon ne rend pas la mémoire de sa machine : sortie 3, dite, rien n'est posé ni demandé à la forge" {
  routes_nominales
  HOTE_MEMOIRE='' run_runner
  [ "$status" -eq 3 ]
  [[ "$output" == *"le daemon ne rend pas la mémoire de sa machine"* ]] || { echo "$output"; return 1; }
  refute grep -q '^DOCKER:compose .* \(down\|create\|up\)' "$CALLS"
  refute grep -q '^CURL-ARGV:' "$CALLS"
  # --reconfigure et --apt-cache passent par le même compose : le même refus, avant lui
  : > "$CALLS"
  HOTE_MEMOIRE='' run_runner --reconfigure
  [ "$status" -eq 3 ]
  refute grep -q '^DOCKER:compose' "$CALLS"
}

@test "--name qui n'est pas un nom d'hôte, --cpus qui n'est pas un entier : refus d'arguments, rien n'est posé" {
  run_runner --name 'deux mots'
  [ "$status" -eq 1 ]
  [[ "$output" == *"--name « deux mots » n'est pas un nom d'hôte"* ]]
  run_runner --cpus 2.5
  [ "$status" -eq 1 ]
  [[ "$output" == *"--cpus « 2.5 » n'est pas un nombre entier de cœurs"* ]]
  refute grep -q '^DOCKER:compose' "$CALLS"
}

# ⚖ 2026-10-19 : un label ne cloisonne rien — tout workflow peut le nommer. Un runner qui lève des
# protections pour ses jobs (--job-options) ne doit servir que le dépôt qui en a besoin : la forge le lui
# garantit quand il s'enregistre sur ce dépôt, pas sur l'instance.
@test "--repo : le jeton se minte sur le dépôt, la preuve se lit dans la liste du dépôt, jamais sur l'instance" {
  forge_route POST /api/v1/repos/lcars/LCARS/actions/runners/registration-token 200 '{"token":"REG-DEPOT"}'
  forge_route GET /api/v1/repos/lcars/LCARS/actions/runners 200 '{"runners":[{"id":7}]}'
  run_runner --repo lcars/LCARS
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$PORTE/.jeton-enregistrement")" = REG-DEPOT ]
  [ "$(forge_requests 'select(.path == "/api/v1/repos/lcars/LCARS/actions/runners/registration-token") | [.method, .auth]')" = '["POST","token ADMIN-TOK"]' ]
  [ -z "$(forge_requests 'select(.path | startswith("/api/v1/admin/")) | .path')" ]
  [[ "$output" == *"enregistré : la forge liste ce runner (id 7)"* ]]
  [[ "$output" == *"jobs du seul dépôt lcars/LCARS"* ]]
}

@test "--job-options : elles atteignent compose et la config des jobs de CE runner, ajoutées à celles du compose (--init compris) ; sans elles, rien" {
  compose_requis
  routes_nominales
  run_runner --job-options "--security-opt seccomp=unconfined --security-opt systempaths=unconfined"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxF 'ENV:LCARS_RUNNER_JOB_OPTIONS=--security-opt seccomp=unconfined --security-opt systempaths=unconfined' "$CALLS"
  local options
  options="$(sed -n '/^ *options: >-$/,/^ *valid_volumes:$/p' <<<"$(jq -r '.configs.runner.content' "$RENDU")")"
  grep -qE -- '^ *--security-opt seccomp=unconfined --security-opt systempaths=unconfined$' <<<"$options" \
    || { cat "$RENDU"; return 1; }
  # ajoutées, pas à la place : l'init et les caches du compose restent dans les options des jobs
  grep -qxE -- ' *--init' <<<"$options" || { cat "$RENDU"; return 1; }
  grep -qxE -- ' *--volume lcars-ci-pip:/root/.cache/pip' <<<"$options" || { cat "$RENDU"; return 1; }
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q -- '--security-opt' <<<"$(jq -r '.configs.runner.content' "$RENDU")"
  grep -qxE -- ' *--init' <<<"$(jq -r '.configs.runner.content' "$RENDU")" || { cat "$RENDU"; return 1; }
}

# ⚖ 2026-10-23 : le runner fusionne `options` en sautant les valeurs vides, et systempaths=unconfined
# n'est que des listes vides — le run 2687 de LCARS sur beta a gardé /proc/sys en lecture seule (99 tests
# rouges sous bwrap --disable-userns). Seul `container.privileged` de la config démasque /proc.
@test "--job-privileged : les jobs de CE runner en privileged dans sa config ; sans lui, false ; jamais sans --repo" {
  compose_requis
  forge_route POST /api/v1/repos/lcars/LCARS/actions/runners/registration-token 200 '{"token":"REG-DEPOT"}'
  forge_route GET /api/v1/repos/lcars/LCARS/actions/runners 200 '{"runners":[{"id":7}]}'
  run_runner --repo lcars/LCARS --job-privileged
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxF 'ENV:LCARS_RUNNER_JOB_PRIVILEGED=true' "$CALLS"
  grep -qxE ' *privileged: true' <<<"$(sed -n '/^container:$/,/^ *options:/p' <<<"$(jq -r '.configs.runner.content' "$RENDU")")" \
    || { cat "$RENDU"; return 1; }
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxF 'ENV:LCARS_RUNNER_JOB_PRIVILEGED=false' "$CALLS"
  grep -qxE ' *privileged: false' <<<"$(jq -r '.configs.runner.content' "$RENDU")"
  : > "$CALLS"
  run_runner --job-privileged
  [ "$status" -eq 1 ]
  [[ "$output" == *"--job-privileged exige --repo"* ]]
  refute grep -q '^DOCKER:compose' "$CALLS"
}

@test "--repo qui n'est pas <owner>/<dépôt>, --job-options qui sortirait de la config YAML : refus d'arguments, rien n'est posé" {
  run_runner --repo LCARS
  [ "$status" -eq 1 ]
  [[ "$output" == *"--repo « LCARS » n'est pas <owner>/<dépôt>"* ]]
  run_runner --job-options $'--security-opt seccomp=unconfined\n  privileged: true'
  [ "$status" -eq 1 ]
  [[ "$output" == *"--job-options porte un caractère refusé"* ]]
  run_runner --job-options '--privileged; true'
  [ "$status" -eq 1 ]
  refute grep -q '^DOCKER:compose' "$CALLS"
  [ -z "$(forge_requests '.path')" ]
}

# ⚖ 2026-10-17 : apt passe par un cache dans le daemon embarqué, que deux jobs simultanés partagent
# sans verrou. Sans lui, l'apt de chaque job viserait un proxy muet : sa pose se prouve.
image_du_cache() { printf 'lcars/apt-cache:%s' "$(cat "$ARBRE/deploy/docker/apt-cache.Dockerfile" "$ARBRE/deploy/docker/apt-cache-guard.sh" | sha256sum | cut -c1-12)"; }

@test "cache apt : absent du daemon embarqué, il y est bâti depuis sa recette et sa garde, lancé en réseau hôte sur son volume, prouvé depuis un réseau de job" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local img; img="$(image_du_cache)"
  # le contexte du build, en archive : la recette et la garde qu'elle copie, rien d'autre
  mkdir -p "$BATS_TEST_TMPDIR/contexte"
  tar -xf "$CACHE_RECETTE" -C "$BATS_TEST_TMPDIR/contexte"
  [ "$(cd "$BATS_TEST_TMPDIR/contexte" && find . -type f | sort | paste -sd' ' -)" = "./apt-cache-guard.sh ./apt-cache.Dockerfile" ]
  cmp "$BATS_TEST_TMPDIR/contexte/apt-cache.Dockerfile" "$ARBRE/deploy/docker/apt-cache.Dockerfile"
  cmp "$BATS_TEST_TMPDIR/contexte/apt-cache-guard.sh" "$ARBRE/deploy/docker/apt-cache-guard.sh"
  grep -qxF "DOCKER:exec -i cid-du-runner docker build -q -t $img -f apt-cache.Dockerfile -" "$CALLS"
  # la garde nomme le runner dans ses traces : son nom sur la forge et son conteneur
  grep -qxF "DOCKER:exec cid-du-runner docker run -d --name lcars-apt-cache --restart unless-stopped --network host -e LCARS_APT_CACHE_RUNNER=lcars-runner (bt-runner-act-1) -v lcars-ci-apt-cache:/var/cache/apt-cacher-ng $img" "$CALLS"
  grep -qE "^DOCKER:exec cid-du-runner docker run --rm --network lcars-apt-cache-sonde --add-host lcars-apt-cache:host-gateway $img timeout [0-9]+ bash -c " "$CALLS"
  grep -qxF "DOCKER:exec cid-du-runner docker volume rm lcars-ci-apt-archives lcars-ci-apt-lists" "$CALLS"
  [[ "$output" == *"cache apt des jobs : en ligne, joint depuis un réseau de job ($img)"* ]]
}

@test "cache apt : déjà en marche sur la recette de cette passe, rien n'est rebâti ni relancé — la sonde se joue quand même" {
  routes_nominales
  echo "true $(image_du_cache)" > "$CACHE_ETAT"; : > "$CACHE_IMAGE"
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -qE '^DOCKER:exec .* docker (build|run -d|rm -f lcars-apt-cache)' "$CALLS"
  grep -qE '^DOCKER:exec cid-du-runner docker run --rm --network lcars-apt-cache-sonde ' "$CALLS"
}

@test "cache apt : un cache d'une autre recette est remplacé ; un job qui ne le joint pas le fait RETIRER — dit, jamais un refus du runner" {
  routes_nominales
  echo "true lcars/apt-cache:ancienne" > "$CACHE_ETAT"; : > "$CACHE_IMAGE"
  echo 1 > "$SONDE_RC"
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qE "^DOCKER:exec cid-du-runner docker run -d --name lcars-apt-cache .* $(image_du_cache)\$" "$CALLS"
  # retiré APRÈS la sonde ratée : 49 le verra absent, au lieu d'un cache en marche qui passerait pour conforme
  [ "$(grep -E '^DOCKER:exec cid-du-runner docker (run --rm|rm -f lcars-apt-cache)' "$CALLS" | tail -1)" = "DOCKER:exec cid-du-runner docker rm -f lcars-apt-cache" ]
  [[ "$output" == *"CACHE APT ABSENT : un job ne le joint pas (lcars-apt-cache:3142) — les jobs vont en direct"* ]]
  [[ "$output" == *"runner opérationnel"* ]]
  refute grep -q 'docker volume rm lcars-ci-apt-archives' "$CALLS"
  # le réseau de la sonde ne reste pas derrière elle
  [ "$(grep -c '^DOCKER:exec cid-du-runner docker network rm lcars-apt-cache-sonde$' "$CALLS")" -ge 2 ]
}

@test "cache apt : la sonde est bornée — un cache qui accepte sans répondre ne suspend pas la pose" {
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qE "^DOCKER:exec cid-du-runner docker run --rm --network lcars-apt-cache-sonde --add-host lcars-apt-cache:host-gateway $(image_du_cache) timeout [0-9]+ bash -c " "$CALLS"
  grep -q 'read -r -t [0-9]' "$CALLS"
}

# ⚖ 2026-10-17 : le runner du code joue deux jobs à la fois ; celui des images en garde un
# (runner-images.md : deux builds se partageraient ses cœurs).
@test "--capacity : la capacité posée dans la config du runner ; sans elle, celle des constantes ; un non-nombre est refusé" {
  compose_requis
  routes_nominales
  run_runner --capacity 1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxE ' *capacity: 1' <<<"$(jq -r '.configs.runner.content' "$RENDU")" || { cat "$RENDU"; return 1; }
  routes_nominales
  run_runner
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qxE " *capacity: $(sed -n 's/^PROV_RUNNER_CAPACITY=//p' "$CONSTANTES")" <<<"$(jq -r '.configs.runner.content' "$RENDU")"
  run_runner --capacity 0
  [ "$status" -eq 1 ]
  [[ "$output" == *"--capacity « 0 » n'est pas un nombre de jobs"* ]]
}
