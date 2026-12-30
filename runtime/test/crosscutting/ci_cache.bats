#!/usr/bin/env bats
# témoin du cache de la CI (.gitea/ci/cache.sh, entrees.sh, cache-plt.sh, bilan.sh) — préparé une fois,
# relu ensuite, jamais modifié
#
# Les scripts sont copiés dans un arbre jetable ; le cache du runner est un répertoire du test. Ce qui
# télécharge, installe ou compile (curl, unzip, mix, python3 et le pip de son venv) est doublé par des
# scripts qui journalisent chaque appel et fabriquent ce que le vrai poserait : un témoin compte les
# préparations. Chaque job tourne sous `env -i` : le job qui lance ces témoins pose lui-même
# LCARS_CI_CACHE_DIR, GITHUB_ENV, GITHUB_REPOSITORY, MIX_HOME et LCARS_CI_DEPS_LIEES (prepare.sh), et
# un témoin qui en hériterait lirait ou écrirait le vrai cache.

setup() {
  SRC="$BATS_TEST_DIRNAME/../../../.gitea/ci"
  [ -f "$SRC/cache.sh" ] && [ -f "$SRC/entrees.sh" ]
  ARBRE="$BATS_TEST_TMPDIR/arbre"
  DOUBLES="$BATS_TEST_TMPDIR/doubles"
  JOURNAL="$BATS_TEST_TMPDIR/journal"
  CACHE="$BATS_TEST_TMPDIR/cache"
  TMPJ="$BATS_TEST_TMPDIR/tmp-du-job"
  BIN="$BATS_TEST_TMPDIR/bin"
  BILAN="$BATS_TEST_TMPDIR/bilan"
  GENV="$BATS_TEST_TMPDIR/github-env"
  DEPOT="$CACHE/fleet/lcars-fleet"
  mkdir -p "$ARBRE/.gitea/ci" "$ARBRE/runtime" "$DOUBLES" "$CACHE" "$TMPJ" "$BIN" "$BILAN" "$BATS_TEST_TMPDIR/home"
  cp "$SRC/cache.sh" "$SRC/entrees.sh" "$SRC/cache-plt.sh" "$SRC/bilan.sh" "$ARBRE/.gitea/ci/"
  printf '%%{"jason": {:hex, :jason, "1.4.4"}}\n' >"$ARBRE/runtime/mix.lock"
  printf 'defmodule LcarsFleet.MixProject do end\n' >"$ARBRE/runtime/mix.exs"
  : >"$JOURNAL"
  : >"$GENV"
  PIN_SHA="$(printf 'zip-elixir-fictif' | sha256sum | cut -d' ' -f1)"
  ST_SHA="$(printf 'archive-syncthing-fictive' | sha256sum | cut -d' ' -f1)"
  ST_URL=https://github.com/syncthing/syncthing/releases/download/v9.9.9/syncthing-linux-amd64-v9.9.9.tar.gz
  SYNC="$BATS_TEST_TMPDIR/share/lcars-ci/syncthing"

  cat >"$DOUBLES/curl" <<'EOF'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do case "$1" in -o) out="$2"; shift 2 ;; *) url="$1"; shift ;; esac; done
printf 'curl|%s\n' "$url" >>"$JOURNAL"
case "$url" in
  *.tar.gz) printf 'archive-syncthing-fictive' >"$out" ;;
  *) printf 'zip-elixir-fictif' >"$out" ;;
esac
EOF
  cat >"$DOUBLES/unzip" <<'EOF'
#!/usr/bin/env bash
printf 'unzip|%s\n' "$*" >>"$JOURNAL"
dest="${*: -1}"
mkdir -p "$dest/bin"
for b in elixir elixirc mix iex; do printf '#!/usr/bin/env bash\necho %s\n' "$b" >"$dest/bin/$b"; chmod +x "$dest/bin/$b"; done
EOF
  # mix : ce que chaque sous-commande poserait. `PANNE=<sous-commande>` la fait échouer à chaque appel.
  cat >"$DOUBLES/mix" <<'EOF'
