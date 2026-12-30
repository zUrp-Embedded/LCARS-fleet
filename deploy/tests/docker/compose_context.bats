#!/usr/bin/env bats
# bats file_tags=integration
# bats tests for les compose — chacun rendu par docker compose avec les constantes de l'installeur, sans daemon

load ../refute
load ../support/compose

setup() {
  compose_requis
  DOCKER="$(cd "$BATS_TEST_DIRNAME/../../docker" && pwd)"
  CF="$DOCKER/docker-compose.yml"
  [ -f "$CF" ]
  # des valeurs que rien d'autre n'écrit : un compose qui les rend les a lues dans le fichier donné
  CONST="$BATS_TEST_TMPDIR/installer-constants.env"
  local cles='PROV_STORE_ROOT|PROV_SSH_PORT_DEFAULT|PROV_DECK_PORT_DEFAULT|PROV_FORGE_HOST_PORT_DEFAULT|PROV_FORGE_INTERNAL_URL|PROV_RUNNER_LABELS|PROV_RUNNER_CAPACITY|PROV_RUNNER_JOB_TIMEOUT'
  { grep -vE "^($cles)=" "$DOCKER/../installer-constants.env"
    printf '%s\n' PROV_STORE_ROOT=/srv/magasin-temoin PROV_SSH_PORT_DEFAULT=4222 PROV_DECK_PORT_DEFAULT=4999 PROV_FORGE_HOST_PORT_DEFAULT=4300 \
      PROV_FORGE_INTERNAL_URL=http://forge-temoin:3000 PROV_RUNNER_LABELS=shell:docker://alpine:temoin PROV_RUNNER_CAPACITY=7 PROV_RUNNER_JOB_TIMEOUT=42m
  } > "$CONST"
  # le plafond de mémoire d'un runner, que forge-runner.sh calcule sur la machine du daemon et pose : ici
  # une valeur que rien d'autre n'écrit
  MEM=LCARS_RUNNER_MEMORY=7340032000
}

# compose rend le fichier sans daemon : aucune adresse de daemon ne répond, et l'environnement de
# l'appelant ne fournit rien que le cas ne pose
rendu() { env -i PATH="$PATH" HOME="$HOME" DOCKER_HOST="unix://$BATS_TEST_TMPDIR/aucun-daemon.sock" "$@"; }

@test "le compose nomme son image et ne la bâtit pas : elle vient de pack.sh" {
  run rendu LCARS_STORE_PREFIX=p docker compose --env-file "$CONST" -f "$CF" -p p config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '[.services[] | select(has("build") and .build != null)] | length' <<<"$output")" = 0 ]
  [ -n "$(jq -r '.services.lcars.image // empty' <<<"$output")" ]
}

@test "le magasin : chaque nature de store.sh est un volume externe au nom du projet, monté sous la racine des constantes — sans préfixe, compose refuse en le nommant" {
  # shellcheck source=../../lib/store.sh
  source "$DOCKER/../lib/store.sh"
  [ "${#LCARS_STORE_TREES[@]}" -ge 3 ]
  run rendu LCARS_STORE_PREFIX=p docker compose --env-file "$CONST" -f "$CF" -p p config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local j="$output" n
  # externe : un down -v ne l'emporte pas ; au préfixe : deux instances ne partagent pas de magasin
  [ "$(jq '[.volumes[] | select(.external == true)] | length' <<<"$j")" -eq "${#LCARS_STORE_TREES[@]}" ]
  for n in "${LCARS_STORE_TREES[@]}"; do
    [ "$(jq -c --arg k "lcars-$n" '.volumes[$k] | [.external, .name]' <<<"$j")" = "[true,\"p-$n\"]" ] || { echo "nature $n : $(jq -c --arg k "lcars-$n" '.volumes[$k]' <<<"$j")"; return 1; }
    [ "$(jq -r --arg k "lcars-$n" '.services.lcars.volumes[] | select(.source == $k) | .target' <<<"$j")" = "/srv/magasin-temoin/$n" ]
  done
  run rendu docker compose --env-file "$CONST" -f "$CF" -p p config -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_STORE_PREFIX absent"* ]]
}

