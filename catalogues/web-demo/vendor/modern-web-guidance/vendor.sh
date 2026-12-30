#!/usr/bin/env bash
# Modern Web Guidance, vendorisée dans ce catalogue : l'archive npm épinglée (fichier `pin`), et la
# copie installée sous skills/modern-web-guidance, tenue à l'octet contre elle.
#
# USAGE  vendor.sh verify  [<archive> [<skill>]]   l'archive porte l'épingle, et la copie EST l'archive
#        vendor.sh install <archive> [<skill>]     pose la copie depuis une archive qui porte l'épingle
#        vendor.sh edits   [<archive> [<skill>]]   imprime les modifications du SKILL.md de la copie,
#                                                  sous la forme de SKILL.md.diff
#
#   <archive>  défaut : l'archive que `pin` nomme, à côté de ce script
#   <skill>    défaut : skills/modern-web-guidance de ce catalogue
#
#   La copie, c'est package/skills/modern-web-guidance/ de l'archive, tel quel, plus trois fichiers :
#     LICENSE, THIRD_PARTY_NOTICES  ceux de package/, à l'octet : la licence Apache-2.0 voyage avec le code
#     .go7-exempt                   vide : le hook d'en-têtes du dépôt ne réécrit ni ne refuse le vendor
#   et son SKILL.md est celui de l'archive plus les modifications de SKILL.md.diff, et rien d'autre.
#   Un autre écart — un octet, un fichier en plus ou en moins, un bit d'exécution, un lien — est un
#   refus qui le nomme. Une archive qui ne porte pas l'épingle (sha1 ET intégrité sha512) n'est pas
#   même dépliée.
#
#   Aucun réseau : l'archive est un fichier. Pour changer de version, voir le GUIDE.md du catalogue.
#   EXIT  0 conforme · 1 refus (sa ligne dit lequel) · 2 usage
set -euo pipefail

ICI="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN="$ICI/pin"
EDITS="$ICI/SKILL.md.diff"
SKILL_DEFAUT="$(cd "$ICI/../.." && pwd)/skills/modern-web-guidance"

refus() { echo "REFUS modern-web-guidance: $*" >&2; exit 1; }
usage() { echo "usage: vendor.sh verify [<archive> [<skill>]] | install <archive> [<skill>] | edits [<archive> [<skill>]]" >&2; exit 2; }

epingle() { # epingle <clé> — la valeur du fichier pin, ou un refus
  local v
  v="$(sed -n "s/^$1=//p" "$PIN")"
  [[ -n "$v" ]] || refus "$PIN ne porte pas $1"
  printf '%s' "$v"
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

# La copie attendue, sans SKILL.md modifié : la skill de l'archive et les trois ajouts, sous $TMP/attendu.
deplie() {
  TMP="$(mktemp -d)"
  tar -xzf "$1" -C "$TMP" --no-same-owner package/skills/modern-web-guidance package/LICENSE package/THIRD_PARTY_NOTICES \
    || refus "$1 : l'archive ne porte pas package/skills/modern-web-guidance, LICENSE et THIRD_PARTY_NOTICES"
  mv "$TMP/package/skills/modern-web-guidance" "$TMP/attendu"
  cp "$TMP/package/LICENSE" "$TMP/package/THIRD_PARTY_NOTICES" "$TMP/attendu/"
  : > "$TMP/attendu/.go7-exempt"
}

# Les modifications du SKILL.md de la copie, dans la forme de SKILL.md.diff : des étiquettes fixes,
# aucune date, pour qu'une même modification s'écrive toujours aux mêmes octets.
modifications() {
  diff -u --label a/SKILL.md --label b/SKILL.md "$TMP/attendu/SKILL.md" "$1/SKILL.md" || true
}

verifie_copie() {
  local skill="$1" ecarts
  [[ -d "$skill" && ! -L "$skill" ]] || refus "la copie n'est pas un répertoire : $skill"
  [[ -f "$skill/SKILL.md" ]] || refus "$skill n'a pas de SKILL.md"
  [[ -z "$(find "$skill" -type l -print -quit)" ]] || refus "$skill porte un lien : $(find "$skill" -type l -print -quit)"
  ecarts="$(diff -r --exclude=SKILL.md "$TMP/attendu" "$skill" 2>&1)" \
    || refus "la copie $skill n'est pas l'archive $(epingle ARCHIVE) :"$'\n'"$ecarts"
  bits_executables "$skill"
  [[ -f "$EDITS" ]] || refus "$EDITS introuvable : les modifications du SKILL.md ne sont pas déclarées"
  ecarts="$(diff <(modifications "$skill") "$EDITS" 2>&1)" \
    || refus "le SKILL.md de $skill porte d'autres modifications que $EDITS :"$'\n'"$ecarts"
}

bits_executables() {
  local skill="$1" f a b
  while IFS= read -r -d '' f; do
    f="${f#"$TMP/attendu/"}"
    a=0; b=0
    [[ -x "$TMP/attendu/$f" ]] && a=1
    [[ -x "$skill/$f" ]] && b=1
    [[ "$a" == "$b" ]] || refus "$skill/$f : bit d'exécution $b, l'archive dit $a"
  done < <(find "$TMP/attendu" -type f -print0)
}

archive_de() { if [[ -n "${1:-}" ]]; then printf '%s' "$1"; else printf '%s' "$ICI/$(epingle ARCHIVE)"; fi; }

commande="${1:-}"
[[ $# -ge 1 ]] && shift
case "$commande" in
  verify)
    [[ $# -le 2 ]] || usage
    archive="$(archive_de "${1:-}")"; skill="${2:-$SKILL_DEFAUT}"
    archive_epinglee "$archive"
    deplie "$archive"
    verifie_copie "$skill"
    echo "OK modern-web-guidance $(epingle VERSION) : $skill est l'archive épinglée, aux modifications de SKILL.md.diff près"
    ;;
  edits)
    [[ $# -le 2 ]] || usage
    archive="$(archive_de "${1:-}")"; skill="${2:-$SKILL_DEFAUT}"
    archive_epinglee "$archive"
    deplie "$archive"
    modifications "$skill"
    ;;
  install)
    [[ $# -ge 1 && $# -le 2 ]] || usage
    archive="$1"; skill="${2:-$SKILL_DEFAUT}"
    archive_epinglee "$archive"
    deplie "$archive"
    cp -a "$TMP/attendu" "$TMP/pose"
    # Des modifications qui ne s'appliquent plus (une nouvelle version) : la copie est posée telle
    # que l'archive la livre, et le refus dit quoi refaire.
    patch_ok=1
    patch --no-backup-if-mismatch --quiet -p1 -d "$TMP/pose" < "$EDITS" >/dev/null 2>&1 || patch_ok=0
    if [[ "$patch_ok" -eq 0 ]]; then cp "$TMP/attendu/SKILL.md" "$TMP/pose/SKILL.md"; fi
    rm -rf "$skill"
    mkdir -p "$(dirname "$skill")"
    cp -a "$TMP/pose" "$skill"
    [[ "$patch_ok" -eq 1 ]] \
      || refus "copie posée sous $skill, mais SKILL.md.diff ne s'applique pas à ce SKILL.md : refaites les modifications à la main, puis « vendor.sh edits > $EDITS »"
    verifie_copie "$skill"
    echo "POSÉ modern-web-guidance $(epingle VERSION) sous $skill"
    ;;
  *) usage ;;
esac
