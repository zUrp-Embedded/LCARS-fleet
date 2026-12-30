#!/usr/bin/env bats
# temoins de `cmd_apply` et `cmd_install` — l'org SYSTEME sans role metier, puis le catalogue
#         de la release installe comme n'importe quel catalogue, depuis la release
#
# CE QUE CES TEMOINS TIENNENT (⚖ user 2026-09-16, option B) :
#
#   1. le play `.` de `cmd_apply` est celui de l'org systeme : `-var org=<systeme>` et les quatre
#      listes de roles VIDES, qui l'emportent sur le `roles.auto.tfvars.json` du roster ; le play
#      `instance/` ne recoit que `-var sas_org=<org des sas>` (il ne declare pas `org`, tofu
#      refuserait), et le master sort des Owners de l'org des sas, dont la recette nomme le
#      proprietaire (sa sortie `sas_owner`) ;
#   2. `cmd_apply` enchaine sur `cmd_install <catalogue de la release>` : l'org du catalogue standard
#      n'est plus l'org systeme, elle se pose comme les autres — sinon aucun projet n'a d'org ;
#   3. pour le catalogue de la release, `cmd_install` prend sa source DANS LA RELEASE : ni
#      `tool catalogue-source` (qui le refuse, exit 4), ni clone ; la recette est jouee dans son
#      dossier de travail, SANS `-var` (son roster porte son org) ; le magasin recoit la projection,
#      avec un trailer `Source-Commit` seulement quand la machine connait sa revision ; le materiel
#      local n'est PAS pose (`Fleet.Catalogue` ignore un dossier installe de ce nom) ;
#   4. un autre catalogue passe toujours par `tool catalogue-source` et un clone — sauf `embedded`,
#      que l'apply installe ensuite depuis l'image (ses temoins : deploy/tests/forge_gestures.bats) ;
#   5. le depot systeme cree par `cmd_apply` vit dans l'org systeme (`<systeme>/_ops`).
#
# Le script est SOURCE (sa frontiere de sourcing existe pour ca) ; tofu, curl, git et la CLI du
# release sont des doublures qui NOTENT ce qu'on leur demande.

# shellcheck disable=SC1090

load ../support/refute

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../services/forge-gestures.sh"
  [ -f "$SCRIPT" ]

  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  export PATH="$BIN:$PATH"
  export FORGE_BASE_URL="http://forge.test"

  # la machine : jetons, seed, recette, dossier de travail, release
  export LCARS_PRIVATE_DIR="$BATS_TEST_TMPDIR/tokens"; mkdir -p "$LCARS_PRIVATE_DIR"
  printf 'MASTER\n' > "$LCARS_PRIVATE_DIR/forge-master.token"
  printf 'graine\n' > "$LCARS_PRIVATE_DIR/forge-seed.pass"
  printf 'SYS\n' > "$LCARS_PRIVATE_DIR/system_starfleet.gitea_token"
  export LCARS_RECIPE_DIR="$BATS_TEST_TMPDIR/recette"; mkdir -p "$LCARS_RECIPE_DIR/instance"
  printf 'terraform {}\n' > "$LCARS_RECIPE_DIR/versions.tf"
  printf '{"org":"fleet","roles":["fleet_engineer"],"system_account":"system_starfleet"}\n' > "$LCARS_RECIPE_DIR/roles.auto.tfvars.json"
  export LCARS_CATALOGUES_WORK="$BATS_TEST_TMPDIR/tofu"; mkdir -p "$LCARS_CATALOGUES_WORK"
  export LCARS_CATALOGUES_DIR="$BATS_TEST_TMPDIR/catalogues"
  export LCARS_DEMO_CATALOGUE="$BATS_TEST_TMPDIR/absent"
  RELEASE_CAT="$BATS_TEST_TMPDIR/release/catalogue"; mkdir -p "$RELEASE_CAT"
  printf 'api_version: 1\nname: fleet\n' > "$RELEASE_CAT/catalogue.yaml"
  export RELEASE_CAT
  # embedded, le catalogue genere que l'apply installe apres celui de la release
  export LCARS_EMBEDDED_CATALOGUE="$BATS_TEST_TMPDIR/release/embedded"; mkdir -p "$LCARS_EMBEDDED_CATALOGUE"
  printf 'api_version: 1\nname: embedded\n' > "$LCARS_EMBEDDED_CATALOGUE/catalogue.yaml"
  unset LCARS_FORGE_ORG LCARS_SAS_ORG LCARS_IMAGE_REVISION LCARS_REFERENCE_CATALOGUE

  # la CLI du release : quatre portes, chacune notee
  export LCARS_CLI="$BIN/lcars"
  cat > "$LCARS_CLI" <<'EOF'
#!/usr/bin/env bash
echo "CLI:$*" >> "$CALLS"
case "$2" in
  catalogue-root)   [[ -n "${STUB_SANS_RELEASE:-}" ]] && exit 1; printf '%s\n' "$RELEASE_CAT" ;;
  verify)           exit 0 ;;
  roles-tfvars)     printf '{"org":"%s","roles":[]}\n' "$(sed -n 's/^name: //p' "$3/catalogue.yaml")" ;;
  catalogue-source) printf 'quelquun/%s main deadbeefcafe\n' "$3" ;;
  system-project)   printf 'lcars-fleet\n' ;;
  # la porte des labels : elle note le jeton et l'adresse qu'on lui passe, et rend ce que le cas veut
  system-project-labels)
    echo "LABELS-ENV:${FORGE_BASE_URL:-<absente>} ${FORGE_TOKEN:-<aucun>}" >> "$CALLS"
    printf '%s\n' "19:40:20.292 [info] le journal du release parle sur stderr" >&2
    if [[ "${STUB_LABELS_RC:-0}" -ne 0 ]]; then
      printf '%s\n' "${STUB_LABELS_ERR:-UNLABELED $3/lcars-fleet {:labels_missing, [\"destination/workshop\"]}}" >&2
      exit "$STUB_LABELS_RC"
    fi
    [[ -n "${STUB_LABELS_MUET:-}" ]] || printf 'LABELED %s/lcars-fleet\n' "$3" ;;
esac
EOF
  cat > "$BIN/tofu" <<'EOF'
