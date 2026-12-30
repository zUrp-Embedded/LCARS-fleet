#!/usr/bin/env bats
# témoin de .gitea/ci/suite.sh — la règle des exécutants, les deux formes de liste, et les refus
#
# Le script est copié dans un arbre jetable : il calcule sa racine depuis son propre chemin, et ses
# exécutants (mix, bats, python3) sont des doublures qui journalisent « nom|répertoire|arguments ».
# `id` est doublé aussi : le refus de root se mesure sans être root.

setup() {
  SUITE_SRC="$BATS_TEST_DIRNAME/../../../.gitea/ci/suite.sh"
  [ -f "$SUITE_SRC" ]
  ARBRE="$BATS_TEST_TMPDIR/arbre"
  DOUBLES="$BATS_TEST_TMPDIR/doubles"
  JOURNAL="$BATS_TEST_TMPDIR/journal"
  mkdir -p "$ARBRE/.gitea/ci" "$ARBRE/runtime/test/fleet" "$ARBRE/runtime/test/support" \
    "$ARBRE/runtime/test/services" "$ARBRE/runtime/vendor/token_saver/lcars_tests" \
    "$ARBRE/deploy/tests" "$DOUBLES"
  cp "$SUITE_SRC" "$ARBRE/.gitea/ci/suite.sh"
  : > "$JOURNAL"
  touch "$ARBRE/runtime/test/fleet/a_test.exs" "$ARBRE/runtime/test/support/double.ex" \
    "$ARBRE/runtime/test/services/b_test.py" "$ARBRE/runtime/vendor/token_saver/lcars_tests/test_c.py" \
    "$ARBRE/deploy/tests/d.bats" "$ARBRE/.gitea/ci/prepare.sh"

  # Une doublure par exécutant. `ROUGE_<nom>` la fait sortir avec ce code.
  for nom in bats python3; do
    cat > "$DOUBLES/$nom" <<EOF
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$nom" "\$PWD" "\$*" >> "\$JOURNAL"
code="\${ROUGE_$nom:-0}"
exit "\$code"
EOF
    chmod +x "$DOUBLES/$nom"
  done
  # mix : `ROUGE_mix` ne vaut que pour `mix test`, la préparation reste verte — sauf
  # `PANNE=<sous-commande>` (local.hex, local.rebar, deps.get), qui la fait échouer à ses
  # `PANNE_FOIS` premiers appels (à tous, sans le nombre), avec le message de hex.
  cat > "$DOUBLES/mix" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s|%s\n' mix "$PWD" "$*" >> "$JOURNAL"
if [[ "$1" == test ]]; then exit "${ROUGE_mix:-0}"; fi
if [[ -n "${PANNE:-}" && "$1" == "$PANNE" ]] &&
   (( $(grep -c "^mix|[^|]*|$PANNE" "$JOURNAL") <= ${PANNE_FOIS:-999} )); then
  echo "Failed to fetch record for jose from registry"
  echo ":timeout"
  exit 1
fi
exit 0
EOF
  chmod +x "$DOUBLES/mix"
  # sleep journalise et rend la main : les pauses entre tentatives se comptent sans s'attendre.
  printf '#!/usr/bin/env bash\nprintf "sleep|%%s\\n" "$*" >> "$JOURNAL"\n' > "$DOUBLES/sleep"
  chmod +x "$DOUBLES/sleep"
  printf '#!/usr/bin/env bash\necho "${ID_U:-1000}"\n' > "$DOUBLES/id"
  chmod +x "$DOUBLES/id"
  printf '#!/usr/bin/env bash\nprintf "gates|%%s\\n" "$*" >> "$JOURNAL"\n' > "$ARBRE/.gitea/ci/gates.sh"
}

# Hermétique : ce que suite.sh lit de son environnement (LCARS_SUITE_FILES) et les réglages des
# doublures sont retirés de l'environnement hérité — la sonde de pertinence lance ces témoins avec
# LCARS_SUITE_FILES posée, et le témoin « sans liste » y voyait sa liste à elle. Un témoin les pose
# lui-même, en arguments de suite.
suite() {
  run env -u LCARS_SUITE_FILES -u ROUGE_bats -u ROUGE_python3 -u ROUGE_mix -u PANNE -u PANNE_FOIS -u ID_U \
    JOURNAL="$JOURNAL" PATH="$DOUBLES:$PATH" "$@" bash "$ARBRE/.gitea/ci/suite.sh" "${ARGS[@]}"
}