#!/usr/bin/env bash
printf 'mix|%s|%s|MIX_HOME=%s|HEX_OFFLINE=%s\n' "$PWD" "$*" "${MIX_HOME:-}" "${HEX_OFFLINE:-}" >>"$JOURNAL"
if [[ -n "${PANNE:-}" && "$1" == "$PANNE" ]]; then echo "Request failed (:timeout)"; exit 1; fi
case "$1" in
  local.hex) mkdir -p "$MIX_HOME/archives/hex-2.2.1/ebin" && echo hex >"$MIX_HOME/archives/hex-2.2.1/ebin/hex.app" ;;
  local.rebar) mkdir -p "$MIX_HOME/elixir/1-20-otp-27" && echo rebar >"$MIX_HOME/elixir/1-20-otp-27/rebar3" ;;
  deps.get) mkdir -p "$MIX_DEPS_PATH/jason/priv" && echo 'defmodule Jason.MixProject do end' >"$MIX_DEPS_PATH/jason/mix.exs" \
              && echo p >"$MIX_DEPS_PATH/jason/priv/x" ;;
  deps.compile) mkdir -p "$MIX_BUILD_PATH/lib/jason/ebin" "$MIX_BUILD_PATH/lib/lcars_fleet/ebin" \
                  && echo beam >"$MIX_BUILD_PATH/lib/jason/ebin/Elixir.Jason.beam" \
                  && ln -s ../../../../deps/jason/priv "$MIX_BUILD_PATH/lib/jason/priv" ;;
esac
exit 0
EOF
  # python3 -m venv : un venv dont le pip pose un ruff qui dit sa version
  cat >"$DOUBLES/python3" <<'EOF'
