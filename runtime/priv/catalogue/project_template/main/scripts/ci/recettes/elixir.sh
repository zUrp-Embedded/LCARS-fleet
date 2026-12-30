#!/usr/bin/env bash
# RECETTE ELIXIR : Erlang/OTP, Elixir et Hex, puis les dépendances hex d'un projet mix, chacun
# téléchargé une fois par version, rangé sous `$LCARS_CI_CACHE_DIR`, relu ensuite.
#
#   bash scripts/ci/recettes/elixir.sh elixir <projet>
#                                     Erlang/OTP et Elixir de `<projet>/.tool-versions`, et Hex :
#                                     une entrée immuable par version
#   bash scripts/ci/recettes/elixir.sh elixir-deps <projet>
#                                     les dépendances hex de `<projet>/mix.lock`, récupérées et
#                                     compilées une fois, rangées de même, liées dans le projet
#
# `projet` est le répertoire du projet mix (`.` s'il est à la racine du dépôt).
#
# LA MÉTHODE. Aucun volume du runner ne porte `~/.mix`, `~/.hex` ni un OTP, et rien de ce qu'il
# faut n'a besoin d'en être un : chaque partie est immuable par version, et se range comme le dit
# le socle, sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/` (`entree_immuable` : `mktemp -d` dans le
# même répertoire, `mv -T`, le perdant d'une course lit l'entrée du gagnant, un `.prepa.*` n'est
# jamais lu) :
#
#   otp/<version>-<cible>-<sha256, 16>/       l'OTP précompilé de builds.hex.pm pour la cible de
#                                             l'image (`/etc/os-release` : `<ID>-<VERSION_ID>`),
#                                             son `Install` joué avec le chemin FINAL de l'entrée
#                                             (`-cross`) : rien à réécrire après la publication
#   elixir/<version>-<sha256, 16>/            l'Elixir précompilé de builds.hex.pm (`-otp-<N>`)
#   hex/<version>-<sha512, 16>/archives/      l'archive Hex, installée par `mix archive.install` ;
#                                             le job la lit par `MIX_ARCHIVES` (`$GITHUB_ENV`), et
#                                             `~/.mix` n'est jamais écrit
#   elixir-deps/<clé>/                        `deps/` (les sources hex) et `_build/test/lib/` (les
#                                             mêmes, compilées en `MIX_ENV=test`)
#
# Les builds précompilés sont ceux de `setup-beam`, sans l'action. Les versions d'OTP et d'Elixir
# sont lues dans `<projet>/.tool-versions`, et nulle part ailleurs ; les sommes des archives,
# publiées par builds.hex.pm, et la version de Hex sont dans `<projet>/sommes-ci` : une version
# sans somme déclarée est refusée, le journal dit où la lire. L'OTP précompilé ne vaut que pour la
# distribution où il a été construit : sa somme se déclare pour la cible de l'image, et une image
# dont la cible n'a pas de somme déclarée est refusée. L'archive Hex est construite pour un Elixir
# mineur et un OTP majeur : une archive qui ne va pas avec `.tool-versions` est refusée.
#
# LES DÉPENDANCES. La clé est la somme de `mix.lock` et des versions d'OTP et d'Elixir que le job
# a sur son `PATH` (une dépendance compilée ne vaut que pour elles) : changer une dépendance ou une
# version change l'entrée. Ce qu'elle ne voit pas : `config/`. Une dépendance qui lit la
# configuration du projet à sa compilation (`Application.compile_env`) garderait la valeur de sa
# préparation ; un projet dont la configuration atteint ses dépendances ajoute ses `config/*.exs`
# à la clé. ci-banc n'a pas de configuration : ce cas n'est pas éprouvé ici.
# La préparation joue `mix deps.get --check-locked` (un `mix.lock` qui ne suffit pas à `mix.exs`
# est refusé, pas complété) puis `mix deps.compile`, avec `MIX_DEPS_PATH` et `MIX_BUILD_PATH` dans
# le `.prepa.*` et un `HEX_HOME` jetable. Publiée, l'entrée est LIÉE dans le projet, un lien par
# dépendance : `<projet>/deps/<dép>` et `<projet>/_build/test/lib/<dép>`. `mix test` y lit tout et
# n'y écrit rien : il ne recompile une dépendance que si sa version, celle d'Elixir ou d'OTP
# change, et chacune est dans la clé. Deux gardes, parce qu'une écriture de mix au travers d'un
# lien modifierait l'entrée :
#   · les liens posés, `mix deps.loadpaths --no-compile` doit les accepter tels quels. Sinon
#     (`mix.exs` déclare une dépendance que `mix.lock` n'a pas) les liens sont retirés : la suite
#     récupère elle-même ses dépendances dans le projet, et le journal le dit ;
#   · l'entrée porte la somme de son contenu (`.contenu`), recalculée à chaque lecture : une
#     entrée qui a changé depuis sa publication est refusée, rouge, jamais relue.
# Pourquoi pas un volume pour `~/.hex` : son cache ne sert qu'à `mix deps.get`, que la préparation
# seule joue ; la suite ne le joue pas quand les liens sont là (elle interrogerait le registre
# hex à chaque run, même satisfaite).
#
# CE QU'UN PROJET ELIXIR COPIE POUR AVOIR LA MÊME CI. Pas d'action `setup-beam`, pas
# d'`actions/cache` :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · les steps « Outils — Elixir » et « Dépendances — Elixir » du `ci.yml`, avant son step de
#     test, avec le `if:` de ce step et leur `shell:` de mesure :
#     `bash scripts/ci/recettes/elixir.sh elixir <projet>` et `… elixir-deps <projet>`.
# CE QU'IL DÉCLARE, dans son projet mix :
#   · `.tool-versions`, qui épingle `erlang <version>` et `elixir <version>-otp-<majeur d'OTP>` ;
#   · `mix.lock`, commité ;
#   · `sommes-ci`, trois lignes :
#       otp <version d'erlang> <cible de l'image> <sha256>
#                     https://builds.hex.pm/builds/otp/<cible>/builds.txt (4e colonne)
#       elixir <version d'elixir> <sha256>
#                     https://builds.hex.pm/builds/elixir/builds.txt (4e colonne)
#       hex <version> <Elixir mineur> <OTP majeur> <sha512>
#                     https://builds.hex.pm/installs/hex.csv (version, sha512, Elixir, OTP : celui
#                     que lit `mix local.hex`) ; l'archive est
#                     `https://builds.hex.pm/installs/<Elixir mineur>.0/hex-<version>-otp-<OTP majeur>.ez`
# CE QUE LA RECETTE POSE pour les steps suivants : le `bin/` d'OTP et d'Elixir sur le `PATH`, et
# `MIX_ARCHIVES` (Hex). Rien d'autre : ni `MIX_HOME`, ni `HEX_HOME`, ni `MIX_DEPS_PATH` — les
# dépendances sont des liens dans `deps/` et `_build/test/lib/`. Elle LIT `LCARS_CI_CACHE_DIR`,
# `GITHUB_REPOSITORY`, `GITHUB_PATH`, `GITHUB_ENV` et `RUNNER_TEMP`.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test : `mix deps.loadpaths` qui accepte
# les dépendances liées, sinon `mix deps.get` (75 s'il échoue : un pod sans réseau), puis `mix test` :
#   command -v mix >/dev/null || { echo "Prérequis absent : mix (l'Elixir de <projet>/.tool-versions)."; exit 75; }
#   (cd <projet> && { MIX_ENV=test mix deps.loadpaths >/dev/null 2>&1 || mix deps.get; }) || { echo "Prérequis absent : les dépendances hex de <projet>/mix.lock."; exit 75; }
#   (cd <projet> && mix test)
# AUCUN VOLUME n'est demandé : tout est sous `$LCARS_CI_CACHE_DIR`.
# LES RUNS QUI LA PROUVENT. Mesuré, le `ci.yml` de ci-banc à `name:` et `on:` près, même tête : à
# froid (run 6371), « Outils — Elixir » reçoit 89 954 747 octets et en écrit 292 818 944 en 8,9 s
# (l'OTP fait 77 Mo compressé, 177 Mo posé), « Dépendances — Elixir » reçoit 122 179 octets et en
# écrit 667 648 en 2,8 s, le job dure 34,8 s ; à chaud (run 6372), le premier reçoit 0 octet et en
# écrit 8 192, le second 0 et 0. Dans « Suite », à chaud (run 6374, chaque commande sous sa propre
# enveloppe) : le contrôle des dépendances 0 octet écrit, la compilation du projet 159 744,
# `mix test` 8 192. Base actuelle, à chaud (run 6485, puis 6505 sur cette recette) : 8 192 écrits
# et 0 reçu, puis 0 et 360 (du fond de l'interface). Seule avec le socle, dans un répertoire qui ne
# porte que lui, elle et le projet mix (`sommes-ci` compris) : 12 288 écrits et 172 reçus, puis
# 4 096 et 0, et `mix test` vert (run 6509, job `elixir`).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

