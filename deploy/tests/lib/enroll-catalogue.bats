#!/usr/bin/env bats
# bats file_tags=integration
# bats tests for deploy/lib/enroll-catalogue.sh — la dérivation du roster, jouée contre une image doublée

load ../refute

setup() {
  SUT="$BATS_TEST_DIRNAME/../../lib/enroll-catalogue.sh"
  [ -x "$SUT" ]
  BIN="$BATS_TEST_TMPDIR/bin"
  OUT="$BATS_TEST_TMPDIR/tofu"
  mkdir -p "$BIN" "$OUT"
  export PATH="$BIN:$PATH"
  export DOCKER_BIN="$BIN/docker"
  export ROSTER="$BATS_TEST_TMPDIR/roster.json"

  # `system_*` est dans le roster : la ligne des rôles les remet devant les rôles métier
  cat > "$ROSTER" <<'JSON'
{"org":"fleet","roles":["fleet_dev"],"system_roles":["system_architect"],
 "writers":["fleet_dev"],"judges":[],"externals":[]}
JSON
  cat > "$BIN/docker" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" > "$BATS_TEST_TMPDIR/argv"
cat "\$ROSTER"
SH
  chmod +x "$BIN/docker"
}

@test "--image SANS --catalogue : l'image lit le SIEN, aucun chemin d'hote ne transite" {
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 0 ]
  [[ "$output" == *"rôles     : system_architect fleet_dev"* ]]
  [[ "$output" == *"org       : fleet"* ]]
  [ -f "$OUT/roles.auto.tfvars.json" ]

  # Ni `-v`, ni argument de racine : la commande est nue.
  [[ "$(cat "$BATS_TEST_TMPDIR/argv")" == "run --rm lcars-fleet:2 roles-tfvars" ]]
}

@test "--image AVEC --catalogue : l'arbre de l'hote est monte a la MEME place, en lecture seule" {
  # Le cas de l'operateur qui APPORTE son catalogue. Le chemin doit etre identique des deux cotes,
  # sinon la porte lit le cwd du conteneur.
  CAT="$BATS_TEST_TMPDIR/mon-catalogue"
  mkdir -p "$CAT"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2 --catalogue "$CAT"
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/argv")" == *"-v $CAT:$CAT:ro"* ]]
  [[ "$(cat "$BATS_TEST_TMPDIR/argv")" == *"roles-tfvars $CAT"* ]]
}

@test "un --catalogue RELATIF est absolutise avant de traverser la frontiere" {
  # Un chemin relatif monte « quelque part » et se lit ailleurs : les deux cotes du `-v` doivent
  # etre absolus, et l'argument passe a la porte aussi.
  mkdir -p "$BATS_TEST_TMPDIR/rel/cat"
  cd "$BATS_TEST_TMPDIR/rel"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2 --catalogue cat
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/argv")" != *" cat "* ]]
  [[ "$(cat "$BATS_TEST_TMPDIR/argv")" == *"-v $BATS_TEST_TMPDIR/rel/cat:"* ]]
}

@test "--repo sans mix.exs REFUSE et nomme la sortie — jamais un roster devine" {
  # `--repo` exige un toolchain sur la machine appelante. Le refus doit nommer `--image`, sinon il
  # envoie l'operateur installer Elixir pour une raison qui n'existe pas.
  mkdir -p "$BATS_TEST_TMPDIR/pas-un-depot"
  run "$SUT" --tofu-dir "$OUT" --catalogue "$BATS_TEST_TMPDIR" --repo "$BATS_TEST_TMPDIR/pas-un-depot"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--image"* ]]
  [ ! -f "$OUT/roles.auto.tfvars.json" ]
}

@test "sans --catalogue NI --image, le refus dit que l'image porte le sien" {
  run "$SUT" --tofu-dir "$OUT" --repo "$BATS_TEST_TMPDIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--catalogue"* ]]
}

@test "--served est un argument inconnu, et rien n'est écrit" {
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2 --served "fleet_old"
  [ "$status" -eq 1 ]
  [[ "$output" == *"argument inconnu: --served"* ]]
  [ ! -f "$OUT/roles.auto.tfvars.json" ]
}

