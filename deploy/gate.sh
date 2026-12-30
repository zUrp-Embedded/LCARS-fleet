#!/usr/bin/env bash
# la porte de l'installeur — plancher shellcheck, en-têtes déclaratifs, puis le corpus bats, entier ou par couche
#
# USAGE  deploy/gate.sh [unit | integration | structure]
#        deploy/gate.sh --suites <témoin>...  ces témoins seulement (tests/….bats, relatifs à deploy/) :
#                                          l'entrée d'une portée de la CI (.gitea/ci/portees), qui ne
#                                          joue ni le plancher shellcheck ni GO-7
#        deploy/gate.sh --list-corpora     le corpus que cette porte joue, lu par mix lcars.contracts.check
#
#   unit          les fonctions d'une lib, sourcées et jouées avec des doublures
#   integration   un script ou un module joué entier sous un décor
#   structure     ce que les sources doivent porter, lu sans les jouer (murs, manifestes, composes)
#
#   Chaque témoin déclare sa couche en tête (« # bats file_tags=<couche> ») ; un témoin sans couche
#   est refusé, sinon une entrée par couche jouerait moins qu'elle n'annonce.
#   EXIT  0 tout vert · 1 refus de la porte · sinon le code de bats
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$HERE/tests"
REPO_ROOT="$(cd "$HERE/.." && pwd)"
COUCHES="unit integration structure"

# --list-corpora imprime la variable que la découverte utilise : le registre des corpus du runtime
# demande à chaque porte ce qu'elle joue au lieu de le croire
if [[ "${1:-}" == "--list-corpora" ]]; then
  [[ -d "$TESTS_DIR" ]] && printf '%s\n' "${TESTS_DIR#"$REPO_ROOT/"}"
  exit 0
