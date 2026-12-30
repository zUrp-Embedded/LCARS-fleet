#!/usr/bin/env bats
# témoins de la portée de la CI — la carte .gitea/ci/portees, son calcul et son contrôle (.gitea/ci/portee.sh),
# et l'entrée par portée des portes (.gitea/ci/gates.sh, runtime/test/shell_gate.sh --suites)
#
# Le calcul et le contrôle se jouent sur un dépôt fabriqué (une carte à deux portées, alpha et beta),
# dont main et une branche portent des diffs construits ; la carte livrée, elle, se joue contre le vrai
# dépôt (son contrôle, la liste exacte de la probe). Les portes se jouent avec des doublures qui
# journalisent ce qu'on leur demande.

load ../support/refute

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  PORTEE_SRC="$ROOT/.gitea/ci/portee.sh"
  [ -f "$PORTEE_SRC" ]
  D="$BATS_TEST_TMPDIR/depot"
  export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  export HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$HOME"
  unset GITHUB_EVENT_NAME GITHUB_OUTPUT
}

need_git_checkout() {
  git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 \
    || skip "pas de checkout git (arbre livré par tarball) — ce témoin mesure un dépôt"
}

# ─── le dépôt fabriqué ───────────────────────────────────────────────────────────────────────────
ecrire() { mkdir -p "$(dirname "$D/$1")"; printf '%s\n' "$2" > "$D/$1"; }
CARTE_ALPHA='population runtime/test/
population deploy/tests/

portee alpha
  chemin alpha/
  chemin alpha.sh
  chemin runtime/test/alpha/
  suite shellcheck
  suite runtime/test/alpha/a_test.py
  suite runtime/test/foo/lit_test.py
  suite runtime/test/foo/charge.bats
  suite deploy/tests/mur.bats
  support runtime/test/support/alpha_decor.bash

portee beta
  chemin beta/
  suite contrats
  suite runtime/test/foo/charge.bats
  suite runtime/test/foo/beta_test.exs'
depot() { # depot [<carte>] — main porte l'arbre et la carte ; la branche f part de main
  mkdir -p "$D/.gitea/ci"
  cp "$PORTEE_SRC" "$D/.gitea/ci/portee.sh"
  printf '%s\n' "${1:-$CARTE_ALPHA}" > "$D/.gitea/ci/portees"
  ecrire alpha/bin/a.sh '#!/usr/bin/env bash'
  ecrire alpha/bin/outil '#!/bin/sh'
  ecrire alpha/doc.txt 'doc'
  ecrire alpha.sh '#!/usr/bin/env bash'
  ecrire beta/b.txt 'b'
  ecrire autre/x.txt 'x'
  ecrire runtime/test/alpha/a_test.py 'print("PASS: a")'
  ecrire runtime/test/support/alpha_decor.bash 'A="$REPO/alpha/bin/a.sh"'
  ecrire runtime/test/foo/lit_test.py 'CLIENT = os.path.join(HERE, "..", "..", "..", "alpha", "bin", "a.sh")'
  ecrire runtime/test/foo/charge.bats $'#!/usr/bin/env bats\nload ../support/alpha_decor'
  ecrire runtime/test/foo/beta_test.exs 'defmodule BetaTest do end'
  ecrire runtime/test/foo/autre.bats $'#!/usr/bin/env bats\n@test "x" { true; }'
  ecrire runtime/test/fixtures/alpha/f.txt 'x'
  ecrire runtime/test/foo/faux_test.py $'# describe "alpha/3", la route "/alpha", fixtures/alpha/f.txt, le mot "alpha"\nX = "alpha"'
  ecrire deploy/tests/mur.bats $'#!/usr/bin/env bats\n# bats file_tags=structure\n# MUR : $REPO/alpha/ exempté'
  git -C "$D" init -q -b main
  git -C "$D" add -A
  git -C "$D" commit -qm base
  git -C "$D" checkout -qb f
}
changer() { # changer <chemin>... — un commit sur la branche courante qui touche ces chemins (un commentaire :
  # la carte et le script se relisent après)
  local c
  for c in "$@"; do mkdir -p "$(dirname "$D/$c")"; printf '# %s\n' "$RANDOM" >> "$D/$c"; done
  git -C "$D" add -A
  git -C "$D" commit -qm change
}
calculer() { run bash "$D/.gitea/ci/portee.sh" calculer --main main "$@"; }
controler() { run bash "$D/.gitea/ci/portee.sh" controler; }
jouees() { printf '%s\n' "$output" | sed -n 's/^  jouée  \([^ ]*\).*/\1/p'; }
sautees() { printf '%s\n' "$output" | sed -n 's/^  sautée \(.*\)$/\1/p'; }
complet() { # complet <motif de la raison> — le gate complet, et la raison qui le dit
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"portée retenue : aucune — gate complet ("*"$1"*")"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"suites jouées : toutes — le gate complet"* ]]
  [ -z "$(jouees)" ]
}