#!/usr/bin/env bash
echo "TOFU:${PWD#"$BATS_TEST_TMPDIR"/} $*" >> "$CALLS"
[[ "$1" != apply ]] || echo "TOFU-JETON:${PWD#"$BATS_TEST_TMPDIR"/} ${TF_VAR_gitea_token:-}" >> "$CALLS"
[[ "$1" != apply ]] || echo "Apply complete! Resources: 0 added, 0 changed, 0 destroyed."
# la sortie de `instance/` : le proprietaire de l'org des sas (`STUB_SAS_OWNER=` la rend muette)
[[ "$1 $2 $3" != "output -raw sas_owner" ]] || printf '%s' "${STUB_SAS_OWNER-system_architect}"
EOF
  # curl : l'URL et la methode sont notees ; tout est « deja la » (200, corps vide ou liste vide)
  cat > "$BIN/curl" <<'EOF'
#!/usr/bin/env bash
DEF_TEAMS='[{"id":9,"name":"admins"}]'
DEF_ADMINS='[{"login":"le-siege","is_admin":true,"active":true}]'
method=GET; url=""; fmt=""; out=""
while [[ $# -gt 0 ]]; do
  case "$1" in -X) method="$2"; shift 2 ;; -w) fmt="$2"; shift 2 ;; -o) out="$2"; shift 2 ;;
    -K|-m|-H|-d) shift 2 ;; -*) shift ;; *) url="$1"; shift ;; esac
done
[[ -t 0 ]] || cat >/dev/null
echo "CURL:$method ${url#http://forge.test}" >> "$CALLS"
code=200
# Les listes se lisent PAGE A PAGE (`all_pages`) : la page 1 porte la liste du stub, toute page
# suivante est vide — sauf `STUB_PAGE2_ADMINS`, qui pose une deuxieme page de comptes,
# `STUB_PAGE2_CASSEE`, qui fait rendre une erreur a toute page 2, et `STUB_MEMBRES_PAGE2_CASSEE`, a
# la seule page 2 des membres de la team.
if [[ "$url" == *'page='* && "$url" != *'page=1&'* ]]; then
  if [[ "$url" == *'page=2&'* && -n "${STUB_PAGE2_CASSEE:-}" ]]; then rep='{"message":"boom"}'
  elif [[ "$url" == *'/teams/9/members?page=2&'* && -n "${STUB_MEMBRES_PAGE2_CASSEE:-}" ]]; then rep='{"message":"boom"}'
  elif [[ "$url" == *'/admin/users?page=2&'* && -n "${STUB_PAGE2_ADMINS:-}" ]]; then rep="$STUB_PAGE2_ADMINS"
  else rep='[]'; fi
  printf '%s' "$rep"; exit 0