@test "--select garde les quatre formes de test et écarte support, fixtures et scripts" {
  ARGS=(--select runtime/test/fleet/a_test.exs runtime/test/support/double.ex deploy/tests/d.bats
    runtime/test/services/b_test.py .gitea/ci/prepare.sh runtime/vendor/token_saver/lcars_tests/test_c.py
    runtime/test/fixtures/x.json)
  suite
  [ "$status" -eq 0 ]
  [ "$output" = "runtime/test/fleet/a_test.exs
deploy/tests/d.bats
runtime/test/services/b_test.py
runtime/vendor/token_saver/lcars_tests/test_c.py" ]
  [ ! -s "$JOURNAL" ]
}

@test "des fichiers en arguments : chacun joué par son exécutant, depuis son répertoire" {
  ARGS=(runtime/test/fleet/a_test.exs deploy/tests/d.bats runtime/test/services/b_test.py
    runtime/vendor/token_saver/lcars_tests/test_c.py)
  suite
  [ "$status" -eq 0 ]
  grep -qxF "mix|$ARBRE/runtime|deps.get" "$JOURNAL"
  grep -qxF "mix|$ARBRE/runtime|test test/fleet/a_test.exs" "$JOURNAL"
  grep -qxF "bats|$PWD|$ARBRE/deploy/tests/d.bats" "$JOURNAL"
  grep -qxF "python3|$PWD|$ARBRE/runtime/test/services/b_test.py" "$JOURNAL"
  grep -qxF "python3|$ARBRE/runtime/vendor/token_saver|-m pytest lcars_tests/test_c.py -q -p no:cacheprovider -o addopts=" "$JOURNAL"
  [ "$(grep -c '^gates|' "$JOURNAL")" -eq 0 ]
}

@test "la liste par LCARS_SUITE_FILES, blancs et retours à la ligne mêlés, vaut la liste en arguments" {
  ARGS=()
  suite LCARS_SUITE_FILES="runtime/test/fleet/a_test.exs
deploy/tests/d.bats   runtime/test/services/b_test.py"
  [ "$status" -eq 0 ]
  grep -qxF "mix|$ARBRE/runtime|test test/fleet/a_test.exs" "$JOURNAL"
  grep -qxF "bats|$PWD|$ARBRE/deploy/tests/d.bats" "$JOURNAL"
  grep -qxF "python3|$PWD|$ARBRE/runtime/test/services/b_test.py" "$JOURNAL"
}

@test "sans liste, ce sont les portes de la CI : gates.sh, et rien d'autre" {
  ARGS=()
  suite
  [ "$status" -eq 0 ]
  [ "$(cat "$JOURNAL")" = "gates|" ]
}

@test "une LCARS_SUITE_FILES héritée de qui lance les témoins ne devient pas leur liste" {
  ARGS=()
  LCARS_SUITE_FILES="runtime/test/fleet/a_test.exs" ROUGE_mix=3 suite
  [ "$status" -eq 0 ]
  [ "$(cat "$JOURNAL")" = "gates|" ]
}

@test "un fichier qui n'est pas un test est refusé en 2, avant que rien ne joue" {
  ARGS=(runtime/test/fleet/a_test.exs runtime/test/support/double.ex)
  suite
  [ "$status" -eq 2 ]
  [[ "$output" == *"runtime/test/support/double.ex"* ]]
  [ ! -s "$JOURNAL" ]
}

@test "un fichier absent de l'arbre est refusé en 2" {
  ARGS=(runtime/test/fleet/absent_test.exs)
  suite
  [ "$status" -eq 2 ]
  [ ! -s "$JOURNAL" ]
}

@test "en root, la suite réduite refuse de jouer" {
  ARGS=(runtime/test/fleet/a_test.exs)
  suite ID_U=0
  [ "$status" -eq 1 ]
  [[ "$output" == *"sans privilège"* ]]
  [ ! -s "$JOURNAL" ]
}

@test "le premier exécutant rouge arrête la suite, avec son code" {
  ARGS=(runtime/test/fleet/a_test.exs deploy/tests/d.bats)
  suite ROUGE_bats=0 ROUGE_mix=3
  [ "$status" -eq 3 ]
  grep -qxF "mix|$ARBRE/runtime|test test/fleet/a_test.exs" "$JOURNAL"
  [ "$(grep -c '^bats|' "$JOURNAL")" -eq 0 ]
}

@test "un prérequis qui échoue à chaque tentative : 75, aucun test joué, la fin de son journal citée" {
  ARGS=(runtime/test/fleet/a_test.exs deploy/tests/d.bats)
  suite PANNE=deps.get
  [ "$status" -eq 75 ]
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get$" "$JOURNAL")" -eq 3 ]
  [ "$(grep -c '^sleep|' "$JOURNAL")" -eq 2 ]
  [ "$(grep -c '^mix|.*|test ' "$JOURNAL")" -eq 0 ]
  [ "$(grep -c '^bats|' "$JOURNAL")" -eq 0 ]
  [[ "$output" == *"PRÉREQUIS INDISPONIBLE"* ]]
  [[ "$output" == *"  | Failed to fetch record for jose from registry"* ]]
}

@test "local.hex ou local.rebar en échec : le même signal, pas un rouge ordinaire" {
  ARGS=(runtime/test/fleet/a_test.exs)
  for etape in local.hex local.rebar; do
    : > "$JOURNAL"
    suite PANNE="$etape"
    [ "$status" -eq 75 ]
    [ "$(grep -c '^mix|.*|test ' "$JOURNAL")" -eq 0 ]
  done
}

@test "un prérequis qui revient à la tentative suivante : la suite joue, verte" {
  ARGS=(runtime/test/fleet/a_test.exs)
  suite PANNE=deps.get PANNE_FOIS=1
  [ "$status" -eq 0 ]
  [ "$(grep -c "^mix|$ARBRE/runtime|deps.get$" "$JOURNAL")" -eq 2 ]
  grep -qxF "sleep|15" "$JOURNAL"
  grep -qxF "mix|$ARBRE/runtime|test test/fleet/a_test.exs" "$JOURNAL"
}

@test "un test rouge après des prérequis installés garde son code : ce n'est pas un prérequis" {
  ARGS=(runtime/test/fleet/a_test.exs)
  suite ROUGE_mix=2
  [ "$status" -eq 2 ]
  [ "$(grep -c '^sleep|' "$JOURNAL")" -eq 0 ]
}
