# shellcheck shell=bash # lu par `.` depuis une recette, jamais joué : pas de shebang
# Le SOCLE des recettes de `scripts/ci/recettes/` : ce que toutes partagent pour mettre sur le
# `PATH` du job les outils que l'image ne porte pas, SANS rien retélécharger de ce qui est déjà en
# cache — la règle du chantier, « ce qui existe en cache ne doit jamais être retéléchargé, sauf si
# la version change ». Il ne se joue pas : une recette le lit (`. <recettes>/../socle.sh`), après
# son `set -euo pipefail`. Il ne pose aucune valeur propre à un projet : ni version, ni somme, ni
# chemin de sous-projet. Ce que le projet déclare, il le déclare dans ses fichiers ; la recette les
# lit, et `declaration` ci-dessous lit ceux qu'aucun écosystème ne lit déjà.
#
# UN PROJET QUI ADOPTE UNE CHAÎNE COPIE CE FICHIER ET LA RECETTE DE LA CHAÎNE, tels quels, au même
# endroit l'un de l'autre (`scripts/ci/socle.sh`, `scripts/ci/recettes/<chaîne>.sh`), et rien
# d'autre de ce répertoire. Une mise à jour du gabarit se recopie par-dessus : rien à fusionner, le
# projet n'y a rien écrit. Ce qu'il copie en plus et ce qu'il déclare : en tête de chaque recette.
#
# LA MÉTHODE. Ce qu'aucun volume du runner ne porte se range dans une entrée IMMUABLE, par version
# et somme, ou par clé de contenu :
#
#   $LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/<outil>/<version ou clé>/
#
# `entree_immuable` la relit si elle est valide ; sinon il la prépare dans un `mktemp -d` du MÊME
# répertoire (même système de fichiers : le renommage est atomique), puis la publie par `mv -T`.
# Un lecteur voit l'entrée complète ou rien. Deux jobs qui la préparent en même temps : le second
# `mv -T` échoue sur un répertoire non vide, et celui-là jette sa copie et lit celle du premier
# (les courses des runs 6339, 6394, 6401 et 6482). Une entrée n'est valide que si son
# témoin le dit (la somme épinglée, ou `.contenu`, la somme de son contenu recalculée à chaque
# lecture : `somme_contenu`) ; elle n'est jamais modifiée après publication. Une entrée qui existe
# sans être valide n'est ni relue ni réécrite : rouge, et le journal dit de l'effacer. Changer de
# version change l'entrée : un téléchargement au run suivant, puis plus aucun.
#
# UN JOB COUPÉ LAISSE SA PRÉPARATION. La borne de temps du job tue le step sans laisser jouer le
# `trap` qui efface le `mktemp -d` (run 6349) : un `.prepa.*` reste. Il n'est jamais lu (seul le
# chemin exact de l'entrée l'est), et jamais effacé : rien ne distingue le reste d'un job tué de la
# préparation en cours d'un job simultané. Le job suivant prépare la sienne et publie (les suites
# `scripts/tests/outils*.bats`).
#
# Sans `LCARS_CI_CACHE_DIR` utilisable (un autre runner), `parent_cache` range l'entrée dans le
# répertoire temporaire du job, et le journal le dit : le job reste vert, il retélécharge.
#
# Un outil posé par `publier_path` l'est par `$GITHUB_PATH` : les steps SUIVANTS le trouvent,
# celui-ci non. Ce qu'il lit du moteur : `LCARS_CI_CACHE_DIR` (le runner la pose),
# `GITHUB_REPOSITORY`, `GITHUB_PATH`, `GITHUB_ENV` et `RUNNER_TEMP`.
#
# LES DÉCLARATIONS DU PROJET. Une somme (ou une version) qu'aucun fichier de l'écosystème ne porte
# se déclare dans un fichier `sommes-ci`, à côté du fichier qui porte la version (`go.mod`,
# `.tool-versions`…) : une ligne par outil, des champs séparés par des blancs, les premiers disent
# de quoi il s'agit, les derniers la valeur ; `#` commence un commentaire. La forme de chaque ligne
# est en tête de la recette qui la lit.

# Le répertoire de préparation en cours, effacé si le script sort avant de l'avoir publié.
PREPA=""

publier_path() {
  if [ -n "${GITHUB_PATH:-}" ]; then
    printf '%s\n' "$1" >>"$GITHUB_PATH"
  else
    echo "outils : pas de GITHUB_PATH (hors d'un job) : ajoute toi-même $1 au PATH."
  fi
}

