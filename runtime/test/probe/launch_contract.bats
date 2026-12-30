#!/usr/bin/env bats
# témoins du mur de contrat entre la probe et runtime/bin/claude_launch.sh (runtime/test/support/probe_launch_contract.sh)
#
# Le mur joue d'abord contre le vrai lanceur et la vraie probe ; puis contre des COPIES mutées, sous
# $BATS_TEST_TMPDIR : le lanceur du dépôt, la classification et les fichiers de la probe ne sont
# jamais touchés, et chaque mutant vérifie qu'il diffère de l'original avant d'être joué — un sed qui
# ne mord plus rendrait un mutant identique, vert pour une mauvaise raison.

load ../support/refute

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  MUR="$BATS_TEST_DIRNAME/../support/probe_launch_contract.sh"
  LANCEUR="$REPO/runtime/bin/claude_launch.sh"
  CLASSEMENT="$REPO/probe/contrat-lanceur.md"
  COPIE="$BATS_TEST_TMPDIR/claude_launch.sh"
}

# mute <sed…> — une copie du vrai lanceur passée par sed, qui doit en différer
mute() {
  sed "$@" "$LANCEUR" >"$COPIE"
  refute cmp -s "$LANCEUR" "$COPIE"
}

# une copie de l'arbre de la probe, pour en muter un fichier
probe_copie() {
  PROBE_COPIE="$BATS_TEST_TMPDIR/probe"
  mkdir -p "$PROBE_COPIE"
  cp -R "$REPO/probe/bin" "$REPO/probe/agent" "$REPO/probe/contrat-lanceur.md" "$PROBE_COPIE/"
}

# ─── le vrai lanceur ──────────────────────────────────────────────────────────────────────────────

@test "le contrat tient sur le vrai lanceur et la vraie probe" {
  run "$MUR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"le contrat tient"* ]]
  [[ "$output" == *"mode « append » accepté"* ]]
}

@test "inventaire : dérivé du lanceur, il contient au moins les entrées relevées par lecture" {
  run "$MUR" --inventaire
  [ "$status" -eq 0 ]
  for e in \
    'arg $1' 'arg $2' 'arg $3' \
    'env LCARS_CLAUDE_BIN' 'env LCARS_JQ_BIN' 'env LCARS_PERMISSION_MODE' 'env LCARS_POD_CWD' \
    'env LCARS_POD_HOME' 'env LCARS_POD_REMOTE_CONTROL' 'env LCARS_POD_RESUME' 'env LCARS_POD_SESSION_ID' \
    'env LCARS_POD_SESSION_NAME_PREFIX' 'env LCARS_SETTING_SOURCES' 'env LCARS_SKILLS_PLUGIN_DIR' \
    'fichier .lcars/system-prompt.md' 'fichier .cap-profile.json' 'fichier .lcars/settings.json' \
    'fichier .mcp-fleet.json' 'fichier .claude.json' 'fichier .claude/projects' \
    'champ .spec.invocation.remote_control' 'champ .spec.invocation.permission_mode' \
    'champ .spec.invocation.model' 'champ .spec.invocation.effort' 'champ .spec.invocation.system_prompt_mode' \
    'champ .spec.scope.allowedTools' 'champ .spec.scope.disallowedTools' 'champ .spec.interlocutor'; do
    grep -qxF -- "$e" <<<"$output" || { echo "absente de l'inventaire dérivé : $e" >&2; return 1; }
  done
}

@test "inventaire : les commentaires du lanceur n'y entrent pas, ni le \$1 d'une fonction" {
  run "$MUR" --inventaire
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out '\.local/bin'
  [ "$(grep -c '^arg ' <<<"$output")" -eq 3 ]
}

@test "divergences connues : chacune reste visible, en skip, avec le ticket de son correctif" {
  run "$MUR"
  [ "$status" -eq 0 ]
  connues="$(grep '^connue: ' <<<"$output" || true)"
  if [[ -n "$connues" ]]; then
    skip "divergence(s) connue(s) entre la probe et claude_launch.sh — $(paste -sd';' <<<"$connues")"
  fi
}

