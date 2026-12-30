#!/usr/bin/env bats
# bats tests for forge.d/tokens.sh — la sonde de l'org des sas de contribution
#
# La recette pose l'org (`forge-recipe/instance/sas.tf`), PRIVÉE et tenue par l'architecte. Cette
# sonde dit si elle est là, et si elle est encore privée : un sas visible montre une contribution
# avant que le capitaine l'approuve.
#
# LE CŒUR DU FICHIER : la sonde lit sous le JETON MASTER. Une org privée rend 404 à un non-membre
# comme à une org absente — mesuré le 2026-11-15 sur Gitea 1.26.1 : `system_starfleet`, hors de
# l'org, lit 404 ; le site-admin, hors de ses teams, lit 200. Sondée au jeton système, une org
# parfaitement posée serait déclarée ABSENTE à chaque boot. Le stub ci-dessous rend donc 404 à tout
# appel qui ne porte pas le jeton master.
#
# ON EXECUTE LE MODULE, on ne le source pas : patron des autres témoins de `forge.d/tokens.sh`.

load ../../support/refute

setup() {
  MODULE="$BATS_TEST_DIRNAME/../../../services/forge.d/tokens.sh"
  [ -f "$MODULE" ]

  BIN="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$BIN" "$BATS_TEST_TMPDIR/tokens"

  export LCARS_MODULE_PROTOCOL="$BATS_TEST_DIRNAME/../../../services/lib/module-protocol.sh"
  export LCARS_MODULE_TAG=63-forge-tokens
  printf '%s\n' '#!/usr/bin/env bash' '[[ "$1" == tool ]] && shift' '[[ "$1" == roles-tfvars ]] && echo "{\"org\":\"fleet\",\"roles\":[\"fleet_engineer\"],\"system_roles\":[\"system_architect\"]}"' 'exit 0' > "$BIN/lcars"
  chmod +x "$BIN/lcars"; export LCARS_CLI="$BIN/lcars"
  export FORGE_BASE_URL="http://forge.test"
  export LCARS_LOGIN=""
  export LCARS_PRIVATE_DIR="$BATS_TEST_TMPDIR/tokens"
  export LCARS_CATALOGUES_DIR="$BATS_TEST_TMPDIR/nocat"
  export LCARS_MASTER_TOKEN_FILE="$BATS_TEST_TMPDIR/tokens/master"
  printf 'MASTERTOK' > "$LCARS_MASTER_TOKEN_FILE"
  printf 'SYSTOK' > "$LCARS_PRIVATE_DIR/system_starfleet.gitea_token"
  export CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"
  unset LCARS_SAS_ORG
  export PATH="$BIN:$PATH"
}

# stub_curl <code rendu au jeton master> [corps] — l'org n'est lisible qu'au jeton master ; tout
# autre lecteur reçoit 404, comme un non-membre d'une org privée. Les comptes existent (la sonde de
# l'org vient après celle des comptes dans `apply`), le reste n'existe pas.
stub_curl() {
  cat > "$BIN/curl" <<EOF
#!/usr/bin/env bash
# la config ne se lit sur stdin que si l'appel le demande (-K -) : lire un stdin herite bloquerait
cfg=""; url=""; fmt=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -K) [[ "\$2" != - ]] || cfg="\$(cat)"; shift 2 ;;
    -w) fmt="\$2"; shift 2 ;; -m|-o) shift 2 ;; http*) url="\$1"; shift ;; *) shift ;;
  esac
done
case "\$url" in
  */api/v1/version) printf '{"version":"1.26.1"}'; exit 0 ;;
  */api/v1/users/*) exit 0 ;;
  */api/v1/orgs/*)
    echo "ORG:\${url##*/orgs/} \$([[ "\$cfg" == *'token MASTERTOK'* ]] && echo master || echo autre)" >> "$CALLS"
    if [[ "\$cfg" == *'token MASTERTOK'* ]]; then body='${2:-}'; code='$1'; else body=''; code=404; fi
    printf '%s' "\$body"
    [[ -z "\$fmt" ]] || printf '\n%s' "\$code"
    exit 0 ;;