fi
url="${url%%\?page=*}"
case "$url" in
  # la team des approbateurs : son ID se demande a l'org, ses membres a la team, et les site-admins
  # a l'API d'administration. Les trois portent la derivation (`derive_admins`).
  #
  # ⚠ LES DEFAUTS SONT DES VARIABLES, PAS DES `${x:-…}` : le premier `}` d'un JSON FERME
  # l'expansion, et le reste devient du texte (mesure du 2026-09-18 : `[{"id":9,"name":"admins"]}`).
  */api/v1/orgs/*/teams) rep="${STUB_TEAMS:-$DEF_TEAMS}" ;;
  */api/v1/teams/9/members) rep="${STUB_MEMBRES:-[]}" ;;
  */api/v1/teams/9/members/*) rep=''; code="${STUB_TEAM_ECRITURE:-204}" ;;
  */api/v1/admin/users*) rep="${STUB_ADMINS:-$DEF_ADMINS}" ;;
  */members|*/teams) rep='[]' ;;
  */api/v1/user) [[ -n "${STUB_SANS_SIEGE:-}" ]] && rep='' || rep='{"login":"le-siege"}' ;;
  # le magasin des catalogues : pose par la recette, SONDE par le geste
  */api/v1/repos/*/_catalogues) rep=''; [[ -z "${STUB_SANS_MAGASIN:-}" ]] || code=404 ;;
  # le projet du systeme : ABSENT par defaut (une forge neuve), pose par le geste
  */api/v1/repos/*/lcars-fleet) rep=''; code="${STUB_PROJET_CODE:-404}" ;;
  */api/v1/orgs/*/repos)        rep=''; code="${STUB_CREATION_CODE:-201}" ;;
  # l'espace de noms partage : une org REPOND aux deux routes, un compte a `/users` seul
  # `STUB_ORGS_ABSENTES` : des orgs NOMMEES absentes, les autres restant la
  */api/v1/orgs/*)  rep=''; [[ -z "${STUB_ORG_ABSENTE:-}" ]]   || code="${STUB_ORG_CODE:-404}"
                    [[ " ${STUB_ORGS_ABSENTES:-} " != *" ${url##*/} "* ]] || code=404 ;;
  */api/v1/users/*) rep=''; [[ -z "${STUB_SANS_HOMONYME:-}" ]] || code="${STUB_USER_CODE:-404}" ;;
  *) rep='' ;;
esac
if [[ -n "$out" && "$out" != /dev/null ]]; then printf '%s' "$rep" > "$out"; elif [[ -z "$out" ]]; then printf '%s' "$rep"; fi
[[ -z "$fmt" ]] || printf '%s' "$code"
EOF
  cat > "$BIN/git" <<'EOF'
#!/usr/bin/env bash
echo "GIT:$*" >> "$CALLS"
[[ "$*" != *clone* ]] || mkdir -p "${@: -1}"
exit 0
EOF
  printf '#!/usr/bin/env bash\necho "PY3" >> "$CALLS"; printf ""\n' > "$BIN/python3"
  chmod 0755 "$BIN"/*
}

apply() { run bash -c "source '$SCRIPT'; cmd_apply" < /dev/null; }
# Les appels du geste, hors le clone du materiel d'embedded : `apply` installe aussi ce catalogue
# genere (temoins : deploy/tests/forge_gestures.bats), et lui, comme tout catalogue autre que celui de
# la release, pose son materiel en clonant sa branche du magasin.
sans_embedded() { grep -v -- "^GIT:clone --quiet --depth 1 --branch embedded " "$CALLS"; }
apply_stdin() { run bash -c "printf '%s' '$1' | { source '$SCRIPT'; cmd_apply; }"; }
install() { run bash -c "source '$SCRIPT'; cmd_install '$1'" < /dev/null; }

# ─── 1. l'org systeme, sans role metier ──────────────────────────────────────────────────────────

@test "apply : le play de la racine est celui de l'org systeme — -var org=lcars et les quatre listes de roles vides ; instance/ ne recoit que l'org des sas" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "TOFU:recette/instance apply -auto-approve -input=false -no-color -var sas_org=lcars-sas" "$CALLS"
  grep -qx "TOFU:recette apply -auto-approve -input=false -no-color -var org=lcars -var roles=\[\] -var writers=\[\] -var judges=\[\] -var externals=\[\] -var approvers=\[\"le-siege\"\]" "$CALLS"
  # le tfvars du roster reste : il nomme le compte systeme, sans defaut par contrat
  [ -f "$LCARS_RECIPE_DIR/roles.auto.tfvars.json" ]
  [[ "$output" == *"apply . (org lcars, sans role metier)"* ]]
}

@test "apply : l'org systeme est LCARS_FORGE_ORG quand l'installeur la nomme" {
  LCARS_FORGE_ORG=flotte apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^TOFU:recette apply .* -var org=flotte " "$CALLS"
}

@test "apply : le depot du systeme n'est PAS cree par le geste — la recette le pose ; le siege, resolu par /api/v1/user, est son approbateur" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "^CURL:POST /api/v1/orgs/lcars/repos" "$CALLS"
  refute grep -q "^CURL:GET /api/v1/repos/lcars/_ops" "$CALLS"
  grep -qx "CURL:GET /api/v1/user" "$CALLS"
  grep -q '^TOFU:recette apply .* -var approvers=\["le-siege"\]$' "$CALLS"
  # le play du catalogue ne recoit pas d'approbateurs : il ne pose aucun depot
  refute grep -q "^TOFU:tofu/fleet apply .*approvers" "$CALLS"
}

@test "apply : un jeton dont la forge ne dit pas le proprietaire est un refus NOMME avant toute recette — la protection n'aurait aucun approbateur" {
  STUB_SANS_SIEGE=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la forge ne dit pas a qui appartient le jeton master (/api/v1/user) — la protection de tool_request n'aurait aucun approbateur, RIEN n'est pose"* ]]
  refute grep -q "^TOFU:" "$CALLS"
}

@test "apply : un COMPTE homonyme de l'org systeme est un refus NOMME avant toute recette — sur Gitea une org et un compte partagent l'espace de noms" {
  STUB_ORG_ABSENTE=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"un COMPTE nomme « lcars » existe deja sur cette forge"* ]]
  [[ "$output" == *"RIEN n'a ete pose"* ]]
  refute grep -q "^TOFU:" "$CALLS"
  # la question se pose DEUX FOIS : /orgs ne rend 200 que pour une org, /users pour les deux
  grep -qx "CURL:GET /api/v1/orgs/lcars" "$CALLS"
  grep -qx "CURL:GET /api/v1/users/lcars" "$CALLS"
}

@test "apply : un nom que PERSONNE ne porte passe — le garde refuse un homonyme, pas une forge vierge" {
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^TOFU:recette apply .* -var org=lcars " "$CALLS"
}

@test "apply : une org systeme DEJA POSEE ne fait pas sonder les comptes — /orgs a repondu, la question est close" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CURL:GET /api/v1/orgs/lcars" "$CALLS"
  refute grep -qx "CURL:GET /api/v1/users/lcars" "$CALLS"
}

@test "apply : le compte et l'org nes du MEME plan ne peuvent pas porter le meme nom — la collision se lit sans reseau" {
  # L'INCIDENT REEL (banc vierge, 2026-09-17) : ni l'org ni le compte n'existaient, et le meme apply
  # posait les deux. Aucune sonde ne voit ca ; seule la comparaison de deux noms qu'on tient deja.
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_BUILTIN_HUMAN=lcars apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars » est demande a la fois comme COMPTE et comme nom de l'org systeme"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"

  # le compte SYSTEME est pose par le meme plan : meme collision, meme refus
  : > "$CALLS"
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_SYSTEM_ACCOUNT=lcars apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars » est demande a la fois comme COMPTE et comme nom de l'org systeme"* ]]
  refute grep -q "^TOFU:" "$CALLS"

  # deux COMPTES du meme nom, poses par le meme plan : refus aussi
  : > "$CALLS"
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_BUILTIN_HUMAN=system_starfleet apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"s'appellent tous deux « system_starfleet »"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"

  # desarme : un humain de demonstration d'un AUTRE nom passe, sur la meme forge vierge
  : > "$CALLS"
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_BUILTIN_HUMAN=captain apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^TOFU:recette apply .* -var org=lcars " "$CALLS"
}

@test "apply : une forge qui ne dit ni 200 ni 404 est un refus NOMME — un garde qui se desarme en silence ne garde rien" {
  # un 500, un 403, une connexion coupee : lus comme « absent », ils rendraient le garde muet
  local code
  for code in 000 403 500; do
    : > "$CALLS"
    STUB_ORG_ABSENTE=1 STUB_ORG_CODE="$code" apply
    [ "$status" -eq 1 ] || { echo "code $code : $output"; return 1; }
    [[ "$output" == *"la forge ne dit pas si « lcars » est libre (/api/v1/orgs : HTTP"* ]] || { echo "$output"; return 1; }
    refute grep -q "^TOFU:" "$CALLS"
  done

  # la seconde question a le meme regime : /users muet est fatal aussi
  : > "$CALLS"
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 STUB_USER_CODE=500 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la forge ne dit pas si « lcars » est libre (/api/v1/users : HTTP 500)"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"
}

@test "install : les noms du systeme sont refuses — l'org systeme, et tout nom qui commence par _" {
  install lcars
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars » est un nom du systeme (l'org systeme « lcars », ou un nom qui commence par « _ ») — un catalogue ne le porte pas, RIEN n'a ete pose"* ]]
  refute grep -q "^TOFU:\|^CLI:" "$CALLS"
  install _ops
  [ "$status" -eq 1 ]
  [[ "$output" == *"« _ops » est un nom du systeme"* ]]
  LCARS_FORGE_ORG=flotte install flotte
  [ "$status" -eq 1 ]
  [[ "$output" == *"« flotte » est un nom du systeme (l'org systeme « flotte »"* ]]
}

# ─── 1 bis. l'org des sas de contribution, posee par le play instance/ ──────────────────────────
#
# Elle est privee, tenue par l'architecte, et la fleet ne la decouvre pas : le poller et
# `Migration.reconcile` ne lisent que les orgs des catalogues installes. Ces temoins tiennent ce
# que le geste en fait : son nom vient du fait `LCARS_SAS_ORG`, il ne part qu'au play `instance/`,
# il ne collisionne avec aucun compte, le master sort de ses Owners, et aucun catalogue ne le porte.

@test "apply : l'org des sas est LCARS_SAS_ORG, nommee au seul play instance/" {
  LCARS_SAS_ORG=sas-ailleurs apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "TOFU:recette/instance apply -auto-approve -input=false -no-color -var sas_org=sas-ailleurs" "$CALLS"
  # le play de l'org systeme ne la recoit pas : il ne la declare pas, tofu refuserait
  refute grep -q "^TOFU:recette apply .*sas_org" "$CALLS"
  [[ "$output" == *"apply instance (comptes partages, org des sas sas-ailleurs)"* ]] || { echo "$output"; return 1; }
}

@test "apply : le master sort des Owners de l'org des sas — son proprietaire est lu dans la sortie de la recette" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "TOFU:recette/instance output -raw sas_owner" "$CALLS"
  grep -qx "CURL:GET /api/v1/orgs/lcars-sas/teams" "$CALLS"
}

@test "apply : une recette qui ne nomme pas le proprietaire de l'org des sas laisse le master en place, et le DIT" {
  # sans le proprietaire attendu, rien ne dit qui resterait : retirer le master pourrait laisser
  # l'org sans proprietaire, et ca ne se repare pas sans site-admin
  STUB_SAS_OWNER='' apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"lcars-sas — la recette ne nomme pas son proprietaire (tofu output sas_owner) : le master reste dans ses Owners"* ]] \
    || { echo "$output"; return 1; }
  refute grep -qx "CURL:GET /api/v1/orgs/lcars-sas/teams" "$CALLS"
}

@test "apply : l'org des sas ne porte le nom d'aucun compte du meme plan, ni celui de l'org systeme" {
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_BUILTIN_HUMAN=lcars-sas apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars-sas » est demande a la fois comme COMPTE et comme nom de l'org des sas"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"

  : > "$CALLS"
  STUB_ORG_ABSENTE=1 STUB_SANS_HOMONYME=1 LCARS_SYSTEM_ACCOUNT=lcars-sas apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars-sas » est demande a la fois comme COMPTE et comme nom de l'org des sas"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"

  : > "$CALLS"
  LCARS_SAS_ORG=lcars apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"l'org des sas (LCARS_SAS_ORG « lcars ») doit etre nommee, et autrement que l'org systeme"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"
}

@test "apply : un COMPTE homonyme de l'org des sas, deja sur la forge, est un refus NOMME avant toute recette" {
  # l'org systeme est la, l'org des sas non, et un compte porte son nom
  STUB_ORGS_ABSENTES=lcars-sas apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"un COMPTE nomme « lcars-sas » existe deja sur cette forge, et l'org des sas doit porter ce nom"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:" "$CALLS"

  # desarme : personne ne porte ce nom, l'apply passe
  : > "$CALLS"
  STUB_ORGS_ABSENTES=lcars-sas STUB_SANS_HOMONYME=1 apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^TOFU:recette/instance apply " "$CALLS"
}

@test "install : l'org des sas n'est le nom d'aucun catalogue — la fleet ne la decouvre pas" {
  install lcars-sas
  [ "$status" -eq 1 ]
  [[ "$output" == *"« lcars-sas » est l'org des sas de contribution"*"un catalogue ne porte pas son nom. RIEN n'a ete pose"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:\|^CLI:\|^GIT:" "$CALLS"

  # le nom vient du fait, pas d'un litteral du geste
  : > "$CALLS"
  LCARS_SAS_ORG=sas-ailleurs install sas-ailleurs
  [ "$status" -eq 1 ]
  [[ "$output" == *"« sas-ailleurs » est l'org des sas de contribution"* ]] || { echo "$output"; return 1; }
  refute grep -q "^TOFU:\|^CLI:\|^GIT:" "$CALLS"
}

# ─── 2. puis le catalogue de la release, comme n'importe quel catalogue ─────────────────────────

@test "apply : apres la structure, le catalogue de la release est installe — son org par la recette dans SON dossier, sans -var, depuis la release, sans clone ni resolution" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # le nom vient du manifeste de la release, demande a la CLI
  grep -qx "CLI:tool catalogue-root" "$CALLS"
  refute grep -q "CLI:tool catalogue-source" "$CALLS"
  # le seul clone du geste est le materiel d'embedded, que l'apply installe ensuite (cf. sans_embedded)
  sans_embedded | refute_out "^GIT:clone"
  grep -qx "CLI:tool verify $RELEASE_CAT" "$CALLS"
  grep -qx "CLI:tool roles-tfvars $RELEASE_CAT" "$CALLS"
  [ "$(cat "$LCARS_CATALOGUES_WORK/fleet/roles.auto.tfvars.json")" = '{"org":"fleet","roles":[]}' ]
  grep -qx "TOFU:tofu/fleet apply -auto-approve -input=false -no-color" "$CALLS"
  # l'ordre : l'org systeme d'abord, le catalogue ensuite
  local systeme catalogue
  systeme="$(grep -n "^TOFU:recette apply" "$CALLS" | cut -d: -f1)"
  catalogue="$(grep -n "^TOFU:tofu/fleet apply" "$CALLS" | cut -d: -f1)"
  [ "$systeme" -lt "$catalogue" ]
  [[ "$output" == *"fleet <- la release ($RELEASE_CAT)"* ]]
  [[ "$output" == *"fleet installe (org, comptes, teams, sa source sur lcars/_catalogues:fleet) — le materiel est celui de la release"* ]]
}

@test "apply : le magasin du catalogue de la release recoit la projection — SA BRANCHE du magasin du systeme, poussee de force, sans trailer quand la revision est inconnue, avec quand l'image la porte" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # le magasin est POSE PAR LA RECETTE : le geste le SONDE, il ne le cree pas
  grep -qx "CURL:GET /api/v1/repos/lcars/_catalogues" "$CALLS"
  refute grep -q "^CURL:POST /api/v1/orgs/fleet/repos" "$CALLS"
  grep -q "^GIT:push -q --force http://forge.test/lcars/_catalogues.git HEAD:refs/heads/fleet$" "$CALLS"
  grep -q "^GIT:-c user.name=system_starfleet -c user.email=system_starfleet@lcars.local commit -q -m chore(catalogue): projection de fleet depuis sa source$" "$CALLS"
  refute grep -q "Source-Commit" "$CALLS"
  : > "$CALLS"
  LCARS_IMAGE_REVISION=0123456789ab apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "commit -q -m chore(catalogue): projection de fleet depuis sa source -m Source-Commit: 0123456789ab$" "$CALLS"
  [[ "$output" == *"fleet <- la release ($RELEASE_CAT @ 01234567)"* ]]
}

@test "apply : le materiel local du catalogue de la release n'est PAS pose — la release est son materiel" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$LCARS_CATALOGUES_DIR/fleet" ]
  [ ! -e "$LCARS_CATALOGUES_DIR/fleet.tmp" ]
  sans_embedded | refute_out "^GIT:clone"
}

@test "apply : une release qui ne nomme pas son catalogue est un echec NOMME, apres la structure — une forge sans org de projets n'accueille rien" {
  STUB_SANS_RELEASE=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la release ne nomme pas son catalogue — la structure est posee, mais AUCUNE org de projets ne l'est"* ]]
  grep -q "^TOFU:recette apply" "$CALLS"
  refute grep -q "^TOFU:tofu/" "$CALLS"
}

@test "apply : UN SEUL jeton pour tout le geste — celui de stdin sert aussi au play du catalogue de la release, le fichier n'est pas relu" {
  apply_stdin TOK-APPELANT
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "TOFU-JETON:recette TOK-APPELANT" "$CALLS"
  grep -qx "TOFU-JETON:tofu/fleet TOK-APPELANT" "$CALLS"
  refute grep -q "TOFU-JETON:.* MASTER$" "$CALLS"
}

@test "apply : le master, createur de l'org du catalogue, en est retire des Owners comme pour l'org systeme — le compte systeme est le proprietaire" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CURL:GET /api/v1/orgs/lcars/teams" "$CALLS"
  grep -qx "CURL:GET /api/v1/orgs/fleet/teams" "$CALLS"
}

@test "apply : la release n'est demandee qu'UNE fois par geste — chaque porte outil la demarre" {
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^CLI:tool catalogue-root$' "$CALLS")" -eq 1 ]
}

# ─── 3. un autre catalogue : la voie de la forge, inchangee ──────────────────────────────────────

@test "install <autre> : resolu par tool catalogue-source, clone depuis la forge, recette sans -var, materiel pose" {
  install web-demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CLI:tool catalogue-source web-demo" "$CALLS"
  grep -q "^GIT:clone --quiet --depth 1 --branch main http://forge.test/quelquun/web-demo.git " "$CALLS"
  grep -qx "TOFU:tofu/web-demo apply -auto-approve -input=false -no-color" "$CALLS"
  grep -q "^GIT:clone --quiet --depth 1 --branch web-demo http://forge.test/lcars/_catalogues.git " "$CALLS"
  grep -q "commit -q -m chore(catalogue): projection de web-demo depuis sa source -m Source-Commit: deadbeefcafe$" "$CALLS"
  [[ "$output" == *"web-demo <- quelquun/web-demo (main@deadbeef)"* ]]
}

@test "magasin ABSENT : refus NOMME qui renvoie a la recette — l'org est posee, la source n'est nulle part" {
  STUB_SANS_MAGASIN=1 install web-demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"le magasin des catalogues (lcars/_catalogues) ne repond pas (HTTP 404) — la recette de la forge le pose"*"web-demo n'est PAS installe"* ]]
  refute grep -q "^GIT:push" "$CALLS"
}

@test "install <catalogue de la release> a la main : la meme voie que celle de l'apply, depuis la release" {
  install fleet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "CLI:tool catalogue-source" "$CALLS"
  grep -qx "TOFU:tofu/fleet apply -auto-approve -input=false -no-color" "$CALLS"
  [[ "$output" == *"le materiel est celui de la release"* ]]
}

# ─── 4. LE PROJET DU SYSTEME, POSE PAR CE GESTE ─────────────────────────────────────────────────
#
# ⚠ IL SE POSE ICI, ET PAS PAR UNE PORTE DU RUNTIME. La porte aurait demande son jeton au rail
# d'autorite, qui ne sert QUE les humains de la flotte ; sur un poste neuf il n'y en a pas encore, et
# « pas encore d'humain » n'est pas une raison pour que le projet n'existe pas. Ce geste, lui, a le
# jeton master, l'adresse de la forge et git.

@test "apply : le projet du systeme est pose dans l'org du catalogue embarque, et sa source y est poussee" {
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  # le NOM vient de la release, jamais d'un litteral du geste
  grep -qx "CLI:tool system-project" "$CALLS"
  # l'org est celle du catalogue embarque, PAS l'org systeme : elle ne porte aucun projet
  grep -qx "CURL:GET /api/v1/repos/fleet/lcars-fleet" "$CALLS"
  grep -qx "CURL:POST /api/v1/orgs/fleet/repos" "$CALLS"
  refute grep -q "POST /api/v1/orgs/lcars/repos" "$CALLS"
  grep -q "^GIT:-C $BATS_TEST_TMPDIR/source push -q .*/fleet/lcars-fleet.git HEAD:refs/heads/main" "$CALLS" \
    || { grep '^GIT:' "$CALLS"; return 1; }
  [[ "$output" == *"fleet/lcars-fleet pose"* ]]
}