# ─── critère 1 : la portée suit le diff ──────────────────────────────────────────────────────────

@test "un diff qui ne touche qu'alpha retient alpha, et imprime ses suites jouées et les suites sautées" {
  depot
  changer alpha/doc.txt alpha.sh
  calculer --evenement pull_request
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"portée retenue : alpha"* ]]
  [ "$(jouees)" = "$(printf '%s\n' shellcheck runtime/test/alpha/a_test.py runtime/test/foo/lit_test.py runtime/test/foo/charge.bats deploy/tests/mur.bats)" ]
  [[ "$output" == *"jouée  shellcheck (3 fichier(s) shell de la portée)"* ]]
  # le reste du gate complet est sauté, et nommé : ses étapes et ses tests hors de la portée
  sautees | grep -qxF dialyzer
  sautees | grep -qxF contrats
  sautees | grep -qxF runtime/test/foo/autre.bats
  sautees | grep -qxF runtime/test/foo/beta_test.exs
  sautees | refute_out '^runtime/test/foo/charge\.bats$'
}

@test "deux portées touchées : l'union de leurs suites, sans doublon, dans l'ordre de la carte" {
  depot
  changer alpha/doc.txt beta/b.txt
  calculer --evenement pull_request
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"portée retenue : alpha beta"* ]]
  [ "$(jouees)" = "$(printf '%s\n' shellcheck runtime/test/alpha/a_test.py runtime/test/foo/lit_test.py runtime/test/foo/charge.bats deploy/tests/mur.bats contrats runtime/test/foo/beta_test.exs)" ]
}

@test "le diff se prend contre la base de fusion, pas contre la pointe de main" {
  depot
  changer beta/b.txt
  git -C "$D" checkout -q main
  changer autre/x.txt
  git -C "$D" checkout -q f
  calculer --evenement pull_request
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"portée retenue : beta"* ]]
  [[ "$output" == *"base de fusion $(git -C "$D" merge-base f main | cut -c1-12) avec main"* ]]
}

@test "--sortie rend la portée au job : ses noms, ou rien pour le gate complet" {
  depot
  changer alpha/doc.txt beta/b.txt
  calculer --evenement workflow_dispatch --sortie "$BATS_TEST_TMPDIR/sortie"
  [ "$(cat "$BATS_TEST_TMPDIR/sortie")" = "portee=alpha beta" ]
  changer autre/x.txt
  : > "$BATS_TEST_TMPDIR/sortie"
  calculer --evenement workflow_dispatch --sortie "$BATS_TEST_TMPDIR/sortie"
  [ "$(cat "$BATS_TEST_TMPDIR/sortie")" = "portee=" ]
}

@test "ci : le contrôle d'abord, puis la portée de l'évènement du job contre origin/main, dans GITHUB_OUTPUT" {
  depot
  git -C "$D" update-ref refs/remotes/origin/main main
  changer alpha/doc.txt
  run env GITHUB_EVENT_NAME=pull_request GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out" bash "$D/.gitea/ci/portee.sh" ci
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"--- carte des portées : OK"*"portée retenue : alpha"* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/out")" = "portee=alpha" ]
  # une carte rompue rougit le step avant toute portée
  printf '  suite runtime/test/foo/absent_test.py\n' >> "$D/.gitea/ci/portees"
  run env GITHUB_EVENT_NAME=pull_request GITHUB_OUTPUT="$BATS_TEST_TMPDIR/out2" bash "$D/.gitea/ci/portee.sh" ci
  [ "$status" -eq 1 ]
  [[ "$output" == *"absent_test.py"* ]]
  [ ! -s "$BATS_TEST_TMPDIR/out2" ]
}

