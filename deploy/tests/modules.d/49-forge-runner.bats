#!/usr/bin/env bats
# bats file_tags=integration
# témoins de 49-forge-runner — l'enrôlement du runner CI, reporté, sauté, refusé ou posé, l'adresse qu'un job joint, les enregistrements périmés

load ../refute
load ../support/decor

setup() {
  local _v
  while read -r _v; do unset "$_v" 2>/dev/null || true; done \
    < <(compgen -v | grep -E '^(LCARS_|PROV_|FORGE_)' || true)
  MODULE="$BATS_TEST_DIRNAME/../../modules.d/49-forge-runner.sh"; [ -f "$MODULE" ]
  DEPLOY="$BATS_TEST_DIRNAME/../.."
  export PROVISION_LIB="$DEPLOY/lib/provision-lib.sh"
  export PROVISION_MODULE=49-forge-runner PROV_SUBSTRATE=wsl PROV_HUMAN=zoe
  decor_pose
  MASTER="$LCARS_DECOR_ROOT/opt/lcars/var/tokens/forge-master.token"
  printf 'MASTERTOK' > "$MASTER"
  forge_double_start
  # la forge du poste écoute sur la loopback au port choisi : celui de la forge locale
  export PROV_FORGE_HOST_PORT="${FORGE_DOUBLE_URL##*:}"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$TMPDIR"
  # un daemon répond par le DOCKER_HOST hérité : la doublure rend 0 à « version »
  printf '#!/usr/bin/env bash\nexit 0\n' > "$DECOR_BIN/docker"; chmod +x "$DECOR_BIN/docker"
  export PROV_DOCKER_BIN="$DECOR_BIN/docker" DOCKER_HOST=unix:///dev/null
  printf '#!/usr/bin/env bash\necho nat\n' > "$DECOR_BIN/wslinfo"; chmod +x "$DECOR_BIN/wslinfo"
}

teardown() { forge_double_stop; }

forge_runners() { # forge_runners <code> <corps> — la forge vivante, et sa liste de runners
  forge_route GET /api/v1/version 200 '{"version":"1.26.1"}'
  forge_route GET /api/v1/admin/actions/runners "$@"
}