@test "apply : un projet DEJA sur la forge n'est PAS reecrit — la seconde passe ne pousse rien" {
  # `main` est ce que le projet est DEVENU : le remplacer par l'arbre d'installation effacerait du travail
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  STUB_PROJET_CODE=200 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"fleet/lcars-fleet est deja sur la forge — la source n'est PAS reecrite"* ]]
  refute grep -q "POST /api/v1/orgs/fleet/repos" "$CALLS"
  refute grep -q "GIT:.*lcars-fleet.git" "$CALLS"
}

@test "apply : un depot CREE par le geste recoit ses labels de protocole, apres sa source, au jeton du geste" {
  # un projet adopte les recoit de `finish_adopt` ; celui-ci est cree ICI, et l'adoption du module 67
  # le trouve deja la. Les labels viennent de la release (`ensure_protocol_labels`), jamais d'ici.
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CLI:tool system-project-labels fleet" "$CALLS" || { cat "$CALLS"; return 1; }
  grep -qx "LABELS-ENV:http://forge.test MASTER" "$CALLS" || { grep LABELS "$CALLS"; return 1; }
  # l'ordre : le depot, sa source, puis ses labels
  local pousse labels
  pousse="$(grep -n "^GIT:.*lcars-fleet.git HEAD:refs/heads/main" "$CALLS" | cut -d: -f1)"
  labels="$(grep -n "^CLI:tool system-project-labels" "$CALLS" | cut -d: -f1)"
  [ "$pousse" -lt "$labels" ]
  [[ "$output" == *"fleet/lcars-fleet porte ses labels de protocole"* ]]
}

