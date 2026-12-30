#!/usr/bin/env bash
# la structure de la forge (orgs, comptes de rôle, teams, dépôt modèle) — le roster dérivé de la release posée, la recette jouée sur une copie, son état tofu gardé d'une passe à l'autre
# APPLY-ON: wsl linux
# CHECK-ON: wsl linux
# NEEDS: root
# AFTER: 10-packages 25-directories 44-media 46-tofu 48-forge-host 50-runtime-helpers 60-deploy
#
# ⚠ 50-runtime-helpers AVANT, et c'est la cause mesurée de B-01 : le roster se demande à la release
# (`enroll-catalogue.sh --release`), qui lit les faits (`/opt/lcars/etc/facts.env`) au démarrage, et
# `forge-gestures.sh` passe par la CLI du PATH, qui charge `services/lib/facts.sh`. Les deux sont
# posés par 50. Quand ce module précédait la pose, le premier passage d'un poste vierge mourait sur
# « could not read facts », et la même commande, rejouée après coup, réussissait.

set -euo pipefail
# shellcheck source=../lib/provision-lib.sh
. "${PROVISION_LIB:?PROVISION_LIB non posé — ce module se joue par ./provision, pas nu}"

RELEASE_BIN="$PROV_PREFIX/rel/lcars_fleet/bin/lcars_fleet"
# l'état de chaque module de la recette ; il porte le seed des comptes en clair
etat_garde() { case "$1" in instance) echo "$PROV_FORGE_STATE_DIR/instance.tfstate" ;; .) echo "$PROV_FORGE_STATE_DIR/structure.tfstate" ;; esac; }

# la structure se sonde compte par compte dans 63-forge-tokens ; release et tofu, dans 60 et 46
check() {
  if ! forge_up; then
    p_drift "forge muette ($PROV_FORGE_URL) — rien à structurer tant que 48-forge-host ne l'a pas relevée"
  elif [[ -s "$PROV_MASTER_TOKEN_FILE" ]]; then
    p_ok "forge vivante ($PROV_FORGE_URL), autorité de création présente ($PROV_MASTER_TOKEN_FILE)"
  else
    p_drift "aucune autorité de création ($PROV_MASTER_TOKEN_FILE) — 48-forge-host la minte"
  fi
  verdict_check
}

SIEGE=""
as_siege() { PROV_HUMAN="$SIEGE" as_human "$@"; } # la commande sous le compte du siège, que 20-groups met dans fleet