@test "la ligne des rôles met les rôles système devant, sans doublon, et l'org suit" {
  printf '%s\n' '{"org":"escadre","roles":["fleet_dev","system_architect","fleet_scribe"],"system_roles":["system_architect","system_chief"]}' > "$ROSTER"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 0 ]
  [ "${lines[-2]}" = '[enroll-catalogue] rôles     : system_architect system_chief fleet_dev fleet_scribe' ]
  [ "${lines[-1]}" = '[enroll-catalogue] org       : escadre' ]
}

@test "un roster sans org est écrit et rend 0 : la recette porte l'org par défaut" {
  printf '%s\n' '{"roles":["fleet_dev"]}' > "$ROSTER"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = '[enroll-catalogue] org       : <non déclarée>' ]
  [ -f "$OUT/roles.auto.tfvars.json" ]
}

@test "un roster sans rôle rend 2 sans rien écrire, et nomme le catalogue lu" {
  printf '%s\n' '{"org":"fleet","roles":[],"system_roles":["system_architect"]}' > "$ROSTER"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 2 ]
  [[ "$output" == *"roster illisible ou sans rôle pour son catalogue livré" ]]
  [ ! -e "$OUT/roles.auto.tfvars.json" ]
}

@test "un roster illisible rend 2 sans rien écrire" {
  printf 'pas du json\n' > "$ROSTER"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 2 ]
  [[ "$output" == *"roster illisible ou sans rôle"* ]]
  [ ! -e "$OUT/roles.auto.tfvars.json" ]
}

@test "sans jq sur la machine : refus en 1 qui le nomme, avant de demander le roster à l'image" {
  local sans="$BATS_TEST_TMPDIR/sans-jq" t
  mkdir -p "$sans"
  for t in bash dirname mv cat; do ln -s "$(command -v "$t")" "$sans/$t"; done
  run env PATH="$sans" "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq requis sur cette machine"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/argv" ]
  [ ! -e "$OUT/roles.auto.tfvars.json" ]
}

@test "le roster se lit sans python3 : un PATH qui ne le porte pas rend la ligne des rôles" {
  local sans="$BATS_TEST_TMPDIR/sans-python" t
  mkdir -p "$sans"
  for t in bash dirname mv jq cat mktemp rm; do ln -s "$(command -v "$t")" "$sans/$t"; done
  run env PATH="$sans" "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 0 ]
  [[ "$output" == *"rôles     : system_architect fleet_dev"* ]]
  [ -f "$OUT/roles.auto.tfvars.json" ]
}

# ⚠ B-01 (banc 2003) : le premier passage d'une installation vierge échouait sur « la release ne rend
# pas le roster », et rien d'autre — la cause était sur le stderr de la release, jeté.
@test "B-01 : la release qui échoue — son stderr est RENDU dans le refus, et rien n'est écrit" {
  cat > "$BIN/release" <<'SH'
#!/usr/bin/env bash
echo "** (RuntimeError) cause precise du premier passage" >&2
exit 1
SH
  chmod +x "$BIN/release"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$TMPDIR"
  run "$SUT" --tofu-dir "$OUT" --release "$BIN/release"
  [ "$status" -eq 2 ]
  [[ "$output" == *"cause precise du premier passage"* ]]
  # le constat en DERNIER : l'installeur ne montre que la fin d'un geste
  [ "${lines[-1]}" = "[enroll-catalogue] ERREUR: la release ne rend pas le roster de son catalogue livré — sa sortie d'erreur est ci-dessus" ]
  [ ! -e "$OUT/roles.auto.tfvars.json" ]
  # la capture ne reste pas, sur le chemin d'échec non plus
  [ -z "$(ls -A "$TMPDIR")" ]
}