@test "apply : rejeu sur un depot DEJA la sans ses labels — la porte des labels est jouee, main n'est ni reecrit ni pousse" {
  # le defaut du 2026-11-10 : fleet/lcars-fleet sorti de l'installation sans `destination/workshop`,
  # et la seconde passe rendait la main sans rien faire. Elle converge les labels, et RIEN d'autre.
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  STUB_PROJET_CODE=200 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CLI:tool system-project-labels fleet" "$CALLS" || { cat "$CALLS"; return 1; }
  grep -qx "LABELS-ENV:http://forge.test MASTER" "$CALLS" || { grep LABELS "$CALLS"; return 1; }
  refute grep -q "POST /api/v1/orgs/fleet/repos" "$CALLS"
  refute grep -q "GIT:.*lcars-fleet" "$CALLS"
  [[ "$output" == *"la source n'est PAS reecrite"* ]]
  [[ "$output" == *"fleet/lcars-fleet porte ses labels de protocole"* ]]
}

@test "apply : des labels que la release ne pose pas sont un refus NOMME qui relaie sa plainte" {
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  STUB_PROJET_CODE=200 STUB_LABELS_RC=1 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"fleet/lcars-fleet est sur la forge SANS ses labels de protocole — UNLABELED fleet/lcars-fleet"*"destination/workshop"* ]] || { echo "$output"; return 1; }
}

