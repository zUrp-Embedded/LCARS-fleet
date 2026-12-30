#!/usr/bin/env bash
# les jetons de rôle : un APPELANT du geste de forge du produit (runtime/services/forge.d/tokens.sh)
# APPLY-ON: wsl linux
# CHECK-ON: wsl linux
# NEEDS: root
# AFTER: 10-packages 21-service-accounts 25-directories 48-forge-host 50-runtime-helpers 60-deploy 61-forge-structure 62-catalogues

set -euo pipefail
# shellcheck source=../lib/provision-lib.sh
. "${PROVISION_LIB:?PROVISION_LIB non posé — ce module se joue par ./provision, pas nu}"

prov_geste tokens "${1:?usage: 63-forge-tokens.sh <check|apply>}" LCARS_CLI="$PROV_LINK_DIR/lcars"