#!/usr/bin/env bash
printf 'python3|%s\n' "$*" >>"$JOURNAL"
[[ "$1 $2" == "-m venv" ]] || exit 1
mkdir -p "$3/bin"
cat >"$3/bin/pip" <<'PIP'
#!/usr/bin/env bash
printf 'pip|%s\n' "$*" >>"$JOURNAL"
printf '#!/usr/bin/env bash\necho "ruff %s"\n' "${3#ruff==}" >"$(dirname "$0")/ruff"
chmod +x "$(dirname "$0")/ruff"
PIP
chmod +x "$3/bin/pip"
EOF
  printf '#!/usr/bin/env bash\nprintf "sleep|%%s\\n" "$*" >>"$JOURNAL"\n' >"$DOUBLES/sleep"
  chmod +x "$DOUBLES"/*
}

# `job '<bash>' [VAR=valeur…]` : un job, sous `env -i`, les deux bibliothèques sourcées.
# `DESARME=<VAR>` retire une variable de son environnement.
job() {
  local code="$1"
  shift
  run env -i PATH="$DOUBLES:/usr/bin:/bin" HOME="$BATS_TEST_TMPDIR/home" TMPDIR="$TMPJ" JOURNAL="$JOURNAL" \
    ARBRE="$ARBRE" LCARS_CI_CACHE_DIR="$CACHE" GITHUB_REPOSITORY=fleet/lcars-fleet GITHUB_ENV="$GENV" \
    LCARS_CI_BILAN="$BILAN" PIN=1.20.4 PIN_SHA="$PIN_SHA" OTP=27 OTP_COMPLET=27.3.4 \
    RUNTIME="$ARBRE/runtime" RUFF_VERSION=0.16.5 BIN="$BIN" SYNC="$SYNC" ST_VERSION=v9.9.9 \
    ST_SOURCE=https://github.com/syncthing/syncthing/releases/download/v9.9.9/ \
    ST_ARCHIVE=syncthing-linux-amd64-v9.9.9.tar.gz ST_SHA="$ST_SHA" "$@" \
    bash -c 'set -euo pipefail
      if [[ -n "${DESARME:-}" ]]; then unset "$DESARME"; fi
      . "$ARBRE/.gitea/ci/cache.sh"
      . "$ARBRE/.gitea/ci/entrees.sh"
      '"$code"
}
# prepare.sh : les outils du cache, comme il les appelle
outils() { job 'outils_du_cache "$BIN" "$SYNC" || exit 1' "$@"; }
# le step de fin d'un job vert
publier_plt() {
  run env -i PATH="$DOUBLES:/usr/bin:/bin" JOURNAL="$JOURNAL" LCARS_CI_CACHE_DIR="$CACHE" \
    GITHUB_REPOSITORY=fleet/lcars-fleet LCARS_CI_BILAN="$BILAN" \
    LCARS_CI_PLT_ENTREE="$(sed -n 's/^LCARS_CI_PLT_ENTREE=//p' "$GENV" | tail -n 1)" \
    bash "$ARBRE/.gitea/ci/cache-plt.sh"
}
bilan() { run env -i PATH="/usr/bin:/bin" LCARS_CI_BILAN="$BILAN" bash "$ARBRE/.gitea/ci/bilan.sh"; }
# le job suivant : un checkout neuf, un journal, un bilan et un GITHUB_ENV vierges ; le cache reste
nouveau_job() {
  rm -rf "$ARBRE/runtime/deps" "$ARBRE/runtime/_build" "${BIN:?}"/*
  : >"$JOURNAL"
  : >"$GENV"
  rm -f "${BILAN:?}"/*
}
appels() { grep -c "$1" "$JOURNAL" || true; }
# l'unique entrée publiée d'une sorte
entree() {
  local e
  e="$(find "$DEPOT/$1" -mindepth 1 -maxdepth 1 -type d ! -name '.prepa.*')"
  [ "$(printf '%s\n' "$e" | grep -c .)" -eq 1 ] || { echo "entrées de $1 : ${e:-aucune}" >&2; return 1; }
  printf '%s' "$e"
}
etat_bilan() { grep "^$1|" "$BILAN/entrees" | tail -n 1 | cut -d'|' -f2; }
aucune_prepa() { [ -z "$(find "$CACHE" -name '.prepa.*')" ]; }
# `! grep` seul ne fait pas échouer un cas bats (errexit l'ignore) : une fonction, si.
pas_dans() { ! grep -q "$1" "$2"; }
# aucune entrée publiée sous ce répertoire (absent, ou vide)
vide() { [ ! -e "$1" ] || [ -z "$(ls -A "$1")" ]; }

@test "à froid : chaque entrée absente est préparée une fois, scellée, puis publiée sous le cache du dépôt" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(appels '^curl|https://github.com/elixir-lang/elixir/releases/download/v1.20.4/elixir-otp-27.zip')" -eq 1 ]
  [ "$(appels '^mix|[^|]*|local.hex --force|')" -eq 1 ]
  [ "$(appels '^mix|[^|]*|local.rebar --force|')" -eq 1 ]
  [ "$(appels '^mix|[^|]*|deps.get --check-locked|')" -eq 1 ]
  [ "$(appels '^mix|[^|]*|deps.compile|')" -eq 1 ]
  [ "$(appels '^pip|install -q ruff==0.16.5')" -eq 1 ]
  [ "$(appels "^curl|$ST_URL\$")" -eq 1 ]
  for s in elixir mix-home runtime-deps ruff syncthing; do
    e="$(entree "$s")"
    [ -s "$e/.contenu" ]
    [ "$(etat_bilan "$s")" = préparé ]
  done
  # l'archive figée de Syncthing, vérifiée, liée là où le témoin du vrai binaire la lit
  [[ "$(entree syncthing)" == */syncthing/v9.9.9-linux-amd64-"${ST_SHA:0:16}" ]]
  [ "$(readlink "$SYNC")" = "$(entree syncthing)" ]
  [ "$(sha256sum <"$SYNC/syncthing-linux-amd64-v9.9.9.tar.gz" | cut -d' ' -f1)" = "$ST_SHA" ]
  aucune_prepa
  [[ "$(entree elixir)" == */elixir/1.20.4-otp27-"${PIN_SHA:0:16}"-scelle ]]
  [[ "$(entree ruff)" == */ruff/0.16.5-"$(uname -m)"-scelle ]]
  [ ! -e "$(entree elixir)/elixir.zip" ]
  [ "$(readlink "$BIN/mix")" = "$(entree elixir)/bin/mix" ]
  [ "$(readlink "$BIN/ruff")" = "$(entree ruff)/ruff" ]
  [ ! -e "$(entree ruff)/venv" ]
  # l'entrée des dépendances ne garde que les dépendances
  [ -d "$(entree runtime-deps)/_build/test/lib/jason" ]
  [ ! -e "$(entree runtime-deps)/_build/test/lib/lcars_fleet" ]
  grep -qxF "MIX_HOME=$(entree mix-home)" "$GENV"
  grep -qxF "LCARS_CI_DEPS_LIEES=1" "$GENV"
  grep -q "^LCARS_CI_PLT_ENTREE=$DEPOT/plts/" "$GENV"
  [ "$(etat_bilan plts)" = absentes ]
}