# ─── le mur mord : des copies mutées du lanceur ───────────────────────────────────────────────────

@test "mutation : la copie NON mutée du lanceur passe" {
  cp "$LANCEUR" "$COPIE"
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 0 ]
}

@test "mutation : une variable fournie renommée (LCARS_POD_CWD) fait échouer le mur, en la nommant" {
  mute 's/LCARS_POD_CWD/LCARS_POD_WORKDIR/g'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NON CLASSÉE : env LCARS_POD_WORKDIR"* ]]
  [[ "$output" == *"PÉRIMÉE : env LCARS_POD_CWD"* ]]
}

@test "mutation : un fichier facultatif renommé (.lcars/settings.json) fait échouer le mur" {
  mute 's#\.lcars/settings\.json#.lcars/pod-settings.json#g'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NON CLASSÉE : fichier .lcars/pod-settings.json"* ]]
  [[ "$output" == *"PÉRIMÉE : fichier .lcars/settings.json"* ]]
}

@test "mutation : une nouvelle variable LCARS_* lue fait échouer le mur, en la nommant" {
  mute '/^set -euo pipefail$/a NOUVEAU="${LCARS_POD_NOUVEAU:-}"'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NON CLASSÉE : env LCARS_POD_NOUVEAU"* ]]
}

@test "mutation : le champ system_prompt_mode renommé fait échouer le mur, et le contrôle du mode" {
  mute 's/system_prompt_mode/prompt_mode/g'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NON CLASSÉE : champ .spec.invocation.prompt_mode"* ]]
  [[ "$output" == *"MODE : le lanceur ne lit plus le mode du prompt à .spec.invocation.system_prompt_mode"* ]]
}

@test "mutation : la valeur append retirée des modes du lanceur fait échouer le mur" {
  mute '/^  append)$/,/^    ;;$/d'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MODE : la probe déclare .spec.invocation.system_prompt_mode=« append », que le lanceur n'accepte plus"* ]]
}

@test "mutation : un fichier du pod_dir lu sous une forme non reconnue arrête le mur, en la nommant" {
  mute 's#"\$POD_DIR/\.mcp-fleet\.json"#"$POD_DIR/$MCP_NOM"#'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 2 ]
  [[ "$output" == *'FORME NON RECONNUE'*'$POD_DIR/$MCP_NOM'* ]]
}

@test "mutation : un champ du profil lu sous une forme non reconnue arrête le mur" {
  mute 's/\.spec\.interlocutor/.spec["interlocutor"]/'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 2 ]
  [[ "$output" == *'FORME NON RECONNUE'*'.spec['* ]]
}

@test "mutation : le lanceur exige un quatrième argument, la probe n'en passe que trois" {
  mute -e 's/\$# -ne 3/$# -ne 4/' -e 's/^POD_ID="\$2"$/POD_ID="$2"; QUATRE="$4"/'
  run "$MUR" --lanceur "$COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"la probe passe 3 argument(s) au lanceur, qui en exige 4"* ]]
  [[ "$output" == *'NON CLASSÉE : arg $4'* ]]
}

@test "mutation : le fichier du dépôt n'a pas bougé" {
  avant="$(sha256sum "$LANCEUR")"
  mute 's/LCARS_POD_CWD/LCARS_POD_WORKDIR/g'
  run "$MUR" --lanceur "$COPIE"
  [ "$(sha256sum "$LANCEUR")" = "$avant" ]
}

# ─── la classification ne ment pas ────────────────────────────────────────────────────────────────

@test "classement : une entrée sans ligne fait échouer le mur, avec son nom" {
  grep -vF '`LCARS_POD_RESUME`' "$CLASSEMENT" >"$BATS_TEST_TMPDIR/c.md"
  run "$MUR" --classement "$BATS_TEST_TMPDIR/c.md"
  [ "$status" -eq 1 ]
  [[ "$output" == *"NON CLASSÉE : env LCARS_POD_RESUME"* ]]
}