OS_RELEASE="/etc/os-release"
BUILDS="https://builds.hex.pm/builds"

# Les valeurs que lisent les fonctions de préparation et de validité ci-dessous.
OTP_VERSION="" OTP_CIBLE="" OTP_SHA="" ELIXIR_VERSION="" ELIXIR_SHA=""
HEX_VERSION="" HEX_ELIXIR="" HEX_OTP="" HEX_SHA512="" HEX_EZ=""

otp_valide() {
  [ -x "$1/bin/erl" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$OTP_SHA" ]
}

preparer_otp() {
  local d="$1" final="$2"
  telecharger "$BUILDS/otp/$OTP_CIBLE/OTP-$OTP_VERSION.tar.gz" "$d/otp.tar.gz" sha256 "$OTP_SHA"
  tar -xzf "$d/otp.tar.gz" -C "$d" --strip-components=1 --no-same-owner
  rm -f "$d/otp.tar.gz"
  # Joué dans la préparation, pour le chemin où elle sera publiée : `erl` y porte sa racine finale.
  (cd "$d" && ./Install -cross -minimal "$final" >/dev/null)
  printf '%s\n' "$OTP_SHA" >"$d/.sha256"
}

elixir_valide() {
  [ -x "$1/bin/elixir" ] && [ -x "$1/bin/mix" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$ELIXIR_SHA" ]
}

preparer_elixir() {
  local d="$1"
  telecharger "$BUILDS/elixir/v$ELIXIR_VERSION.zip" "$d/elixir.zip" sha256 "$ELIXIR_SHA"
  python3 -I -m zipfile -e "$d/elixir.zip" "$d"
  rm -f "$d/elixir.zip"
  # `zipfile` ne garde pas les modes : les seuls exécutables de l'archive sont sous `bin/`.
  chmod 755 "$d"/bin/*
  printf '%s\n' "$ELIXIR_SHA" >"$d/.sha256"
}

hex_valide() {
  [ -d "$1/archives/hex-$HEX_VERSION" ] && [ "$(cat "$1/.sha512" 2>/dev/null)" = "$HEX_SHA512" ]
}

# Joué avec l'OTP et l'Elixir de ce job sur le `PATH`.
preparer_hex() {
  local d="$1"
  telecharger "$HEX_EZ" "$d/hex.ez" sha512 "$HEX_SHA512"
  MIX_ARCHIVES="$d/archives" mix archive.install "$d/hex.ez" --force >/dev/null
  rm -f "$d/hex.ez"
  printf '%s\n' "$HEX_SHA512" >"$d/.sha512"
}

cmd_elixir() {
  local projet="$1" tv decl otp_dir ex_dir hex_dir cible=""
  tv="$projet/.tool-versions"
  decl="$projet/sommes-ci"
  OTP_VERSION=$(version_outil erlang "$tv")
  ELIXIR_VERSION=$(version_outil elixir "$tv")
  case "$OTP_VERSION" in
    [0-9]*.[0-9]*) ;;
    *) echo "outils : $tv doit épingler une version exacte d'erlang (lu : '${OTP_VERSION}')."; exit 1 ;;
  esac
  case "$ELIXIR_VERSION" in
    [0-9]*.[0-9]*.[0-9]*-otp-"${OTP_VERSION%%.*}") ;;
    *)
      echo "outils : $tv doit épingler un Elixir exact compilé pour OTP ${OTP_VERSION%%.*}"
      echo "         (<version>-otp-${OTP_VERSION%%.*}, lu : '${ELIXIR_VERSION}')."
      exit 1
      ;;
  esac
  # L'OTP précompilé ne vaut que pour la distribution où il a été construit : celle de l'image.
  if [ -r "$OS_RELEASE" ]; then
    # shellcheck source=/dev/null # /etc/os-release, lu exprès : la distribution de l'image
    cible=$(. "$OS_RELEASE" && printf '%s-%s' "${ID:-}" "${VERSION_ID:-}")
  fi
  case "$cible" in
    ?*-?*) ;;
    *) echo "outils : la distribution de l'image est inconnue ($OS_RELEASE, lu : '${cible}')."; exit 1 ;;
  esac
  OTP_CIBLE="$cible"
  OTP_SHA=$(declaration "$decl" otp "$OTP_VERSION" "$OTP_CIBLE") && [[ "$OTP_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "outils : pas de somme déclarée pour OTP ${OTP_VERSION} sur ${OTP_CIBLE} (la cible de l'image) :"
    echo "         ajouter à $decl la ligne « otp ${OTP_VERSION} ${OTP_CIBLE} <sha256> », depuis"
    echo "         $BUILDS/otp/$OTP_CIBLE/builds.txt"
    exit 1
  }
  ELIXIR_SHA=$(declaration "$decl" elixir "$ELIXIR_VERSION") && [[ "$ELIXIR_SHA" =~ ^[0-9a-f]{64}$ ]] || {
    echo "outils : pas de somme déclarée pour Elixir ${ELIXIR_VERSION} : ajouter à $decl la ligne"
    echo "         « elixir ${ELIXIR_VERSION} <sha256> », depuis $BUILDS/elixir/builds.txt"
    exit 1
  }
  read -r HEX_VERSION HEX_ELIXIR HEX_OTP HEX_SHA512 _ < <(declaration "$decl" hex) || true
  if [ -z "$HEX_VERSION" ] || [ -z "$HEX_ELIXIR" ] || [ -z "$HEX_OTP" ] || ! [[ "$HEX_SHA512" =~ ^[0-9a-f]{128}$ ]]; then
    echo "outils : $decl doit déclarer « hex <version> <Elixir mineur> <OTP majeur> <sha512> »"
    echo "         (https://builds.hex.pm/installs/hex.csv)."
    exit 1
  fi
  case "$ELIXIR_VERSION" in
    "$HEX_ELIXIR".*-otp-"$HEX_OTP") ;;
    *)
      echo "outils : l'archive Hex déclarée est construite pour Elixir ${HEX_ELIXIR} et OTP ${HEX_OTP},"
      echo "         $tv demande ${ELIXIR_VERSION} : changer la ligne hex de $decl"
      echo "         (https://builds.hex.pm/installs/hex.csv)."
      exit 1
      ;;
  esac
  HEX_EZ="https://builds.hex.pm/installs/${HEX_ELIXIR}.0/hex-${HEX_VERSION}-otp-${HEX_OTP}.ez"

  entree_immuable "$(parent_cache otp)" "${OTP_VERSION}-${OTP_CIBLE}-${OTP_SHA:0:16}" \
    preparer_otp otp_valide "OTP ${OTP_VERSION}"
  otp_dir="$ENTREE"
  entree_immuable "$(parent_cache elixir)" "${ELIXIR_VERSION}-${ELIXIR_SHA:0:16}" \
    preparer_elixir elixir_valide "Elixir ${ELIXIR_VERSION}"
  ex_dir="$ENTREE"
  export PATH="$otp_dir/bin:$ex_dir/bin:$PATH"
  entree_immuable "$(parent_cache hex)" "${HEX_VERSION}-${HEX_SHA512:0:16}" \
    preparer_hex hex_valide "Hex ${HEX_VERSION}"
  hex_dir="$ENTREE"

  publier_path "$otp_dir/bin"
  publier_path "$ex_dir/bin"
  publier_env MIX_ARCHIVES "$hex_dir/archives"
  MIX_ARCHIVES="$hex_dir/archives" elixir --version
}

# Les valeurs que lisent la préparation et la validité des dépendances.
DEPS_PROJET=""

deps_valide() {
  [ -d "$1/deps" ] && [ -f "$1/.contenu" ] && [ "$(cat "$1/.contenu")" = "$(somme_contenu "$1")" ]
}

preparer_deps() {
  local d="$1" hexhome l
  hexhome=$(mktemp -d "${RUNNER_TEMP:-/tmp}/hex-home.XXXXXX")
  (
    cd "$DEPS_PROJET"
    export MIX_ENV=test HEX_HOME="$hexhome" MIX_DEPS_PATH="$d/deps" MIX_BUILD_PATH="$d/_build/test"
    mix deps.get --check-locked
    mix deps.compile
  )
  rm -rf "$hexhome"
  # `mix deps.compile` pose aussi la structure de l'application du projet : l'entrée ne garde que
  # les dépendances.
  for l in "$d/_build/test/lib"/*; do
    [ -d "$d/deps/${l##*/}" ] || rm -rf "$l"
  done
  somme_contenu "$d" >"$d/.contenu"
}

cmd_elixir_deps() {
  local projet="$1" otp ex cle entree d n=0 ok=1
  local -a liens=()
  DEPS_PROJET="$projet"
  [ -f "$projet/mix.lock" ] || { echo "outils : pas de $projet/mix.lock : rien à poser."; exit 1; }
  command -v mix >/dev/null || { echo "outils : mix absent du PATH (« elixir.sh elixir » d'abord)."; exit 1; }
  # Les versions que le job a vraiment sur son PATH : ce sont elles qui compilent.
  otp=$(erl -noshell -eval '{ok, V} = file:read_file(filename:join([code:root_dir(), "releases", erlang:system_info(otp_release), "OTP_VERSION"])), io:put_chars(string:trim(V)), halt().')
  ex=$(elixir --short-version)
  cle=$({ printf 'otp %s\nelixir %s\nMIX_ENV test\n' "$otp" "$ex"; cat "$projet/mix.lock"; } | sha256sum | cut -c1-16)

  entree_immuable "$(parent_cache elixir-deps)" "$cle" preparer_deps deps_valide \
    "les dépendances de $projet/mix.lock (OTP $otp, Elixir $ex)"
  entree="$ENTREE"

  shopt -s nullglob
  mkdir -p "$projet/deps" "$projet/_build/test/lib"
  for d in "$entree/deps"/*; do
    lier "$d" "$projet/deps/${d##*/}" && liens+=("$projet/deps/${d##*/}") || ok=0
    n=$((n + 1))
  done
  for d in "$entree/_build/test/lib"/*; do
    lier "$d" "$projet/_build/test/lib/${d##*/}" && liens+=("$projet/_build/test/lib/${d##*/}") || ok=0
  done
  # Les liens ne servent que si mix les prend tels quels : sinon il récupérerait ou recompilerait
  # au travers d'eux, donc dans l'entrée.
  # shellcheck disable=SC2209 # MIX_ENV=test est un préfixe d'environnement de mix, pas une affectation de sortie
  if [ "$ok" = 1 ] && (cd "$projet" && MIX_ENV=test mix deps.loadpaths --no-compile); then
    echo "outils : ${n} dépendance(s) liée(s) depuis $entree : mix les prend telles quelles."
  else
    rm -f "${liens[@]}"
    echo "outils : les dépendances liées ne satisfont pas $projet/mix.exs (ou un chemin n'était pas libre) :"
    echo "         liens retirés, la suite récupère et compile elle-même ses dépendances dans le projet."
  fi
}

usage() {
  echo "usage : $0 elixir <projet> | elixir-deps <projet>" >&2
  exit 2
}

[ -n "${2:-}" ] || usage
case "${1:-}" in
  elixir) cmd_elixir "$2" ;;
  elixir-deps) cmd_elixir_deps "$2" ;;
  *) usage ;;
esac