@test "à chaud : toute entrée valide est relue — rien de retéléchargé, réinstallé ni recompilé" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  nouveau_job
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(appels '^curl|')" -eq 0 ]
  [ "$(appels '^unzip|')" -eq 0 ]
  [ "$(appels '^python3|')" -eq 0 ]
  [ "$(appels '^pip|')" -eq 0 ]
  [ "$(appels '^mix|[^|]*|local\.')" -eq 0 ]
  [ "$(appels '^mix|[^|]*|deps.get')" -eq 0 ]
  [ "$(appels '^mix|[^|]*|deps.compile')" -eq 0 ]
  # le seul appel à mix : la vérification hors ligne des dépendances posées
  [ "$(appels '^mix|')" -eq 1 ]
  grep -q "^mix|$ARBRE/runtime|deps.loadpaths --no-compile|MIX_HOME=$(entree mix-home)|HEX_OFFLINE=1$" "$JOURNAL"
  for s in elixir mix-home runtime-deps ruff syncthing; do [ "$(etat_bilan "$s")" = lu ]; done
  [ "$(readlink "$SYNC")" = "$(entree syncthing)" ]
  [ "$(readlink "$BIN/elixir")" = "$(entree elixir)/bin/elixir" ]
  grep -qxF "LCARS_CI_DEPS_LIEES=1" "$GENV"
}

@test "les dépendances sont COPIÉES dans runtime/ : les récupérer ou les recompiler n'écrit pas dans l'entrée" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  e="$(entree runtime-deps)"
  for p in deps/jason _build/test/lib/jason; do
    [ -d "$ARBRE/runtime/$p" ] && [ ! -L "$ARBRE/runtime/$p" ]
  done
  [ "$(readlink "$ARBRE/runtime/_build/test/lib/jason/priv")" = ../../../../deps/jason/priv ]
  # ce que ferait mix sur un autre mix.lock (la base d'une sonde) : remplacer la dépendance, la recompiler
  rm -rf "$ARBRE/runtime/deps/jason"
  mkdir -p "$ARBRE/runtime/deps/jason"
  echo autre >"$ARBRE/runtime/deps/jason/mix.exs"
  echo autre >"$ARBRE/runtime/_build/test/lib/jason/ebin/Elixir.Jason.beam"
  job "cache_intacte '$e'"
  [ "$status" -eq 0 ]
  [ "$(cat "$e/deps/jason/mix.exs")" = 'defmodule Jason.MixProject do end' ]
}

@test "Elixir modifié depuis sa publication (un binaire réécrit, sa somme épinglée intacte) : refusé, pas relu, pas réécrit" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  e="$(entree elixir)"
  chmod u+w "$e/bin/elixir"
  echo '# réécrit' >>"$e/bin/elixir"
  nouveau_job
  outils
  [ "$status" -ne 0 ]
  [[ "$output" == *"ÉCHEC: $e existe mais n'est pas une entrée valide"* ]]
  [ "$(appels '^curl|')" -eq 0 ]
  [ "$(tail -n 1 "$e/bin/elixir")" = '# réécrit' ]
  [ ! -e "$BIN/mix" ]
  [ "$(etat_bilan elixir)" = refusée ]
}