@test "apply : une porte des labels qui rend 0 SANS RIEN DIRE n'est pas un conforme" {
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  STUB_PROJET_CODE=200 STUB_LABELS_MUET=1 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"SANS ses labels de protocole"* ]] || { echo "$output"; return 1; }
  refute_out "porte ses labels" <<<"$output"
}

@test "apply : sans arbre a publier, le projet n'est pas pose — et la structure, elle, l'est" {
  # un kit sans historique, ou un appelant qui ne dit pas d'ou vient la source
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "CLI:tool system-project" "$CALLS"
  refute grep -q "POST /api/v1/orgs/fleet/repos" "$CALLS"
  grep -q "^TOFU:recette apply .* -var org=lcars " "$CALLS"
}

@test "apply : une forge qui ne dit pas si le projet existe est un refus NOMME — rien n'est pose a l'aveugle" {
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  STUB_PROJET_CODE=500 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la forge ne dit pas si fleet/lcars-fleet existe (HTTP 500)"* ]] || { echo "$output"; return 1; }
  refute grep -q "POST /api/v1/orgs/fleet/repos" "$CALLS"
}

@test "apply : un depot cree mais une source NON poussee est un refus qui dit que le depot est vide" {
  LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" mkdir -p "$BATS_TEST_TMPDIR/source/.git"
  # SEUL le push du projet echoue : le reste du geste doit atteindre cette etape
  printf '#!/usr/bin/env bash\necho "GIT:$*" >> "$CALLS"\n[[ "$*" != *lcars-fleet.git* ]] || exit 1\nexit 0\n' > "$BIN/git"
  chmod 0755 "$BIN/git"
  STUB_PROJET_CODE=404 LCARS_SYSTEM_SOURCE="$BATS_TEST_TMPDIR/source" apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"source NON poussee sur fleet/lcars-fleet"*"le depot est cree et VIDE"* ]] || { echo "$output"; return 1; }
}

# ─── 5. L'ETAT QUI NOMME UN COMPTE DISPARU ──────────────────────────────────────────────────────
#
# ⚠ LE PENDANT DE L'IMPORT. `existing.tf` reprend dans l'etat ce qui existe deja ; le cas MIROIR
# n'avait rien. Le provider ne rafraichit pas un compte supprime de la forge, il MEURT dessus —
# mesure du 2026-09-17 sur LCARS-beta, ou l'architecte avait retire le compte homonyme de l'org :
#
#     gitea_user.human[0]: Refreshing state... [id=2]
#     Error: user not found with id 2
#
# Et il meurt au PLAN, donc avant que le moindre objet ne soit pose : l'installation entiere
# s'arretait sur un compte que plus personne ne voulait.

etat_avec() { # etat_avec <dossier du play> <login>… — un tfstate qui NOMME ces comptes
  local dir="$1"; shift
  mkdir -p "$dir"
  local n=1 insts=""
  for l in "$@"; do
    insts="$insts${insts:+,}{\"index_key\":0,\"attributes\":{\"id\":\"$n\",\"username\":\"$l\"}}"
    n=$((n + 1))
  done
  printf '{"resources":[{"type":"gitea_user","name":"human","instances":[%s]}]}\n' "$insts" \
    > "$dir/terraform.tfstate"
}

@test "apply : un compte de l'etat que la forge n'a PLUS est retire, et la recette rejoue" {
  etat_avec "$LCARS_RECIPE_DIR/instance" disparu
  # `disparu` rend 404 sur /users ; tout le reste de la forge repond
  STUB_SANS_HOMONYME=1 apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  [[ "$output" == *"gitea_user.human[0] (« disparu ») n'est plus sur la forge — retire de l'etat"* ]] \
    || { echo "$output"; return 1; }
  # -F : l'adresse porte des crochets, qu'une expression reguliere lirait comme une classe
  grep -qxF "TOFU:recette/instance state rm -no-color gitea_user.human[0]" "$CALLS" \
    || { grep '^TOFU:' "$CALLS"; return 1; }
  # et le play est joue APRES, pas a la place
  grep -qx "TOFU:recette/instance apply -auto-approve -input=false -no-color -var sas_org=lcars-sas" "$CALLS"
}

