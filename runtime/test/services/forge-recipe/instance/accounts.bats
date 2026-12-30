#!/usr/bin/env bats
# bats tests for services/forge-recipe/instance/accounts.tf — l'adminité que la recette pose, compte par compte
#
# Deux adminités, et la recette n'en porte qu'une : l'ADMIN DE LCARS, un compte site-admin de la forge,
# que lit la porte de `lcars catalogue install`. L'humain de démonstration en est un ; les comptes de
# mécanique (système, rôles) n'en sont pas. L'admin du SYSTÈME, le siège, n'est pas déclaré ici.
#
# Le témoin lit la déclaration : son jeu contre une forge (apply, promotion, second plan sans
# changement) est un banc, décrit dans le message du commit qui l'a posé.

setup() {
  TF="$BATS_TEST_DIRNAME/../../../../services/forge-recipe/instance/accounts.tf"
  [ -f "$TF" ]
}

# admin_of <nom de ressource gitea_user> → la valeur de `admin` dans son bloc, commentaire retiré
admin_of() {
  awk -v r="$1" '
    $0 ~ "^resource \"gitea_user\" \"" r "\"" { dans = 1; next }
    dans && /^}/ { dans = 0 }
    dans { sub(/#.*/, ""); if ($1 == "admin" && $2 == "=") print $3 }
  ' "$TF"
}

@test "l'humain de démonstration est un admin de LCARS : site-admin, posé par la recette" {
  run admin_of human
  [ "$status" -eq 0 ]
  [ "$output" = "true" ] || { echo "gitea_user.human : admin = « $output » — la recette rétrograderait à chaque passe l'humain que la porte de l'exécuteur doit admettre" >&2; return 1; }
}

@test "les comptes de mécanique ne sont pas admins de LCARS : leur pouvoir s'arrête à l'org" {
  local r
  for r in system system_role probe; do
    run admin_of "$r"
    [ "$status" -eq 0 ]
    [ "$output" = "false" ] || { echo "gitea_user.$r : admin = « $output » — un compte de mécanique site-admin passerait outre toutes les teams" >&2; return 1; }
  done
}

@test "garde d'instrument : chaque bloc gitea_user porte une ligne admin, et le lecteur les voit toutes" {
  local n
  n="$(grep -c '^resource "gitea_user"' "$TF")"
  [ "$n" -eq 4 ] || { echo "$n ressources gitea_user dans $TF : le témoin en attend quatre (system, system_role, probe, human)" >&2; return 1; }
  run admin_of inexistant
  [ -z "$output" ]
}

# attr_of <ressource gitea_user> <attribut> → sa valeur dans le bloc, commentaire retiré
attr_of() {
  awk -v r="$1" -v a="$2" '
    $0 ~ "^resource \"gitea_user\" \"" r "\"" { dans = 1; next }
    dans && /^}/ { dans = 0 }
    dans { sub(/#.*/, ""); if ($1 == a && $2 == "=") { $1 = ""; $2 = ""; sub(/^ +/, ""); print } }
  ' "$TF"
}

@test "le compte des probes : posé par le module instance, avec le seed, et sans changement de mot de passe exigé" {
  # le service d'autorité minte ses jetons en basic auth avec le seed qu'il détient : un autre mot de
  # passe, ou un changement exigé au premier login, et aucun jeton de probe ne se forge
  [ "$(attr_of probe username)" = "var.probe_account" ]
  [ "$(attr_of probe password)" = "var.seed_password" ] || { echo "gitea_user.probe : password = « $(attr_of probe password) » — le service d'autorité ne détient que le seed" >&2; return 1; }
  [ "$(attr_of probe must_change_password)" = "false" ]
  [ "$(attr_of probe allow_create_organization)" = "false" ]
  local def
  def="$(awk '/^variable "probe_account" \{/ { b = 1 } b && /^  default/ { gsub(/.*= *"|".*/, ""); print; exit }' "$TF")"
  [ "$def" = "probe" ] || { echo "variable probe_account : défaut « $def », attendu « probe »" >&2; return 1; }
}

@test "le compte des probes : la sonde d'existence le reprend s'il est déjà sur la forge" {
  # sans lui dans la sonde et sans son import, une forge qui le porte déjà (état perdu, second
  # déploiement) meurt en 409 sur sa création
  local EX="$BATS_TEST_DIRNAME/../../../../services/forge-recipe/instance/existing.tf"
  grep -qE '^ *users *= *join\(.*var\.probe_account' "$EX" || { echo "existing.tf : var.probe_account absent de la liste sondée" >&2; return 1; }
  awk '/^import \{/ { b = 1; t = "" } b { t = t $0 "\n" } b && /^}/ { b = 0; print t }' "$EX" \
    | grep -A2 'local.existing_probe' | grep -qE 'to *= *gitea_user\.probe$' \
    || { echo "existing.tf : aucun import de local.existing_probe vers gitea_user.probe" >&2; return 1; }
}
