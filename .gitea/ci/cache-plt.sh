#!/usr/bin/env bash
# publie les PLT de Dialyzer qu'un job vient de construire — joué en root, après les portes vertes
#
# USAGE  .gitea/ci/cache-plt.sh
#
#   prepare.sh a nommé l'entrée des PLT de ce job (`LCARS_CI_PLT_ENTREE`, par `$GITHUB_ENV`) : déjà
#   liée en runtime/_build/plts, il n'y a rien à faire ; absente, les PLT que Dialyzer vient de
#   construire dans le projet y sont copiées, scellées, puis publiées comme toute entrée
#   (.gitea/ci/cache.sh, plt_publier dans .gitea/ci/entrees.sh). Seul un job dont les portes sont
#   vertes les publie : Dialyzer a fini de les écrire. Sans cache utilisable, prepare.sh ne nomme
#   aucune entrée, et rien n'est publié.
#   EXIT  0 publié, ou rien à publier · 1 la publication a échoué
set -euo pipefail

ARBRE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=cache.sh
. "$ARBRE/.gitea/ci/cache.sh"
# shellcheck source=entrees.sh
. "$ARBRE/.gitea/ci/entrees.sh"

if [[ -z "${LCARS_CI_PLT_ENTREE:-}" ]]; then
  echo "cache : aucune entrée de PLT nommée par prepare.sh (sans cache) : rien à publier."
  exit 0
fi
plt_publier "$ARBRE/runtime/_build/plts" "$LCARS_CI_PLT_ENTREE"