apply() {
  forge_up || { p_fail "forge muette ($PROV_FORGE_URL) — 48-forge-host la monte ou la relève, ce module la structure"; verdict_apply; }
  [[ -s "$PROV_MASTER_TOKEN_FILE" ]] || { p_fail "aucune autorité de création ($PROV_MASTER_TOKEN_FILE) — 48-forge-host la minte"; verdict_apply; }
  [[ -x "$PROV_TOFU_BIN" ]] || { p_fail "tofu absent ($PROV_TOFU_BIN) — 46-tofu le pose"; verdict_apply; }
  [[ -x "$RELEASE_BIN" ]] || { p_fail "aucune release exécutable posée ($RELEASE_BIN) — 60-deploy n'a pas abouti, et le roster s'en dérive"; verdict_apply; }
  ensure_dir "$PROV_FORGE_STATE_DIR" "$(prov_manifest_mode "$PROV_FORGE_STATE_DIR")" "$(prov_manifest_owner "$PROV_FORGE_STATE_DIR")" || verdict_apply

  # le roster se dérive hors de root, en mode outil (sans les gardes d'uid), sous le siège : 20-groups le met
  # dans fleet, qui ouvre la release ; un --human qui n'est pas le siège n'y entre que par le convergeur
  local enroll; enroll="$(mktemp -d "${TMPDIR:-/tmp}/prov-enroll.XXXXXX")"
  SIEGE="$(getent passwd "$LCARS_SYSADMIN_UID" | cut -d: -f1 || true)"
  [[ -n "$SIEGE" ]] \
    || { p_fail "siège introuvable (uid $LCARS_SYSADMIN_UID) — le roster se dérive sous lui"; rm -rf "$enroll"; verdict_apply; }
  chown "$SIEGE" "$enroll" \
    || { p_fail "dossier de roster non cédé à $SIEGE ($enroll)"; rm -rf "$enroll"; verdict_apply; }
  run_step "roster du catalogue, dérivé de la release ($RELEASE_BIN)" -- as_siege "$(dirname "$PROVISION_LIB")/enroll-catalogue.sh" --tofu-dir "$enroll" --release "$RELEASE_BIN" \
    || { rm -rf "$enroll"; verdict_apply; }
  [[ -s "$enroll/roles.auto.tfvars.json" ]] \
    || { p_fail "roster vide — la recette serait appliquée sans comptes"; rm -rf "$enroll"; verdict_apply; }

  p_step "forge : pose de la structure (orgs, comptes de rôle, teams, dépôt modèle)"
  local recipe m; recipe="$(mktemp -d "${TMPDIR:-/tmp}/prov-recipe.XXXXXX")"
  cp -a "$(product_tree)/services/forge-recipe/." "$recipe/" \
    || { p_fail "recette non copiable ($(product_tree)/services/forge-recipe)"; rm -rf "$recipe" "$enroll"; verdict_apply; }
  cp "$enroll/roles.auto.tfvars.json" "$recipe/roles.auto.tfvars.json" \
    || { p_fail "roster non déposé dans la recette"; rm -rf "$recipe" "$enroll"; verdict_apply; }
  rm -rf "$recipe/.terraform" "$recipe/instance/.terraform"
  # sans l'état de la passe précédente, tofu réimporte la forge et recrée ce qui ne s'importe pas
  for m in instance .; do
    [[ ! -f "$(etat_garde "$m")" ]] || cp "$(etat_garde "$m")" "$recipe/$m/terraform.tfstate" \
      || { p_fail "état tofu non repris ($(etat_garde "$m"))"; rm -rf "$recipe" "$enroll"; verdict_apply; }
  done

  local rc=0 tf_out
  tf_out="$(mktemp "${TMPDIR:-/tmp}/prov-tofu.XXXXXX")"
  p_step "structure de la forge"
  prov_product_env
  # le geste initialise la recette avec le tofu de son PATH, et lit un jeton sur son entrée
  env "${PROV_PRODUCT_ENV[@]}" \
    PATH="$(dirname "$PROV_TOFU_BIN"):$PATH" \
    LCARS_RECIPE_DIR="$recipe" \
    LCARS_DEMO_CATALOGUE="$(repo_root)/catalogues/web-demo" \
    TF_CLI_CONFIG_FILE="$PROV_TOFU_RC" \
    bash "$(product_tree)/services/forge-gestures.sh" apply >"$tf_out" 2>&1 </dev/null || rc=$?
  # l'état d'un apply en échec dit aussi ce que tofu a déjà posé : il est gardé dans les deux cas
  for m in instance .; do
    [[ ! -f "$recipe/$m/terraform.tfstate" ]] \
      || write_atomic "$(etat_garde "$m")" 0600 "$(prov_manifest_owner "$PROV_FORGE_STATE_DIR")" < "$recipe/$m/terraform.tfstate" \
      || true
  done
  rm -rf "$recipe" "$enroll"
  if [[ "$rc" -ne 0 ]]; then
    p_fail "structure non posée (rc=$rc) — la sortie ci-dessous dit pourquoi"
    PROV_LAST_OUT="$tf_out"; prov_dump_last
    verdict_apply
  fi
  # la recette rend 0 qu'elle ait changé la forge ou non : seul le bilan de tofu le dit ; un import seul n'y change rien
  local moved
  moved="$(grep -c -E 'Apply complete! Resources: (.*[ ,])?[1-9][0-9]* (added|changed|destroyed)' "$tf_out" || true)"
  rm -f "$tf_out"
  if [[ "$moved" -gt 0 ]]; then
    PROV_CHANGED=$((PROV_CHANGED + 1))
    p_chg "structure de la forge posée — 63-forge-tokens peut minter les jetons de rôle"
  else
    p_ok "structure de la forge déjà conforme — rien à poser"
  fi
  verdict_apply
}

case "${1:-}" in check|apply) "$1" ;; *) p_die "mode inconnu: ${1:-} (check|apply)" ;; esac
