#!/bin/bash
#
# hook-config.sh — the repository type, for the hooks whose policy depends on it. Sourced by
# pre-push (the faces it protects differ between LCARS and a project) and by repo_type.bats.
# Exports HOOK_REPO_TYPE (lcars|project) and HOOK_POST_PUSH (fleet-update|none).
#
# pre-commit does not read it: the header rule is the same for every repository.

# ⚠ AUCUN `set` ICI : ce fichier est SOURCE (pre-push, repo_type.bats). Un `set -e` y imposerait son
# mode a l'appelant — un hook qui n'en veut pas mourrait sur la premiere commande non nulle d'un
# autre fichier que le sien.

HOOK_REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo ".")"

# LE MARQUEUR EST L'IDENTITE DE L'APP, versionnee et impossible a deplacer par accident :
# `runtime/mix.exs` DOIT porter `app: :lcars_fleet` (6-117). Un marqueur de chemin sans producteur
# (`fleet/fleet-env.sh`, qui n'existe nulle part dans le depot) rend la branche `lcars` MORTE sans
# que rien ne le dise : toute installation nominale des hooks DANS LCARS prend la branche `project`,
# et la politique LCARS de pre-push est inatteignable. Un detecteur qui ne detecte rien ne leve pas :
# il repond l'autre branche.
#
# Le test du contenu et pas seulement du chemin,
# parce qu'un depot projet peut tres bien porter un `runtime/mix.exs` a lui.
# `git-hooks/tests/repo_type.bats` tient la propriete, et l'un de ses cas lit le VRAI `mix.exs` du
# depot : le jour ou l'app est renommee, c'est ce test qui le dit, pas un hook redevenu muet.
if [ -f "$HOOK_REPO_ROOT/runtime/mix.exs" ] &&
   grep -q 'app: :lcars_fleet' "$HOOK_REPO_ROOT/runtime/mix.exs"; then
    HOOK_REPO_TYPE="lcars"
    HOOK_POST_PUSH="fleet-update"
else
    HOOK_REPO_TYPE="project"
    HOOK_POST_PUSH="none"
fi

export HOOK_REPO_TYPE HOOK_POST_PUSH
