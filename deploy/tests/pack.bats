#!/usr/bin/env bats
# bats file_tags=integration
# témoins de deploy/pack.sh — le refus d'un arbre modifié, le kit et son nom, la porte de la version, le tiroir, ce que la publication dit du jeton

load refute
load support/minisign_double

setup() {
  local _v
  while read -r _v; do unset "$_v" 2>/dev/null || true; done \
    < <(compgen -v | grep -E '^(LCARS_|PROV_)' || true)
  SRC="$BATS_TEST_DIRNAME/../pack.sh"; [ -f "$SRC" ]
  RACINE_REELLE="$BATS_TEST_DIRNAME/../.."
  R="$BATS_TEST_TMPDIR/depot"
  mkdir -p "$R/deploy/lib" "$R/deploy/modules.d" "$R/deploy/docker" "$R/runtime/etc" "$R/runtime/bin" "$R/runtime/services" \
           "$R/assets/avatars" "$R/assets/favicon" "$R/assets/github.io"
  cp "$SRC" "$R/deploy/pack.sh"
  cp "$RACINE_REELLE"/deploy/lib/*.sh "$R/deploy/lib/"
  cp "$RACINE_REELLE/deploy/system.manifest" "$RACINE_REELLE/deploy/installer-constants.env" "$R/deploy/"
  cp "$RACINE_REELLE/install.sh" "$R/install.sh"
  cp "$RACINE_REELLE/runtime/etc/release.manifest" "$RACINE_REELLE/runtime/etc/fleet.env.template" "$R/runtime/etc/"
  local n
  while read -r n _; do [[ -n "$n" && "$n" != \#* ]] || continue; cp "$RACINE_REELLE/runtime/bin/$n" "$R/runtime/bin/"; done < "$R/runtime/etc/release.manifest"
  cp "$RACINE_REELLE"/runtime/bin/lcars-toolchain-converge "$RACINE_REELLE"/runtime/bin/lcars-authority-ask "$R/runtime/bin/"
  for n in $(sed -n 's/^PROV_HELPERS\(_DATA\)\{0,1\}=//p' "$R/deploy/installer-constants.env") lcars.bashrc; do
    cp "$RACINE_REELLE/runtime/services/$n" "$R/runtime/services/"
  done
  # ⚖ décision 3 : les FAITS de la machine et leur lecteur shell voyagent par PROV_EMBEDDED, donc
  # hors des deux listes ci-dessus — et `kit-verify` les exige, parce qu'un kit sans eux ne démarre
  # ni l'installeur ni un geste du produit.
  mkdir -p "$R/runtime/services/lib"
  cp "$RACINE_REELLE/runtime/etc/facts.env" "$R/runtime/etc/"
  cp "$RACINE_REELLE/runtime/services/lib/facts.sh" "$RACINE_REELLE/runtime/services/lib/uid-bounds.sh" "$RACINE_REELLE/runtime/services/lib/primitives.sh" "$R/runtime/services/lib/"
  printf 'png' > "$R/assets/avatars/a.png"; printf 'ico' > "$R/assets/favicon/f.ico"
  printf '{"name":"doc"}\n' > "$R/assets/github.io/package.json"
  cp "$RACINE_REELLE/deploy/docker/docker-compose.yml" "$R/deploy/docker/"; printf '{}\n' > "$R/deploy/docker/lcars-hardened-seccomp.json"
  printf 'dist\n_build\n' > "$R/.gitignore"
  export GATE_LOG="$BATS_TEST_TMPDIR/gate.log"
  printf '#!/usr/bin/env bash\necho gate >> "$GATE_LOG"\nexit "${STUB_GATE_RC:-0}"\n' > "$R/deploy/gate.sh"; chmod 0755 "$R/deploy/gate.sh"
  git -C "$R" init -q; git -C "$R" add -A; git -C "$R" -c user.email=t@t -c user.name=t commit -qm décor
  HEAD_SHA="$(git -C "$R" rev-parse --short HEAD)"; HEAD8="$(git -C "$R" rev-parse --short=8 HEAD)"
  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"; export PATH="$BIN:$PATH"
  export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  printf '#!/usr/bin/env bash\nprintf 27\n' > "$BIN/erl"
  cat > "$BIN/mix" <<'EOF'
#!/usr/bin/env bash
echo "mix $*" >> "$CALLS"
if [[ "$1" == release ]]; then
  rel=_build/prod/rel/lcars_fleet
  mkdir -p "$rel/bin" "$rel/lib/lcars_fleet-0.9.0/priv/api"
  printf '#!/bin/sh\nexit 0\n' > "$rel/bin/lcars_fleet"; chmod 0755 "$rel/bin/lcars_fleet"
  printf 'sha=%s\n' "${STUB_MIX_SHA:-$(git rev-parse --short HEAD)}" > "$rel/lib/lcars_fleet-0.9.0/priv/api/build_info.txt"
fi
exit 0
EOF
  cat > "$BIN/npm" <<'EOF'
#!/usr/bin/env bash
echo "npm $*" >> "$CALLS"
[[ "$1 $2" == "run build" ]] && { mkdir -p dist; printf '<html>doc</html>' > dist/index.html; }
exit 0
EOF
  printf '#!/usr/bin/env bash\necho "CURL $*" >> "$CALLS"; cat >/dev/null; printf 000\n' > "$BIN/curl"
  # le code part par « lcars publish run » : la doublure journalise son argv, STUB_LCARS_RC règle sa sortie
  printf '#!/usr/bin/env bash\necho "LCARS $*" >> "$CALLS"\n[[ "${STUB_LCARS_RC:-0}" == 0 ]] || echo "lcars: publication refusée (doublure)" >&2\nexit "${STUB_LCARS_RC:-0}"\n' > "$BIN/lcars"
  chmod 0755 "$BIN"/*
  export LCARS_PACK_DIR="$BATS_TEST_TMPDIR/packs"
  # le HOME du témoin : les liaisons se lisent sous $HOME/.lcars/publish, jamais celles de l'opérateur
  export HOME="$BATS_TEST_TMPDIR/home"; mkdir -p "$HOME"
  ARCH="$(uname -m)"
}

# lier [<dest_host> <dest_repo>] — origin = le projet atelier/lcars sur la forge du poste, lié vers la
# destination (défaut forge.decor, fleet/lcars-fleet)
ORIGIN_PROJET=atelier/lcars
lier() {
  git -C "$R" remote get-url origin >/dev/null 2>&1 || git -C "$R" remote add origin "http://forge.poste:3000/$ORIGIN_PROJET.git"
  mkdir -p "$HOME/.lcars/publish"
  jq -n --arg h "${1:-forge.decor}" --arg r "${2:-fleet/lcars-fleet}" \
    '{host: "forge.poste:3000", dest_host: $h, dest_repo: $r, base: "main"}' \
    > "$HOME/.lcars/publish/${ORIGIN_PROJET/\//__}.json"
}

teardown() {
  [[ -z "${SRV_PID:-}" ]] || { kill "$SRV_PID" 2>/dev/null || true; wait "$SRV_PID" 2>/dev/null || true; }
  [[ -z "${MUET_PID:-}" ]] || kill "$MUET_PID" 2>/dev/null || true
}

pack() { run bash "$R/deploy/pack.sh" "$@"; }

# servir_tiroir <dir> [port] — sert <dir> en http local (SRV_URL, SRV_PID, SRV_LOG : son stderr) et ne
# rend la main qu'une fois que le serveur a RÉPONDU. Sans port, un port libre pris à l'instant (bind sur
# 0) : deux CI partagent la machine. Le port sondé puis relâché peut être repris avant le bind du
# serveur, et l'installeur ne réessaie pas un téléchargement (`fetch`, install.sh) : sans l'attente, un
# serveur mort ou lent ne se voyait que par une assertion de sortie muette.
servir_tiroir() {
  local port="${2:-}"
  [[ -n "$port" ]] || port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  SRV_LOG="$BATS_TEST_TMPDIR/http.log"
  python3 -m http.server --bind 127.0.0.1 "$port" --directory "$1" > "$SRV_LOG" 2>&1 3>&- &
  SRV_PID=$!
  SRV_URL="http://127.0.0.1:$port"
  attendre_serveur
}

# attendre_serveur — attend une réponse http de SRV_URL, bornée à SRV_ATTENTE secondes (15 par défaut).
# Le client est python3, pas curl : le setup double curl dans $BIN, en tête du PATH, et la doublure
# « répond » toujours. Un serveur mort avant de répondre, ou muet jusqu'à la borne, est arrêté, et
# l'attente échoue en le nommant, son journal à la suite.
attendre_serveur() {
  local cause
  cause="$(python3 - "$SRV_URL/" "$SRV_PID" "${SRV_ATTENTE:-15}" 2>&1 <<'PY'
import sys, time, urllib.request
url, pid, borne = sys.argv[1], sys.argv[2], float(sys.argv[3])
def vivant():
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except FileNotFoundError:
        return False
ouvreur = urllib.request.build_opener(urllib.request.ProxyHandler({}))  # le serveur lui-même, jamais un proxy de l'environnement
fin = time.monotonic() + borne
while True:
    if not vivant():
        sys.exit("mort avant d'avoir répondu")
    reste = fin - time.monotonic()
    if reste <= 0:
        sys.exit(f"muet après {borne:g} s")
    try:
        ouvreur.open(url, timeout=min(1.0, reste)).close()
        sys.exit(0)
    except Exception:
        time.sleep(0.1)
PY
)" && return 0
  kill "$SRV_PID" 2>/dev/null || true
  wait "$SRV_PID" 2>/dev/null || true
  { echo "serveur http de décor (python3 -m http.server, $SRV_URL, pid $SRV_PID) : $cause"
    echo "--- son journal ($SRV_LOG) :"; cat "$SRV_LOG" 2>/dev/null || true; } >&2
  return 1
}

# port_tenu — un port DÉJÀ tenu par une écoute qui n'accepte jamais, liée avant que la main revienne :
# MUET_PORT, MUET_PID (détachée, tuée au teardown)
port_tenu() {
  local l
  l="$(python3 3>&- - <<'PY'
import os, socket, sys, time
s = socket.socket(); s.bind(("127.0.0.1", 0)); s.listen(1)
pid = os.fork()
if pid:
    print(s.getsockname()[1], pid); sys.exit(0)
os.closerange(3, s.fileno()); os.closerange(s.fileno() + 1, 1024)
n = os.open(os.devnull, os.O_RDWR)
for fd in (0, 1, 2):
    os.dup2(n, fd)
time.sleep(120)
PY
)"
  MUET_PORT="${l% *}"; MUET_PID="${l#* }"
}

forge_qui_repond() { # une forge Gitea doublée : le tag n'existe pas (ou FORGE_TAG_CODE), la release se crée
  cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
out=""; m=GET; url=""; prev=""; entete=""
for a in "$@"; do case "$prev" in -o) out="$a" ;; -X) m="$a" ;; -H) [[ "$a" != @- ]] || entete="$(cat)" ;; esac; [[ "$a" == http* ]] && url="$a"; prev="$a"; done
echo "CURL $m $url" >> "$CALLS"
# ce que curl reçoit du jeton : son entrée, son argv, son environnement
printf '%s\n' "$entete" >> "$CALLS.entetes"
printf '%s\n' "$*" >> "$CALLS.argv"
env >> "$CALLS.env"
case "$m $url" in
  "GET "*/releases/tags/*) printf '{}' > "$out"; printf '%s' "${FORGE_TAG_CODE:-404}" ;;
  "POST "*/releases)       printf '{"id":1}' > "$out"; printf 201 ;;
  "POST "*/assets*)        : > "$out"; printf 201 ;;
  "PATCH "*)               : > "$out"; printf 200 ;;
  *) printf 599 ;;
