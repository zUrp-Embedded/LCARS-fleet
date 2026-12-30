#!/usr/bin/env bash
# RECETTE BATS : bats, à la version que le projet déclare, téléchargé une fois, rangé sous
# `$LCARS_CI_CACHE_DIR`, relu ensuite.
#
#   bash scripts/ci/recettes/bats.sh bats <projet>
#
# `projet` est le répertoire qui porte la déclaration `sommes-ci` (celui des suites bats).
#
# LA MÉTHODE. Aucun volume ne porte bats. La première fois, le `.deb` d'Ubuntu est téléchargé par
# `apt-helper` (le téléchargeur d'apt : il suit la configuration d'apt, donc le cache apt du
# runner, et vérifie la somme), sans `apt-get update` (35 Mo d'index reçus et 97 Mo écrits à
# chaque job dans la référence, run 6326) ; il est extrait, sans dpkg, dans une entrée IMMUABLE
# rangée par version et par somme :
#
#   $LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/bats/<version>-<sha256 du .deb, 16 premiers>/
#
# préparée et publiée comme le dit le socle (`mktemp -d` dans le même répertoire, `mv -T`, le
# perdant d'une course lit l'entrée du gagnant, un `.prepa.*` n'est jamais lu). Une entrée n'est
# valide que si son témoin `.sha256` porte la somme déclarée. Changer de version ou de somme change
# l'entrée : un téléchargement au run suivant, puis plus aucun. Sans `LCARS_CI_CACHE_DIR`
# utilisable, bats est quand même posé, dans le répertoire temporaire du job, et le journal le dit :
# le job reste vert, il retélécharge.
#
# CE QU'UN PROJET COPIE POUR AVOIR LA MÊME CI :
#   · `scripts/ci/socle.sh` et cette recette, tels quels, au même endroit l'un de l'autre ;
#   · le step « Outils — bats » du `ci.yml`, avant son step de test, avec le `if:` de ce step et
#     son `shell:` de mesure : `bash scripts/ci/recettes/bats.sh bats <projet>`.
# CE QU'IL DÉCLARE, dans `<projet>/sommes-ci`, une ligne :
#   bats <version du paquet Ubuntu> <sha256 du .deb>
# Le `.deb` est `http://archive.ubuntu.com/ubuntu/pool/universe/b/bats/bats_<version>_all.deb` ;
# sa somme est le `SHA256` de ce paquet dans l'index `Packages` de la release qui le porte.
# CE QUE LA RECETTE POSE pour les steps suivants : le `usr/bin/` de l'entrée sur le `PATH`
# (`$GITHUB_PATH`). Rien d'autre.
# LES LIGNES DE `## Test` QUI VONT AVEC, dans son step de test :
#   command -v bats >/dev/null || { echo "Prérequis absent : bats."; exit 75; }
#   bats <projet>
# AUCUN VOLUME n'est demandé : l'entrée est sous `$LCARS_CI_CACHE_DIR`.
# LES RUNS QUI LA PROUVENT : 6336 (téléchargé une fois) et 6337 (chaud), contre `apt-get` à chaque
# job (6325, 6326) ; le job coupé (6349, rejoué par `scripts/tests/outils.bats`) ; à chaud, le step
# écrit 4 096 octets et n'en reçoit aucun (run 6485, puis 6505 sur cette recette). Seule avec le
# socle, dans un répertoire qui ne porte que lui, elle, `sommes-ci` et une suite `.bats` : 8 192
# écrits, 0 reçu, puis la suite verte (run 6509, job `bats`).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/../socle.sh"

# Ce que le projet déclare, lu par `cmd_bats`.
BATS_VERSION="" BATS_DEB="" BATS_SHA256=""

# Vrai si `$1` est une entrée bats complète, à la somme déclarée.
bats_valide() {
  [ -x "$1/usr/bin/bats" ] && [ "$(cat "$1/.sha256" 2>/dev/null)" = "$BATS_SHA256" ]
}

# Prépare dans `$1` (un répertoire vide) l'arbre extrait du `.deb` et son témoin.
preparer_bats() {
  local d="$1"
  /usr/lib/apt/apt-helper -o APT::Sandbox::User=root \
    download-file "$BATS_DEB" "$d/bats.deb" "SHA256:$BATS_SHA256"
  echo "$BATS_SHA256  $d/bats.deb" | sha256sum -c --quiet -
  dpkg-deb -x "$d/bats.deb" "$d"
  rm -f "$d/bats.deb"
  printf '%s\n' "$BATS_SHA256" >"$d/.sha256"
  chmod 755 "$d"
}

cmd_bats() {
  local projet="$1" decl racine="${LCARS_CI_CACHE_DIR:-}" depot="${GITHUB_REPOSITORY:-}" parent entree tmp
  decl="$projet/sommes-ci"
  read -r BATS_VERSION BATS_SHA256 _ < <(declaration "$decl" bats) || true
  if [ -z "$BATS_VERSION" ] || ! [[ "$BATS_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "outils : $decl doit déclarer « bats <version du paquet Ubuntu> <sha256 du .deb> »."
    exit 1
  fi
  BATS_DEB="http://archive.ubuntu.com/ubuntu/pool/universe/b/bats/bats_${BATS_VERSION}_all.deb"

  case "$depot" in
    */*) ;;
    *) depot="" ;;
  esac
  if [ -z "$racine" ] || [ ! -d "$racine" ] || [ ! -w "$racine" ] || [ -z "$depot" ]; then
    echo "outils : LCARS_CI_CACHE_DIR (${racine:-absent}) ou GITHUB_REPOSITORY (${depot:-absent}) inutilisable :"
    echo "         bats est posé sans cache, dans le temporaire du job, et sera retéléchargé au prochain job."
    tmp=$(mktemp -d "${RUNNER_TEMP:-/tmp}/bats.XXXXXX")
    preparer_bats "$tmp"
    publier_path "$tmp/usr/bin"
    "$tmp/usr/bin/bats" --version
    return 0
  fi

  parent="$racine/$depot/bats"
  entree="$parent/${BATS_VERSION}-${BATS_SHA256:0:16}"
  if bats_valide "$entree"; then
    echo "outils : bats ${BATS_VERSION} en cache, rien de téléchargé : $entree"
  else
    [ ! -e "$entree" ] || { echo "outils : $entree existe mais n'est pas une entrée valide : je n'y touche pas."; exit 1; }
    echo "outils : bats ${BATS_VERSION} absent du cache : téléchargement, puis publication dans $entree"
    mkdir -p "$parent"
    PREPA=$(mktemp -d "$parent/.prepa.XXXXXX")
    trap 'rm -rf "$PREPA"' EXIT
    preparer_bats "$PREPA"
    if mv -T "$PREPA" "$entree" 2>/dev/null; then
      PREPA=""
    elif bats_valide "$entree"; then
      echo "outils : un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
      rm -rf "$PREPA"
      PREPA=""
    else
      echo "outils : publication de $entree impossible."
      exit 1
    fi
    trap - EXIT
  fi
  publier_path "$entree/usr/bin"
  "$entree/usr/bin/bats" --version
}

case "${1:-}" in
  bats)
    [ -n "${2:-}" ] || { echo "usage : $0 bats <projet>" >&2; exit 2; }
    cmd_bats "$2"
    ;;
  *)
    echo "usage : $0 bats <projet>" >&2
    exit 2
    ;;
esac
