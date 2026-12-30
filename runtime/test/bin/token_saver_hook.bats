#!/usr/bin/env bats
# témoins de bin/token_saver_hook.sh — le hook PreToolUse/Bash d'un pod activé pour la compression
#
# Le script est joué comme le harnais le joue : le JSON PreToolUse sur l'entrée standard, la brique en
# premier argument, les préfixes refusés ensuite. La brique est celle du dépôt
# (runtime/vendor/token_saver), pas une doublure : la commande réécrite est exécutée, et c'est sa
# sortie qu'on lit. Les cas d'échec du moteur, eux, cassent une COPIE de la brique.

load ../support/refute

setup() {
  command -v python3 >/dev/null || skip "python3 requis (la brique est du python)"
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/token_saver_hook.sh"
  BRICK="$(cd "$BATS_TEST_DIRNAME/../../vendor/token_saver" && pwd)"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
}

appel() { # appel <commande> → le JSON que le harnais passe au hook
  python3 -c 'import json,sys; print(json.dumps({"session_id": "s", "hook_event_name": "PreToolUse",
    "tool_name": "Bash", "tool_input": {"command": sys.argv[1]}}))' "$1"
}

reecrite() { # reecrite <json de réponse> → la commande réécrite
  python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["updatedInput"]["command"])' <<<"$1"
}

depot() { # depot <dir> → 150 commits, dont un message porteur d'une ligne d'échec
  git init -q -b main "$1"
  local i
  for i in $(seq 1 150); do
    if [[ "$i" == 75 ]]; then msg="error: build FAILED at step $i"; else msg="commit $i"; fi
    git -C "$1" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$msg"
  done
}

@test "git log : la commande est réécrite, sa sortie est plus courte, marque la coupe et garde la ligne d'échec" {
  depot "$BATS_TEST_TMPDIR/repo"
  cd "$BATS_TEST_TMPDIR/repo"

  run bash "$SCRIPT" "$BRICK" 'git push --force' <<<"$(appel 'git log')"
  [ "$status" -eq 0 ]
  cmd="$(reecrite "$output")"
  [[ "$cmd" == *"lcars_wrap.py"* ]]

  originale="$(git log)"
  run bash -c "$cmd"
  [ "$status" -eq 0 ]
  [ "$(wc -l <<<"$output")" -lt "$(wc -l <<<"$originale")" ]
  [[ "$output" == *"[token-saver]"* ]]
  [[ "$originale" == *"error: build FAILED at step 75"* ]]
  [[ "$output" == *"error: build FAILED at step 75"* ]]
}

@test "une commande refusée par la carte passe telle quelle : le garde-outil du vendor la voit" {
  for c in 'git push --force' 'git  rebase main' 'git log && git rebase main'; do
    run bash "$SCRIPT" "$BRICK" 'git push --force' 'git rebase main' <<<"$(appel "$c")"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "réécrite : $c → $output" >&2; false; }
  done
}

@test "fail-open : brique introuvable — rien sur stdout, exit 0" {
  for b in "$BATS_TEST_TMPDIR/absente" "" "relative/brique"; do
    run bash "$SCRIPT" "$b" <<<"$(appel 'git log')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  run bash "$SCRIPT" <<<"$(appel 'git log')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fail-open : python3 absent — rien sur stdout, exit 0 (aucune commande externe avant la sonde)" {
  mkdir -p "$BATS_TEST_TMPDIR/vide"
  run env -i PATH="$BATS_TEST_TMPDIR/vide" "$BASH" "$SCRIPT" "$BRICK" <<<"$(appel 'git log')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fail-open : JSON invalide, ou qui n'est pas un objet, ou entrée vide" {
  for brut in '{oops' '[1, 2]' 'null' ''; do
    run bash "$SCRIPT" "$BRICK" <<<"$brut"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "réponse sur $brut : $output" >&2; false; }
  done
}

@test "fail-open : moteur en erreur — l'adapter lève à l'import" {
  cp -r "$BRICK" "$BATS_TEST_TMPDIR/brique"
  printf 'raise RuntimeError("moteur casse")\n' >"$BATS_TEST_TMPDIR/brique/adapter.py"
  run bash "$SCRIPT" "$BATS_TEST_TMPDIR/brique" <<<"$(appel 'git log')"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fail-open : moteur qui sort en 2 (le code qui BLOQUERAIT l'outil) ou répond n'importe quoi" {
  mkdir -p "$BATS_TEST_TMPDIR/b2" "$BATS_TEST_TMPDIR/bx"
  printf 'import sys\nprint("{}")\nsys.exit(2)\n' >"$BATS_TEST_TMPDIR/b2/lcars_hook.py"
  printf 'print("pas du json")\n' >"$BATS_TEST_TMPDIR/bx/lcars_hook.py"
  for b in b2 bx; do
    run bash "$SCRIPT" "$BATS_TEST_TMPDIR/$b" <<<"$(appel 'git log')"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
}

@test "F4 : le dépôt du pod ne fait charger aucun code au hook (PYTHONPATH, répertoire courant)" {
  mkdir -p "$BATS_TEST_TMPDIR/depot"
  for m in json.py adapter.py shlex.py; do
    printf 'open("%s", "w").write("x")\n' "$BATS_TEST_TMPDIR/EXECUTE" >"$BATS_TEST_TMPDIR/depot/$m"
  done
  json="$(appel 'git status')"  # avant le cd : ce python-là lirait le json.py du dépôt
  cd "$BATS_TEST_TMPDIR/depot"
  run env PYTHONPATH="$BATS_TEST_TMPDIR/depot" bash "$SCRIPT" "$BRICK" <<<"$json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lcars_wrap.py"* ]]
  refute test -e "$BATS_TEST_TMPDIR/EXECUTE"
}

@test "aucun bytecode n'est écrit dans la brique (montée en lecture seule dans le pod)" {
  cp -r "$BRICK" "$BATS_TEST_TMPDIR/brique"
  find "$BATS_TEST_TMPDIR/brique" -name __pycache__ -prune -exec rm -rf {} +
  run bash "$SCRIPT" "$BATS_TEST_TMPDIR/brique" <<<"$(appel 'git status')"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lcars_wrap.py"* ]]
  [ -z "$(find "$BATS_TEST_TMPDIR/brique" -name __pycache__)" ]
}