publier_env() {
  if [ -n "${GITHUB_ENV:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_ENV"
  else
    echo "outils : pas de GITHUB_ENV (hors d'un job) : exporte toi-même $1=$2."
  fi
}

# Le répertoire où ranger les entrées de `$1` : sous `$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/`, ou,
# sans cache utilisable, dans le temporaire du job (le journal le dit : tout sera retéléchargé).
parent_cache() {
  local racine="${LCARS_CI_CACHE_DIR:-}" depot="${GITHUB_REPOSITORY:-}"
  case "$depot" in
    */*) ;;
    *) depot="" ;;
  esac
  if [ -z "$racine" ] || [ ! -d "$racine" ] || [ ! -w "$racine" ] || [ -z "$depot" ]; then
    echo "outils : LCARS_CI_CACHE_DIR (${racine:-absent}) ou GITHUB_REPOSITORY (${depot:-absent}) inutilisable :" >&2
    echo "         $1 est posé sans cache, dans le temporaire du job, et sera retéléchargé au prochain job." >&2
    printf '%s' "${RUNNER_TEMP:-/tmp}/outils-sans-cache/$1"
    return 0
  fi
  printf '%s' "$racine/$depot/$1"
}

# Télécharge `$1` dans `$2` et vérifie sa somme `$4` (algorithme `$3` : sha256, sha512).
telecharger() {
  curl -fsSL --retry 3 --max-time 600 -o "$2" "$1"
  echo "$4  $2" | "$3sum" -c --quiet -
}

# `entree_immuable <parent> <nom> <préparer> <valide> <quoi>` : rend dans ENTREE l'entrée publiée
# `<parent>/<nom>`. Relue si `<valide> <chemin>` l'accepte ; sinon préparée par
# `<préparer> <répertoire vide> <chemin final>` dans un `.prepa.*` du même parent, puis publiée par
# `mv -T`. Seul le chemin exact de l'entrée est lu, jamais un `.prepa.*`.
entree_immuable() {
  local parent="$1" nom="$2" preparer="$3" valide="$4" quoi="$5"
  ENTREE="$parent/$nom"
  if "$valide" "$ENTREE"; then
    echo "outils : $quoi en cache, rien de téléchargé : $ENTREE"
    return 0
  fi
  if [ -e "$ENTREE" ]; then
    echo "outils : $ENTREE existe mais n'est pas une entrée valide (incomplète, ou modifiée depuis"
    echo "         sa publication) : je n'y touche pas. Réglage du cache : l'effacer."
    exit 1
  fi
  echo "outils : $quoi absent du cache : préparation, puis publication dans $ENTREE"
  mkdir -p "$parent"
  PREPA=$(mktemp -d "$parent/.prepa.XXXXXX")
  trap 'rm -rf "$PREPA"' EXIT
  "$preparer" "$PREPA" "$ENTREE"
  chmod 755 "$PREPA"
  if mv -T "$PREPA" "$ENTREE" 2>/dev/null; then
    PREPA=""
  elif "$valide" "$ENTREE"; then
    echo "outils : un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
    rm -rf "$PREPA"
    PREPA=""
  else
    echo "outils : publication de $ENTREE impossible."
    exit 1
  fi
  trap - EXIT
}

# La somme du contenu de l'entrée `$1` (fichiers et liens, sauf son témoin `.contenu`).
somme_contenu() {
  (
    # shellcheck disable=SC2164 # dans un sous-shell, sous le set -e de la recette : un cd qui échoue fait échouer le sous-shell, donc l'appelant
    cd "$1"
    {
      find . -path ./.contenu -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
      find . -type l -printf '%p -> %l\n' | LC_ALL=C sort
    } | sha256sum | cut -d' ' -f1
  )
}

# Lie `$1` (une dépendance de l'entrée) en `$2`, sans toucher à ce qui n'est pas un lien.
lier() {
  if [ -L "$2" ]; then
    ln -sfn "$1" "$2"
  elif [ -e "$2" ]; then
    echo "outils : $2 existe et n'est pas un lien : je n'y touche pas."
    return 1
  else
    ln -s "$1" "$2"
  fi
}

# La version de l'outil `$1` dans le `.tool-versions` `$2` (la première, au sens d'asdf).
version_outil() {
  awk -v o="$1" '$1 == o { print $2; exit }' "$2" 2>/dev/null
}

# `declaration <fichier> <mot>…` : les champs qui suivent les `<mot>` sur la première ligne de
# `<fichier>` qui commence par eux (les lignes vides et les commentaires `#` sont passés). Faux si
# le fichier n'est pas lisible ou si aucune ligne ne commence par ces mots.
declaration() {
  local f="$1"
  shift
  [ -r "$f" ] || return 1
  awk -v cle="$*" '
    /^[[:space:]]*(#|$)/ { next }
    {
      sub(/[[:space:]]#.*$/, "")
      n = split(cle, c, " ")
      if (NF <= n) next
      for (i = 1; i <= n; i++) if ($i != c[i]) next
      s = $(n + 1)
      for (i = n + 2; i <= NF; i++) s = s " " $i
      print s
      trouve = 1
      exit
    }
    END { exit !trouve }' "$f"
}
