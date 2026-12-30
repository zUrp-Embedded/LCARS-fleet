#!/usr/bin/env bash
# le bilan du cache d'un job CI : pour chaque entrée, lue ou préparée — le dernier step du job
#
# USAGE  .gitea/ci/bilan.sh
#
#   prepare.sh ouvre le bilan (`LCARS_CI_BILAN`, par `$GITHUB_ENV`) ; les entrées y écrivent leur ligne
#   (.gitea/ci/cache.sh, .gitea/ci/entrees.sh, cache-plt.sh), les portes la leur (gates.sh : le
#   registre hex interrogé ou non). Ce script l'imprime à la fin du journal, où `project_ci_log` la
#   lit, et dit en une ligne si TOUT a été lu du cache. Il ne rend jamais le job rouge : il rapporte.
#   Pour une sorte écrite deux fois (les PLT : absentes au début, publiées à la fin), la dernière
#   ligne fait foi.
#   EXIT  0 toujours
set -uo pipefail

SORTES=(elixir mix-home runtime-deps plts ruff syncthing)

echo "===== BILAN DU CACHE ====="
BILAN="${LCARS_CI_BILAN:-}"
if [[ -z "$BILAN" || ! -f "$BILAN/entrees" ]]; then
  echo "aucun bilan : prepare.sh n'a pas ouvert le sien (LCARS_CI_BILAN=${BILAN:-absent}) — il n'a pas tourné, ou pas jusque-là."
  exit 0
fi

# La dernière ligne de chaque sorte, dans l'ordre de leur première apparition.
etat() { awk -F'|' -v s="$1" '$1 == s { e = $2 } END { print e }' "$BILAN/entrees"; }
detail() { awk -F'|' -v s="$1" '$1 == s { d = $3 } END { print d }' "$BILAN/entrees"; }

tout_lu=1
for s in "${SORTES[@]}"; do
  e="$(etat "$s")"
  printf '%-14s %-12s %s\n' "$s" "${e:-(aucune ligne)}" "$(detail "$s")"
  [[ "$e" == lu ]] || tout_lu=0
done
# Ce qui n'est pas une entrée : les dépendances posées dans runtime/, et le registre hex vu des portes.
awk -F'|' '$1 == "runtime/deps" { printf "%-14s %s — %s\n", $1, $2, $3 }' "$BILAN/entrees"
[[ ! -f "$BILAN/portes" ]] || awk -F'|' '{ printf "%-14s %s — %s\n", $1, $2, $3 }' "$BILAN/portes"
if grep -q '|interrogé' "$BILAN/portes" 2>/dev/null; then tout_lu=0; fi

if [[ "$tout_lu" == 1 ]]; then
  echo "=> TOUT LU DU CACHE : ${#SORTES[@]} entrées lues, rien de retéléchargé, réinstallé ni reconstruit, aucun appel au registre hex."
else
  echo "=> PAS TOUT DU CACHE : une entrée au moins a été préparée (ou manque), ou une porte a interrogé le registre hex."
fi
exit 0