@test "classement : une entrée absente sans raison ne passe pas" {
  sed -E 's/^(\| env \| `LCARS_POD_HOME` \| absente \|).*$/\1 |/' "$CLASSEMENT" >"$BATS_TEST_TMPDIR/c.md"
  refute cmp -s "$CLASSEMENT" "$BATS_TEST_TMPDIR/c.md"
  run "$MUR" --classement "$BATS_TEST_TMPDIR/c.md"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ABSENTE SANS RAISON : env LCARS_POD_HOME"* ]]
}

@test "classement : une entrée dite fournie que la probe ne fournit pas fait échouer le mur" {
  sed -E 's/^(\| env \| `LCARS_POD_HOME` \|) absente /\1 fournie /; s/^(\| champ \| `\.spec\.invocation\.model` \|) absente /\1 fournie /' \
    "$CLASSEMENT" >"$BATS_TEST_TMPDIR/c.md"
  refute cmp -s "$CLASSEMENT" "$BATS_TEST_TMPDIR/c.md"
  run "$MUR" --classement "$BATS_TEST_TMPDIR/c.md"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : env LCARS_POD_HOME — probe/bin/probe_launch.sh ne l'exporte pas"* ]]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : champ .spec.invocation.model"* ]]
}

@test "classement : une entrée dite absente que la probe fournit fait échouer le mur" {
  sed -E 's/^(\| fichier \| `\.lcars\/settings\.json` \|) fournie /\1 absente /' "$CLASSEMENT" >"$BATS_TEST_TMPDIR/c.md"
  refute cmp -s "$CLASSEMENT" "$BATS_TEST_TMPDIR/c.md"
  run "$MUR" --classement "$BATS_TEST_TMPDIR/c.md"
  [ "$status" -eq 1 ]
  [[ "$output" == *"ABSENTE, MAIS LA PROBE LA FOURNIT : fichier .lcars/settings.json"* ]]
}

@test "classement : une divergence connue compte comme classée, et sort en « connue: »" {
  sed -E 's/^(\| env \| `LCARS_SKILLS_PLUGIN_DIR` \|) absente \|.*$/\1 connue | ticket à ouvrir : les skills de l agent |/' \
    "$CLASSEMENT" >"$BATS_TEST_TMPDIR/c.md"
  refute cmp -s "$CLASSEMENT" "$BATS_TEST_TMPDIR/c.md"
  run "$MUR" --classement "$BATS_TEST_TMPDIR/c.md"
  [ "$status" -eq 0 ]
  [[ "$output" == *"connue: env LCARS_SKILLS_PLUGIN_DIR — ticket à ouvrir : les skills de l agent"* ]]
}

@test "classement : la configuration MCP de l'agent est fournie — la pose la pose depuis probe/agent/mcp-fleet.json" {
  grep -qE '^\| fichier \| `\.mcp-fleet\.json` \| fournie \|' "$CLASSEMENT"
  probe_copie
  sed -i '/"\$H\/\.mcp-fleet\.json"/d' "$PROBE_COPIE/bin/probe_pose.sh"
  refute cmp -s "$REPO/probe/bin/probe_pose.sh" "$PROBE_COPIE/bin/probe_pose.sh"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : fichier .mcp-fleet.json"* ]]
}

# ─── la probe fournit vraiment ────────────────────────────────────────────────────────────────────

@test "probe : une variable que probe_launch.sh n'exporte plus fait échouer le mur" {
  probe_copie
  sed -i '/^export LCARS_POD_CWD=/d' "$PROBE_COPIE/bin/probe_launch.sh"
  refute cmp -s "$REPO/probe/bin/probe_launch.sh" "$PROBE_COPIE/bin/probe_launch.sh"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : env LCARS_POD_CWD"* ]]
}