esac
EOF
  chmod 0755 "$BIN/curl"
}

docker_double() { # un daemon doublé qui journalise ; STUB_MANIFEST=absent|present|injoignable, STUB_PUSH_RC, STUB_ANONYME=public|prive, STUB_REGISTRE_REV
  cat > "$BIN/docker" <<'EOF'
#!/usr/bin/env bash
# anonyme : un magasin de configuration nommé qui ne porte aucun identifiant
anonyme=""; [[ -n "${DOCKER_CONFIG:-}" && ! -e "$DOCKER_CONFIG/config.json" ]] && anonyme=" (anonyme)"
echo "DOCKER $*$anonyme" >> "$CALLS"
case "$1" in
  version) exit 0 ;;
  # le tag local du registre porte la révision du kit (le tag d'une passe précédente) ; tiré, il porte celle du registre
  pull)    : > "$CALLS.tire" ;;
  image)   if [[ -e "$CALLS.tire" ]]; then printf '%s\n' "${STUB_REGISTRE_REV:-$(git rev-parse --short=8 HEAD)}"; else git rev-parse --short=8 HEAD; fi ;;
  login)   cat >/dev/null ;;
  manifest)
    if [[ -n "$anonyme" ]]; then
      [[ "${STUB_ANONYME:-public}" == public ]] && exit 0
      echo "unauthorized: authentication required" >&2; exit 1
    fi
    case "${STUB_MANIFEST:-absent}" in
      present) exit 0 ;;
      absent) echo "no such manifest: $3" >&2; exit 1 ;;
      *) echo "Get https://registre: dial tcp: i/o timeout" >&2; exit 1 ;;
    esac ;;
  push) echo "a1b2c3: Pushing"; [[ -z "${STUB_PUSH_SLEEP:-}" ]] || sleep "$STUB_PUSH_SLEEP"; echo "a1b2c3: Pushed"; exit "${STUB_PUSH_RC:-0}" ;;
  buildx) [[ -z "${STUB_SANS_BUILDX:-}" ]] || { echo "docker: 'buildx' is not a docker command." >&2; exit 1; } ;;