# ─── critère 2 : hors portée, tout est joué ──────────────────────────────────────────────────────

@test "un chemin qui n'appartient à aucune portée : le gate complet, qui nomme le chemin" {
  depot
  changer alpha/doc.txt autre/x.txt
  calculer --evenement pull_request
  complet "autre/x.txt n'appartient à aucune portée déclarée"
}

@test "un diff qui touche .gitea/, la carte, son contrôle, un CLAUDE.md ou un .lcars.json : le gate complet" {
  local p
  for p in .gitea/workflows/ci.yml .gitea/ci/portees .gitea/ci/portee.sh CLAUDE.md alpha/CLAUDE.md .lcars.json alpha/.lcars.json; do
    rm -rf "$D"
    depot
    changer alpha/doc.txt "$p"
    calculer --evenement pull_request
    complet "le diff touche $p" || { echo "chemin : $p"; return 1; }
  done
}

@test "une base de fusion qui ne se calcule pas : le gate complet" {
  depot
  changer alpha/doc.txt
  calculer --evenement pull_request --main origin/absente
  complet "la base de fusion"
  # une main sans histoire commune avec le commit
  git -C "$D" checkout -q --orphan seule
  git -C "$D" commit -qm seule
  git -C "$D" checkout -q f
  calculer --evenement pull_request --main seule
  complet "ne se calcule pas"
}

@test "un push : le gate complet, même pour un diff qui ne touche qu'une portée" {
  depot
  changer alpha/doc.txt
  calculer --evenement push
  complet "un push"
}

@test "un diff vide (le sha est sa base, un dispatch sur main) : le gate complet" {
  depot
  git -C "$D" checkout -q main
  calculer --evenement workflow_dispatch
  complet "le diff contre la base de fusion est vide"
}

@test "un autre évènement, ou aucun : le gate complet" {
  depot
  changer alpha/doc.txt
  calculer --evenement schedule
  complet "schedule"
  calculer
  complet "aucun évènement"
}

# ─── critère 6 : un essai prouve la même chose que la PR ─────────────────────────────────────────

@test "pour un même sha, pull_request et workflow_dispatch retiennent la même portée et les mêmes suites" {
  depot
  changer alpha/doc.txt beta/b.txt
  local pr dispatch
  calculer --evenement pull_request --sortie "$BATS_TEST_TMPDIR/pr"
  [ "$status" -eq 0 ]
  pr="$(printf '%s\n' "$output" | tail -n +2)"
  calculer --evenement workflow_dispatch --sortie "$BATS_TEST_TMPDIR/dispatch"
  [ "$status" -eq 0 ]
  dispatch="$(printf '%s\n' "$output" | tail -n +2)"
  [ -n "$pr" ]
  [ "$pr" = "$dispatch" ]
  [ "$(cat "$BATS_TEST_TMPDIR/pr")" = "$(cat "$BATS_TEST_TMPDIR/dispatch")" ]
  # même sha, et un diff qui sort des portées : complet pour les deux
  changer autre/x.txt
  calculer --evenement pull_request
  pr="$(printf '%s\n' "$output" | tail -n +2)"
  calculer --evenement workflow_dispatch
  [ "$pr" = "$(printf '%s\n' "$output" | tail -n +2)" ]
  [[ "$pr" == *"gate complet"* ]]
}

# ─── critère 3 : la carte ne peut pas oublier une suite ──────────────────────────────────────────

@test "le contrôle passe sur la carte du dépôt fabriqué, et compte ce qui la cite" {
  depot
  controler
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"--- carte des portées : OK (2 portée(s) : alpha beta"* ]]
}

@test "une suite qui charge un support de la portée, retirée de la carte : le contrôle la nomme" {
  depot "$(printf '%s\n' "$CARTE_ALPHA" | grep -vF 'suite runtime/test/foo/charge.bats')"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"runtime/test/foo/charge.bats cite « alpha_decor » et n'est pas rattaché"* ]] || { echo "$output"; return 1; }
}