@test "ruff modifié depuis sa publication (il dit toujours sa version) : refusé, pas relu, pas réinstallé" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  e="$(entree ruff)"
  chmod u+w "$e/ruff"
  echo '# réécrit' >>"$e/ruff"
  [ "$("$e/ruff" --version)" = "ruff 0.16.5" ]
  nouveau_job
  outils
  [ "$status" -ne 0 ]
  [[ "$output" == *"ÉCHEC: $e existe mais n'est pas une entrée valide"* ]]
  [ "$(appels '^python3|')" -eq 0 ]
  [ "$(tail -n 1 "$e/ruff")" = '# réécrit' ]
  [ ! -e "$BIN/ruff" ]
}

@test "Hex et rebar, les dépendances, les PLT : une entrée modifiée est refusée de même" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  mkdir -p "$ARBRE/runtime/_build/plts" && echo plt >"$ARBRE/runtime/_build/plts/deps.plt"
  publier_plt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  for cible in mix-home/archives/hex-2.2.1/ebin/hex.app runtime-deps/deps/jason/mix.exs plts/plts/deps.plt; do
    sorte="${cible%%/*}" reste="${cible#*/}"
    e="$(entree "$sorte")"
    chmod u+w "$e/$reste"
    cp -a "$e/$reste" "$BATS_TEST_TMPDIR/origine"
    echo réécrit >>"$e/$reste"
    nouveau_job
    outils
    [ "$status" -ne 0 ] || { echo "$sorte relue malgré sa modification : $output"; return 1; }
    [[ "$output" == *"ÉCHEC: $e existe mais n'est pas une entrée valide"* ]]
    [ "$(appels '^mix|[^|]*|\(local\.\|deps.get\|deps.compile\)')" -eq 0 ]
    [ "$(tail -n 1 "$e/$reste")" = réécrit ]
    cp -a "$BATS_TEST_TMPDIR/origine" "$e/$reste"
  done
}

@test "Elixir : un zip qui ne porte pas la somme épinglée n'est pas publié, et rien n'en reste" {
  outils PIN_SHA="$(printf autre | sha256sum | cut -d' ' -f1)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne porte pas la somme épinglée"* ]]
  vide "$DEPOT/elixir"
  aucune_prepa
}

@test "Syncthing : une archive qui ne porte pas la somme figée n'est pas publiée, rien n'en reste, et le job échoue" {
  outils ST_SHA="$(printf autre | sha256sum | cut -d' ' -f1)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ne porte pas la somme figée"* ]]
  vide "$DEPOT/syncthing"
  aucune_prepa
  [ ! -e "$SYNC" ]
}

@test "Syncthing : l'archive en cache est relue, jamais retéléchargée ; modifiée depuis sa publication, refusée" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  nouveau_job
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(appels "^curl|$ST_URL\$")" -eq 0 ]
  [ "$(etat_bilan syncthing)" = lu ]
  e="$(entree syncthing)"
  chmod u+w "$e" "$e/syncthing-linux-amd64-v9.9.9.tar.gz"
  printf 'archive-syncthing-fictive' >"$e/README"
  nouveau_job
  outils
  [ "$status" -ne 0 ]
  [ "$(appels '^curl|')" -eq 0 ]
  [ "$(etat_bilan syncthing)" = refusée ]
}

@test "une préparation qui échoue (le registre injoignable) : rien de publié, aucun .prepa laissé" {
  outils PANNE=deps.get
  [ "$status" -ne 0 ]
  [ "$(appels '^mix|[^|]*|deps.get --check-locked|')" -eq 3 ]
  vide "$DEPOT/runtime-deps"
  aucune_prepa
}