esac
exit 0
EOF
  chmod 0755 "$BIN/docker"
  export DOCKER_HOST=unix:///daemon-double
}

publier() { # publier — une publication complète vers la destination de la liaison (forge https doublée), le jeton de l'opérateur dans un fichier ; les doublures se règlent par l'environnement de l'appel
  JETON="jeton-du-fichier-de-l-operateur"
  printf '%s\n' "$JETON" > "$BATS_TEST_TMPDIR/jeton-operateur"
  [[ -e "$HOME/.lcars/publish/${ORIGIN_PROJET/\//__}.json" ]] || lier
  run env LCARS_PACK_TAG=v9.9 LCARS_PACK_TOKEN_FILE="$BATS_TEST_TMPDIR/jeton-operateur" bash "$R/deploy/pack.sh" --publish
}

@test "un arbre modifié est refusé avant tout — ni gate, ni release" {
  printf 'x\n' >> "$R/install.sh"
  pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"pack: ERREUR — arbre modifié"* ]]
  [ ! -s "$GATE_LOG" ]
  [ ! -s "$CALLS" ]
}

@test "un fichier non suivi est refusé avant tout : le gate le lirait, le kit ne l'emporterait pas" {
  printf 'defmodule Neuf do end\n' > "$R/runtime/neuf.ex"
  pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"fichiers non suivis"* ]]
  [ ! -s "$GATE_LOG" ]
}

@test "un tag mal formé est refusé avant le gate" {
  LCARS_PACK_TAG='v1/2' pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"tag « v1/2 »"* ]]
  [ ! -s "$GATE_LOG" ]
}

@test "un tag qui nomme une tête (main, master, latest, une branche du dépôt) est refusé avant le gate : le compose du kit ne rafraîchirait jamais son image" {
  local t
  git -C "$R" branch release-courante
  for t in main master latest HEAD release-courante; do
    : > "$GATE_LOG"
    LCARS_PACK_TAG="$t" pack --no-image
    [ "$status" -eq 1 ] || { echo "$t : $output"; return 1; }
    [[ "$output" == *"tag « $t » : c'est un nom de tête"*"pull_policy: missing"*"LCARS_PACK_TAG=<version>"* ]]
    [ ! -s "$GATE_LOG" ]
  done
  # un tag git posé sur HEAD sous un nom de branche est refusé de même
  git -C "$R" tag release-courante
  pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"tag « release-courante » : c'est un nom de tête"* ]]
  [ ! -s "$GATE_LOG" ]
  # une version passe le refus et atteint le gate
  git -C "$R" tag -d release-courante >/dev/null
  STUB_GATE_RC=1 LCARS_PACK_TAG=v9.7 pack --no-image
  [ -s "$GATE_LOG" ]
}

@test "lancé en root : refus avant le gate" {
  run unshare -Ur bash "$R/deploy/pack.sh" --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"ne se lance pas en root"* ]]
  [ ! -s "$GATE_LOG" ]
}

@test "origin https avec identifiants et suffixe .git : la base de l'installeur n'emporte ni l'un ni l'autre" {
  git -C "$R" remote add origin https://utilisateur:jeton-secret@forge.example/Flotte/Depot.git
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^DOOR_BASE="https://forge.example/Flotte/Depot/releases/download/v9.9" ' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
  refute grep -q 'jeton-secret' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
  [[ "$output" != *"jeton-secret"* ]]
}

@test "origin en http : --publish sans liaison est refusé avant le gate, une forge surchargée en http aussi, et un tiroir local le dit sans refuser" {
  git -C "$R" remote add origin http://10.42.0.118:80/fleet/lcars
  LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"« fleet/lcars » (origin) n'est pas lié ($HOME/.lcars/publish/fleet__lcars.json)"*"lcars publish link fleet/lcars"* ]]
  [ ! -s "$GATE_LOG" ]
  # lié, la destination est en https ; une surcharge en http reste un refus avant le gate
  mkdir -p "$HOME/.lcars/publish"
  printf '{"dest_host":"forge.decor","dest_repo":"fleet/lcars-fleet"}\n' > "$HOME/.lcars/publish/fleet__lcars.json"
  LCARS_PACK_FORGE=http://forge.decor LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"n'est pas en https"*"LCARS_PACK_FORGE=https://"* ]]
  [ ! -s "$GATE_LOG" ]
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"base de l'installeur en clair"*"LCARS_DOOR_INSECURE_HTTP=1"* ]]
}

@test "LCARS_DOOR_BASE avec --publish est refusée : l'installeur publié chercherait son kit ailleurs" {
  lier
  LCARS_DOOR_BASE=http://banc.local:28090 LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_DOOR_BASE est posée"* ]]
  [ ! -s "$GATE_LOG" ]
}

@test "un second pack du même tag vide le tiroir de la version : aucun artefact d'avant n'y reste" {
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ]
  printf 'vieux\n' > "$LCARS_PACK_DIR/dist/v9.9/lcars-fleet-v9.9-otp26-$ARCH.tar.gz"
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ]
  [ ! -e "$LCARS_PACK_DIR/dist/v9.9/lcars-fleet-v9.9-otp26-$ARCH.tar.gz" ]
  refute grep -q 'otp26' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
}

@test "--publish : une release du tag déjà là est vue avant l'image — rien n'est poussé" {
  forge_qui_repond; docker_double
  FORGE_TAG_CODE=200 publier
  [ "$status" -eq 1 ]
  [[ "$output" == *"existe déjà"* ]]
  refute grep -q '^LCARS' "$CALLS"   # la garde précède la publication : rien ne part vers la destination
  refute grep -q '^DOCKER push' "$CALLS"
  refute grep -q '^CURL POST' "$CALLS"
}

@test "--publish : un registre qui ne dit pas si l'image existe est un refus, et le jeton est retiré du daemon" {
  forge_qui_repond; docker_double
  STUB_MANIFEST=injoignable publier
  [ "$status" -eq 1 ]
  [[ "$output" == *"le registre ne dit pas si"* ]]
  refute grep -q '^DOCKER push' "$CALLS"
  grep -q '^DOCKER logout forge.decor' "$CALLS"
}

@test "--publish : un push refusé laisse la release non créée, et le jeton est retiré du daemon" {
  forge_qui_repond; docker_double
  STUB_PUSH_RC=1 publier
  [ "$status" -eq 1 ]
  [[ "$output" == *"push de forge.decor/fleet/lcars-fleet:v9.9 refusé"* ]]
  refute grep -q '^CURL POST' "$CALLS"
  grep -q '^DOCKER logout forge.decor' "$CALLS"
}

