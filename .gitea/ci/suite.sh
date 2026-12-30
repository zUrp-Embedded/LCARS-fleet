#!/usr/bin/env bash
# la suite de LCARS : entière (les portes de la CI), ou réduite aux fichiers de test qu'on lui nomme
#
# USAGE  .gitea/ci/suite.sh                    les portes de la CI (.gitea/ci/gates.sh), à l'identique
#        .gitea/ci/suite.sh <fichier>...        ces fichiers de test seulement, chacun par son exécutant
#        LCARS_SUITE_FILES="<fichier>..." .gitea/ci/suite.sh
#                                               idem, la liste par l'environnement : la forme de la sonde
#                                               de pertinence, dont la commande est fixe (## Test du CLAUDE.md)
#        .gitea/ci/suite.sh --select <fichier>... imprime, un par ligne, ceux que cette suite sait jouer
#
#   Les fichiers sont relatifs à la racine du dépôt. Les exécutants sont ceux des portes :
#     runtime/test/…_test.exs                          mix test (MIX_ENV=test), depuis runtime/
#     ….bats                                           bats
#     runtime/test/…_test.py                           python3 <fichier>, comme runtime/test/shell_gate.sh
#     runtime/vendor/token_saver/lcars_tests/test_….py pytest, depuis runtime/vendor/token_saver
#   Un autre fichier nommé est refusé : une liste qui en porterait un se lirait comme jouée.
#
#   Prérequis, comme gates.sh : la toolchain de .gitea/ci/prepare.sh, un compte sans privilège.
#   Réduite, la suite ne joue ni format, ni credo, ni dialyzer, ni les murs : elle prouve des cas, elle
#   ne remplace pas la CI.
#   EXIT  0 vert · 2 usage refusé · 75 prérequis indisponible · sinon le code du premier exécutant rouge
#
#   75 : l'installation des prérequis de la suite réduite (mix local.hex, local.rebar, deps.get) a
#   échoué à chaque tentative — un registre ou un miroir injoignable. Aucun test n'a joué : c'est le
#   contrat « prérequis indisponible » de la sonde de pertinence (en-tête de son gabarit,
#   runtime/priv/catalogue/project_template/main/.gitea/workflows/probe-test-relevance.yml), qui
#   le lit comme une mesure qui n'a pas eu lieu, jamais comme une suite rouge.
set -euo pipefail

ARBRE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# la règle des exécutants, en un seul endroit : --select l'imprime, le jeu la suit
executant() {
  case "$1" in
    runtime/test/*_test.exs) echo exunit ;;
    *.bats) echo bats ;;
    runtime/test/*_test.py) echo pyscript ;;
    runtime/vendor/token_saver/lcars_tests/test_*.py) echo pytest ;;
    *) echo "" ;;
  esac
}

if [[ "${1:-}" == "--select" ]]; then
  shift
  for f in "$@"; do
    if [[ -n "$(executant "$f")" ]]; then printf '%s\n' "$f"; fi
  done
  exit 0
fi

if [[ $# -gt 0 ]]; then
  FICHIERS=("$@")
elif [[ -n "${LCARS_SUITE_FILES:-}" ]]; then
  read -r -d '' -a FICHIERS <<< "$LCARS_SUITE_FILES" || true
else
  exec bash "$ARBRE/.gitea/ci/gates.sh"
fi

[[ "$(id -u)" -ne 0 ]] || { echo "ÉCHEC: la suite se joue sans privilège — des témoins mesurent un refus de permission que root ne voit pas" >&2; exit 1; }
export LANG=C.UTF-8 LC_ALL=C.UTF-8

EXUNIT=()
BATS=()
PYSCRIPT=()
PYTEST=()
for f in "${FICHIERS[@]}"; do
  [[ -f "$ARBRE/$f" ]] || { echo "ÉCHEC: « $f » n'est pas un fichier de $ARBRE" >&2; exit 2; }
  case "$(executant "$f")" in
    exunit) EXUNIT+=("${f#runtime/}") ;;
    bats) BATS+=("$ARBRE/$f") ;;
    pyscript) PYSCRIPT+=("$ARBRE/$f") ;;
    pytest) PYTEST+=("${f#runtime/vendor/token_saver/}") ;;
    *) echo "ÉCHEC: « $f » n'est pas un fichier de test que cette suite sait jouer" >&2; exit 2 ;;
  esac
done

echo "=== suite réduite : ${#EXUNIT[@]} ExUnit, ${#BATS[@]} bats, $(( ${#PYSCRIPT[@]} + ${#PYTEST[@]} )) python ==="

# Les deps du runtime d'abord, comme gates.sh : ExUnit les compile, et des témoins de deploy/ lancent le
# runtime réel (ils se sautent sans elles). Ils viennent du réseau (hex.pm) : trois tentatives, puis
# 75 avec la fin du journal de la dernière — la sonde cite ce qui précède son fait.
PREREQUIS_INDISPONIBLE=75
# le même délai de requête hex que gates.sh : sur un lien lent, celui par défaut tombe en :timeout
export HEX_HTTP_TIMEOUT="${HEX_HTTP_TIMEOUT:-120}"
prerequis() {
  ( cd "$ARBRE/runtime" \
    && mix local.hex --force --if-missing \
    && mix local.rebar --force --if-missing \
    && MIX_ENV="test" mix deps.get ) 2>&1
}
tentative=1
until journal="$(prerequis)"; do
  if [[ "$tentative" -ge 3 ]]; then
    {
      echo "PRÉREQUIS INDISPONIBLE : mix local.hex / local.rebar / deps.get en échec, $tentative tentatives."
      echo "Aucun test n'a joué. Fin du journal de la dernière tentative :"
      printf '%s\n' "$journal" | tail -n 15 | sed 's/^/  | /'
    } >&2
    exit "$PREREQUIS_INDISPONIBLE"
  fi
  echo "prérequis en échec (tentative $tentative/3), nouvel essai dans $(( tentative * 15 )) s" >&2
  sleep "$(( tentative * 15 ))"
  tentative=$(( tentative + 1 ))
done
printf '%s\n' "$journal"

if [[ "${#EXUNIT[@]}" -gt 0 ]]; then
  ( cd "$ARBRE/runtime" && MIX_ENV="test" mix test "${EXUNIT[@]}" )
fi
if [[ "${#BATS[@]}" -gt 0 ]]; then
  bats "${BATS[@]}"
fi
for f in "${PYSCRIPT[@]}"; do
  python3 "$f"
done
if [[ "${#PYTEST[@]}" -gt 0 ]]; then
  ( cd "$ARBRE/runtime/vendor/token_saver" && python3 -m pytest "${PYTEST[@]}" -q -p no:cacheprovider -o addopts="" )
fi
echo "=== suite réduite : verte ==="