@test "probe : un fichier que la pose ne pose plus, ou dont la source est vide, fait échouer le mur" {
  probe_copie
  sed -i '/"\$H\/\.lcars\/settings\.json"/d' "$PROBE_COPIE/bin/probe_pose.sh"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : fichier .lcars/settings.json"* ]]

  probe_copie
  : >"$PROBE_COPIE/agent/system-prompt.md"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : fichier .lcars/system-prompt.md — probe_pose.sh le pose depuis probe/agent/system-prompt.md, absent ou vide"* ]]
}

@test "probe : un profil qui déclare un mode que le lanceur refuse fait échouer le mur" {
  probe_copie
  jq '.spec.invocation.system_prompt_mode = "ajout"' "$REPO/probe/agent/cap-profile.json" >"$PROBE_COPIE/agent/cap-profile.json"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"MODE : la probe déclare .spec.invocation.system_prompt_mode=« ajout », que le lanceur n'accepte plus (il accepte : append replace)"* ]]
}

@test "probe : chaque source d'un fichier posé compte — le prompt de macOS vide fait échouer le mur" {
  grep -qE '^[[:space:]]*pose "\$AGENT_FILES/system-prompt-macos\.md" "\$H/\.lcars/system-prompt\.md"' "$REPO/probe/bin/probe_pose.sh"
  probe_copie
  : >"$PROBE_COPIE/agent/system-prompt-macos.md"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : fichier .lcars/system-prompt.md — probe_pose.sh le pose depuis probe/agent/system-prompt-macos.md, absent ou vide"* ]]
}

# ─── Windows (W1) : les mêmes fichiers, lus pour les trois systèmes ───────────────────────────────

@test "classement : LCARS_JQ_BIN est fournie — probe_launch.sh l'exporte (Windows : le jq de la fenêtre, par probe_jq.sh)" {
  grep -qE '^\| env \| `LCARS_JQ_BIN` \| fournie \|' "$CLASSEMENT"
  probe_copie
  sed -i '/^export LCARS_JQ_BIN=/d' "$PROBE_COPIE/bin/probe_launch.sh"
  refute cmp -s "$REPO/probe/bin/probe_launch.sh" "$PROBE_COPIE/bin/probe_launch.sh"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : env LCARS_JQ_BIN — probe/bin/probe_launch.sh ne l'exporte pas"* ]]
}

@test "probe : le prompt de Windows est une source du fichier posé — vide, il fait échouer le mur" {
  grep -qE '^[[:space:]]*pose "\$AGENT_FILES/system-prompt-windows\.md" "\$H/\.lcars/system-prompt\.md"' "$REPO/probe/bin/probe_pose.sh"
  probe_copie
  : >"$PROBE_COPIE/agent/system-prompt-windows.md"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FOURNIE, MAIS PAS PAR LA PROBE : fichier .lcars/system-prompt.md — probe_pose.sh le pose depuis probe/agent/system-prompt-windows.md, absent ou vide"* ]]
}

@test "probe : Windows appelle le lanceur par la même ligne que Linux et macOS — un second appel fait échouer le mur" {
  [ "$(grep -vE '^[[:space:]]*#' "$REPO/probe/bin/probe_launch.sh" | grep -cE 'bash "\$CLAUDE_LAUNCH"[[:space:]]')" -eq 1 ]
  probe_copie
  sed -i 's/^lance bash "\$CLAUDE_LAUNCH" probe "\$LABEL" "\$HOME"$/&\n[[ "$OS" != Windows ]] || bash "$CLAUDE_LAUNCH" probe "$LABEL" "$HOME"/' "$PROBE_COPIE/bin/probe_launch.sh"
  refute cmp -s "$REPO/probe/bin/probe_launch.sh" "$PROBE_COPIE/bin/probe_launch.sh"
  run "$MUR" --probe "$PROBE_COPIE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"doit appeler le lanceur une fois"*"trouvé : 2 appel(s)"* ]]
}