@test "--publish complet : l'image poussée puis la release créée, le jeton jamais imprimé" {
  forge_qui_repond; docker_double
  publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^DOCKER push forge.decor/fleet/lcars-fleet:v9.9$' "$CALLS"
  local l_push l_post
  l_push="$(grep -n '^DOCKER push' "$CALLS" | cut -d: -f1)"; l_post="$(grep -n '^CURL POST .*/releases$' "$CALLS" | cut -d: -f1)"
  [ "$l_push" -lt "$l_post" ]
  [[ "$output" != *"$JETON"* ]]
  grep -q '^DOOR_IMAGE="forge.decor/fleet/lcars-fleet:v9.9"' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
  # l'image se bâtit depuis le kit posé dans l'étage : son Dockerfile, et l'arbre du kit pour contexte
  local build; build="$(grep '^DOCKER build ' "$CALLS")"
  [[ "$build" =~ ^DOCKER\ build\ -f\ (/[^\ ]+)/lcars_install/deploy/docker/Dockerfile\ .*\ ([^\ ]+)$ ]] || { echo "$build"; return 1; }
  [ "${BASH_REMATCH[2]}" = "${BASH_REMATCH[1]}/lcars_install" ] || { echo "contexte ${BASH_REMATCH[2]}, étage ${BASH_REMATCH[1]}"; return 1; }
  [[ "$build" == *" --build-arg GIT_SHA=$HEAD8 "*" -t lcars-fleet:v9.9 -t lcars-fleet:local "* ]]
  # ni provenance ni sbom : l'image publiée est un manifeste simple, pas un index OCI
  [[ "$build" == *" --provenance=false --sbom=false "* ]]
  # le compose du kit et celui du tiroir nomment l'image publiée de la version, celui du checkout reste local
  local x="$BATS_TEST_TMPDIR/x"; mkdir -p "$x"; tar -xzf "$LCARS_PACK_DIR/lcars-fleet-v9.9-otp27-$ARCH.tar.gz" -C "$x"
  grep -qF 'image: "${LCARS_IMAGE:-forge.decor/fleet/lcars-fleet:v9.9}"' "$x/lcars_install/deploy/docker/docker-compose.yml"
  grep -qF 'image: "${LCARS_IMAGE:-forge.decor/fleet/lcars-fleet:v9.9}"' "$LCARS_PACK_DIR/dist/v9.9/docker-compose.yml"
  grep -qF 'image: "${LCARS_IMAGE:-lcars-fleet:local}"' "$R/deploy/docker/docker-compose.yml"
}

@test "--publish : le code part d'abord, tagué — « lcars publish run <projet d'origin> --tag --source <sha complet> --sans-release », après la garde, avant le registre et la release" {
  forge_qui_repond; docker_double
  publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local sha; sha="$(git -C "$R" rev-parse HEAD)"
  [ "$(grep -c '^LCARS' "$CALLS")" -eq 1 ]
  grep -qx "LCARS publish run $ORIGIN_PROJET --tag v9.9 --source $sha --sans-release" "$CALLS"
  [[ "$output" == *"pack: code v9.9 → fleet/lcars-fleet (source $HEAD8)"* ]]
  local l_garde l_jalon l_registre l_post
  l_garde="$(grep -n '^CURL GET .*/releases/tags/v9.9$' "$CALLS" | cut -d: -f1)"
  l_jalon="$(grep -n '^LCARS publish run' "$CALLS" | cut -d: -f1)"
  l_registre="$(grep -nE '^DOCKER (login|manifest|tag|push|pull)' "$CALLS" | head -1 | cut -d: -f1)"
  l_post="$(grep -n '^CURL POST .*/releases$' "$CALLS" | cut -d: -f1)"
  [ -n "$l_garde" ]
  [ -n "$l_jalon" ]
  [ -n "$l_registre" ]
  [ -n "$l_post" ]
  [ "$l_garde" -lt "$l_jalon" ]
  [ "$l_jalon" -lt "$l_registre" ]
  [ "$l_jalon" -lt "$l_post" ]
}

@test "--publish : une publication du code refusée est un refus nommé — ni session au registre, ni image poussée, ni release (curl comme gh)" {
  forge_qui_repond; docker_double
  STUB_LCARS_RC=3 publier
  [ "$status" -eq 1 ]
  [[ "$output" == *"lcars: publication refusée (doublure)"*"pack: ERREUR — --publish : le code v9.9 n'est pas publié sur fleet/lcars-fleet (cause au-dessus) — ni image ni release publiées"* ]]
  grep -q '^LCARS publish run' "$CALLS"
  refute grep -qE '^DOCKER (login|manifest|tag|push)' "$CALLS"
  refute grep -qE '^CURL (POST|PATCH)' "$CALLS"
  # par gh, de même : aucune release, ni brouillon
  gh_double; lier github.com fleet/lcars-fleet; : > "$CALLS"
  STUB_LCARS_RC=1 publier_gh
  [ "$status" -eq 1 ]
  [[ "$output" == *"le code v9.9 n'est pas publié sur fleet/lcars-fleet"* ]]
  grep -q '^LCARS publish run' "$CALLS"
  refute grep -q '^GH release' "$CALLS"
}

@test "--publish : lcars absent du PATH est un refus nommé avant le gate, sans image ni release" {
  forge_qui_repond; lier; rm "$BIN/lcars"
  printf 'jeton\n' > "$BATS_TEST_TMPDIR/jeton"
  run env PATH="$BIN:/usr/bin:/bin" LCARS_PACK_TAG=v9.9 LCARS_PACK_TOKEN_FILE="$BATS_TEST_TMPDIR/jeton" \
    bash "$R/deploy/pack.sh" --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"--publish : lcars absent du PATH"*"« lcars publish run »"* ]]
  [ ! -s "$GATE_LOG" ]
  refute grep -qE '^CURL (POST|PATCH)' "$CALLS"
}

@test "--publish : la destination est celle de la liaison — garde, image, installeur et release sur son dépôt, rien vers origin ; LCARS_PACK_* la surchargent" {
  forge_qui_repond; docker_double
  lier forge.publique vitrine/lcars-pub
  publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'CURL GET https://forge.publique/api/v1/repos/vitrine/lcars-pub/releases/tags/v9.9' "$CALLS"
  grep -qx 'CURL POST https://forge.publique/api/v1/repos/vitrine/lcars-pub/releases' "$CALLS"
  grep -qx 'DOCKER push forge.publique/vitrine/lcars-pub:v9.9' "$CALLS"
  grep -q '^DOOR_BASE="https://forge.publique/vitrine/lcars-pub/releases/download/v9.9"' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
  [[ "$output" == *"pack: → https://forge.publique/vitrine/lcars-pub/releases/tag/v9.9"* ]]
  # la publication nomme le projet d'origin ; ni la garde, ni le registre, ni la release ne vont vers origin
  grep -q "^LCARS publish run $ORIGIN_PROJET " "$CALLS"
  refute grep -qE '^(CURL|DOCKER) .*(forge\.poste|atelier)' "$CALLS"
  # les surcharges l'emportent sur la liaison ; la publication reste celle du projet d'origin
  : > "$CALLS"
  LCARS_PACK_FORGE=https://forge.autre LCARS_PACK_OWNER=autre LCARS_PACK_REPO=depot publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'CURL POST https://forge.autre/api/v1/repos/autre/depot/releases' "$CALLS"
  grep -q "^LCARS publish run $ORIGIN_PROJET " "$CALLS"
  refute grep -qE '^(CURL|DOCKER) .*(forge\.publique|vitrine)' "$CALLS"
}