stub_delegue() { # stub_delegue <rc> [ligne écrite sur stdout] — l'argv reçu, un argument par ligne
  local d="$BATS_TEST_TMPDIR/repo/deploy"
  mkdir -p "$d/docker" "$d/lib"
  ARGV="$BATS_TEST_TMPDIR/runner.argv"
  cat > "$d/docker/forge-runner.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" >> "$ARGV"
[ -n '${2:-}' ] && echo '${2:-}'
exit $1
EOF
  chmod +x "$d/docker/forge-runner.sh"
  cp "$DEPLOY"/lib/*.sh "$d/lib/"
  cp "$DEPLOY/docker/apt-cache.Dockerfile" "$DEPLOY/docker/apt-cache-guard.sh" "$d/docker/"
  cp "$DEPLOY/installer-constants.env" "$DEPLOY/system.manifest" "$d/"
  export PROVISION_LIB="$d/lib/provision-lib.sh"
}

adresse_de_sortie() { # adresse_de_sortie [adresse] — ce que « ip route get » rend sur ce Linux ; sans argument, aucune route
  printf '#!/usr/bin/env bash\n[ -z "%s" ] || echo "1.1.1.1 via 10.0.0.1 dev eth0 src %s uid 0"\n' "${1:-}" "${1:-}" > "$DECOR_BIN/ip"
  chmod +x "$DECOR_BIN/ip"
}

mod() { run bash "$MODULE" "$1"; }

# l'étiquette du cache apt : l'empreinte de sa recette et de sa garde (apt_cache_image)
empreinte_du_cache() { cat "$BATS_TEST_DIRNAME/../../docker/apt-cache.Dockerfile" "$BATS_TEST_DIRNAME/../../docker/apt-cache-guard.sh" | sha256sum | cut -c1-12; }

# docker_config <config.yaml en place> [apt-proxy.conf en place] [état du cache apt] — sans le second, le
# fichier est ABSENT ; sans le troisième, le cache tourne sur la recette de cette passe
docker_config() {
  printf '%s' "$1" > "$BATS_TEST_TMPDIR/config-en-place"
  rm -f "$BATS_TEST_TMPDIR/proxy-en-place"
  [ "$#" -lt 2 ] || printf '%s' "$2" > "$BATS_TEST_TMPDIR/proxy-en-place"
  printf '%s' "${3-true lcars/apt-cache:$(empreinte_du_cache)}" > "$BATS_TEST_TMPDIR/cache-en-place"
  # le script de repli tel que posé : `$`, là où compose le rend `$$`
  printf '#!/bin/bash\ncase "$1" in\n' > "$BATS_TEST_TMPDIR/detect-en-place"
  cat > "$DECOR_BIN/docker" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "info --format {{.MemTotal}}") echo 24910000000 ;;
  # compose refuse le fichier sans le plafond de mémoire du runner, que runner-compose.yml exige
  *"config --format json"*) [ -n "\${LCARS_RUNNER_MEMORY:-}" ] || { echo "required variable LCARS_RUNNER_MEMORY is missing a value" >&2; exit 1; }; printf '%s' '{"configs":{"runner":{"content":"runner:\\n  capacity: 2\\n"},"apt-proxy":{"content":"Acquire::By-Hash \\"no\\";\\n"},"apt-proxy-detect":{"content":"#!/bin/bash\\ncase \\"\$\$1\\" in\\n"}}}' ;;
  "exec "*" cat /etc/lcars-runner/config.yaml") cat "$BATS_TEST_TMPDIR/config-en-place" ;;
  "exec "*" cat /etc/lcars-runner/apt-proxy.conf") cat "$BATS_TEST_TMPDIR/proxy-en-place" 2>/dev/null || exit 1 ;;
  "exec "*" cat /etc/lcars-runner/apt-proxy-detect") cat "$BATS_TEST_TMPDIR/detect-en-place" ;;
  "exec "*" docker inspect -f "*" lcars-apt-cache") cat "$BATS_TEST_TMPDIR/cache-en-place" ;;
esac
exit 0
EOF
  chmod +x "$DECOR_BIN/docker"
}

@test "forge éteinte : l'enrôlement est reporté, ce n'est pas un échec ; le check n'y voit pas de dérive" {
  export PROV_FORGE_HOST_PORT=9
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN  49-forge-runner: forge du poste éteinte — enrôlement du runner reporté (48 la monte)"* ]]
  mod check
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK    49-forge-runner: forge du poste éteinte — le runner n'est pas mesurable"* ]]
}

@test "un runner en ligne : lu par l'API avec le jeton master en en-tête, le délégué n'est pas rejoué, le check est vert" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}],"total_count":1}'
  stub_delegue 0
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK    49-forge-runner: 1 runner(s) CI en ligne"* ]]
  [ ! -e "$ARGV" ]
  [ "$(forge_requests 'select(.path == "/api/v1/admin/actions/runners") | .auth' | sort -u)" = '"token MASTERTOK"' ]
  mod check
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK    49-forge-runner: 1 runner(s) CI en ligne"* ]]
}

@test "le seul runner enregistré est hors ligne : il ne compte pas, le runner est réenrôlé et l'enregistrement périmé retiré de la forge" {
  forge_runners 200 x2 '{"runners":[{"id":1,"name":"lcars-runner","status":"offline"}]}'
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"offline"},{"id":2,"name":"lcars-runner","status":"offline"}]}'
  forge_route DELETE /api/v1/admin/actions/runners/1 204
  stub_delegue 0
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: aucun runner CI en ligne"* ]]
  mod apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"POSÉ  49-forge-runner: runner CI enrôlé"* ]]
  [ -s "$ARGV" ]
  [[ "$output" == *"POSÉ  49-forge-runner: enregistrement périmé du runner retiré de la forge (id 1, hors ligne)"* ]]
  [ "$(forge_requests 'select(.method == "DELETE") | .path' | jq -r .)" = /api/v1/admin/actions/runners/1 ]
}

@test "un enregistrement périmé à côté d'un runner en ligne : dit au check, retiré à l'apply, le runner neuf et un runner d'un autre nom restent" {
  forge_runners 200 '{"runners":[{"id":3,"name":"lcars-runner","status":"offline"},{"id":7,"name":"lcars-runner","status":"online"},{"id":2,"name":"autre","status":"offline"}]}'
  forge_route DELETE '/api/v1/admin/actions/runners/*' 204
  stub_delegue 0
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: enregistrement(s) périmé(s) du runner sur la forge, hors ligne (id 3)"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [ ! -e "$ARGV" ]
  [ "$(forge_requests 'select(.method == "DELETE") | .path' | jq -r .)" = /api/v1/admin/actions/runners/3 ]
}

@test "jeton master absent : dit au check comme à l'apply, sans dérive ni échec" {
  forge_runners 200 '{"runners":[],"total_count":0}'
  stub_delegue 0
  rm -f "$MASTER"
  mod check
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN  49-forge-runner: runner CI non mesurable (jeton master absent, API muette ou réponse illisible)"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN  49-forge-runner: runner CI non enrôlable : aucun jeton master ($MASTER)"* ]]
  [ ! -e "$ARGV" ]
}

@test "le délégué refuse : drift, sa sortie remonte et reste lisible, sa ligne de commande n'est pas imprimée" {
  forge_runners 200 '{"runners":[],"total_count":0}'
  stub_delegue 1 "REFUS : image(s) introuvable(s)"
  mod apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"REFUS : image(s) introuvable(s)"*"DRIFT 49-forge-runner: runner CI NON enrôlé (rc=1"* ]]
  [[ "$output" != *"FAIL"* ]]
  [[ "$output" != *"--forge-api"* ]]
  [ -s "$ARGV" ]
  f="$(printf '%s\n' "$output" | sed -n 's/.*conservée : \([^ ]*\).*/\1/p' | tail -n1)"
  [ -s "$f" ]
}

