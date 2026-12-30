#!/usr/bin/env bash
# les entrées immuables de la CI de LCARS, sous `$LCARS_CI_CACHE_DIR` — lu par prepare.sh (source)
#
#   Ce qui se réinstallait à chaque job (le zip d'Elixir, Hex et rebar, les dépendances hex et leur
#   compilation, les PLT de Dialyzer, ruff), et l'archive figée de Syncthing, est préparé UNE fois
#   par version, rangé dans une entrée que plus rien ne modifie, et relu ensuite. Les sortes sont dans
#   .gitea/ci/entrees.sh ; ce fichier est la recette, celle de ci-banc (fleet/ci-banc,
#   scripts/ci/outils.sh), prouvée à froid, à chaud et à deux jobs simultanés :
#
#     $LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/<sorte>/<clé>/
#
#   Une entrée est préparée dans un `mktemp -d` du MÊME répertoire, scellée (`.contenu` : la somme de
#   ce qu'elle porte), puis publiée par `mv -T` : un lecteur voit l'entrée complète ou rien. Deux jobs
#   qui la préparent ensemble (le runner de LCARS en sert deux à la fois) : le second `mv -T` échoue
#   sur un répertoire non vide, celui-là jette sa copie et lit celle du premier. Un `.prepa.*` laissé
#   par un job tué n'est jamais lu ni effacé : rien ne le distingue d'une préparation en cours.
#
#   Une entrée n'est relue que si elle porte encore son sceau. Une entrée présente mais refusée
#   (incomplète, ou modifiée depuis sa publication) est un ÉCHEC : elle n'est ni relue, ni effacée,
#   ni remplacée — deux jobs la partagent, et l'effacer sous un lecteur casserait l'autre. D'où la
#   règle des clés : une sorte dont on change la validation, le contenu ou la somme change de clé.
#
#   Les entrées appartiennent à root et ne s'écrivent pas pour le compte des portes (`ci`) : ce qui
#   les lit au travers d'un lien ne peut pas les modifier. Une écriture tentée est un échec du job,
#   jamais une entrée corrompue pour le suivant.
#
#   Sans `LCARS_CI_CACHE_DIR` utilisable (absent, pas un répertoire, non inscriptible) ou sans
#   `GITHUB_REPOSITORY` (un autre runner, un poste), tout est préparé dans un temporaire neuf du job,
#   et le journal le dit : le job reste vert, il réinstalle, et rien n'est écrit sous le cache.
#
#   Chaque entrée laisse sa ligne dans le bilan du job (`$LCARS_CI_BILAN/entrees`, lu par
#   .gitea/ci/bilan.sh) : lue, préparée, ou préparée sans cache.

# Le répertoire de préparation en cours, effacé si le script sort avant de l'avoir publié.
PREPA=""
# Le temporaire du job quand le cache est inutilisable : un seul par processus, créé au besoin.
CACHE_SANS_RACINE=""

# Le temporaire du job : RUNNER_TEMP quand le runner en donne un, sinon TMPDIR, sinon /tmp.
cache_tmp() {
  local t
  for t in "${RUNNER_TEMP:-}" "${TMPDIR:-}"; do
    [[ -n "$t" && -d "$t" && -w "$t" ]] && { printf '%s' "$t"; return 0; }
  done
  printf '/tmp'
}

