#!/usr/bin/env bats
# bats tests for forge.d/deck-oidc.sh — les entrees APPRISES survivent au geste rejoue
#
# CE QUE CES TEMOINS TIENNENT. Le deck fait enregistrer par le service d'autorite l'adresse privee
# par laquelle un navigateur est arrive ; le service la tient dans son fichier
# (`LCARS_DECK_ENTRANCES_FILE`). Ce geste est rejoue au provisioning et a CHAQUE boot du conteneur :
# s'il ne connaissait que les entrees declarees, il verrait les apprises comme une derive et
# reposerait le client sans elles — chaque humain du LAN referait sa premiere connexion, et le
# secret appris serait perdu avec le client.
#
# Meme doublure que deck-oidc.bats : `curl` en tete de PATH, et ce qui est mesure est la decision du
# module (ce qu'il DELETE, ce qu'il POST, ce qu'il ecrit).

load ../../support/refute

setup() {
  SUT="$BATS_TEST_DIRNAME/../../../services/forge.d/deck-oidc.sh"
  [ -f "$SUT" ]
  BIN="$BATS_TEST_TMPDIR/bin"; mkdir -p "$BIN"
  export PATH="$BIN:$PATH"
  export APPS_JSON="$BATS_TEST_TMPDIR/apps.json"
  export TRACE="$BATS_TEST_TMPDIR/trace"
  export POSTED="$BATS_TEST_TMPDIR/posted"
  : > "$TRACE"

  cat > "$BIN/curl" <<'SH'
#!/usr/bin/env bash
url="${@: -1}"
case "$url" in */api/v1/version) exit 0 ;; esac
method=GET; prev=""; body=""
for a in "$@"; do [[ "$prev" == "-X" ]] && method="$a"; [[ "$prev" == "-d" ]] && body="$a"; prev="$a"; done
printf '%s %s\n' "$method" "$url" >> "$TRACE"
case "$method" in
  GET)    cat "$APPS_JSON" ;;
  DELETE) echo '{}' ;;
  POST)   printf '%s\n' "$body" > "$POSTED"; echo '{"client_id":"NEWCID","client_secret":"NEWSECRET"}' ;;
esac
SH
  chmod +x "$BIN/curl"

  export LCARS_MODULE_PROTOCOL="$BATS_TEST_DIRNAME/../../../services/lib/module-protocol.sh"
  export LCARS_MODULE_TAG=66-deck-oidc
  export LCARS_PRIVATE_DIR="$BATS_TEST_TMPDIR/tokens"; mkdir -p "$LCARS_PRIVATE_DIR"
  echo "tok" > "$LCARS_PRIVATE_DIR/system_starfleet.gitea_token"
  export FORGE_BASE_URL="http://forge.test"
  export FORGE_PUBLIC_URL="http://10.0.0.5:21000"
  export LCARS_LANDING_PORT=20999
  export LCARS_DECK_OIDC_FILE="$BATS_TEST_TMPDIR/etc/deck-oidc.json"
  # le bind epingle, pour la meme raison que deck-oidc.bats : sans lui, le temoin mesure le reseau
  export LCARS_DECK_BIND=127.0.0.1
  export LCARS_DECK_ORIGINS="http://10.0.0.5:20999"
  export LCARS_DECK_ENTRANCES_FILE="$BATS_TEST_TMPDIR/var/deck/entrances.json"
  mkdir -p "$BATS_TEST_TMPDIR/etc" "$BATS_TEST_TMPDIR/var/deck"
  printf '{"client_id":"CID","public_url":"%s","internal_url":"%s"}\n' \
    "$FORGE_PUBLIC_URL" "$FORGE_BASE_URL" > "$LCARS_DECK_OIDC_FILE"
  chmod 0640 "$LCARS_DECK_OIDC_FILE"
  # le groupe attendu est celui que porte ce fichier : le module le compare des que le groupe existe, et
  # lcars-system n'existe que la ou LCARS est installe
  LCARS_SYSTEM_GROUP="$(stat -c '%G' "$LCARS_DECK_OIDC_FILE")"
  export LCARS_SYSTEM_GROUP
}