@test "le délégué réussit : posé, il reçoit la forge de la lib, le jeton, le réseau, le projet et les labels des constantes ; le temporaire est retiré" {
  forge_runners 200 '{"runners":[],"total_count":0}'
  stub_delegue 0
  PROV_FORGE_BASE=bob_9 mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"POSÉ  49-forge-runner: runner CI enrôlé"* ]]
  local labels; labels="$(sed -n 's/^PROV_RUNNER_LABELS=//p' "$DEPLOY/installer-constants.env")"
  [ -n "$labels" ]
  [ "$(cat "$ARGV")" = "$(printf '%s\n' --forge-api "$FORGE_DOUBLE_URL/api/v1" --admin-token-file "$MASTER" \
                          --instance-url "http://host.docker.internal:$PROV_FORGE_HOST_PORT" \
                          --network bob_9-forge_default --project bob_9-runner --labels "$labels")" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "Linux : un job joint la forge par l'adresse de sortie de la machine" {
  forge_runners 200 '{"runners":[]}'
  stub_delegue 0
  adresse_de_sortie 192.0.2.44
  PROV_SUBSTRATE=linux mod apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "http://192.0.2.44:$PROV_FORGE_HOST_PORT" "$ARGV"
}

@test "Linux sans adresse de sortie : aucun enrôlement sur 127.0.0.1, un drift qui le dit au check comme à l'apply" {
  forge_runners 200 '{"runners":[]}'
  stub_delegue 0
  adresse_de_sortie
  PROV_SUBSTRATE=linux mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: aucune adresse de cette machine ne joint la forge depuis un job CI"* ]]
  PROV_SUBSTRATE=linux mod apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"DRIFT 49-forge-runner: aucune adresse de cette machine ne joint la forge depuis un job CI"* ]]
  [ ! -e "$ARGV" ]
}