@test "--publish sans liaison : refus avant le gate qui nomme la liaison et « lcars publish link … » ; une liaison sans destination aussi" {
  git -C "$R" remote add origin https://forge.poste/atelier/lcars.git
  LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"pack: ERREUR — --publish : « atelier/lcars » (origin) n'est pas lié ($HOME/.lcars/publish/atelier__lcars.json) — « lcars publish link atelier/lcars --forge <forge> --as <dépôt> … » d'abord"* ]]
  [ ! -s "$GATE_LOG" ]
  [ ! -s "$CALLS" ]
  mkdir -p "$HOME/.lcars/publish"
  printf '{"dest_host":"forge.decor"}\n' > "$HOME/.lcars/publish/atelier__lcars.json"
  LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"--publish : la liaison $HOME/.lcars/publish/atelier__lcars.json ne nomme pas sa destination (dest_host, dest_repo)"* ]]
  [ ! -s "$GATE_LOG" ]
  [ ! -s "$CALLS" ]
}

@test "sans --publish ni forge, le compose du kit nomme l'image bâtie de la version ; sans image, il garde l'image locale" {
  docker_double
  git -C "$R" remote remove origin 2>/dev/null || true
  LCARS_PACK_TAG=v9.9 pack
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qF 'image: "${LCARS_IMAGE:-lcars-fleet:v9.9}"' "$LCARS_PACK_DIR/dist/v9.9/docker-compose.yml"
  LCARS_PACK_TAG=v9.8 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qF 'image: "${LCARS_IMAGE:-lcars-fleet:local}"' "$LCARS_PACK_DIR/dist/v9.8/docker-compose.yml"
}

@test "--publish rejoué : l'image du tag déjà publiée à la révision du kit est reprise sans push, tirée sans identifiants, et la release suit" {
  forge_qui_repond; docker_double
  STUB_MANIFEST=present publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q '^DOCKER push' "$CALLS"
  grep -q '^DOCKER pull -q forge.decor/fleet/lcars-fleet:v9.9$' "$CALLS"
  [[ "$output" == *"image déjà publiée à la révision $HEAD8 : forge.decor/fleet/lcars-fleet:v9.9 est reprise, rien n'est poussé"* ]]
  local l_anon l_post
  l_anon="$(grep -n '^DOCKER manifest inspect .* (anonyme)$' "$CALLS" | cut -d: -f1)"
  l_post="$(grep -n '^CURL POST .*/releases$' "$CALLS" | cut -d: -f1)"
  [ -n "$l_anon" ]
  [ "$l_anon" -lt "$l_post" ]
}

@test "--publish : une image du tag déjà publiée à une autre révision est un refus qui nomme les deux révisions, sans push ni release" {
  forge_qui_repond; docker_double
  STUB_MANIFEST=present STUB_REGISTRE_REV=0badc0de publier
  [ "$status" -eq 1 ]
  [[ "$output" == *"forge.decor/fleet/lcars-fleet:v9.9 existe déjà, à la révision « 0badc0de » et non $HEAD8"* ]]
  refute grep -q '^DOCKER push' "$CALLS"
  refute grep -q '^CURL POST' "$CALLS"
  grep -q '^DOCKER logout forge.decor' "$CALLS"
}

@test "--help rend l'usage, les prérequis et les codes de sortie, sans rien jouer" {
  pack --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"deploy/pack.sh --publish"*"PRÉ-REQUIS"*"bats et shellcheck"*"EXIT"* ]]
  [ ! -s "$GATE_LOG" ]
  [ ! -s "$CALLS" ]
}

@test "--publish : l'image poussée est tirée sans identifiants avant la release — privée, la release n'est pas créée et le geste est dit ; publique, la release suit" {
  forge_qui_repond; docker_double
  STUB_ANONYME=prive publier
  [ "$status" -eq 1 ]
  grep -q '^DOCKER push forge.decor/fleet/lcars-fleet:v9.9$' "$CALLS"
  grep -q '^DOCKER manifest inspect forge.decor/fleet/lcars-fleet:v9.9 (anonyme)$' "$CALLS"
  [[ "$output" == *"un tirage anonyme est refusé (unauthorized: authentication required)"*"la release n'est pas créée"* ]]
  [[ "$output" == *"sur GHCR, un paquet est privé à sa première publication, il se passe public dans ses réglages"* ]]
  refute grep -q '^CURL POST' "$CALLS"
  grep -q '^DOCKER logout forge.decor' "$CALLS"
  : > "$CALLS"
  STUB_ANONYME=public publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local l_push l_anon l_post
  l_push="$(grep -n '^DOCKER push' "$CALLS" | cut -d: -f1)"
  l_anon="$(grep -n '^DOCKER manifest inspect .* (anonyme)$' "$CALLS" | cut -d: -f1)"
  l_post="$(grep -n '^CURL POST .*/releases$' "$CALLS" | cut -d: -f1)"
  [ "$l_push" -lt "$l_anon" ]
  [ "$l_anon" -lt "$l_post" ]
  [[ "$output" == *"image tirable sans identifiants : forge.decor/fleet/lcars-fleet:v9.9"* ]]
}

@test "--publish : chaque appel à la forge reçoit le jeton par l'entrée de curl, le registre par celle de docker login ; ni argv ni environnement" {
  forge_qui_repond; docker_double
  sed -i 's/^  login)   cat >\/dev\/null ;;$/  login)   cat >> "$CALLS.login" ;;/' "$BIN/docker"
  publier
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^CURL' "$CALLS")" -gt 0 ]
  [ "$(grep -cx "Authorization: token $JETON" "$CALLS.entetes")" -eq "$(grep -c '^CURL' "$CALLS")" ]
  [ "$(cat "$CALLS.login")" = "$JETON" ]
  refute grep -q "$JETON" "$CALLS.argv"
  refute grep -q "$JETON" "$CALLS.env"
  refute grep -q "$JETON" "$CALLS"
}

@test "--publish : un jeton donné par l'environnement est refusé avant le gate, et le refus nomme le fichier qui le remplace" {
  printf '#!/usr/bin/env bash\nenv >> "$CALLS.env-npm"\n' > "$BIN/npm"
  LCARS_PACK_TOKEN=jeton-par-environnement LCARS_PACK_TAG=v9.9 LCARS_PACK_FORGE=https://forge.decor LCARS_PACK_OWNER=fleet pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_PACK_TOKEN n'est pas lu"*"LCARS_PACK_TOKEN_FILE=<fichier>"* ]]
  [ ! -s "$GATE_LOG" ]
  [ ! -e "$CALLS.env-npm" ]
}