# L'expression évaluée par la release est une CONSTANTE : la racine voyage dans l'environnement.
@test "B-01 : --release — un chemin de catalogue qui porte \" ou #{} n'est jamais du code évalué" {
  cat > "$BIN/release" <<'SH'
#!/usr/bin/env bash
printf 'ARGS=%s\n' "$*" >&2
printf 'ARG=%s\n' "$LCARS_TOOL_ARG" >&2
exit 1
SH
  chmod +x "$BIN/release"
  local piege="$BATS_TEST_TMPDIR/x\"#{System.halt(9)}"
  mkdir -p "$piege"
  run "$SUT" --tofu-dir "$OUT" --release "$BIN/release" --catalogue "$piege"
  [ "$status" -eq 2 ]
  [[ "$output" == *'ARGS=eval Fleet.Roster.eval_tfvars(case System.get_env("LCARS_TOOL_ARG", "") do "" -> Fleet.Catalogue.root(); r -> r end)'* ]] \
    || { echo "$output"; return 1; }
  [[ "$output" == *"ARG=$piege"* ]]
  local args; args="$(grep '^ARGS=' <<<"$output")"
  [[ -n "$args" && "$args" != *halt* ]]
}

@test "B-01 : l'image qui échoue — son stderr est rendu ; un stderr vide est DIT vide" {
  printf '#!/usr/bin/env bash\necho "pull access denied" >&2\nexit 125\n' > "$BIN/docker"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 2 ]
  [[ "$output" == *"pull access denied"*"l'image ne rend pas le roster"* ]]

  printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/docker"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 2 ]
  [[ "$output" == *"(sortie d'erreur vide)"* ]]
}

@test "B-01 : --repo — l'échec de compilation et celui du roster rendent le stderr de mix" {
  local depot="$BATS_TEST_TMPDIR/depot"
  mkdir -p "$depot"; : > "$depot/mix.exs"
  printf '#!/usr/bin/env bash\n[[ "$1" == compile ]] && { echo "== Compilation error in lib/x.ex ==" >&2; exit 1; }\nexit 0\n' > "$BIN/mix"
  chmod +x "$BIN/mix"
  run "$SUT" --tofu-dir "$OUT" --catalogue "$BATS_TEST_TMPDIR" --repo "$depot"
  [ "$status" -eq 2 ]
  [[ "$output" == *"Compilation error in lib/x.ex"*"ne compile pas — sa sortie d'erreur est ci-dessus"* ]]

  printf '#!/usr/bin/env bash\n[[ "$1" == compile ]] && exit 0\necho "catalogue: api_version absente" >&2; exit 1\n' > "$BIN/mix"
  run "$SUT" --tofu-dir "$OUT" --catalogue "$BATS_TEST_TMPDIR" --repo "$depot"
  [ "$status" -eq 2 ]
  [[ "$output" == *"api_version absente"*"mix ne rend pas le roster"* ]]
  [ ! -e "$OUT/roles.auto.tfvars.json" ]
}

# La coupe est au MILIEU : une pile Elixir dit sa cause en TÊTE (`** (File.Error) …`), un script en
# dernier. Les deux bouts restent ; la sortie complète reste dans le journal du geste.
@test "B-01 : un stderr fleuve est coupé au milieu — la tête ET la fin restent, sous 4 000 caractères" {
  printf '#!/usr/bin/env bash\necho "** (File.Error) CAUSE EN TETE" >&2\nfor i in $(seq 1 2000); do echo "ligne de pile $i" >&2; done\necho "CAUSE FINALE" >&2\nexit 1\n' > "$BIN/docker"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 2 ]
  [[ "$output" == *"CAUSE EN TETE"*"[…]"*"CAUSE FINALE"* ]] || { echo "$output" | head; return 1; }
  [[ "$output" != *"ligne de pile 1000"$'\n'* ]]
  [ "${#output}" -lt 4400 ]
  [[ "${lines[-1]}" == *"l'image ne rend pas le roster"* ]]
}

@test "B-01 : le stderr d'un SUCCÈS ne se montre pas, et le fichier de capture ne reste pas" {
  printf '#!/usr/bin/env bash\necho "warning: bruit" >&2\ncat "$ROSTER"\n' > "$BIN/docker"
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"; mkdir -p "$TMPDIR"
  run "$SUT" --tofu-dir "$OUT" --image lcars-fleet:2
  [ "$status" -eq 0 ]
  [[ "$output" != *"bruit"* ]]
  [ -z "$(ls -A "$TMPDIR")" ]
}