@test "un runner du poste qui vise une adresse qu'un job n'atteint pas : drift au check, réenrôlé sur le port publié à l'apply" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}]}'
  stub_delegue 0
  printf '#!/usr/bin/env bash\n[[ "$*" == "inspect "*" %s-act-1" ]] || exit 0\nprintf "PATH=/bin\\nGITEA_INSTANCE_URL=http://gitea:3000\\n"\n' \
    lcars-runner > "$DECOR_BIN/docker"
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: le runner lcars-runner vise http://gitea:3000, qu'un job n'atteint pas (attendu http://host.docker.internal:$PROV_FORGE_HOST_PORT)"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"POSÉ  49-forge-runner: runner CI enrôlé"* ]]
  grep -qx "http://host.docker.internal:$PROV_FORGE_HOST_PORT" "$ARGV"
}

@test "un runner du poste qui vise le port publié est conforme, et un runner sans conteneur de ce projet n'est pas touché" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}]}'
  stub_delegue 0
  printf '#!/usr/bin/env bash\n[[ "$*" == "inspect "*" lcars-runner-act-1" ]] || exit 0\nprintf "GITEA_INSTANCE_URL=http://host.docker.internal:%s\\n"\n' \
    "$PROV_FORGE_HOST_PORT" > "$DECOR_BIN/docker"
  mod check
  [ "$status" -eq 0 ]
  mod apply
  [ "$status" -eq 0 ]
  [ ! -e "$ARGV" ]
  printf '#!/usr/bin/env bash\nexit 0\n' > "$DECOR_BIN/docker"
  mod check
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 runner(s) CI en ligne"* ]]
}

@test "un runner du poste qui porte d'autres labels que les constantes : drift au check, réenrôlé avec les labels des constantes à l'apply" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}]}'
  stub_delegue 0
  printf '#!/usr/bin/env bash\n[[ "$*" == "inspect "*" lcars-runner-act-1" ]] || exit 0\nprintf "GITEA_INSTANCE_URL=http://host.docker.internal:%s\\nGITEA_RUNNER_LABELS=shell:docker://alpine:ancien\\n"\n' \
    "$PROV_FORGE_HOST_PORT" > "$DECOR_BIN/docker"
  local labels; labels="$(sed -n 's/^PROV_RUNNER_LABELS=//p' "$DEPLOY/installer-constants.env")"
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: le runner lcars-runner porte les labels shell:docker://alpine:ancien (attendu $labels) — l'apply le réenrôle"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"POSÉ  49-forge-runner: runner CI enrôlé"* ]]
  grep -qxF "$labels" "$ARGV"
}

@test "l'argv émis vers forge-runner.sh passe son vrai parseur : les labels arrivent à la vérification des images" {
  forge_runners 200 '{"runners":[],"total_count":0}'
  stub_delegue 0
  mod apply
  [ "$status" -eq 0 ]
  local -a argv; mapfile -t argv < "$ARGV"
  # un daemon qui rend sa mémoire (le plafond du runner se calcule avant tout) et aucune image
  printf '#!/usr/bin/env bash\n[[ "$1" != info ]] || { echo 24910000000; exit 0; }\nexit 1\n' > "$DECOR_BIN/docker-sans-images"; chmod +x "$DECOR_BIN/docker-sans-images"
  run env DOCKER_BIN="$DECOR_BIN/docker-sans-images" bash "$DEPLOY/docker/forge-runner.sh" "${argv[@]}"
  [ "$status" -eq 1 ]
  refute_out 'option inconnue|requis' <<<"$output"
  # l'image que deux labels nomment n'est nommée qu'une fois : elle n'est regardée et tirée qu'une fois
  grep -qxF '[forge-runner] REFUS : image(s) introuvable(s) sur ce daemon, et non tirables : catthehacker/ubuntu:act-latest,docker:cli' <<<"$output" || { echo "$output"; return 1; }
}

