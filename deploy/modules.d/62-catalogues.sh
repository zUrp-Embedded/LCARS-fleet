#!/usr/bin/env bash
# le matériel des catalogues installés, convergé depuis la forge — un appelant du geste du produit (runtime/services/forge.d/catalogues.sh)
# APPLY-ON: any
# CHECK-ON: any
# NEEDS: root
# AFTER: 10-packages 25-directories 48-forge-host 50-runtime-helpers 60-deploy
#
# ⚠ APRES 60-deploy, ET C'EST POUR ÇA QU'IL PORTE CE NUMÉRO (B-01, banc 2001) : le geste interroge la
# release par la CLI du PATH (« lcars tool catalogue-installed »), que 60 pose ; la CLI charge les
# faits que 50 a posés. Numéroté 50, il jouait avant la release sur un poste vierge et rendait un
# drift au premier passage. Il précède 63-forge-tokens, qui lit ce matériel. Le runner ne connaît que
# l'ordre du nom ; AFTER le déclare, et un mur exige qu'il précède.

set -euo pipefail
# shellcheck source=../lib/provision-lib.sh
. "${PROVISION_LIB:?PROVISION_LIB non posé — ce module se joue par ./provision, pas nu}"

prov_geste catalogues "${1:?usage: 62-catalogues.sh <check|apply>}"