@test "l'image demandée sans buildx sur le daemon : refus avant le gate qui le nomme ; --no-image passe" {
  docker_double
  STUB_SANS_BUILDX=1 LCARS_PACK_TAG=v9.9 pack
  [ "$status" -eq 1 ]
  [[ "$output" == *"docker buildx absent"*"--no-image"* ]]
  [ ! -s "$GATE_LOG" ]
  refute grep -q '^DOCKER build ' "$CALLS"
  STUB_SANS_BUILDX=1 LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "le tiroir produit par pack, servi, est retrouvé par son propre installeur : kit nommé, téléchargé, sha256 vérifié" {
  mkdir -p "$LCARS_PACK_DIR/dist"
  servir_tiroir "$LCARS_PACK_DIR/dist"
  LCARS_DOOR_BASE="$SRV_URL/v9.9" LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  run env HOME="$BATS_TEST_TMPDIR/home" LCARS_DOOR_INSECURE_HTTP=1 PATH=/usr/bin:/bin \
    bash -c "cat '$LCARS_PACK_DIR/dist/v9.9/install.sh' | bash -s -- --workstation"
  [[ "$output" == *"lcars-fleet-v9.9-otp27-$ARCH.tar.gz : téléchargé, sha256 vérifié"* ]] \
    || { echo "$output"; echo "--- le serveur ($SRV_LOG) :"; cat "$SRV_LOG"; return 1; }
}

@test "clés minisign : le kit est signé dans le tiroir de la version, et son installeur, servi, vérifie la signature avec la clé qu'il porte" {
  minisign_double "$BATS_TEST_TMPDIR/minisign-bin"
  minisign_cle "$BATS_TEST_TMPDIR/cle-secrete" RWQclepack
  mkdir -p "$LCARS_PACK_DIR/dist/v9.9"
  printf 'untrusted comment: signature doublée\nRWQancienne 0\n' > "$LCARS_PACK_DIR/dist/v9.9/lcars-fleet-v9.9-otp27-$ARCH.tar.gz.minisig"
  servir_tiroir "$LCARS_PACK_DIR/dist"
  PATH="$BATS_TEST_TMPDIR/minisign-bin:$PATH" LCARS_MINISIGN_PUBKEY=RWQclepack LCARS_MINISIGN_SECKEY="$BATS_TEST_TMPDIR/cle-secrete" \
    LCARS_DOOR_BASE="$SRV_URL/v9.9" LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local kit="$LCARS_PACK_DIR/dist/v9.9/lcars-fleet-v9.9-otp27-$ARCH.tar.gz"
  [[ "$output" == *"pack: kit signé : $kit.minisig"* ]]
  PATH="$BATS_TEST_TMPDIR/minisign-bin:$PATH" minisign -Vq -P RWQclepack -m "$kit"
  grep -qE '^MINISIGN_PUBKEY="RWQclepack" +# @@DOOR_PUBKEY@@' "$LCARS_PACK_DIR/dist/v9.9/install.sh"
  run env HOME="$BATS_TEST_TMPDIR/home" LCARS_DOOR_INSECURE_HTTP=1 PATH="$BATS_TEST_TMPDIR/minisign-bin:/usr/bin:/bin" \
    bash -c "cat '$LCARS_PACK_DIR/dist/v9.9/install.sh' | bash -s -- --workstation"
  [[ "$output" == *"lcars-fleet-v9.9-otp27-$ARCH.tar.gz : signature vérifiée (minisign)"* ]] \
    || { echo "$output"; echo "--- le serveur ($SRV_LOG) :"; cat "$SRV_LOG"; return 1; }
}

@test "décor servi : un serveur mort avant de répondre (son port déjà tenu) fait échouer l'attente, en le nommant avec son journal, sans laisser de processus" {
  port_tenu
  local err="$BATS_TEST_TMPDIR/attente.err" t0=$SECONDS
  refute servir_tiroir "$BATS_TEST_TMPDIR" "$MUET_PORT" 2> "$err"
  cat "$err"
  grep -q "serveur http de décor (python3 -m http.server, http://127.0.0.1:$MUET_PORT, pid $SRV_PID) : mort avant d'avoir répondu" "$err"
  grep -qi 'address already in use' "$err"
  [ $((SECONDS - t0)) -lt 15 ]
  refute kill -0 "$SRV_PID" 2>/dev/null
}

@test "décor servi : un serveur vivant qui ne répond jamais fait échouer l'attente à sa borne, en le nommant, sans laisser de processus" {
  # le « serveur » : un enfant du témoin, vivant, qui écoute sur son port et n'accepte jamais
  local port; port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  python3 -c 'import socket, sys, time; s=socket.socket(); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(1); time.sleep(120)' "$port" >/dev/null 2>&1 3>&- &
  SRV_PID=$!; SRV_URL="http://127.0.0.1:$port"; SRV_LOG="$BATS_TEST_TMPDIR/http.log"; : > "$SRV_LOG"
  local err="$BATS_TEST_TMPDIR/attente.err" t0=$SECONDS
  SRV_ATTENTE=2 refute attendre_serveur 2> "$err"
  cat "$err"
  grep -q "serveur http de décor (python3 -m http.server, $SRV_URL, pid $SRV_PID) : muet après 2 s" "$err"
  [ $((SECONDS - t0)) -ge 2 ]
  [ $((SECONDS - t0)) -lt 10 ]
  refute kill -0 "$SRV_PID" 2>/dev/null
}

@test "clés minisign : l'une sans l'autre, une clé secrète illisible ou minisign absent sont refusés avant le gate" {
  LCARS_MINISIGN_PUBKEY=RWQclepack LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_MINISIGN_PUBKEY et LCARS_MINISIGN_SECKEY vont ensemble"* ]]
  LCARS_MINISIGN_SECKEY="$BATS_TEST_TMPDIR/cle-secrete" LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"vont ensemble"* ]]
  LCARS_MINISIGN_PUBKEY=RWQclepack LCARS_MINISIGN_SECKEY="$BATS_TEST_TMPDIR/absente" LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"clé secrète minisign illisible : $BATS_TEST_TMPDIR/absente"* ]]
  minisign_cle "$BATS_TEST_TMPDIR/cle-secrete" RWQclepack
  run env PATH="$BIN:/usr/bin:/bin" LCARS_MINISIGN_PUBKEY=RWQclepack LCARS_MINISIGN_SECKEY="$BATS_TEST_TMPDIR/cle-secrete" LCARS_PACK_TAG=v9.9 \
    bash "$R/deploy/pack.sh" --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"minisign absent"* ]]
  [ ! -s "$GATE_LOG" ]
}

@test "une option inconnue est refusée en se nommant" {
  pack --no-push
  [ "$status" -eq 1 ]
  [[ "$output" == *"option inconnue: --no-push"* ]]
}