@test "une suite qui cite un fichier de la portée en os.path.join, retirée : le contrôle la nomme" {
  depot "$(printf '%s\n' "$CARTE_ALPHA" | grep -vF 'suite runtime/test/foo/lit_test.py')"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *'runtime/test/foo/lit_test.py cite « alpha", "bin", "a.sh" »'* ]] || { echo "$output"; return 1; }
}

@test "un mur qui cite un dossier de la portée depuis une variable, retiré : le contrôle le nomme" {
  depot "$(printf '%s\n' "$CARTE_ALPHA" | grep -vF 'suite deploy/tests/mur.bats')"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"deploy/tests/mur.bats cite « \$REPO/alpha/"* ]] || { echo "$output"; return 1; }
}

@test "un support retiré de la carte : il cite la portée, le contrôle le nomme" {
  depot "$(printf '%s\n' "$CARTE_ALPHA" | grep -vF 'support runtime/test/support/alpha_decor.bash')"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"runtime/test/support/alpha_decor.bash cite « \$REPO/alpha/bin/a.sh"* ]] || { echo "$output"; return 1; }
}

@test "un test situé dans la portée et absent de ses suites : le contrôle le nomme" {
  depot "$(printf '%s\n' "$CARTE_ALPHA" | grep -vF 'suite runtime/test/alpha/a_test.py')"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"runtime/test/alpha/a_test.py est un test de la portée, et n'en est pas une suite"* ]]
}

@test "une arité, une route, un fixture homonyme, le mot seul : rien de cela ne cite la portée" {
  depot
  controler
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute_out 'faux_test.py' <<<"$output"
}

@test "une entrée morte est refusée : une suite absente, un ignore ou un controle qui ne citent plus la portée" {
  depot "$CARTE_ALPHA
  ignore runtime/test/foo/autre.bats  il ne cite rien
  controle runtime/test/foo/faux_test.py  il ne cite rien non plus
  suite runtime/test/foo/disparu_test.py"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"ignore runtime/test/foo/autre.bats ne cite plus la portée"* ]]
  [[ "$output" == *"controle runtime/test/foo/faux_test.py ne cite plus la portée"* ]]
  [[ "$output" == *"la suite runtime/test/foo/disparu_test.py n'est pas un fichier suivi"* ]]
}

@test "une carte qui ne se lit pas est refusée, sans deviner" {
  depot "population runtime/test/
  chemin alpha/"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"« chemin » hors d'une portée"* ]]
  rm -rf "$D"
  depot "population runtime/test/
portee alpha
  chemin alpha/
  suite shellcheck
  controle runtime/test/support/alpha_decor.bash"
  controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"controle <fichier> <motif>"* ]]
}

@test "la carte livrée passe son contrôle contre le dépôt" {
  need_git_checkout
  run bash "$PORTEE_SRC" controler
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"--- carte des portées : OK"*"probe"* ]]
}

@test "carte livrée : la suite qui charge probe_launch_contract.sh, retirée, est nommée par le contrôle" {
  need_git_checkout
  grep -qF 'support/probe_launch_contract.sh' "$ROOT/runtime/test/probe/launch_contract.bats"
  grep -vxF '  suite runtime/test/probe/launch_contract.bats' "$ROOT/.gitea/ci/portees" > "$BATS_TEST_TMPDIR/carte"
  refute cmp -s "$BATS_TEST_TMPDIR/carte" "$ROOT/.gitea/ci/portees"
  run bash "$PORTEE_SRC" --carte "$BATS_TEST_TMPDIR/carte" controler
  [ "$status" -eq 1 ]
  [[ "$output" == *"runtime/test/probe/launch_contract.bats"* ]] || { echo "$output"; return 1; }
}

# ─── critère 4 : la portée « probe » joue au moins ce qui la lit, et rien d'autre ────────────────