@test "API muette : rien n'est conclu, ni au check ni à l'apply — une liste inconnue n'enrôle pas un runner qui remplacerait l'existant" {
  forge_runners 500 '{"message":"panne"}'
  stub_delegue 0
  mod check
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN  49-forge-runner: runner CI non mesurable"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN  49-forge-runner: runner CI non mesurable (API muette ou réponse illisible) — rien n'est enrôlé"* ]]
  [ ! -e "$ARGV" ]
}

@test "une réponse sans liste de runners n'est pas mesurée ; une liste sans total_count se lit" {
  forge_runners 200 x1 '{"total_count":null}'
  forge_runners 200 '{"runners":[]}'
  mod check
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"WARN  49-forge-runner: runner CI non mesurable"* ]]
  mod check
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [[ "$output" == *"DRIFT 49-forge-runner: aucun runner CI en ligne — la CI acceptera des jobs que rien ne servira"* ]]
}

@test "forge fournie : son runner est à qui la tient — rien n'est compté ni enrôlé, au check comme à l'apply" {
  forge_runners 200 '{"runners":[],"total_count":0}'
  stub_delegue 0
  export FORGE_BASE_URL="$FORGE_DOUBLE_URL"
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK    49-forge-runner: forge fournie ($FORGE_DOUBLE_URL) — son runner CI est à qui la tient"* ]]
  [ ! -e "$ARGV" ]
  mod check
  [ "$status" -eq 0 ]
  [ -z "$(forge_requests 'select(.path == "/api/v1/admin/actions/runners")')" ]
}

# ⚖ capitaine, 2026-10-14 : la capacité et les caches des jobs vivent dans la config du runner, posée à
# sa création. Un runner déjà enrôlé gardait celle de sa pose (banc 2005 : 22/22, et la vieille config en
# place). Le geste est la RECRÉATION, volumes gardés — un réenrôlement (`down -v`) viderait les images et
# les caches que la config vient justement d'ajouter.
@test "config du runner changée : l'apply le recrée (--reconfigure), sans réenrôlement ; le check le dit" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}],"total_count":1}'
  stub_delegue 0
  # un runner d'AVANT le cache apt : la capacité qui ne l'est plus, pas de fichier apt-proxy (le cas de beta)
  docker_config "$(printf 'runner:\n  capacity: 1\n')"
  # la vraie passe mesure AVANT que docker_endpoint pose PROV_DOCKER_BIN (banc 2005 : mesure muette)
  unset PROV_DOCKER_BIN
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: le runner"*"n'est plus celle de l'installeur — l'apply le recrée, volumes gardés"* ]]
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"recréé, volumes gardés"* ]]
  grep -qx -- '--reconfigure' "$ARGV"
  [ "$(grep -c -- '--reconfigure' "$ARGV")" -eq 1 ]
}

@test "config du runner celle de cette passe : rien n'est rejoué" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}],"total_count":1}'
  stub_delegue 0
  docker_config "$(printf 'runner:\n  capacity: 2\n')" "$(printf 'Acquire::By-Hash "no";\n')"
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK    49-forge-runner: 1 runner(s) CI en ligne"* ]]
  [ ! -e "$ARGV" ]
}

# ⚖ 2026-10-17 : l'apt de chaque job vise le cache du daemon embarqué. Absent, arrêté ou d'une autre
# recette, chaque `apt-get` irait en direct — la config conforme n'y change rien.
# ⚖ 2026-10-22 (relecture hostile) : il se repose SANS recréer le runner. Un cache qui ne peut pas se
# poser (registre ou miroir injoignable) recréait sinon le runner à chaque passe, son job en cours avec.
@test "config conforme mais cache apt absent, arrêté ou d'une autre recette : dit au check, reposé à l'apply sans recréer le runner" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}],"total_count":1}'
  stub_delegue 0
  local etat
  for etat in "" "false lcars/apt-cache:$(empreinte_du_cache)" "true lcars/apt-cache:ancienne"; do
    docker_config "$(printf 'runner:\n  capacity: 2\n')" "$(printf 'Acquire::By-Hash "no";\n')" "$etat"
    rm -f "$ARGV"
    mod check
    [ "$status" -eq 1 ] || { echo "[$etat] $output"; return 1; }
    [[ "$output" == *"DRIFT 49-forge-runner: le runner"*"n'a pas le cache apt des jobs en marche (lcars-apt-cache, lcars/apt-cache:"*"l'apply le repose, sans recréer le runner"* ]]
    mod apply
    [ "$status" -eq 0 ] || { echo "[$etat] $output"; return 1; }
    grep -qx -- '--apt-cache' "$ARGV"
    refute grep -qx -- '--reconfigure' "$ARGV"
    # la doublure ne pose rien : le cache reste absent, et c'est dit — pas de recréation pour autant
    [[ "$output" == *"les jobs vont en direct ; la passe suivante le retente, sans recréer le runner"* ]]
  done
}

