#!/usr/bin/env bats
# témoin de .gitea/ci/gates.sh — les deps du runtime, venues du réseau, se retentent avant les portes
#
# Le script est copié dans un arbre jetable : il calcule sa racine depuis son propre chemin. mix, sleep
# et id sont des doublures qui journalisent ; deploy/gate.sh aussi. Ce que gates.sh lit de prepare.sh
# (LCARS_CI_DEPS_LIEES, LCARS_CI_BILAN) est retiré de l'environnement hérité — le job qui lance ces
# témoins le pose — et chaque témoin le pose lui-même.

setup() {
  GATES_SRC="$BATS_TEST_DIRNAME/../../../.gitea/ci/gates.sh"
  [ -f "$GATES_SRC" ]
  ARBRE="$BATS_TEST_TMPDIR/arbre"
  DOUBLES="$BATS_TEST_TMPDIR/doubles"
  JOURNAL="$BATS_TEST_TMPDIR/journal"
  mkdir -p "$ARBRE/.gitea/ci" "$ARBRE/runtime" "$ARBRE/deploy" "$DOUBLES"
  cp "$GATES_SRC" "$ARBRE/.gitea/ci/gates.sh"
  : > "$JOURNAL"
  printf '#!/usr/bin/env bash\nprintf "deploy-gate\\n" >> "$JOURNAL"\n' > "$ARBRE/deploy/gate.sh"
  chmod +x "$ARBRE/deploy/gate.sh"
  # mix : `PANNE=<sous-commande>` la fait échouer à ses `PANNE_FOIS` premiers appels (à tous, sans le
  # nombre), avec le message de hex ; `HORS_LIGNE_REFUSE` fait échouer la vérification hors ligne
  # (`deps.loadpaths`) ; le délai hex vu par mix est journalisé
  cat > "$DOUBLES/mix" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' mix "$PWD" "$*" "${HEX_HTTP_TIMEOUT:-}" >> "$JOURNAL"
if [[ -n "${HORS_LIGNE_REFUSE:-}" && "$1" == deps.loadpaths ]]; then exit 1; fi
if [[ -n "${PANNE:-}" && "$1" == "$PANNE" ]] &&
   (( $(grep -c "^mix|[^|]*|$PANNE[ |]" "$JOURNAL") <= ${PANNE_FOIS:-999} )); then
  echo "Request failed (:timeout)"
  exit 1
fi
exit 0
EOF
  chmod +x "$DOUBLES/mix"
  printf '#!/usr/bin/env bash\nprintf "sleep|%%s\\n" "$*" >> "$JOURNAL"\n' > "$DOUBLES/sleep"
  printf '#!/usr/bin/env bash\necho 1000\n' > "$DOUBLES/id"
  chmod +x "$DOUBLES/sleep" "$DOUBLES/id"
}

gates() {
  run env -u PANNE -u PANNE_FOIS -u HORS_LIGNE_REFUSE -u HEX_HTTP_TIMEOUT -u LCARS_CI_DEPS_LIEES -u LCARS_CI_BILAN -u MIX_HOME \
    JOURNAL="$JOURNAL" PATH="$DOUBLES:$PATH" "$@" \
    bash "$ARBRE/.gitea/ci/gates.sh" deploy
}

@test "des deps qui reviennent à la tentative suivante : la porte joue, verte, avec un délai hex long" {
  gates PANNE=deps.get PANNE_FOIS=1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get|" "$JOURNAL")" -eq 2 ]
  grep -qxF "sleep|15" "$JOURNAL"
  grep -qxF deploy-gate "$JOURNAL"
  grep -qxF "mix|$ARBRE/runtime|deps.get|120" "$JOURNAL"
}

@test "des deps en échec à chaque tentative : trois essais, rouge, et aucune porte jouée" {
  gates PANNE=deps.get
  [ "$status" -ne 0 ]
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get|" "$JOURNAL")" -eq 3 ]
  [ "$(grep -c '^sleep|' "$JOURNAL")" -eq 2 ]
  refute_porte
  [[ "$output" == *"3 tentatives"* ]]
}

@test "local.hex en échec se retente aussi, et un délai hex posé par l'appelant est gardé" {
  gates PANNE=local.hex PANNE_FOIS=2 HEX_HTTP_TIMEOUT=300
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c "^mix|$ARBRE/runtime|local.hex " "$JOURNAL")" -eq 3 ]
  grep -qxF "mix|$ARBRE/runtime|deps.get|300" "$JOURNAL"
  grep -qxF deploy-gate "$JOURNAL"
}

@test "des deps posées depuis le cache et vérifiées par prepare.sh : aucun appel au registre, la porte joue" {
  gates LCARS_CI_DEPS_LIEES=1 PANNE=deps.get
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q "^mix|$ARBRE/runtime|deps.loadpaths --no-compile|" "$JOURNAL"
  [ "$(grep -c "^mix|[^|]*|deps.get" "$JOURNAL")" -eq 0 ]
  [ "$(grep -c "^mix|[^|]*|local\." "$JOURNAL")" -eq 0 ]
  grep -qxF deploy-gate "$JOURNAL"
}

@test "le même fait, mais des deps que mix refuse hors ligne : retour au registre, avec ses tentatives" {
  gates LCARS_CI_DEPS_LIEES=1 PANNE=deps.loadpaths PANNE_FOIS=1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get|" "$JOURNAL")" -eq 1 ]
  grep -qxF deploy-gate "$JOURNAL"
}

@test "le fait posé, mix qui refuse, et le registre injoignable : trois tentatives, rouge, aucune porte jouée" {
  gates LCARS_CI_DEPS_LIEES=1 PANNE=deps.get PANNE_FOIS=999 HORS_LIGNE_REFUSE=1
  [ "$status" -ne 0 ]
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get|" "$JOURNAL")" -eq 3 ]
  refute_porte
}

@test "le bilan du job : la porte dit si elle a interrogé le registre hex" {
  BILAN="$BATS_TEST_TMPDIR/bilan"
  mkdir -p "$BILAN" && : >"$BILAN/portes"
  gates LCARS_CI_BILAN="$BILAN" LCARS_CI_DEPS_LIEES=1
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$BILAN/portes")" = "registre hex|non interrogé|porte deploy" ]
  : >"$BILAN/portes"
  gates LCARS_CI_BILAN="$BILAN"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$(cat "$BILAN/portes")" == "registre hex|interrogé (repli"*"|porte deploy" ]]
}

refute_porte() { ! grep -qxF deploy-gate "$JOURNAL"; }