@test "le conteneur reçoit SYS_ADMIN sous le profil seccomp durci, jamais sans confinement, chaque surcouche empilée — et un seul compose le porte" {
  [ -f "$DOCKER/lcars-hardened-seccomp.json" ]
  # chaque compose se rend : un fichier de base seul, une surcouche <base>.<nom>.yml empilée sur sa base ; un rendu en échec est un échec
  local c base porteurs=0 rendus=0
  local -a pile
  for c in "$DOCKER"/*compose*.yml; do
    base="${c##*/}"; base="$DOCKER/${base%%.*}.yml"
    pile=(-f "$base"); [[ "$c" == "$base" ]] || pile+=(-f "$c")
    run rendu LCARS_STORE_PREFIX=p LCARS_BENCH_BASE=b LCARS_DEVFORGE_NETWORK=n LCARS_CONTAINER_MASTER_TOKEN=/m LCARS_CONTAINER_SEED=/s \
      LCARS_RUNNER_NETWORK=n "$MEM" docker compose --env-file "$CONST" "${pile[@]}" -p p config --format json
    [ "$status" -eq 0 ] || { echo "${pile[*]} ne se rend pas : $output"; return 1; }
    rendus=$((rendus + 1))
    jq -r '.services[] | .security_opt[]?' <<<"$output" | refute_out '^seccomp=unconfined$' || { echo "${pile[*]}"; return 1; }
    [[ "$(jq -r '.services | has("lcars")' <<<"$output")" == true ]] || continue
    [ "$(jq -c '.services.lcars.cap_add' <<<"$output")" = '["SYS_ADMIN"]' ] || { echo "${pile[*]}"; return 1; }
    jq -r '.services.lcars.security_opt[]' <<<"$output" | grep -qx 'seccomp=./lcars-hardened-seccomp.json' || { echo "${pile[*]}"; return 1; }
    [[ "$c" != "$base" ]] || porteurs=$((porteurs + 1))
  done
  # GARDE D'INSTRUMENT : le compose de l'instance et ses surcouches sont passés par la boucle
  [ "$rendus" -gt 1 ]
  [ "$porteurs" -eq 1 ]
}

@test "le runner : dind rootless sans le socket de l'hôte, son magasin dans un volume nommé, celui du dind rootful en tmpfs" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local j="$output"
  # épinglée par digest : une étiquette mouvante changeait de runner à chaque pose (la 6.0.1 jamais éprouvée)
  [[ "$(jq -r '.services.act.image' <<<"$j")" =~ ^gitea/runner:[0-9]+\.[0-9]+\.[0-9]+-dind-rootless@sha256:[0-9a-f]{64}$ ]] \
    || { jq -r '.services.act.image' <<<"$j"; return 1; }
  [ "$(jq -r '.services.act.privileged' <<<"$j")" = true ]
  jq -r '.services.act.security_opt[]' <<<"$j" | grep -qx 'apparmor=rootlesskit'
  [ "$(jq -r '.services.act.environment.DOCKER_HOST' <<<"$j")" = unix:///var/run/user/1000/docker.sock ]
  jq -r '.services.act.volumes[] | .source // "", .target' <<<"$j" | refute_out 'docker\.sock'
  [ "$(jq -c '.services.act.volumes[] | select(.target == "/home/rootless/.local/share/docker") | [.type, .source]' <<<"$j")" = '["volume","dind"]' ]
  [ "$(jq -r '.volumes | has("dind")' <<<"$j")" = true ]
  [ "$(jq -c '.services.act.tmpfs' <<<"$j")" = '["/var/lib/docker"]' ]
  jq -r '.services.act.volumes[].target' <<<"$j" | refute_out '^/var/lib/docker$'
}

@test "docker-compose.yml publie ses ports par défaut et monte le magasin d'après les constantes" {
  run rendu LCARS_STORE_PREFIX=p docker compose --env-file "$CONST" -f "$CF" -p p config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local j="$output"
  [ "$(jq -c '[.services.lcars.ports[] | [.host_ip, .published, .target]]' <<<"$j")" = '[["127.0.0.1","4222",22],["127.0.0.1","4999",4999]]' ]
  # le port visé dans le conteneur est celui où le deck écoute
  [ "$(jq -r '.services.lcars.environment.LCARS_LANDING_PORT' <<<"$j")" = 4999 ]
  [ "$(jq -r '.services.lcars.environment.LCARS_STORE_ROOT' <<<"$j")" = /srv/magasin-temoin ]
  [ "$(jq -c '[.services.lcars.volumes[] | select(.source | startswith("lcars-cache", "lcars-toolchains", "lcars-sysroots", "lcars-state")) | .target]' <<<"$j")" \
    = '["/srv/magasin-temoin/cache","/srv/magasin-temoin/toolchains","/srv/magasin-temoin/sysroots","/srv/magasin-temoin/state"]' ]
}

@test "docker-compose.yml sans le fichier de constantes est refusé, et le refus nomme la variable" {
  run rendu LCARS_STORE_PREFIX=p docker compose -f "$CF" -p p config -q
  [ "$status" -ne 0 ]
  # compose interpole dans un ordre qui change d'un appel à l'autre : la variable nommée est l'une des constantes
  local nommee; nommee="$(grep -oE 'PROV_[A-Z_]+ absent' <<<"$output" | head -n1)"
  [ -n "$nommee" ] || { echo "$output"; return 1; }
  grep -q "^${nommee% absent}=" "$DOCKER/../installer-constants.env"
}

@test "forge-compose.yml rend ROOT_URL sur l'adresse interne et publie sur la loopback au port de forge des constantes, quand rien ne les pose" {
  run rendu docker compose --env-file "$CONST" -f "$DOCKER/forge-compose.yml" -p f config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.gitea.environment.GITEA__server__ROOT_URL' <<<"$output")" = http://forge-temoin:3000/ ]
  [ "$(jq -c '[.services.gitea.ports[] | [.host_ip, .published, .target]]' <<<"$output")" = '[["127.0.0.1","4300",3000]]' ]
}