esac
exit 22
EOF
  chmod +x "$BIN/curl"
}

@test "org présente et PRIVÉE, lue sous le jeton master -> OK" {
  stub_curl 200 '{"name":"lcars-sas","visibility":"private"}'
  run bash "$MODULE" check
  [[ "$output" == *"OK    63-forge-tokens: org des sas lcars-sas présente, privée"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"org des sas lcars-sas ABSENTE"* ]]
  # ⚠ LE TÉMOIN QUI DISCRIMINE : la seule lecture de l'org porte le jeton master. Sous un autre jeton,
  # le stub rend 404 — et la sonde déclarerait absente une org posée.
  grep -qx "ORG:lcars-sas master" "$CALLS" || { cat "$CALLS"; return 1; }
  refute grep -q "^ORG:lcars-sas autre" "$CALLS"
}

@test "org ABSENTE -> DRIFT qui nomme la conséquence et le geste qui la pose" {
  stub_curl 404
  run bash "$MODULE" check
  [ "$status" -ne 0 ]
  [[ "$output" == *"DRIFT 63-forge-tokens: org des sas lcars-sas ABSENTE"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"aucune contribution ne peut passer par son sas"* ]]
  [[ "$output" == *"deploy/workstation up"* ]]
  [[ "$output" == *"deploy/container forge-apply"* ]]
}

@test "org devenue PUBLIQUE -> DRIFT : la décision est privée, la recette la remet" {
  stub_curl 200 '{"name":"lcars-sas","visibility":"public"}'
  run bash "$MODULE" check
  [[ "$output" == *"DRIFT 63-forge-tokens: org des sas lcars-sas en « public » — elle doit être PRIVÉE"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"présente, privée"* ]]
}

@test "visibilité ILLISIBLE -> on ne conclut pas qu'elle est privée" {
  stub_curl 200 '{"name":"lcars-sas"}'
  run bash "$MODULE" check
  [[ "$output" == *"WARN  63-forge-tokens: org des sas lcars-sas présente, visibilité illisible"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"présente, privée"* ]]
}

@test "forge qui ne dit ni 200 ni 404 -> rien n'est conclu, ni présente ni absente" {
  stub_curl 500
  run bash "$MODULE" check
  [[ "$output" == *"WARN  63-forge-tokens: org des sas lcars-sas non sondable (HTTP 500) — rien n'est conclu"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"ABSENTE"* ]]
  [[ "$output" != *"présente, privée"* ]]
}

@test "jeton master ABSENT -> non sondable, et aucune lecture sous un autre jeton" {
  # le jeton système lirait 404 sur une org privée dont il n'est pas membre : on ne lui demande rien
  rm -f "$LCARS_MASTER_TOKEN_FILE"
  stub_curl 200 '{"visibility":"private"}'
  run bash "$MODULE" check
  [[ "$output" == *"WARN  63-forge-tokens: org des sas lcars-sas non sondable (jeton master absent"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"ABSENTE"* ]]
  refute grep -q "^ORG:lcars-sas " "$CALLS"
}

@test "le nom sondé est le FAIT LCARS_SAS_ORG, pas un littéral du geste" {
  stub_curl 200 '{"visibility":"private"}'
  LCARS_SAS_ORG=sas-ailleurs run bash "$MODULE" check
  [[ "$output" == *"org des sas sas-ailleurs présente, privée"* ]] || { echo "$output"; return 1; }
  grep -qx "ORG:sas-ailleurs master" "$CALLS"
}

@test "l'APPLY la joue aussi — le boot ne joue jamais le check" {
  stub_curl 404
  run bash "$MODULE" apply
  [[ "$output" == *"DRIFT 63-forge-tokens: org des sas lcars-sas ABSENTE"* ]] || { echo "$output"; return 1; }
}