@test "le kit porte le tag dans son nom, la révision à sa racine, la release et la doc bâties, et le tiroir de la version porte la porte qui le retrouve" {
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local tar="$LCARS_PACK_DIR/lcars-fleet-v9.9-otp27-$ARCH.tar.gz"
  [ -s "$tar" ]
  [ "$(cut -d' ' -f1 < "$tar.sha256")" = "$(sha256sum "$tar" | cut -d' ' -f1)" ]
  local x="$BATS_TEST_TMPDIR/x"; mkdir -p "$x"; tar -xzf "$tar" -C "$x"
  [ "$(cat "$x/lcars_install/.source-revision")" = "$HEAD8" ]
  [ -x "$x/lcars_install/runtime/_build/prod/rel/lcars_fleet/bin/lcars_fleet" ]
  [ -s "$x/lcars_install/assets/github.io/dist/index.html" ]
  [ -f "$x/lcars_install/deploy/pack.sh" ]
  [ ! -e "$x/lcars_install/runtime/_build/prod/rel/lcars_fleet/lib/lcars_fleet-0.1.0" ]
  local dist="$LCARS_PACK_DIR/dist/v9.9"
  [ "$(stat -c %i "$dist/lcars-fleet-v9.9-otp27-$ARCH.tar.gz")" = "$(stat -c %i "$tar")" ]
  [ -f "$dist/docker-compose.yml" ]
  [ -f "$dist/lcars-hardened-seccomp.json" ]
  [ "$(bash "$dist/install.sh" --version)" = v9.9 ]
  [ "$(cut -d' ' -f1 < "$dist/install.sh.sha256")" = "$(sha256sum "$dist/install.sh" | cut -d' ' -f1)" ]
  grep -q "  lcars-fleet-v9.9-otp27-$ARCH.tar.gz\$" "$dist/install.sh"
  grep -q "^DOOR_BASE=\"https://forge.invalid/lcars/lcars-fleet/releases/download/v9.9\"" "$dist/install.sh"
  grep -q '^mix deps.get$' "$CALLS"
  grep -q '^mix release$' "$CALLS"
  [[ "$output" == *"pack: --no-image : pas d'image"*"pack: sans --publish : le tar et l'installeur restent dans $dist"* ]]
}

@test "le tiroir de la version porte les constantes de l'installeur, que son compose lit" {
  LCARS_PACK_TAG=v9.9 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$R/deploy/installer-constants.env" "$LCARS_PACK_DIR/dist/v9.9/installer-constants.env"
}

@test "sans tag, la version est <AAAA-MM-JJ>-<révision du kit> et le kit se nomme d'elle" {
  pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  local tars; tars="$(find "$LCARS_PACK_DIR" -maxdepth 1 -name "lcars-fleet-*-$HEAD8-otp27-$ARCH.tar.gz")"
  [ -n "$tars" ]
  [[ "$(basename "$tars")" =~ ^lcars-fleet-[0-9]{4}-[0-9]{2}-[0-9]{2}-$HEAD8-otp27-$ARCH\.tar\.gz$ ]]
  [ -d "$LCARS_PACK_DIR/dist/$(basename "$tars" | sed "s/^lcars-fleet-//; s/-otp27-$ARCH.tar.gz$//")" ]
}

@test "le tiroir : à côté du checkout par défaut, LCARS_PACK_DIR sinon, normalisé et absolu" {
  unset LCARS_PACK_DIR
  LCARS_PACK_TAG=v1 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$BATS_TEST_TMPDIR/lcars-packs/lcars-fleet-v1-otp27-$ARCH.tar.gz" ]
  LCARS_PACK_DIR="$BATS_TEST_TMPDIR/depot/../ailleurs/./tiroir" LCARS_PACK_TAG=v2 pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -s "$BATS_TEST_TMPDIR/ailleurs/tiroir/lcars-fleet-v2-otp27-$ARCH.tar.gz" ]
  [[ "$output" == *"pack: paquet : $BATS_TEST_TMPDIR/ailleurs/tiroir/lcars-fleet-v2-otp27-$ARCH.tar.gz"* ]]
}

@test "gate de l'installeur rouge : rien n'est empaqueté, la release n'est pas bâtie" {
  STUB_GATE_RC=1 pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"pack: ERREUR — gate de l'installeur rouge — rien n'est empaqueté"* ]]
  refute grep -q '^mix release' "$CALLS"
  [ ! -e "$LCARS_PACK_DIR" ]
}

@test "une release dont le tampon n'est pas HEAD n'est pas empaquetée ; l'abréviation courte de HEAD passe" {
  STUB_MIX_SHA=deadbee pack --no-image
  [ "$status" -eq 1 ]
  [[ "$output" == *"le tampon de la release dit « deadbee », HEAD est $HEAD8"* ]]
  [ ! -e "$LCARS_PACK_DIR" ]
  STUB_MIX_SHA="$HEAD_SHA" pack --no-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"release attestée : build $HEAD_SHA"* ]]
}

@test "--publish : sans fichier de jeton, ou un fichier vide, refus qui le nomme ; avec un jeton, son état est dit et jamais sa valeur" {
  lier
  LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"pack: ERREUR — --publish : aucun jeton — LCARS_PACK_TOKEN_FILE=<fichier>"* ]]
  refute grep -q '^CURL' "$CALLS"
  refute grep -q '^LCARS' "$CALLS"
  : > "$BATS_TEST_TMPDIR/vide"
  LCARS_PACK_TOKEN_FILE="$BATS_TEST_TMPDIR/vide" LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"aucun jeton"* ]]
  local sentinelle="s3cr3t-de-forge-a-ne-jamais-imprimer"
  printf '%s\n' "$sentinelle" > "$BATS_TEST_TMPDIR/jeton"
  : > "$CALLS"
  LCARS_PACK_TAG=v9.9 LCARS_PACK_TOKEN_FILE="$BATS_TEST_TMPDIR/jeton" pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"jeton trouvé"*"publication refusée avant tout envoi"* ]]
  [[ "$output" != *"$sentinelle"* ]]
  refute grep -q "$sentinelle" "$CALLS"
  refute grep -q '^LCARS' "$CALLS"
}

@test "--publish : origin non http — pas de projet d'origin, donc pas de liaison : refus avant le gate, même forge et owner posés" {
  LCARS_PACK_TAG=v9.9 pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"--publish : origin n'est pas un projet de la forge du poste"*"face code du projet"* ]]
  [ ! -s "$GATE_LOG" ]
  LCARS_PACK_TAG=v9.9 LCARS_PACK_FORGE=https://forge.decor LCARS_PACK_OWNER=fleet pack --no-image --publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"origin n'est pas un projet de la forge du poste"* ]]
  [ ! -s "$GATE_LOG" ]
}

# bats test_tags=structure
@test "aucun secret ni chemin de machine n'est écrit dans le lanceur" {
  local code; code="$(grep -vE '^\s*#' "$SRC")"
  refute grep -qE '[0-9a-f]{40}' <<<"$code"
  refute grep -qE '/home/commons|/local/LCARS|/opt/lcars|/usr/share/lcars' <<<"$code"
}