# Vrai si le cache du runner est utilisable pour ce dépôt.
cache_utilisable() {
  local racine="${LCARS_CI_CACHE_DIR:-}" depot="${GITHUB_REPOSITORY:-}"
  case "$depot" in */*) ;; *) return 1 ;; esac
  [[ -n "$racine" && -d "$racine" && -w "$racine" ]]
}

# Pose dans CACHE_PARENT le répertoire où ranger les entrées de la sorte `$1`, et CACHE_SANS à 1
# quand c'est le temporaire du job.
cache_parent() {
  if cache_utilisable; then
    CACHE_PARENT="$LCARS_CI_CACHE_DIR/$GITHUB_REPOSITORY/$1"
    CACHE_SANS=0
    return 0
  fi
  if [[ -z "$CACHE_SANS_RACINE" ]]; then
    CACHE_SANS_RACINE="$(mktemp -d "$(cache_tmp)/lcars-ci-sans-cache.XXXXXX")" && chmod 755 "$CACHE_SANS_RACINE" ||
      { echo "ÉCHEC: aucun temporaire du job où préparer sans cache" >&2; CACHE_SANS_RACINE=""; return 1; }
    echo "cache : LCARS_CI_CACHE_DIR (${LCARS_CI_CACHE_DIR:-absent}) ou GITHUB_REPOSITORY (${GITHUB_REPOSITORY:-absent}) inutilisable :" >&2
    echo "        tout est préparé sans cache, dans $CACHE_SANS_RACINE." >&2
  fi
  CACHE_PARENT="$CACHE_SANS_RACINE/$1"
  CACHE_SANS=1
}

# Ajoute au bilan du job la ligne `<sorte>|<état>|<détail>` (sans bilan déclaré : rien).
cache_bilan() {
  [[ -n "${LCARS_CI_BILAN:-}" && -d "$LCARS_CI_BILAN" ]] || return 0
  printf '%s|%s|%s\n' "$1" "$2" "$3" >>"$LCARS_CI_BILAN/entrees"
}

# `cache_entree <sorte> <clé> <préparer> <valide> <quoi>` : rend dans ENTREE l'entrée publiée.
# Relue si `<valide> <chemin>` l'accepte et qu'elle porte son sceau ; absente, préparée par
# `<préparer> <répertoire vide>`, scellée, puis publiée ; présente et refusée, un échec.
cache_entree() {
  local sorte="$1" nom="$2" preparer="$3" valide="$4" quoi="$5"
  # Appelée dans une condition (`|| return 1`), `set -e` n'agit pas ici : chaque geste est vérifié.
  cache_parent "$sorte" || return 1
  ENTREE="$CACHE_PARENT/$nom"
  if cache_valide "$valide" "$ENTREE"; then
    echo "cache : $quoi en cache, rien de réinstallé : $ENTREE"
    cache_bilan "$sorte" lu "$ENTREE"
    return 0
  fi
  if [[ -e "$ENTREE" ]]; then
    echo "ÉCHEC: $ENTREE existe mais n'est pas une entrée valide (incomplète, ou modifiée depuis sa publication) : je n'y touche pas — l'effacer à la main, aucun job ne le fera" >&2
    cache_bilan "$sorte" refusée "$ENTREE"
    return 1
  fi
  echo "cache : $quoi absent : préparation, puis publication dans $ENTREE"
  mkdir -p "$CACHE_PARENT" && PREPA="$(mktemp -d "$CACHE_PARENT/.prepa.XXXXXX")" ||
    { echo "ÉCHEC: aucun répertoire de préparation sous $CACHE_PARENT" >&2; PREPA=""; return 1; }
  trap 'rm -rf "$PREPA"' EXIT
  if ! "$preparer" "$PREPA"; then
    echo "ÉCHEC: préparation de $quoi" >&2
    rm -rf "$PREPA"
    PREPA=""
    trap - EXIT
    return 1
  fi
  # À root, et pour personne d'autre en écriture : ce qui la lit au travers d'un lien ne l'écrit pas.
  if ! { { [[ "$(id -u)" -ne 0 ]] || chown -R 0:0 "$PREPA"; } && chmod -R go-w "$PREPA" && chmod 755 "$PREPA" &&
         cache_somme "$PREPA" >"$PREPA/.contenu" && chmod 644 "$PREPA/.contenu"; }; then
    echo "ÉCHEC: scellement de $quoi" >&2
    rm -rf "$PREPA"
    PREPA=""
    trap - EXIT
    return 1
  fi
  local etat=préparé
  [[ "$CACHE_SANS" == 0 ]] || etat="préparé sans cache"
  if mv -T "$PREPA" "$ENTREE" 2>/dev/null; then
    PREPA=""
  elif cache_valide "$valide" "$ENTREE"; then
    echo "cache : un autre job a publié l'entrée entre-temps : la sienne est lue, la mienne jetée."
    rm -rf "$PREPA"
    PREPA=""
    etat="préparé, copie jetée (un autre job a publié le premier)"
  else
    echo "ÉCHEC: publication de $ENTREE impossible" >&2
    rm -rf "$PREPA"
    PREPA=""
    trap - EXIT
    return 1
  fi
  trap - EXIT
  cache_bilan "$sorte" "$etat" "$ENTREE"
}

# Vrai si `<valide>` accepte l'entrée `$2` et qu'elle porte encore la somme de sa publication.
cache_valide() { [[ -d "$2" ]] && "$1" "$2" && cache_intacte "$2"; }

# La somme du contenu de l'entrée `$1` (fichiers et liens, sauf son sceau `.contenu`).
cache_somme() {
  (
    cd "$1" || exit 1
    {
      find . -path ./.contenu -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
      find . -type l -printf '%p -> %l\n' | LC_ALL=C sort
    } | sha256sum | cut -d' ' -f1
  )
}

# Vrai si l'entrée `$1` porte encore la somme de son contenu à sa publication.
cache_intacte() {
  [[ -f "$1/.contenu" ]] && [[ "$(cat "$1/.contenu")" == "$(cache_somme "$1")" ]]
}

# Lie `$1` en `$2`, sans toucher à ce qui n'est pas un lien.
cache_lier() {
  if [[ -L "$2" ]]; then
    ln -sfn "$1" "$2"
  elif [[ -e "$2" ]]; then
    echo "cache : $2 existe et n'est pas un lien : je n'y touche pas."
    return 1
  else
    ln -s "$1" "$2"
  fi
}

# Ajoute `NOM=valeur` à l'environnement des steps suivants (hors d'un job : le dit).
cache_env() {
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_ENV"
  else
    echo "cache : pas de GITHUB_ENV (hors d'un job) : exporte toi-même $1=$2."
  fi
}