@test "apply : un compte TOUJOURS la n'est PAS retire — on n'oublie que sur un 404 franc" {
  etat_avec "$LCARS_RECIPE_DIR/instance" toujours-la
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "state rm" "$CALLS"
  refute_out "n'est plus sur la forge" <<<"$output"
}

@test "apply : une forge qui ne dit NI 200 NI 404 ne fait oublier personne" {
  # une forge qu'on lit mal n'autorise a effacer aucun etat : 500 laisse tout en place
  etat_avec "$LCARS_RECIPE_DIR/instance" douteux
  STUB_SANS_HOMONYME=1 STUB_USER_CODE=500 apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "state rm" "$CALLS"
}

@test "apply : un « state rm » qui echoue est un refus NOMME — le plan mourrait dessus" {
  etat_avec "$LCARS_RECIPE_DIR/instance" disparu
  printf '#!/usr/bin/env bash\necho "TOFU:${PWD#"$BATS_TEST_TMPDIR"/} $*" >> "$CALLS"\n[[ "$1" != "state" ]] || exit 1\n[[ "$1" != apply ]] || echo "Apply complete!"\n' > "$BIN/tofu"
  chmod 0755 "$BIN/tofu"
  STUB_SANS_HOMONYME=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"nomme un compte absent de la forge et ne sort pas de l'etat"* ]] || { echo "$output"; return 1; }
  refute grep -q "apply -auto-approve" "$CALLS"
}

# ─── 6. UN ETAT QUI DECRIT UNE AUTRE ORG ────────────────────────────────────────────────────────
#
# ⚠ TOFU NE VOIT PAS UN RENOMMAGE, IL VOIT UNE RESSOURCE EN TROP — et la DETRUIT. Quand l'org du
# systeme a change de nom (lot 1, `fleet` → `lcars`), l'etat d'avant decrivait une org que ce play
# ne possede plus. Mesure du 2026-09-18 sur LCARS-beta, mise a jour par-dessus l'instance :
#
#     Error: user is the last member of owner team [uid: 4]
#
# C'etait la destruction de l'org `fleet` qui parlait : celle qui porte desormais les PROJETS.

etat_org() { # etat_org <dossier du play> <nom d org>
  mkdir -p "$1"
  printf '{"resources":[{"type":"gitea_org","name":"fleet","instances":[{"attributes":{"name":"%s"}}]}]}\n' \
    "$2" > "$1/terraform.tfstate"
  : > "$1/terraform.tfstate.backup"
}

@test "apply : un etat qui decrit une AUTRE org est mis de cote — rien n'est detruit sur la forge" {
  etat_org "$LCARS_RECIPE_DIR" fleet
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  [[ "$output" == *"l'etat decrivait l'org « fleet », ce play porte « lcars » — etat mis de cote"* ]] \
    || { echo "$output"; return 1; }
  # MIS DE COTE, pas supprime : le fichier est la, date, et le play repart d'un etat vierge
  [ ! -f "$LCARS_RECIPE_DIR/terraform.tfstate" ]
  ls "$LCARS_RECIPE_DIR"/terraform.tfstate.autre-org-fleet.* >/dev/null
  [ ! -f "$LCARS_RECIPE_DIR/terraform.tfstate.backup" ]
  # et AUCUN destroy : la recette est jouee normalement
  grep -q "^TOFU:recette apply .* -var org=lcars " "$CALLS"
  refute grep -q "destroy" "$CALLS"
}

@test "apply : un etat qui decrit NOTRE org reste en place — on ne jette pas un etat juste" {
  etat_org "$LCARS_RECIPE_DIR" lcars
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$LCARS_RECIPE_DIR/terraform.tfstate" ]
  refute_out "mis de cote" <<<"$output"
}

@test "apply : le play instance n'est PAS juge sur l'org systeme — il porte les comptes partages et l'org des sas" {
  # `instance/` pose les comptes partages et l'org des sas, jamais l'org systeme : lui appliquer
  # cette regle mettrait de cote un etat juste, a chaque passe
  etat_org "$LCARS_RECIPE_DIR/instance" fleet
  apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$LCARS_RECIPE_DIR/instance/terraform.tfstate" ]
}

# ─── 7. QUI APPROUVE SE DERIVE, IL NE SE DECLARE PAS ────────────────────────────────────────────
#
# ⚠ Gitea n'accepte dans une whitelist de protection QUE les membres d'une team de l'org : un
# collaborateur de depot, fut-il site-admin, en est ecarte EN SILENCE (mesure du 2026-09-18, banc
# VIERGE 2004). La recette nomme donc une TEAM et aucun compte ; sa composition est ici, et elle se
# derive du drapeau site-admin de la forge.
#
# ⚖ user 2026-09-18 : « une autre table tenue a la main va diverger, c'est perdu d'avance ».

@test "apply : les site-admins ABSENTS de la team y entrent — la composition se derive, elle ne se declare pas" {
  STUB_ADMINS='[{"login":"le-siege","is_admin":true,"active":true},{"login":"captain","is_admin":true,"active":true}]' \
    STUB_MEMBRES='[]' apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  grep -qx "CURL:PUT /api/v1/teams/9/members/le-siege" "$CALLS" || { grep '^CURL:' "$CALLS"; return 1; }
  grep -qx "CURL:PUT /api/v1/teams/9/members/captain" "$CALLS"
  [[ "$output" == *"admins += le-siege (site-admin de la forge)"* ]]
  [[ "$output" == *"admins += captain (site-admin de la forge)"* ]]
}

@test "apply : un membre qui n'est PLUS site-admin en SORT — sinon il approuverait encore" {
  STUB_ADMINS='[{"login":"le-siege","is_admin":true,"active":true}]' \
    STUB_MEMBRES='[{"login":"le-siege"},{"login":"ancien"}]' apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }

  grep -qx "CURL:DELETE /api/v1/teams/9/members/ancien" "$CALLS" || { grep '^CURL:' "$CALLS"; return 1; }
  [[ "$output" == *"admins -= ancien (n'est plus site-admin)"* ]]
  # celui qui est toujours admin n'est ni ajoute ni retire
  refute grep -q "members/le-siege" "$CALLS"
}

