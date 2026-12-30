#!/usr/bin/env bash
# Le moteur de Modern Web Guidance, vendorisé dans skills/regles-embarquees de ce catalogue : les
# fichiers que `pin` nomme (FILE=), repris de l'archive npm épinglée à l'octet, et tenus contre elle.
#
# USAGE  vendor.sh verify  [<archive> [<skill>]]   l'archive porte l'épingle, et le moteur de la skill EST l'archive
#        vendor.sh install <archive> [<skill>]     pose le moteur depuis une archive qui porte l'épingle
#
#   <archive>  défaut : l'archive que `pin` nomme, à côté de ce script, sinon celle du catalogue
#              web-demo (catalogues/web-demo/vendor/modern-web-guidance/) — le même paquet à la même
#              version : l'archive (8,8 Mo) n'est pas copiée une seconde fois dans le dépôt
#   <skill>    défaut : skills/regles-embarquees de ce catalogue
#
#   Le reste de la skill est à nous, et n'est pas du vendor : SKILL.md, README.md, et l'index que
#   genere-index.mjs construit (gen/, guides/<couche>/<name>.md). verify refuse tout autre fichier :
#   un fichier de l'archive qui n'est pas dans `pin` (legacy-scan.mjs, watchdog/main.js…) n'a rien
#   à faire dans la skill. Aucun fichier vendorisé n'est modifié : un octet, un bit d'exécution, un
#   lien de différence est un refus qui le nomme. Une archive qui ne porte pas l'épingle (sha1 ET
#   intégrité sha512) n'est pas même dépliée.
#
#   Aucun réseau : l'archive est un fichier. Pour changer de version, voir le README.md de la skill.
#   EXIT  0 conforme · 1 refus (sa ligne dit lequel) · 2 usage
set -euo pipefail

ICI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN="$ICI/pin"
CATALOGUE="$(cd "$ICI/../.." && pwd)"
SKILL_DEFAUT="$CATALOGUE/skills/regles-embarquees"
WEB_DEMO="$ICI/../../../../../catalogues/web-demo/vendor/modern-web-guidance"

refus() { echo "REFUS regles-embarquees: $*" >&2; exit 1; }
usage() { echo "usage: vendor.sh verify [<archive> [<skill>]] | install <archive> [<skill>]" >&2; exit 2; }

epingle() { # epingle <clé> — la valeur du fichier pin, ou un refus
  local v
  v="$(sed -n "s/^$1=//p" "$PIN")"
  [[ -n "$v" ]] || refus "$PIN ne porte pas $1"
  printf '%s' "$v"
}

# les lignes FILE= : « <chemin dans l'archive> <chemin sous la skill> », une par fichier
fichiers() {
  local lignes
  lignes="$(sed -n 's/^FILE=//p' "$PIN")"
  [[ -n "$lignes" ]] || refus "$PIN ne nomme aucun fichier (FILE=)"
  printf '%s\n' "$lignes"
}

TMP=""
nettoie() { if [[ -n "$TMP" ]]; then rm -rf "$TMP"; fi; }
trap nettoie EXIT

# L'archive porte-t-elle l'épingle ? Les deux sommes du registre : le sha1 de `dist.shasum`, et
# l'intégrité sha512 en base64 de `dist.integrity` (coreutils seuls : basenc décode l'hexa).
archive_epinglee() {
  local archive="$1" sha1 integrite
  [[ -f "$archive" ]] || refus "archive introuvable : $archive"
  sha1="$(sha1sum "$archive" | cut -d' ' -f1)"
  [[ "$sha1" == "$(epingle SHA1)" ]] \
    || refus "$archive ne porte pas l'épingle : sha1 $sha1, l'épingle dit $(epingle SHA1)"
  integrite="sha512-$(sha512sum "$archive" | cut -d' ' -f1 | tr 'a-f' 'A-F' | basenc --base16 -d | base64 -w0)"
  [[ "$integrite" == "$(epingle INTEGRITY)" ]] \
    || refus "$archive ne porte pas l'épingle : intégrité $integrite, l'épingle dit $(epingle INTEGRITY)"
}