@test "cache apt reposé par le délégué : changement compté, le runner n'est pas recréé" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"}],"total_count":1}'
  local d="$BATS_TEST_TMPDIR/repo/deploy" bon
  bon="true lcars/apt-cache:$(empreinte_du_cache)"
  stub_delegue 0
  docker_config "$(printf 'runner:\n  capacity: 2\n')" "$(printf 'Acquire::By-Hash "no";\n')" ""
  # le délégué pose le cache : l'état relu ensuite est celui de cette passe
  cat > "$d/docker/forge-runner.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" >> "$ARGV"
printf '%s' '$bon' > "$BATS_TEST_TMPDIR/cache-en-place"
EOF
  mod apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"cache apt des jobs reposé — le runner n'a pas été recréé"* ]]
  grep -qx -- '--apt-cache' "$ARGV"
  refute grep -qx -- '--reconfigure' "$ARGV"
}

@test "config du runner changée mais runner occupé : rien n'est recréé, la dérive est dite pour la passe suivante" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online","busy":true}],"total_count":1}'
  stub_delegue 0
  docker_config "$(printf 'runner:\n  capacity: 2\n')"
  mod apply
  # 2 = l'apply laisse une dérive (verdict_apply), pas un échec
  [ "$status" -eq 2 ]
  [[ "$output" == *"DRIFT 49-forge-runner: le runner"*"occupé par un job : recréé à la prochaine passe"* ]]
  [ ! -e "$ARGV" ]
}


# ⚖ capitaine, 2026-10-15 : un runner des images peut être posé à côté (deploy/docker/runner-images.md).
# Il n'est pas la machine de la CI du code : le runner de ce poste se compte par son nom.
@test "un autre runner en ligne (celui des images) ne tient pas lieu du runner du code : drift au check, enrôlé à l'apply" {
  forge_runners 200 '{"runners":[{"id":9,"name":"lcars-runner-images","status":"online"}]}'
  stub_delegue 0
  mod check
  [ "$status" -eq 1 ]
  [[ "$output" == *"DRIFT 49-forge-runner: aucun runner CI en ligne"* ]]
  mod apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"POSÉ  49-forge-runner: runner CI enrôlé"* ]]
  grep -qx -- '--project' "$ARGV"
  # celui des images n'est ni retiré ni touché
  [ -z "$(forge_requests 'select(.method == "DELETE") | .path')" ]
}

@test "le runner des images occupé ne retient pas la recréation du runner du code" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"online"},{"id":9,"name":"lcars-runner-images","status":"online","busy":true}],"total_count":2}'
  stub_delegue 0
  docker_config "$(printf 'runner:\n  capacity: 2\n')"
  mod apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx -- '--reconfigure' "$ARGV"
}

@test "un enregistrement mort encore marqué occupé ne retient pas la recréation" {
  forge_runners 200 '{"runners":[{"id":1,"name":"lcars-runner","status":"offline","busy":true},{"id":2,"name":"lcars-runner","status":"online"}],"total_count":2}'
  forge_route DELETE '/api/v1/admin/actions/runners/*' 204
  stub_delegue 0
  docker_config "$(printf 'runner:\n  capacity: 2\n')"
  mod apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx -- '--reconfigure' "$ARGV"
}