@test "carte livrée : un diff qui ne touche que la probe rend exactement sa liste" {
  need_git_checkout
  local C="$BATS_TEST_TMPDIR/clone" attendu
  git clone -q --shared --no-checkout "$ROOT" "$C"
  git -C "$C" checkout -q -B main "$(git -C "$ROOT" rev-parse HEAD)"
  git -C "$C" checkout -q -b f
  printf '# un diff de la probe\n' >> "$C/probe/bin/probe_jq.sh"
  printf '\n' >> "$C/probe/README.md"
  printf '# un diff de ses témoins\n' >> "$C/runtime/test/probe/probe_sh.bats"
  printf '# et de son lanceur\n' >> "$C/probe.sh"
  git -C "$C" commit -qam probe
  run bash "$C/.gitea/ci/portee.sh" calculer --main main --evenement pull_request
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"portée retenue : probe"$'\n'* ]]
  # le plancher shellcheck sur les fichiers shell de la portée, les tests bats et python de runtime/test/probe/,
  # les suites que le contrôle y rattache, et les contrôles qui balaient tout l'arbre
  attendu="$( {
    printf '%s\n' shellcheck go7 ruff contrats
    git -C "$C" ls-files runtime/test/probe | grep -E '\.bats$|_test\.py$'
    printf '%s\n' runtime/test/services/console-deck_probe_enroll_test.py deploy/tests/variable_walls.bats \
      runtime/git-hooks/tests/go7_exemptions_alive.bats runtime/test/crosscutting/uninstructed_commands_test.py \
      runtime/test/crosscutting/ci_portee.bats
  } | sort)"
  [ "$(jouees | sort)" = "$attendu" ] || { diff <(jouees | sort) <(printf '%s\n' "$attendu"); return 1; }
  # le plancher shellcheck porte sur ses fichiers shell : extension ou shebang, rien d'autre
  run bash "$C/.gitea/ci/portee.sh" shell probe
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qxF probe.sh
  printf '%s\n' "$output" | grep -qxF probe/bin/probe_pose.sh
  printf '%s\n' "$output" | grep -qxF probe/superviseur/mesure_garde.sh
  printf '%s\n' "$output" | grep -qxF runtime/test/probe/probe_sh.bats
  refute_out '\.(py|md|json)$' <<<"$output"
}

# ─── critère 5 : sans portée, chaque porte joue tout, comme avant ────────────────────────────────

# gates.sh dans le dépôt fabriqué : deploy/gate.sh, shell_gate.sh, mix et id sont des doublures
portes() {
  depot
  cp "$ROOT/.gitea/ci/gates.sh" "$D/.gitea/ci/gates.sh"
  J="$BATS_TEST_TMPDIR/journal"; : > "$J"
  DBL="$BATS_TEST_TMPDIR/doubles"; mkdir -p "$DBL"
  printf '#!/usr/bin/env bash\nprintf "deploy/gate.sh|%%s\\n" "$*" >> "$J"\n' > "$D/deploy/gate.sh"
  chmod +x "$D/deploy/gate.sh"
  printf '#!/usr/bin/env bash\nprintf "shell_gate.sh|%%s|%%s\\n" "$*" "${BATS_MISSING_FATAL:-}" >> "$J"\n' > "$D/runtime/test/shell_gate.sh"
  printf '#!/usr/bin/env bash\ncase "$1" in local.*|deps.*) exit 0 ;; esac\nprintf "mix|%%s|%%s|%%s\\n" "${PWD#$ARBRE_D}" "$*" "${MIX_ENV:-}" >> "$J"\n' > "$DBL/mix"
  printf '#!/usr/bin/env bash\necho 1000\n' > "$DBL/id"
  chmod +x "$DBL/mix" "$DBL/id"
}
gates() {
  run env -u LCARS_CI_DEPS_LIEES -u LCARS_CI_BILAN -u MIX_ENV -u BATS_MISSING_FATAL \
    J="$J" ARBRE_D="$D" PATH="$DBL:$PATH" bash "$D/.gitea/ci/gates.sh" "$@"
}

@test "gates.sh sans portée : deploy/gate.sh puis mix gate, sans argument — les commandes d'avant" {
  portes
  gates
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$J")" = "$(printf '%s\n' 'deploy/gate.sh|' 'mix|/runtime|gate|')" ]
  : > "$J"; gates deploy
  [ "$(cat "$J")" = "deploy/gate.sh|" ]
  : > "$J"; gates runtime
  [ "$(cat "$J")" = "mix|/runtime|gate|" ]
}