@test "deux jobs préparent la même entrée : le second à publier jette sa copie et lit celle du premier" {
  # pendant la préparation, « l'autre job » publie la sienne, scellée, au même chemin
  job '
    autre_job() {
      mkdir -p "$1/bin"; printf "du premier\n" >"$1/bin/x"
      local d; d="$(mktemp -d "$CACHE_PARENT/.autre.XXXXXX")"
      printf "du premier\n" >"$d/x"; cache_somme "$d" >"$d/.contenu"; mv -T "$d" "$CACHE_PARENT/k"
      printf "du second\n" >"$1/x"
    }
    forme() { [[ -f "$1/x" ]]; }
    cache_entree sorte k autre_job forme "la sorte" && printf "ENTREE=%s\n" "$ENTREE"'
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"un autre job a publié l'entrée entre-temps"* ]]
  [ "$(cat "$DEPOT/sorte/k/x")" = "du premier" ]
  [[ "$output" == *"ENTREE=$DEPOT/sorte/k"* ]]
  aucune_prepa
  [[ "$(etat_bilan sorte)" == "préparé, copie jetée"* ]]
}

@test "un .prepa.* laissé par un job tué n'est ni lu ni effacé" {
  mkdir -p "$DEPOT/elixir/.prepa.tue/bin"
  printf '#!/usr/bin/env bash\n' >"$DEPOT/elixir/.prepa.tue/bin/elixir"
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$DEPOT/elixir/.prepa.tue/bin/elixir" ]
  [ "$(appels '^curl|https://github.com/elixir-lang/')" -eq 1 ]
  [ "$(readlink "$BIN/elixir")" = "$(entree elixir)/bin/elixir" ]
}