# ─── --publish vers GitHub PAR gh : sans fichier, gh publie sous son propre identifiant ───────────
gh_double() { # STUB_GH_AUTH=0 déconnecté · STUB_GH_TAGS=les tags déjà présents
  cat > "$BIN/gh" <<'EOF'
#!/usr/bin/env bash
echo "GH $*" >> "$CALLS"
case "$1 $2" in
  "auth status") exit "$([[ "${STUB_GH_AUTH:-1}" == 1 ]] && echo 0 || echo 1)" ;;
  "auth token")  echo "jeton-du-helper-gh" ;;
  "api --paginate") printf '%s\n' ${STUB_GH_TAGS:-} ;;
  "release create"|"release edit") exit 0 ;;
  "release upload") exit "$([[ -n "${STUB_GH_UPLOAD_KO:-}" && "$*" == *"$STUB_GH_UPLOAD_KO"* ]] && echo 1 || echo 0)" ;;
esac
exit 0
EOF
  chmod 0755 "$BIN/gh"
}
# la liaison du décor pointe github.com, fleet/lcars-fleet : c'est elle qui choisit GitHub, sans surcharge
publier_gh() { lier github.com fleet/lcars-fleet; run env LCARS_PACK_TAG=v9.9 bash "$R/deploy/pack.sh" --no-image --publish; }
publier_gh_image() { lier github.com fleet/lcars-fleet; run env LCARS_PACK_TAG=v9.9 bash "$R/deploy/pack.sh" --publish; }

@test "--publish vers GitHub sans fichier : gh mesure, la publication pose le tag, gh crée le BROUILLON sur ce tag (--verify-tag) avec les assets, puis le publie — aucun curl" {
  gh_double
  publier_gh
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"par gh, sous son identifiant"*"release publiée par gh"* ]]
  grep -qE "^GH release create v9\.9 -R fleet/lcars-fleet --draft --verify-tag --title lcars v9\.9 --notes-file [^ ]+$" "$CALLS"
  refute grep -q -- '--target' "$CALLS"
  refute grep -q '/git/commits/' "$CALLS"
  [[ "$(grep -n '^GH api --paginate' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^LCARS publish run' "$CALLS" | cut -d: -f1)" ]]
  [[ "$(grep -n '^LCARS publish run' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^GH release create' "$CALLS" | cut -d: -f1)" ]]
  grep -qE "^GH release upload v9\.9 -R fleet/lcars-fleet .*/install\.sh$" "$CALLS"
  [[ "$output" == *"pack: asset → install.sh"* ]]
  [ "$(grep -c '^GH release upload' "$CALLS")" -eq "$(find "$LCARS_PACK_DIR/dist/v9.9" -maxdepth 1 -type f | wc -l)" ]
  [[ "$(grep -n '^GH release create' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^GH release upload' "$CALLS" | head -1 | cut -d: -f1)" ]]
  [[ "$(grep -n '^GH release upload' "$CALLS" | tail -1 | cut -d: -f1)" -lt "$(grep -n '^GH release edit' "$CALLS" | cut -d: -f1)" ]]
  grep -q '^GH release edit v9.9 -R fleet/lcars-fleet --draft=false' "$CALLS"
  refute grep -q '^CURL' "$CALLS"
  refute grep -q '^GH auth token' "$CALLS"
}

@test "--publish vers GitHub : gh déconnecté est un refus qui nomme « gh auth login », rien n'est envoyé" {
  gh_double
  STUB_GH_AUTH=0 publier_gh
  [ "$status" -eq 1 ]
  [[ "$output" == *"gh n'est pas connecté à github.com — « gh auth login »"* ]]
  refute grep -q '^GH release' "$CALLS"
  refute grep -q '^LCARS' "$CALLS"
}

@test "--publish vers GitHub : un tag déjà là (publié ou brouillon) est refusé avant tout envoi" {
  gh_double
  STUB_GH_TAGS="v9.8 v9.9" publier_gh
  [ "$status" -eq 1 ]
  [[ "$output" == *"la release « v9.9 » existe déjà sur fleet/lcars-fleet"* ]]
  refute grep -q '^GH release' "$CALLS"
  refute grep -q '^LCARS' "$CALLS"
}

@test "--publish vers GitHub AVEC un fichier nommé : le chemin curl est gardé, gh n'est pas interrogé" {
  gh_double; lier github.com fleet/lcars-fleet
  printf 'jeton-fichier\n' > "$BATS_TEST_TMPDIR/jeton"
  run env LCARS_PACK_TAG=v9.9 LCARS_PACK_TOKEN_FILE="$BATS_TEST_TMPDIR/jeton" bash "$R/deploy/pack.sh" --no-image --publish
  [[ "$output" == *"jeton trouvé"* ]]
  refute grep -q '^GH' "$CALLS"
}

@test "--publish vers GitHub avec image : docker login reçoit le jeton de gh par son entrée, jamais en argv" {
  gh_double; docker_double
  publier_gh_image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^GH auth token --hostname github.com' "$CALLS"
  grep -q '^DOCKER login ghcr.io -u fleet --password-stdin' "$CALLS"
  refute grep -q 'jeton-du-helper-gh' "$CALLS"
}

@test "--publish : la montée de l'image se VOIT, couche par couche — et un push refusé reste un refus malgré le tube" {
  gh_double; docker_double
  publier_gh_image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"pack: push: a1b2c3: Pushing"*"pack: push: a1b2c3: Pushed"* ]]
  : > "$CALLS"
  STUB_PUSH_RC=1 publier_gh_image
  [ "$status" -eq 1 ]
  [[ "$output" == *"push de ghcr.io/fleet/lcars-fleet:v9.9 refusé"* ]]
  refute grep -q '^GH release create' "$CALLS"
}

@test "--publish par gh : un asset refusé laisse un BROUILLON NOMMÉ, jamais une release publiée" {
  gh_double
  STUB_GH_UPLOAD_KO=install.sh publier_gh
  [ "$status" -eq 1 ]
  [[ "$output" == *"asset install.sh refusé — la release « v9.9 » reste en BROUILLON"* ]]
  refute grep -q '^GH release edit' "$CALLS"
}

@test "--publish : un pack TUÉ pendant le push sort, nettoie son stage ET referme la session du registre" {
  gh_double; docker_double; lier github.com fleet/lcars-fleet
  local log="$BATS_TEST_TMPDIR/pack.out"
  env TMPDIR="$BATS_TEST_TMPDIR/tmp" STUB_PUSH_SLEEP=30 LCARS_PACK_TAG=v9.9 \
    bash "$R/deploy/pack.sh" --publish > "$log" 2>&1 &
  local pid=$!
  mkdir -p "$BATS_TEST_TMPDIR/tmp"
  for _ in $(seq 1 200); do grep -q 'pack: push: a1b2c3: Pushing' "$log" && break; sleep 0.1; done
  grep -q 'pack: push: a1b2c3: Pushing' "$log"
  kill -TERM "$pid"
  local rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 143 ]
  grep -q '^DOCKER logout ghcr.io' "$CALLS"
  refute grep -q '^GH release create' "$CALLS"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/tmp")" ]
}