@test "gates.sh avec une portée : chaque porte ne joue que ses suites, par son entrée" {
  portes
  gates deploy alpha
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$J")" = "deploy/gate.sh|--suites tests/mur.bats" ]
  : > "$J"; gates runtime alpha beta
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$J")" = "$(printf '%s\n' \
    'mix|/runtime|test test/foo/beta_test.exs|test' \
    'shell_gate.sh|--suites shellcheck:alpha.sh shellcheck:alpha/bin/a.sh shellcheck:alpha/bin/outil runtime/test/alpha/a_test.py runtime/test/foo/lit_test.py runtime/test/foo/charge.bats|1' \
    'mix|/runtime|lcars.contracts.check|test')" ]
}

@test "gates.sh : une porte sans suite de la portée ne joue rien, une portée inconnue est refusée" {
  portes
  gates deploy beta
  [ "$status" -eq 0 ]
  [ ! -s "$J" ]
  [[ "$output" == *"aucune suite à cette porte"* ]]
  gates runtime gamma
  [ "$status" -ne 0 ]
  [[ "$output" == *"portée inconnue « gamma »"* ]]
  [ ! -s "$J" ]
  gates "" alpha
  [ "$status" -ne 0 ]
}

# shell_gate.sh, le vrai, avec python3, bats, shellcheck et ruff en doublures qui journalisent
doubles_shell_gate() {
  J="$BATS_TEST_TMPDIR/journal"; : > "$J"
  DBL="$BATS_TEST_TMPDIR/doubles-sg"; mkdir -p "$DBL"
  cat > "$DBL/python3" <<'EOF'
#!/usr/bin/env bash
printf 'python3|%s\n' "$*" >> "$J"
[[ "${1:-}" == -c ]] && exit 0
echo "PASS: doublure"
EOF
  printf '#!/usr/bin/env bash\nprintf "bats|%%s\\n" "$*" >> "$J"\n' > "$DBL/bats"
  printf '#!/usr/bin/env bash\n[[ "$1" == --version ]] && { echo "version: 0.0"; exit 0; }\nprintf "shellcheck|%%s\\n" "$*" >> "$J"\n' > "$DBL/shellcheck"
  printf '#!/usr/bin/env bash\nprintf "ruff|%%s|%%s\\n" "$PWD" "$*" >> "$J"\n' > "$DBL/ruff"
  chmod +x "$DBL"/*
}
shell_gate() { run env -u LCARS_SHELL_LINT J="$J" PATH="$DBL:$PATH" bash "$ROOT/runtime/test/shell_gate.sh" "$@"; }

@test "shell_gate.sh sans --suites : chaque pas joue tout son corpus, comme avant" {
  need_git_checkout
  doubles_shell_gate
  shell_gate
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # python : la liste PYTESTS du script, entière, dans son ordre
  local attendu
  attendu="$(sed -n '/^PYTESTS=($/,/^)$/p' "$ROOT/runtime/test/shell_gate.sh" | sed -n 's#^  "\$HERE/\(.*\)"$#python3|'"$ROOT"'/runtime/test/\1#p')"
  [ "$(printf '%s\n' "$attendu" | wc -l)" -ge 15 ]
  [ "$(grep -E '^python3\|/' "$J")" = "$attendu" ]
  grep -qxF 'python3|-m pytest lcars_tests -q -p no:cacheprovider -o addopts=' "$J"
  # bats : les trois corpus, entiers
  attendu="$( { find "$ROOT/runtime/test" -type f -name '*.bats'; find "$ROOT/.claude/skills" -type f -path '*/tests/*.bats' 2>/dev/null
                find "$ROOT/runtime/git-hooks/tests" -type f -name '*.bats'; } | sort -u | tr '\n' ' ')"
  [ "$(grep '^bats|' "$J")" = "bats|${attendu% }" ]
  # le plancher shellcheck : le shell suivi hors de deploy/, entier
  local n
  n="$(git -C "$ROOT" ls-files -z | while IFS= read -r -d '' f; do
         [[ "$f" != deploy/* ]] || continue
         [[ -f "$ROOT/$f" ]] || continue
         case "$f" in *.sh|*.bash|*.bats) echo "$f"; continue ;; esac
         IFS= read -r first < "$ROOT/$f" || true
         [[ "$first" =~ ^#!.*(bash|[^a-z]sh)([[:space:]]|$) ]] && echo "$f"
       done | wc -l)"
  [ "$(grep -c '^shellcheck|-x --source-path=SCRIPTDIR -S warning -f gcc ' "$J")" -eq 1 ]
  [ "$(grep '^shellcheck|' "$J" | tr ' ' '\n' | grep -c "^$ROOT/")" -eq "$n" ]
  grep -qxF "ruff|$ROOT/runtime|check --no-cache --output-format=concise" "$J"
  [[ "$output" == *"--- GO-7 : OK ---"* ]]
  refute_out 'non joue' <<<"$output"
}

@test "shell_gate.sh --suites : chaque pas ne joue que ce qu'on lui nomme" {
  need_git_checkout
  doubles_shell_gate
  shell_gate --suites runtime/test/probe/probe_enroll_test.py runtime/test/probe/probe_sh.bats shellcheck:probe.sh shellcheck:probe/bin/probe_pose.sh ruff
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$J")" = "$(printf '%s\n' \
    "python3|$ROOT/runtime/test/probe/probe_enroll_test.py" \
    "bats|$ROOT/runtime/test/probe/probe_sh.bats" \
    "shellcheck|-x --source-path=SCRIPTDIR -S warning -f gcc $ROOT/probe.sh $ROOT/probe/bin/probe_pose.sh" \
    "ruff|$ROOT/runtime|check --no-cache --output-format=concise")" ]
  [[ "$output" == *"--- GO-7 : non joue (--suites, go7 non nomme) ---"* ]]
  [[ "$output" == *"--- token-saver : non joue (--suites) ---"* ]]
}

@test "shell_gate.sh --suites go7 seul : GO-7 joue, et aucun autre pas" {
  need_git_checkout
  doubles_shell_gate
  shell_gate --suites go7
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -s "$J" ]
  [[ "$output" == *"--- GO-7 : OK ---"* ]]
  [[ "$output" == *"--- python : non joue"* ]]
  [[ "$output" == *"--- shellcheck plancher : non joue"* ]]
  [[ "$output" == *"--- ruff plancher : non joue"* ]]
}

@test "shell_gate.sh --suites refuse ce que ses pas ne jouent pas, avant de rien jouer" {
  need_git_checkout
  doubles_shell_gate
  local s
  for s in runtime/test/probe/absent_test.py deploy/tests/variable_walls.bats shellcheck:deploy/gate.sh dialyzer; do
    : > "$J"
    shell_gate --suites "$s"
    [ "$status" -eq 1 ] || { echo "$s : $output"; return 1; }
    [ ! -s "$J" ]
  done
  shell_gate --suites
  [ "$status" -eq 1 ]
}

# ─── critères 2 et 7 : le workflow ───────────────────────────────────────────────────────────────

@test "ci.yml : le workflow CI, un seul job gates, pull_request et workflow_dispatch gardés, push sur main ajouté" {
  local W="$ROOT/.gitea/workflows/ci.yml"
  grep -qx 'name: CI' "$W"
  # les déclencheurs : le bloc `on:` jusqu'à la clé de premier niveau suivante
  local on
  on="$(awk '/^on:$/ {f=1; next} f && /^[^ #]/ {exit} f' "$W")"
  printf '%s\n' "$on" | grep -qx '  pull_request:'
  printf '%s\n' "$on" | grep -qx '  workflow_dispatch:'
  printf '%s\n' "$on" | grep -qx '  push:'
  printf '%s\n' "$on" | grep -qx '    branches: \[main\]'
  [ "$(printf '%s\n' "$on" | grep -c '^  [a-z_]*:')" -eq 3 ]
  # un seul job, gates
  [ "$(awk '/^jobs:$/ {f=1; next} f && /^[^ #]/ {exit} f && /^  [A-Za-z0-9_-]+:/' "$W")" = "  gates:" ]
  # la portée calculée avant les portes, et donnée à chacune
  grep -qF 'run: bash .gitea/ci/portee.sh ci' "$W"
  grep -qF 'su ci -c "bash .gitea/ci/gates.sh deploy $PORTEE"' "$W"
  grep -qF 'su ci -c "bash .gitea/ci/gates.sh runtime $PORTEE"' "$W"
  [ "$(grep -c 'PORTEE: ${{ steps.portee.outputs.portee }}' "$W")" -eq 2 ]
}