fi
# --suites : la liste remplace la découverte, chaque témoin passe les mêmes refus (shebang, couche),
# et seul bats joue ; sans elle, rien ne change
SUITES=()
if [[ "${1:-}" == "--suites" ]]; then
  shift
  [[ $# -gt 0 ]] || { echo "ÉCHEC: --suites sans témoin — cette entrée ne mesurerait rien." >&2; exit 1; }
  for _s in "$@"; do
    [[ "$_s" == tests/*.bats && "$_s" != *..* && -f "$HERE/$_s" ]] || { echo "ÉCHEC: « $_s » n'est pas un témoin de $TESTS_DIR (tests/….bats)" >&2; exit 1; }
    SUITES+=("$HERE/$_s")
  done
  set --
fi
COUCHE="${1:-}"
if [[ -n "$COUCHE" && " $COUCHES " != *" $COUCHE "* ]]; then
  echo "ÉCHEC: couche inconnue « $COUCHE » — unit, integration ou structure." >&2
  exit 1
fi
if [[ $# -gt 1 ]]; then
  echo "ÉCHEC: un seul argument, la couche — reçu : $*" >&2
  exit 1
fi

echo "=== gate de l'installeur : $HERE${COUCHE:+ — couche $COUCHE}${SUITES[0]:+ — ${#SUITES[@]} témoin(s) nommé(s)} ==="

# un corpus vide est un échec, jamais un saut : zéro test joué se lirait comme zéro test rouge
if [[ "${#SUITES[@]}" -gt 0 ]]; then
  mapfile -t BATS_FILES < <(printf '%s\n' "${SUITES[@]}" | sort -u)
else
  mapfile -t BATS_FILES < <(find "$TESTS_DIR" -type f -name '*.bats' 2>/dev/null | sort)
fi
if [[ "${#BATS_FILES[@]}" -eq 0 ]]; then
  echo "ÉCHEC: aucun .bats sous $TESTS_DIR — la porte de l'installeur ne mesure rien." >&2
  exit 1
fi

# la couche se lit en deuxième ligne, sous le shebang — pas dans un décor écrit en heredoc plus bas
couche_de() { sed -n '2s/^# bats file_tags=\([a-z]*\)$/\1/p' "$1"; }
SANS_SHEBANG=()
SANS_COUCHE=()
JOUES=()
for f in "${BATS_FILES[@]}"; do
  IFS= read -r first < "$f" || true
  [[ "$first" == "#!"*bats* ]] || { SANS_SHEBANG+=("${f#"$HERE/"}"); continue; }
  t="$(couche_de "$f")"
  case "$t" in
    unit|integration|structure) [[ -n "$COUCHE" && "$t" != "$COUCHE" ]] || JOUES+=("$f") ;;
    *) SANS_COUCHE+=("${f#"$HERE/"}") ;;
  esac
done
# un .bats sans shebang bats sortirait du plancher shellcheck en silence : il est refusé
if [[ "${#SANS_SHEBANG[@]}" -gt 0 ]]; then
  echo "ÉCHEC: ${#SANS_SHEBANG[@]} fichier(s) de tests sans shebang bats en première ligne :" >&2
  printf '   %s\n' "${SANS_SHEBANG[@]}" >&2
  exit 1
fi
if [[ "${#SANS_COUCHE[@]}" -gt 0 ]]; then
  echo "ÉCHEC: ${#SANS_COUCHE[@]} fichier(s) de tests sans couche déclarée (« # bats file_tags=unit|integration|structure » en deuxième ligne) :" >&2
  printf '   %s\n' "${SANS_COUCHE[@]}" >&2
  exit 1
fi
if [[ "${#JOUES[@]}" -eq 0 ]]; then
  echo "ÉCHEC: aucun fichier de tests dans la couche « $COUCHE » — cette entrée ne mesure rien." >&2
  exit 1
fi
# `grep -c` rend 1 sans occurrence, et sous pipefail ce 1 tuerait le script avant la garde « bats absent »
BATS_TEST_COUNT="$( { grep -hcE '^@test' "${JOUES[@]}" 2>/dev/null || true; } | awk '{s+=$1} END {print s+0}')"

if ! command -v bats >/dev/null 2>&1; then
  echo "ÉCHEC: bats absent — ${#JOUES[@]} fichier(s), $BATS_TEST_COUNT cas non joués." >&2
  echo "       Installer : apt install bats (cette porte est la suite de l'installeur)." >&2
  exit 1
fi

if [[ "${#SUITES[@]}" -eq 0 ]]; then
  # les planchers portent sur tout l'arbre de la porte : une liste nommée (--suites) ne les joue pas
  # la liste vient d'un find, pas de git : la porte se joue aussi sur un kit détaré sans .git ; les
  # entrées sans extension se reconnaissent à leur shebang, et chaque .bats a le sien (vérifié ci-dessus)
  mapfile -t ARBRE < <({ find "$HERE" -type f 2>/dev/null; [[ ! -f "$HERE/../install.sh" ]] || readlink -f "$HERE/../install.sh"; } | sort)
  SHELL_FILES=()
  for f in "${ARBRE[@]}"; do
    case "$f" in
      *.bats|*.sh|*.bash) SHELL_FILES+=("$f"); continue ;;
    esac
    IFS= read -r first < "$f" || true
    [[ ! "$first" =~ ^#!.*(bash|[^a-z]sh)([[:space:]]|$) ]] || SHELL_FILES+=("$f")
  done
  if ! command -v shellcheck >/dev/null 2>&1; then
    echo "ÉCHEC: shellcheck absent — ${#SHELL_FILES[@]} fichier(s) shell de l'installeur non audités." >&2
    echo "       Installer : apt install shellcheck." >&2
    exit 1
  fi
  SC_FLOOR_RC=0
  SC_FLOOR="$(shellcheck -x --source-path=SCRIPTDIR -S warning -f gcc "${SHELL_FILES[@]}" 2>&1)" || SC_FLOOR_RC=$?
  if [[ "$SC_FLOOR_RC" -ne 0 ]]; then
    printf '%s\n' "$SC_FLOOR" >&2
    echo "ÉCHEC: shellcheck plancher — $(printf '%s\n' "$SC_FLOOR" | grep -c ':') signalement(s) de sévérité >= warning sur $(printf '%s\n' "$SC_FLOOR" | cut -d: -f1 | sort -u | grep -c .) fichier(s)." >&2
    exit 1
  fi
  echo "--- shellcheck plancher (-S warning, ${#SHELL_FILES[@]} fichier(s) shell de l'installeur) : OK ---"
else
  echo "--- shellcheck plancher : non joué (--suites, ${#SUITES[@]} témoin(s) nommé(s)) ---"
fi

# les deux prédicats GO-7 sont une copie de ceux de runtime/git-hooks/pre-commit : cette porte ne
# source rien hors de deploy/, c'est ce qu'elle garantit ; installer_gate.bats tient l'accord des copies
go7_exempt() { # un `.go7-exempt` dans le dossier ou un de ses parents, jusqu'à la racine de la porte
  local d; d="$(dirname "$1")"
  while :; do
    [[ -f "$d/.go7-exempt" ]] && return 0
    [[ "$d" == "$HERE" || "$d" == "/" || "$d" == "." ]] && return 1
    d="$(dirname "$d")"
  done
}
go7_md_header() {
  local h; h="$(head -15 "$1" 2>/dev/null)"
  grep -qF '**Date**' <<<"$h" && return 0
  grep -qE '^\s+date:' <<<"$h" && return 0
  grep -qE '<!--\s*Date\s*:' <<<"$h" && return 0
  return 1
}
# vrai quand le fichier s'ouvre sur un en-tête de code : la date, l'auteur et l'histoire sont à git
go7_code_header() {
  local h; h="$(head -20 "$1" 2>/dev/null)"
  grep -qE '^[[:space:]]*(#|//|--|;)[^A-Za-z]*(SOURCE|AUTHOR|STARDATE|DATE|Date|REVISED):' <<<"$h"
}
if [[ "${#SUITES[@]}" -eq 0 ]]; then
  GO7_BAD=()
  GO7_N=0
  for f in "${ARBRE[@]}"; do
    case "${f##*.}" in md|sh|bash|bats|py) ;; *) continue ;; esac
    go7_exempt "$f" && continue
    GO7_N=$((GO7_N + 1))
    case "${f##*.}" in
      md) go7_md_header "$f" || GO7_BAD+=("${f#"$HERE/"}  ← document sans en-tête") ;;
      *) ! go7_code_header "$f" || GO7_BAD+=("${f#"$HERE/"}  ← en-tête de code") ;;
    esac
  done
  if [[ ${#GO7_BAD[@]} -gt 0 ]]; then
    echo "ÉCHEC: GO-7 — ${#GO7_BAD[@]} fichier(s) hors de la règle des en-têtes sous $HERE :" >&2
    printf '   %s\n' "${GO7_BAD[@]}" >&2
    echo "   (.md : une ligne **Date** ; le code n'en porte aucun : ni SOURCE:, AUTHOR:, STARDATE:, DATE: ni REVISED:, git les tient)" >&2
    exit 1
  fi
  echo "--- GO-7 : en-têtes ($GO7_N fichier(s) .md et de code de l'installeur) : OK ---"
else
  echo "--- GO-7 : non joué (--suites, ${#SUITES[@]} témoin(s) nommé(s)) ---"
fi

# l'environnement du lanceur ne règle pas la mesure : un FORGE_BASE_URL exporté par provision --env, ou
# un LCARS_DECOR_ROOT posé à la main, retuneraient les témoins
mapfile -t NEUTRES < <(compgen -v | grep -E '^(LCARS_|PROV_|FORGE_)' | sort || true)
BATS_ENV=()
for v in "${NEUTRES[@]}"; do BATS_ENV+=(-u "$v"); done
if [[ "${#NEUTRES[@]}" -gt 0 ]]; then
  echo "--- ${#NEUTRES[@]} variable(s) du lanceur neutralisée(s) : ${NEUTRES[*]}"
fi

echo "--- bats${COUCHE:+ (couche $COUCHE)} : ${#JOUES[@]} fichier(s), $BATS_TEST_COUNT cas ---"
# un cas sauté n'est pas un cas joué : le verdict les compte, sinon un poste qui en saute soixante rend le même vert
SORTIE="$(mktemp "${TMPDIR:-/tmp}/gate-bats.XXXXXX")"
RC=0
env "${BATS_ENV[@]}" bats "${JOUES[@]}" | tee "$SORTIE" || RC=$?
SAUTES="$(grep -c '# skip' "$SORTIE" || true)"
rm -f "$SORTIE"

if [[ "$RC" -ne 0 ]]; then
  echo "=== gate de l'installeur : ÉCHEC (bats exit=$RC) ===" >&2
  exit "$RC"
fi
echo "=== gate de l'installeur : OK ($BATS_TEST_COUNT cas${COUCHE:+, couche $COUCHE}, $SAUTES sauté(s)) ==="