@test "apply : un compte admin mais DESACTIVE n'entre pas — il ne signerait rien" {
  STUB_ADMINS='[{"login":"le-siege","is_admin":true,"active":true},{"login":"dormant","is_admin":true,"active":false}]' \
    STUB_MEMBRES='[]' apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute grep -q "members/dormant" "$CALLS"
  grep -qx "CURL:PUT /api/v1/teams/9/members/le-siege" "$CALLS"
}

# Gitea plafonne `limit` (MAX_RESPONSE_ITEMS) : un admin absent d'une liste partielle serait RETIRE
# de la team. Les deux listes se lisent en entier, ou la derivation refuse.
@test "apply : les site-admins des pages 1 ET 2 restent approbateurs — la liste se lit en entier et s'accumule" {
  STUB_ADMINS='[{"login":"le-siege","is_admin":true,"active":true}]' \
    STUB_PAGE2_ADMINS='[{"login":"captain","is_admin":true,"active":true}]' \
    STUB_MEMBRES='[{"login":"le-siege"},{"login":"captain"}]' apply
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "CURL:GET /api/v1/admin/users?page=3&limit=50" "$CALLS"
  refute grep -q "^CURL:DELETE" "$CALLS"
  refute grep -q "^CURL:PUT .*/members/" "$CALLS"
}

@test "apply : une page ILLISIBLE des COMPTES est un refus NOMME — aucune composition derivee d'une liste partielle" {
  STUB_MEMBRES='[{"login":"le-siege"},{"login":"ancien"}]' STUB_PAGE2_CASSEE=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"les comptes de la forge (/api/v1/admin/users) n'ont pas pu etre lus en entier"* ]] || { echo "$output"; return 1; }
  refute grep -q "^CURL:DELETE" "$CALLS"
}

@test "apply : une page ILLISIBLE des MEMBRES de la team est un refus NOMME — personne n'est retire" {
  STUB_MEMBRES='[{"login":"le-siege"},{"login":"ancien"}]' STUB_MEMBRES_PAGE2_CASSEE=1 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"les membres de la team « admins » n'ont pas pu etre lus en entier"* ]] || { echo "$output"; return 1; }
  refute grep -q "^CURL:DELETE" "$CALLS"
}

# all_pages, seule : sa sortie est une donnee, sans recette ni tofu autour.
pages_with() { # pages_with <corps de hcurl()> [projection] — source le geste, joue all_pages
  run bash -c "
    source '$SCRIPT'
    hcurl() { echo \"\${@: -1}\" >> '$BATS_TEST_TMPDIR/hcurl.log'; $1; }
    all_pages jeton /admin/users '${2:-{id, login\}}'"
}

@test "all_pages : plusieurs centaines de comptes s'accumulent — l'accumulateur ne passe pas par argv" {
  # ~700 octets par compte, 8 pages de 50 : bien au-dela des 128 Kio qu'un argument de commande admet
  local d="$BATS_TEST_TMPDIR/pages" p; mkdir -p "$d"
  for p in 1 2 3 4 5 6 7 8; do
    jq -cn --argjson p "$p" --arg pad "$(printf '%0600d' 0)" \
      '[range(50) | {id: (($p - 1) * 50 + .), login: "u\(($p - 1) * 50 + .)", is_admin: false, active: true, pad: $pad}]' \
      > "$d/$p.json"
  done
  # projection IDENTITE : l'accumulateur garde les ~280 Ko, c'est ce qu'on veut faire passer
  pages_with 'u="${@: -1}"; p="${u##*page=}"; p="${p%%&*}"; [ -f "'"$d"'/$p.json" ] && cat "'"$d"'/$p.json" || echo "[]"' '.'
  [ "$status" -eq 0 ]
  [ "${#output}" -gt 200000 ]
  [ "$(jq 'length' <<<"$output")" -eq 400 ]
}

@test "all_pages : un champ VOLATIL (last_login) qui change entre les deux lectures ne refuse pas — on compare la projection" {
  pages_with 'n=$(grep -c "page=1&" "'"$BATS_TEST_TMPDIR"'/hcurl.log")
              case "$*" in *"page=1&"*) echo "[{\"id\":1,\"login\":\"a\",\"last_login\":\"t$n\"}]" ;; *) echo "[]" ;; esac'
  [ "$status" -eq 0 ]
  [ "$output" = '[{"id":1,"login":"a"}]' ]
}

@test "all_pages : un corps que jq lit comme PLUSIEURS valeurs est un refus, jamais une fin de liste" {
  pages_with 'case "$*" in *"page=1&"*) echo "[{\"id\":1,\"login\":\"a\"}]" ;;
              *"page=2&"*) echo "[] [{\"id\":2,\"login\":\"b\"}]" ;; *) echo "[]" ;; esac'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "all_pages : une liste qui CHANGE entre les deux lectures est refusee — les pages ne sont pas un instantane" {
  pages_with 'n=$(grep -c "page=1&" "'"$BATS_TEST_TMPDIR"'/hcurl.log")
              case "$*" in *"page=1&"*) [ "$n" -le 1 ] && echo "[{\"login\":\"a\"}]" || echo "[{\"login\":\"a\"},{\"login\":\"b\"}]" ;;
              *) echo "[]" ;; esac'
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "all_pages : une route qui ignore la pagination (meme page a chaque fois) est refusee a la 2e page" {
  pages_with 'echo "[{\"login\":\"a\"}]"'
  [ "$status" -eq 1 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/hcurl.log")" -eq 2 ]
}

@test "apply : une forge SANS aucun site-admin actif est un refus NOMME — la protection serait un piege" {
  STUB_ADMINS='[]' apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la forge ne nomme AUCUN site-admin actif"* ]] || { echo "$output"; return 1; }
}

@test "apply : la team ABSENTE de la forge est un refus qui renvoie a la recette" {
  STUB_TEAMS='[{"id":9,"name":"humans"}]' apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"la team « admins » n'est pas sur la forge"* ]] || { echo "$output"; return 1; }
}

@test "apply : une ecriture de team REFUSEE est un refus NOMME — l'approbateur ne signerait pas" {
  STUB_MEMBRES='[]' STUB_TEAM_ECRITURE=403 apply
  [ "$status" -eq 1 ]
  [[ "$output" == *"est site-admin et n'entre pas dans la team « admins » (HTTP 403)"* ]] || { echo "$output"; return 1; }
}