DECLARED=(http://127.0.0.1:20999/auth/callback http://localhost:20999/auth/callback http://10.0.0.5:20999/auth/callback)
LEARNED=(http://192.168.7.20/auth/callback "http://[fd12:3456::7]:8443/auth/callback" http://10.1.2.3:8080/auth/callback)

apps_with() { # apps_with <uris...>
  local j="" u
  for u in "$@"; do j="$j\"$u\","; done
  printf '[{"id":7,"name":"lcars-deck","client_id":"CID","redirect_uris":[%s]}]\n' "${j%,}" > "$APPS_JSON"
}

learned() { # learned <uris...> — le fichier tel que le service d'autorite l'ecrit
  local j="" u
  for u in "$@"; do j="$j\"$u\","; done
  printf '{"client_id":"CID","client_secret":"APPRIS","entrances":[%s]}\n' "${j%,}" > "$LCARS_DECK_ENTRANCES_FILE"
}

@test "apply : declarees + apprises deja enregistrees = AUCUN geste" {
  learned "${LEARNED[@]}"
  apps_with "${DECLARED[@]}" "${LEARNED[@]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"déjà posé et vivant"* ]]
  refute grep -q "DELETE" "$TRACE"
  refute grep -q "POST" "$TRACE"
}

@test "apply : temoin du temoin — sans le fichier des apprises, la meme forge serait une DERIVE" {
  apps_with "${DECLARED[@]}" "${LEARNED[@]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  grep -q "DELETE http://forge.test/api/v1/user/applications/oauth2/7" "$TRACE"
}

@test "check : les apprises enregistrees ne sont pas une derive" {
  learned "${LEARNED[@]}"
  apps_with "${LEARNED[@]}" "${DECLARED[@]}"
  run bash "$SUT" check
  [ "$status" -eq 0 ]
  [[ "$output" == *"posé et connu de la forge"* ]]
}

@test "apply : une liste declaree qui change repose le client AVEC les apprises" {
  learned "${LEARNED[@]}"
  apps_with "${DECLARED[@]}" "${LEARNED[@]}"
  export LCARS_DECK_ORIGINS="http://10.0.0.5:20999,http://poste:20999"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  grep -q "DELETE http://forge.test/api/v1/user/applications/oauth2/7" "$TRACE"
  local u
  for u in "${LEARNED[@]}" "http://poste:20999/auth/callback"; do
    jq -e --arg u "$u" '.redirect_uris | index($u)' "$POSTED" >/dev/null || { echo "POST sans $u"; return 1; }
    jq -e --arg u "$u" '.redirect_uris | index($u)' "$LCARS_DECK_OIDC_FILE" >/dev/null || { echo "fichier sans $u"; return 1; }
  done
  [ "$(jq -r '.confidential_client' "$POSTED")" = true ]
}

@test "apply : une apprise absente de la forge est reposee" {
  learned "${LEARNED[@]}"
  apps_with "${DECLARED[@]}" "${LEARNED[0]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  grep -q "POST http://forge.test/api/v1/user/applications/oauth2" "$TRACE"
  jq -e --arg u "${LEARNED[2]}" '.redirect_uris | index($u)' "$POSTED" >/dev/null
}

@test "le fichier ecrit par un compte moins privilegie ne passe que des retours du deck" {
  # Une chaine avec un espace couperait la liste en deux retours ; une autre forme n'est pas une
  # entree du deck. Ni l'une ni l'autre ne monte sur la forge.
  printf '%s\n' '{"entrances":["http://10.0.0.9 http://evil/auth/callback","https://10.0.0.8/auth/callback","http://10.0.0.7/x","http://10.0.0.6/auth/callback",42]}' \
    > "$LCARS_DECK_ENTRANCES_FILE"
  apps_with "${DECLARED[@]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  [ "$(jq -r '.redirect_uris | join(" ")' "$POSTED")" = "${DECLARED[*]} http://10.0.0.6/auth/callback" ]
}

@test "au plus 32 apprises sont gardees, les plus recentes" {
  local all=() i
  for i in $(seq 1 40); do all+=("http://10.40.0.$i/auth/callback"); done
  learned "${all[@]}"
  apps_with "${DECLARED[@]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  [ "$(jq '.redirect_uris | length' "$POSTED")" -eq 35 ]
  refute jq -e '.redirect_uris | index("http://10.40.0.8/auth/callback")' "$POSTED"
  jq -e '.redirect_uris | index("http://10.40.0.9/auth/callback")' "$POSTED" >/dev/null
}

@test "un fichier d'apprises absent ou illisible ne change rien a la liste declaree" {
  printf 'pas du json\n' > "$LCARS_DECK_ENTRANCES_FILE"
  apps_with "${DECLARED[@]}"
  run bash "$SUT" apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"déjà posé et vivant"* ]]
  rm -f "$LCARS_DECK_ENTRANCES_FILE"
  run bash "$SUT" check
  [ "$status" -eq 0 ]
}