@test "sans LCARS_CI_CACHE_DIR utilisable : tout est préparé dans le temporaire du job, rien n'est écrit sous le cache" {
  ro="$BATS_TEST_TMPDIR/cache-ro"
  mkdir -p "$ro"
  chmod 555 "$ro"
  variantes=("DESARME=LCARS_CI_CACHE_DIR" "LCARS_CI_CACHE_DIR=$BATS_TEST_TMPDIR/absent" "DESARME=GITHUB_REPOSITORY")
  # root écrit partout : le répertoire non inscriptible ne se mesure que sous un autre compte (celui des portes)
  [ "$(id -u)" -eq 0 ] || variantes+=("LCARS_CI_CACHE_DIR=$ro")
  for v in "${variantes[@]}"; do
    nouveau_job
    rm -rf "${TMPJ:?}"/*
    outils "$v"
    [ "$status" -eq 0 ] || { echo "$v : $output"; return 1; }
    [[ "$output" == *"inutilisable"* ]]
    [ -z "$(find "$CACHE" "$ro" -mindepth 1)" ] || { echo "$v : écrit sous le cache"; find "$CACHE" "$ro"; return 1; }
    [ ! -e "$BATS_TEST_TMPDIR/absent" ]
    [[ "$(readlink "$BIN/elixir")" == "$TMPJ"/lcars-ci-sans-cache.*/elixir/*/bin/elixir ]]
    [[ "$(readlink "$BIN/ruff")" == "$TMPJ"/lcars-ci-sans-cache.*/ruff/*/ruff ]]
    [ "$(etat_bilan elixir)" = "préparé sans cache" ]
    [ "$(etat_bilan plts)" = "sans cache" ]
    pas_dans '^LCARS_CI_PLT_ENTREE=' "$GENV"
    # aucune entrée hors du temporaire du job
    [ -z "$(find "$BATS_TEST_TMPDIR" -name 'lcars-ci-sans-cache.*' ! -path "$TMPJ/*")" ]
    [ -n "$(find "$TMPJ" -mindepth 1 -maxdepth 1 -name 'lcars-ci-sans-cache.*')" ]
  done
}

@test "des dépendances que mix refuse hors ligne : copies retirées, LCARS_CI_DEPS_LIEES non posé" {
  outils PANNE=deps.loadpaths
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ARBRE/runtime/deps/jason" ]
  [ ! -e "$ARBRE/runtime/_build/test/lib/jason" ]
  pas_dans '^LCARS_CI_DEPS_LIEES=' "$GENV"
  [ "$(etat_bilan runtime/deps)" = refusées ]
}

@test "une dépendance déjà présente dans runtime/ n'est pas écrasée, et le fait n'est pas posé" {
  mkdir -p "$ARBRE/runtime/deps/jason"
  echo locale >"$ARBRE/runtime/deps/jason/mix.exs"
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$ARBRE/runtime/deps/jason/mix.exs")" = locale ]
  pas_dans '^LCARS_CI_DEPS_LIEES=' "$GENV"
}

@test "les PLT : publiées par la fin d'un job vert, liées au job suivant sans être reconstruites" {
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ARBRE/runtime/_build/plts" ]
  mkdir -p "$ARBRE/runtime/_build/plts"
  echo plt >"$ARBRE/runtime/_build/plts/dialyxir_erlang-27.plt"
  publier_plt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  e="$(entree plts)"
  [ "$e" = "$(sed -n 's/^LCARS_CI_PLT_ENTREE=//p' "$GENV")" ]
  [ -f "$e/plts/dialyxir_erlang-27.plt" ] && [ -s "$e/.contenu" ]
  [ "$(etat_bilan plts)" = préparé ]
  nouveau_job
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(readlink "$ARBRE/runtime/_build/plts")" = "$e/plts" ]
  [ "$(etat_bilan plts)" = lu ]
  publier_plt
  [ "$status" -eq 0 ]
  [[ "$output" == *"rien à publier"* ]]
  [ "$(etat_bilan plts)" = lu ]
}

@test "les PLT d'un mix.exs changé ne sont pas celles d'avant : une autre clé, reconstruites" {
  outils
  mkdir -p "$ARBRE/runtime/_build/plts" && echo plt >"$ARBRE/runtime/_build/plts/a.plt"
  publier_plt
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  nouveau_job
  echo '# plt_add_apps changé' >>"$ARBRE/runtime/mix.exs"
  outils
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ARBRE/runtime/_build/plts" ]
  [ "$(etat_bilan plts)" = absentes ]
}

@test "aucune PLT construite (un job arrêté avant Dialyzer) : rien de publié" {
  outils
  publier_plt
  [ "$status" -eq 0 ]
  vide "$DEPOT/plts"
  [ "$(etat_bilan plts)" = "non construites" ]
}

@test "le bilan : « tout lu » seulement quand les six entrées sont lues et qu'aucune porte n'a interrogé le registre" {
  outils
  mkdir -p "$ARBRE/runtime/_build/plts" && echo plt >"$ARBRE/runtime/_build/plts/a.plt"
  publier_plt
  bilan
  [ "$status" -eq 0 ]
  [[ "$output" == *"BILAN DU CACHE"* ]]
  [[ "$output" == *"PAS TOUT DU CACHE"* ]]
  [[ "$output" =~ elixir\ +préparé ]]
  nouveau_job
  outils
  printf 'registre hex|non interrogé|porte deploy\nregistre hex|non interrogé|porte runtime\n' >"$BILAN/portes"
  bilan
  [ "$status" -eq 0 ]
  for s in elixir mix-home runtime-deps plts ruff syncthing; do [[ "$output" =~ $s\ +lu\  ]] || { echo "$output"; return 1; }; done
  [[ "$output" == *"TOUT LU DU CACHE"* ]]
  printf 'registre hex|interrogé (repli : mix local.hex, local.rebar, deps.get)|porte runtime\n' >>"$BILAN/portes"
  bilan
  [[ "$output" == *"PAS TOUT DU CACHE"* ]]
}

@test "le bilan sans prepare.sh : il le dit, et ne rougit pas le job" {
  run env -i PATH="/usr/bin:/bin" bash "$ARBRE/.gitea/ci/bilan.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"aucun bilan"* ]]
}