@test "runner-compose.yml se lit sans adresse de forge, et rend les labels des constantes quand LCARS_RUNNER_LABELS manque" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.act.environment.GITEA_RUNNER_LABELS' <<<"$output")" = shell:docker://alpine:temoin ]
}

@test "runner-compose.yml : le daemon lit une config qui porte la capacité des constantes, au chemin que CONFIG_FILE nomme" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local cible
  cible="$(jq -r '.services.act.configs[] | select(.source == "runner") | .target' <<<"$output")"
  [ -n "$cible" ]
  # sans CONFIG_FILE, run.sh ne passe pas --config : le fichier serait monté et jamais lu
  [ "$(jq -r '.services.act.environment.CONFIG_FILE' <<<"$output")" = "$cible" ]
  [ "$(jq -r '.configs.runner.content' <<<"$output" | head -3)" = "$(printf 'runner:\n  capacity: 7\n  timeout: 42m')" ]
  # et la constante manquante est un refus qui la nomme, pas un daemon à la capacité de l'image
  grep -v '^PROV_RUNNER_CAPACITY=' "$CONST" > "$BATS_TEST_TMPDIR/sans-capacite.env"
  run rendu "$MEM" docker compose --env-file "$BATS_TEST_TMPDIR/sans-capacite.env" -f "$DOCKER/runner-compose.yml" -p r config -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"PROV_RUNNER_CAPACITY absent"* ]]
  # le plafond d'exécution d'un job est la borne de la forge, celle sur laquelle le runtime s'appuie :
  # absent, c'est un refus qui le nomme, pas le défaut silencieux de l'image
  grep -v '^PROV_RUNNER_JOB_TIMEOUT=' "$CONST" > "$BATS_TEST_TMPDIR/sans-plafond.env"
  run rendu "$MEM" docker compose --env-file "$BATS_TEST_TMPDIR/sans-plafond.env" -f "$DOCKER/runner-compose.yml" -p r config -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"PROV_RUNNER_JOB_TIMEOUT absent"* ]]
}

# ⚖ capitaine, 2026-10-14 : chaque job re-tirait ses paquets (163 Mo par run, banc 2005). Le runner
# monte ses caches dans chaque job ; un volume qu'il n'autorise pas (`valid_volumes`) est retiré du
# job SANS erreur — le cache serait muet, la CI verte, et les 163 Mo re-tirés.
@test "runner-compose.yml : chaque volume monté dans les jobs est autorisé, et le fichier apt est là où l'option le prend" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf sources autorises src
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  sources="$(grep -oE -- '--volume [^: ]+' <<<"$conf" | awk '{print $2}')"
  [ "$(wc -l <<<"$sources")" -ge 5 ]
  autorises="$(awk '/valid_volumes:/{v=1;next} v && /^ *- /{print $2} v && !/^ *- /{v=0}' <<<"$conf")"
  for src in $sources; do
    grep -qxF -- "$src" <<<"$autorises" || { echo "volume monté mais non autorisé : $src"; return 1; }
  done
  # buildroot n'a pas de dossier de sources hors de l'arbre du job : la variable doit nommer le volume
  local dl
  dl="$(grep -oE -- '--env BR2_DL_DIR=[^ ]+' <<<"$conf" | cut -d= -f2)"
  [ -n "$dl" ]
  grep -qE -- "--volume lcars-ci-buildroot-dl:$dl\$" <<<"$conf"
  # le fichier apt monté dans les jobs est celui que compose pose dans le runner
  grep -qE -- '--volume /etc/lcars-runner/apt-proxy.conf:/etc/apt/apt.conf.d/[^:]+:ro' <<<"$conf"
  [ "$(jq -r '.services.act.configs[] | select(.source == "apt-proxy") | .target' <<<"$output")" = /etc/lcars-runner/apt-proxy.conf ]
}

# ⚖ 2026-10-21 : un job Rust réinstallait rustup, sa toolchain et ses crates à chaque run (cyclops,
# ~73 Go d'Internet en 25 h). Les caches sont montés sur les chemins par défaut de rustup et cargo, et
# AUCUNE variable ne les désigne : une image qui porte son propre CARGO_HOME (ex. `rust:*`, sous
# /usr/local) le garde — une variable posée par le runner l'enverrait sur un volume sans toolchain.
# ⚖ 2026-10-22 (relecture hostile) : de ~/.cargo, seuls les téléchargements sont communs — sa config,
# ses identifiants et ses binaires, partagés, passaient d'un projet à tous les autres.
@test "runner-compose.yml : rustup et les téléchargements de cargo gardent leur dossier d'un job à l'autre, sur leurs chemins par défaut, sans variable qui les désigne" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf volumes
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  volumes="$(grep -oE -- '--volume [^ ]+' <<<"$conf")"
  grep -qxF -- "--volume lcars-ci-rustup:/root/.rustup" <<<"$volumes"
  grep -qxF -- "--volume lcars-ci-cargo-registry:/root/.cargo/registry" <<<"$volumes"
  grep -qxF -- "--volume lcars-ci-cargo-git:/root/.cargo/git" <<<"$volumes"
  # rien d'autre de ~/.cargo : ni le dossier entier, ni bin/, config.toml ou credentials.toml
  [ "$(grep -cE -- ':/root/\.cargo(/|$)' <<<"$volumes")" -eq 2 ]
  refute grep -qE -- '--env (CARGO_HOME|RUSTUP_HOME)=' <<<"$conf"
}