# Les fichiers que `pin` nomme, dépliés de l'archive sous $TMP/attendu, à leur place dans la skill.
deplie() {
  local archive="$1" source dest membres=()
  fichiers >/dev/null # le refus d'un pin sans FILE=, ici : dans un < <(…), il ne sortirait pas
  TMP="$(mktemp -d)"
  while read -r source _; do membres+=("$source"); done < <(fichiers)
  tar -xzf "$archive" -C "$TMP" --no-same-owner "${membres[@]}" \
    || refus "$archive : l'archive ne porte pas les fichiers que $PIN nomme"
  mkdir -p "$TMP/attendu"
  while read -r source dest; do
    case "$dest" in "" | /* | *..*) refus "$PIN : destination illisible pour $source : « $dest »" ;; esac
    mkdir -p "$TMP/attendu/$(dirname "$dest")"
    mv "$TMP/$source" "$TMP/attendu/$dest"
  done < <(fichiers)
}

# Ce que la skill porte hors du vendor : ses deux documents, et l'index de genere-index.mjs.
a_nous() {
  case "$1" in
    SKILL.md | README.md) return 0 ;;
    gen/guides.json | gen/guide-chunks.json.gz | gen/guide-chunks.i8 | gen/guide-chunks.scale.f32) return 0 ;;
    gen/query-words.json | gen/query-words.i8 | gen/query-words.scale.f32) return 0 ;;
  esac
  [[ "$1" =~ ^guides/(metier|plateforme|projet)/[a-z0-9][a-z0-9-]*\.md$ ]]
}

verifie_copie() {
  local skill="$1" source dest rel a b etrangers=()
  [[ -d "$skill" && ! -L "$skill" ]] || refus "la skill n'est pas un répertoire : $skill"
  [[ -f "$skill/SKILL.md" ]] || refus "$skill n'a pas de SKILL.md"
  [[ -z "$(find "$skill" -type l -print -quit)" ]] || refus "$skill porte un lien : $(find "$skill" -type l -print -quit)"
  while read -r source dest; do
    [[ -f "$skill/$dest" ]] || refus "$skill/$dest absent : $PIN le reprend de l'archive ($source)"
    cmp -s "$TMP/attendu/$dest" "$skill/$dest" \
      || refus "$skill/$dest n'est pas le $source de l'archive $(epingle ARCHIVE) : un fichier vendorisé ne se modifie pas"
    a=0; b=0
    [[ -x "$TMP/attendu/$dest" ]] && a=1
    [[ -x "$skill/$dest" ]] && b=1
    [[ "$a" == "$b" ]] || refus "$skill/$dest : bit d'exécution $b, l'archive dit $a"
  done < <(fichiers)
  while IFS= read -r -d '' rel; do
    rel="${rel#"$skill/"}"
    [[ -f "$TMP/attendu/$rel" ]] && continue
    a_nous "$rel" || etrangers+=("$rel")
  done < <(find "$skill" -type f -print0)
  [[ ${#etrangers[@]} -eq 0 ]] \
    || refus "$skill porte des fichiers ni repris de l'archive ($PIN), ni à nous (SKILL.md, README.md, gen/, guides/<couche>/<name>.md) : ${etrangers[*]}"
}

archive_de() {
  if [[ -n "${1:-}" ]]; then printf '%s' "$1"; return; fi
  local nom
  nom="$(epingle ARCHIVE)"
  if [[ -f "$ICI/$nom" ]]; then printf '%s' "$ICI/$nom"; else printf '%s' "$WEB_DEMO/$nom"; fi
}

commande="${1:-}"
[[ $# -ge 1 ]] && shift
case "$commande" in
  verify)
    [[ $# -le 2 ]] || usage
    archive="$(archive_de "${1:-}")"; skill="${2:-$SKILL_DEFAUT}"
    archive_epinglee "$archive"
    deplie "$archive"
    verifie_copie "$skill"
    echo "OK regles-embarquees : le moteur de $skill est modern-web-guidance $(epingle VERSION), l'archive épinglée, à l'octet"
    ;;
  install)
    [[ $# -ge 1 && $# -le 2 ]] || usage
    archive="$1"; skill="${2:-$SKILL_DEFAUT}"
    archive_epinglee "$archive"
    deplie "$archive"
    [[ -d "$skill" && ! -L "$skill" ]] || refus "la skill n'est pas un répertoire : $skill"
    while read -r source dest; do
      mkdir -p "$skill/$(dirname "$dest")"
      cp -p "$TMP/attendu/$dest" "$skill/$dest"
    done < <(fichiers)
    verifie_copie "$skill"
    echo "POSÉ le moteur de modern-web-guidance $(epingle VERSION) sous $skill"
    ;;
  *) usage ;;
esac