# ⚖ 2026-11-03 (ticket 63) : un job d'als-app passait 11 min à réinstaller uv et son Python sur un lien
# lent, 35 jobs derrière. uv garde son cache sur son chemin par défaut, sans variable : un workflow qui
# pose son UV_CACHE_DIR le garde. Le répertoire libre, lui, n'a pas de chemin par défaut : la variable
# le nomme, et nomme le chemin même où le volume est monté.
@test "runner-compose.yml : le cache de uv sur son chemin par défaut sans variable, et un répertoire libre persistant que LCARS_CI_CACHE_DIR nomme" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf volumes autorises libre
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  volumes="$(grep -oE -- '--volume [^ ]+' <<<"$conf")"
  autorises="$(awk '/valid_volumes:/{v=1;next} v && /^ *- /{print $2} v && !/^ *- /{v=0}' <<<"$conf")"
  grep -qxF -- "--volume lcars-ci-uv:/root/.cache/uv" <<<"$volumes" || { echo "$conf"; return 1; }
  grep -qxF lcars-ci-uv <<<"$autorises"
  refute grep -qE -- '--env UV_[A-Z_]+=' <<<"$conf"
  libre="$(grep -oE -- '--env LCARS_CI_CACHE_DIR=[^ ]+' <<<"$conf" | cut -d= -f2)"
  [ -n "$libre" ] || { echo "$conf"; return 1; }
  grep -qxF -- "--volume lcars-ci-cache:$libre" <<<"$volumes"
  grep -qxF lcars-ci-cache <<<"$autorises"
  # un chemin absolu, ni sous un autre cache monté ni au-dessus de l'un d'eux : il ne masque rien
  [[ "$libre" == /* ]]
  local cible
  for cible in $(sed -E 's/^--volume [^:]+:([^:]+).*$/\1/' <<<"$volumes"); do
    [ "$cible" = "$libre" ] && continue
    [[ "$libre/" != "$cible"/* && "$cible/" != "$libre"/* ]] || { echo "$libre et $cible s'emboîtent"; return 1; }
  done
}

# ⚖ 2026-11-26 (ci-banc, ticket 378) : sans cache, `go test` recompilait la bibliothèque standard à
# chaque job, 133 Mo écrits (run 6580) contre 3,3 Mo cache rempli. Le cache de Go est monté sur le
# GOCACHE par défaut sous root, sans variable : un workflow qui pose son GOCACHE le garde. Monté sous
# un autre cache, ou au-dessus de l'un d'eux, il en masquerait un — ou serait masqué.
@test "runner-compose.yml : le cache de compilation de Go sur le GOCACHE par défaut, autorisé, sans variable, emboîté dans aucun autre montage" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf volumes autorises nom go=/root/.cache/go-build
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  volumes="$(grep -oE -- '--volume [^ ]+' <<<"$conf")"
  autorises="$(awk '/valid_volumes:/{v=1;next} v && /^ *- /{print $2} v && !/^ *- /{v=0}' <<<"$conf")"
  nom="$(sed -nE "s#^--volume ([^:/]+):$go\$#\1#p" <<<"$volumes")"
  [ -n "$nom" ] || { echo "aucun volume nommé sur $go :"; echo "$volumes"; return 1; }
  [[ "$nom" == lcars-ci-* ]]
  grep -qxF -- "$nom" <<<"$autorises" || { echo "$nom monté mais non autorisé"; return 1; }
  refute grep -qE -- '--env (GOCACHE|GOPATH|XDG_CACHE_HOME)=' <<<"$conf"
  local cible libre
  libre="$(grep -oE -- '--env LCARS_CI_CACHE_DIR=[^ ]+' <<<"$conf" | cut -d= -f2)"
  [ -n "$libre" ]
  for cible in $(sed -E 's/^--volume [^:]+:([^:]+).*$/\1/' <<<"$volumes") "$libre"; do
    [ "$cible" = "$go" ] && continue
    [[ "$go/" != "$cible"/* && "$cible/" != "$go"/* ]] || { echo "$go et $cible s'emboîtent"; return 1; }
  done
  [ "$(grep -cxF -- "--volume $nom:$go" <<<"$volumes")" -eq 1 ]
}

# ⚖ 2026-11-21 : sans init, le PID 1 d'un job (`sleep 10800`) ne ramasse aucun orphelin ; leurs zombies
# ont rempli l'espace PID racine de la VM (32 768), qui s'est éteinte. Chaque job de CHAQUE runner a son
# init, quelles que soient les options du runner, et chaque runner son plafond de tâches : celui qui
# l'atteint voit ses jobs échouer, pas la VM. Les trois runners de la forge (runner-lcars.md) se rendent
# ici par ce qui les distingue : rien (le code), cœurs et capacité (les images), privileged et options (LCARS).
# ⚖ 2026-12-01 : un job du runner du code a pris 19,7 Gio, et le noyau a fait deux OOM globaux. Chaque
# runner, celui d'un banc compris (forge-runner.sh --bench : ses deux surcouches empilées), porte aussi
# un plafond de mémoire, swap compris : celui que forge-runner.sh lui donne.
@test "runner-compose.yml : chaque runner pose --init dans les options de ses jobs, quelles que soient les siennes, et porte le plafond de tâches et celui de mémoire, swap compris" {
  local -a runners=(
    "LCARS_RUNNER_NAME=lcars-runner"
    "LCARS_RUNNER_NAME=lcars-runner LCARS_RUNNER_JOB_OPTIONS="
    "LCARS_RUNNER_NAME=lcars-runner-images LCARS_RUNNER_CPUS=8 PROV_RUNNER_CAPACITY=1"
    "LCARS_RUNNER_NAME=lcars-runner-lcars LCARS_RUNNER_CPUS=6 PROV_RUNNER_CAPACITY=1 LCARS_RUNNER_JOB_PRIVILEGED=true"
    "LCARS_RUNNER_NAME=lcars-runner-lcars LCARS_RUNNER_JOB_PRIVILEGED=true LCARS_RUNNER_JOB_OPTIONS=--security-opt+seccomp=unconfined"
    "LCARS_RUNNER_NAME=lcars-runner LCARS_BENCH_BASE=bt LCARS_RUNNER_NETWORK=bt-forge_default"
  )
  local r conf options plafond memoire swap vus=0 bancs=0
  local -a envs fichiers
  for r in "${runners[@]}"; do
    read -ra envs <<<"$r"
    # `+` tient l'espace d'une valeur dans la liste ci-dessus
    envs=("${envs[@]//+/ }")
    fichiers=(-f "$DOCKER/runner-compose.yml")
    if [[ "$r" == *LCARS_BENCH_BASE=* ]]; then
      fichiers+=(-f "$DOCKER/runner-network.yml" -f "$DOCKER/runner-compose.bench.yml"); bancs=$((bancs + 1))
    fi
    run rendu "$MEM" "${envs[@]}" docker compose --env-file "$CONST" "${fichiers[@]}" -p r config --format json
    [ "$status" -eq 0 ] || { echo "$r : $output"; return 1; }
    conf="$(jq -r '.configs.runner.content' <<<"$output")"
    options="$(sed -n '/^ *options: >-$/,/^ *valid_volumes:$/p' <<<"$conf")"
    grep -qxE ' *--init' <<<"$options" || { echo "$r : pas de --init dans les options des jobs"; echo "$conf"; return 1; }
    # les options du runner s'ajoutent, elles ne remplacent rien
    if [[ "$r" == *LCARS_RUNNER_JOB_OPTIONS=--* ]]; then
      grep -qxE ' *--security-opt seccomp=unconfined' <<<"$options" || { echo "$r : ses options manquent"; echo "$conf"; return 1; }
    fi
    plafond="$(jq -r '.services.act.pids_limit' <<<"$output")"
    [[ "$plafond" =~ ^[1-9][0-9]*$ ]] || { echo "$r : pas de plafond de tâches ($plafond)"; return 1; }
    # quatre runners sur la VM (les trois de la forge et un banc) laissent un quart de l'espace PID
    # racine (32 768) au reste de la VM — le calcul est dans le compose
    [ $((4 * plafond)) -le $((32768 * 3 / 4)) ] || { echo "$r : 4 × $plafond ne laisse pas un quart de 32 768"; return 1; }
    # la mémoire : la valeur posée, telle quelle ; swap compris = mémoire + swap bornées à la même valeur
    memoire="$(jq -r '.services.act.mem_limit // empty' <<<"$output")"
    swap="$(jq -r '.services.act.memswap_limit // empty' <<<"$output")"
    [ "$memoire" = "${MEM#*=}" ] || { echo "$r : plafond de mémoire « $memoire », attendu ${MEM#*=}"; return 1; }
    [ "$swap" = "${MEM#*=}" ] || { echo "$r : plafond mémoire + swap « $swap », attendu ${MEM#*=}"; return 1; }
    vus=$((vus + 1))
  done
  # GARDE D'INSTRUMENT : chaque runner est passé par la boucle, le banc compris
  [ "$vus" -eq "${#runners[@]}" ]
  [ "$bancs" -eq 1 ]
}

# ⚖ 2026-12-02 : « sans échappatoire » — un runner rendu sans son plafond de mémoire est un refus qui
# nomme la variable, pas un runner sans plafond — vide comme absente.
@test "runner-compose.yml sans plafond de mémoire est refusé, et le refus nomme la variable ; le plafond est en dur dans le compose" {
  run rendu docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_RUNNER_MEMORY absent"* ]] || { echo "$output"; return 1; }
  run rendu LCARS_RUNNER_MEMORY= docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_RUNNER_MEMORY absent"* ]] || { echo "$output"; return 1; }
  # aucun défaut : la variable est exigée aux deux clés, sous `:?`
  [ "$(grep -cE '^    (mem_limit|memswap_limit): "?\$\{LCARS_RUNNER_MEMORY:\?' "$DOCKER/runner-compose.yml")" -eq 2 ]
}

# reste, autorisé quand c'est un volume.
@test "runner-compose.yml : les caches et options des jobs d'avant uv sont tous là" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf autorises v
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  autorises="$(awk '/valid_volumes:/{v=1;next} v && /^ *- /{print $2} v && !/^ *- /{v=0}' <<<"$conf")"
  for v in lcars-ci-pip:/root/.cache/pip lcars-ci-npm:/root/.npm lcars-ci-buildroot-dl:/root/.buildroot-dl \
           lcars-ci-buildroot-ccache:/root/.buildroot-ccache lcars-ci-rustup:/root/.rustup \
           lcars-ci-cargo-registry:/root/.cargo/registry lcars-ci-cargo-git:/root/.cargo/git; do
    grep -qxF -- "--volume $v" <<<"$(grep -oE -- '--volume [^ ]+' <<<"$conf")" || { echo "volume perdu : $v"; return 1; }
    grep -qxF -- "${v%%:*}" <<<"$autorises" || { echo "volume non autorisé : ${v%%:*}"; return 1; }
  done
  grep -qF -- '--env BR2_DL_DIR=/root/.buildroot-dl' <<<"$conf"
  grep -qF -- '--add-host lcars-apt-cache:host-gateway' <<<"$conf"
  grep -qxF /etc/lcars-runner/apt-proxy.conf <<<"$autorises"
  grep -qxF /etc/lcars-runner/apt-proxy-detect <<<"$autorises"
}

# ⚖ 2026-10-19 : la CI de LCARS monte des bacs à sable (bwrap, `unshare -Ur`) ; un workflow ne peut pas
# demander les options qui le permettent (le runner les retire), seule sa config les porte — et elles
# valent pour chaque job qu'il sert. Le runner du code sert tous les projets : il n'en porte AUCUNE ; un
# runner qui en porte les reçoit par LCARS_RUNNER_JOB_OPTIONS (forge-runner.sh --job-options).
@test "runner-compose.yml : le runner du code ne lève rien pour ses jobs ; un runner qui en reçoit les pose dans sa config, sans privileged" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  refute grep -qE -- '--security-opt|--privileged|privileged: *true|--cap-add|--device' <<<"$conf"
  run rendu "$MEM" LCARS_RUNNER_JOB_OPTIONS="--security-opt seccomp=unconfined --security-opt systempaths=unconfined" \
    docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  # dans les options des jobs, pas ailleurs dans la config
  grep -qE -- '^ *--security-opt seccomp=unconfined --security-opt systempaths=unconfined$' \
    <<<"$(sed -n '/^ *options: >-$/,/^ *valid_volumes:$/p' <<<"$conf")" || { echo "$conf"; return 1; }
  refute grep -qE -- '--privileged|privileged: *true' <<<"$conf"
  grep -qxE ' *privileged: false' <<<"$conf"
}

# ⚖ 2026-10-23 : systempaths=unconfined ne passe pas le runner (il saute les listes vides en fusionnant
# `options`) ; le runner de LCARS met ses jobs en privileged par sa config, sous `container:`.
@test "runner-compose.yml : LCARS_RUNNER_JOB_PRIVILEGED met les jobs en privileged dans la section container de la config" {
  run rendu "$MEM" LCARS_RUNNER_JOB_PRIVILEGED=true \
    docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  grep -qxE ' *privileged: true' <<<"$(sed -n '/^container:$/,/^ *options:/p' <<<"$conf")" || { echo "$conf"; return 1; }
  [ "$(grep -c 'privileged:' <<<"$conf")" -eq 1 ]
}

# ⚖ 2026-10-17 : un dossier apt partagé tuait le second job simultané sur son verrou. apt passe par
# le cache du daemon embarqué ; le nom que le fichier apt vise est celui que chaque job résout.
@test "runner-compose.yml : l'apt des jobs passe par le cache quand il répond, en direct sinon, https toujours en direct, sans empreinte ; aucun dossier apt partagé" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local conf apt script cible hote
  conf="$(jq -r '.configs.runner.content' <<<"$output")"
  apt="$(jq -r '.configs["apt-proxy"].content' <<<"$output")"
  # le script que apt exécute : celui que compose pose (droits d'exécution), monté là où la conf le nomme
  script="$(sed -nE 's|^Acquire::http::Proxy-Auto-Detect "([^"]+)";$|\1|p' <<<"$apt")"
  [ -n "$script" ]
  grep -qxF -- "--volume /etc/lcars-runner/apt-proxy-detect:$script:ro" <<<"$(grep -oE -- '--volume [^ ]+' <<<"$conf")"
  [ "$(jq -r '.services.act.configs[] | select(.source == "apt-proxy-detect") | "\(.target) \(.mode)"' <<<"$output")" = "/etc/lcars-runner/apt-proxy-detect 0555" ]
  # le nom qu'il vise est celui que chaque job résout
  hote="$(jq -r '.configs["apt-proxy-detect"].content' <<<"$output" | sed -nE 's|^ *echo http://([^:/]+):3142$|\1|p')"
  [ "$hote" = lcars-apt-cache ]
  grep -qxF -- "--add-host $hote:host-gateway" <<<"$(grep -oE -- '--add-host [^ ]+' <<<"$conf")"
  # https hérite sinon du proxy http, et apt-cacher-ng refuse le tunnel
  grep -qxF 'Acquire::https::Proxy "DIRECT";' <<<"$apt"
  # apt-cacher-ng 3.7.4 laisse sans réponse l'un de deux clients simultanés sur une liste demandée par empreinte
  grep -qxF 'Acquire::By-Hash "no";' <<<"$apt"
  refute grep -qE -- '--volume [^ ]+:/(var/lib/apt|var/cache/apt)' <<<"$conf"
  # deux jobs à la fois : la raison même du cache — la VRAIE constante de l'installeur, pas celle du
  # rendu de ce témoin
  [ "$(sed -nE 's/^PROV_RUNNER_CAPACITY=([0-9]+)$/\1/p' "$BATS_TEST_DIRNAME/../../installer-constants.env")" -ge 2 ]
}

@test "le script de repli d'apt, tel que posé : https et un cache injoignable vont en DIRECT, un cache qui répond est le proxy" {
  run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -p r config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # compose rend `$` échappé en `$$` ; le fichier posé porte `$`
  jq -r '.configs["apt-proxy-detect"].content | gsub("\\$\\$"; "$")' <<<"$output" > "$BATS_TEST_TMPDIR/detect"
  [ "$(head -1 "$BATS_TEST_TMPDIR/detect")" = '#!/bin/bash' ]
  run bash "$BATS_TEST_TMPDIR/detect" https://packages.microsoft.com/ubuntu/24.04/prod
  [ "$output" = DIRECT ]
  # un cache absent : le même script, l'hôte remplacé par un nom qui ne se résout nulle part
  # (`.invalid`, RFC 6761). Pas `lcars-apt-cache` tel quel : dans un job de la CI de LCARS, le
  # runner le résout (`--add-host`) et le cache y répond — le témoin y lisait le proxy.
  sed -e "s|lcars-apt-cache/3142|lcars-apt-cache.invalid/3142|" "$BATS_TEST_TMPDIR/detect" > "$BATS_TEST_TMPDIR/detect-absent"
  run bash "$BATS_TEST_TMPDIR/detect-absent" http://archive.ubuntu.com/ubuntu
  [ "$output" = DIRECT ]
  # un cache qui écoute : le même script, l'hôte remplacé par la boucle locale
  command -v socat >/dev/null || skip "socat absent : le cas « cache vivant » se prouve au banc"
  local port=$((30000 + RANDOM % 20000))
  socat "TCP-LISTEN:$port,bind=127.0.0.1,fork,reuseaddr" /dev/null & local ecoute=$!
  sed -e "s|lcars-apt-cache/3142|127.0.0.1/$port|" "$BATS_TEST_TMPDIR/detect" > "$BATS_TEST_TMPDIR/detect-local"
  local _n; for _n in 1 2 3 4 5 6 7 8 9 10; do bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null && break; sleep 0.2; done
  run bash "$BATS_TEST_TMPDIR/detect-local" http://archive.ubuntu.com/ubuntu
  kill "$ecoute" 2>/dev/null || true
  [ "$output" = http://lcars-apt-cache:3142 ]
}

@test "runner-network.yml met le runner sur le réseau externe qu'on lui nomme, et l'exige" {
  local base=(docker compose --env-file "$CONST" -f "$DOCKER/runner-compose.yml" -f "$DOCKER/runner-network.yml" -p r config)
  run rendu "$MEM" "${base[@]}" -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_RUNNER_NETWORK absent"* ]]
  run rendu "$MEM" LCARS_RUNNER_NETWORK=bt-forge_default "${base[@]}" --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '.networks.default | [.name, .external]' <<<"$output")" = '["bt-forge_default",true]' ]
}

@test "lcars-home et lcars-var portent un nom écrit, celui que compose leur donnait : <projet>_<clé>, qu'une clé renommée ne change pas" {
  run rendu LCARS_STORE_PREFIX=p docker compose --env-file "$CONST" -f "$CF" -p p config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '[.volumes["lcars-home"].name, .volumes["lcars-var"].name]' <<<"$output")" = '["p_lcars-home","p_lcars-var"]' ]
  # compose remplit toujours le nom du projet (mesuré : -p "", variable vide, fichier d'env) ; un compose qui ne le
  # remplirait pas rendrait « _lcars-home », un /home vide : l'écriture du nom refuse le vide
  [ "$(grep -cE '^    name: "\$\{COMPOSE_PROJECT_NAME:\?[^}]+\}_lcars-(home|var)"$' "$CF")" -eq 2 ]
  # la même instance, clés renommées dans une copie : le volume monté sur /home ne change pas de nom
  local copie="$BATS_TEST_TMPDIR/docker-compose.yml"
  sed -E 's/^(  |      - )lcars-home:/\1maisons:/; s/^(  |      - )lcars-var:/\1etat:/' "$CF" > "$copie"
  cp "$DOCKER/lcars-hardened-seccomp.json" "$BATS_TEST_TMPDIR/"
  run rendu LCARS_STORE_PREFIX=p docker compose --env-file "$CONST" -f "$copie" -p p config --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -r '.services.lcars.volumes[] | select(.target == "/home") | .source' <<<"$output")" = maisons ]
  [ "$(jq -r '.volumes.maisons.name' <<<"$output")" = p_lcars-home ]
  [ "$(jq -r '.volumes.etat.name' <<<"$output")" = p_lcars-var ]
}

@test "l'override de banc : la forge interne et la source des constantes, et le marqueur du banc sur le conteneur et ses volumes" {
  local base=(docker compose --env-file "$CONST" -f "$CF" -f "$DOCKER/docker-compose.bench.yml" -p bt-fleet config)
  run rendu LCARS_STORE_PREFIX=bt-fleet LCARS_DEVFORGE_NETWORK=bt-forge_default "${base[@]}" -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_BENCH_BASE absent"* ]]
  run rendu LCARS_STORE_PREFIX=bt-fleet LCARS_DEVFORGE_NETWORK=bt-forge_default LCARS_BENCH_BASE=bt "${base[@]}" --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local j="$output"
  [ "$(jq -r '.services.lcars.environment.FORGE_BASE_URL' <<<"$j")" = http://forge-temoin:3000 ]
  [ "$(jq -r '.services.lcars.environment.LCARS_SOURCE_REMOTE' <<<"$j")" = "http://forge-temoin:3000/$(sed -n 's/^PROV_BUNDLED_CATALOGUE=//p' "$CONST")/lcars-fleet.git" ]
  [ "$(jq -c '[.services.lcars.labels["lcars.bench"], .volumes["lcars-home"].labels["lcars.bench"], .volumes["lcars-var"].labels["lcars.bench"]]' <<<"$j")" = '["bt","bt","bt"]' ]
  [ "$(jq -c '.networks.devforge | [.name, .external]' <<<"$j")" = '["bt-forge_default",true]' ]
}

@test "la forge et le runner d'un poste ne portent aucun label ; leur surcouche de banc marque service et volumes, et exige la base" {
  local f svc j
  for f in forge-compose:gitea runner-compose:act; do
    svc="${f#*:}"; f="${f%:*}"
    # un label, même vide, entre dans l'empreinte que compose compare : la forge d'un poste reprise à la main serait recréée
    run rendu "$MEM" LCARS_BENCH_BASE=bt docker compose --env-file "$CONST" -f "$DOCKER/$f.yml" -p x config --format json
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(jq -c --arg s "$svc" '[.services[$s].labels, (.volumes[] | .labels)] | map(select(. != null))' <<<"$output")" = '[]' ]
    run rendu "$MEM" docker compose --env-file "$CONST" -f "$DOCKER/$f.yml" -f "$DOCKER/$f.bench.yml" -p x config -q
    [ "$status" -ne 0 ]
    [[ "$output" == *"LCARS_BENCH_BASE absent"* ]]
    run rendu "$MEM" LCARS_BENCH_BASE=bt docker compose --env-file "$CONST" -f "$DOCKER/$f.yml" -f "$DOCKER/$f.bench.yml" -p x config --format json
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    j="$output"
    # le service ET chacun de ses volumes, quel que soit leur nombre
    [ "$(jq -c --arg s "$svc" '[.services[$s].labels["lcars.bench"]] + [.volumes[].labels["lcars.bench"]] | [length >= 3, unique]' <<<"$j")" = '[true,["bt"]]' ]
  done
}

@test "l'override des secrets exige ses deux chemins, et monte ceux qu'on lui donne" {
  local base=(docker compose --env-file "$CONST" -f "$CF" -f "$DOCKER/docker-compose.secrets.yml" -p p config)
  run rendu LCARS_STORE_PREFIX=p LCARS_CONTAINER_MASTER_TOKEN=/s/maitre "${base[@]}" -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_CONTAINER_SEED absent"* ]]
  run rendu LCARS_STORE_PREFIX=p LCARS_CONTAINER_SEED=/s/graine "${base[@]}" -q
  [ "$status" -ne 0 ]
  [[ "$output" == *"LCARS_CONTAINER_MASTER_TOKEN absent"* ]]
  run rendu LCARS_STORE_PREFIX=p LCARS_CONTAINER_MASTER_TOKEN=/s/maitre LCARS_CONTAINER_SEED=/s/graine "${base[@]}" --format json
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(jq -c '[.secrets.forge_master_token.file, .secrets.forge_seed_password.file]' <<<"$output")" = '["/s/maitre","/s/graine"]' ]
}
