#!/usr/bin/env bats
# bats tests for 70-human — les deux logins claude d'un humain, sondés sans mutation
#
# Le module est chargé sans son dispatch final et `HOME_DIR` posé sur un home jetable : la sonde lit
# des chemins, jamais le home réel de celui qui joue les tests.

setup() {
  SRC="$BATS_TEST_DIRNAME/../../../services/human.d/70-human.sh"
  [ -f "$SRC" ]
  export LCARS_HUMAN_PROTOCOL="$BATS_TEST_DIRNAME/../../../services/lib/human-protocol.sh"
  export PROVISION_MODULE=70-human
  export LCARS_LOGIN
  LCARS_LOGIN="$(id -un)"
  export FORGE_BASE_URL="http://forge.test"
  export LCARS_AUTOMODE_SRC="$BATS_TEST_DIRNAME/../../../services/agent/claude-automode.json"
  export HOME="$BATS_TEST_TMPDIR/home"; mkdir -p "$HOME"
  MOD="$BATS_TEST_TMPDIR/mod.sh"
  sed '/^case "${1:?usage/,$d' "$SRC" > "$MOD"
}

probe() { run bash -c "set -euo pipefail; source \"$MOD\"; HOME_DIR=\"$HOME\"; probe_identity"; }

@test "les deux logins présents : aucun avertissement" {
  mkdir -p "$HOME/.claude" "$HOME/.claude-pods"
  : > "$HOME/.claude/.credentials.json"
  : > "$HOME/.claude-pods/.credentials.json"
  probe
  [ "$status" -eq 0 ]
  [[ "$output" == *"login dédié aux pods présent"* ]]
  [[ "$output" != *"WARN"* ]]
}

@test "login dédié absent, ~/.claude présent : avertit, nomme la commande et la relance des pods" {
  mkdir -p "$HOME/.claude"
  : > "$HOME/.claude/.credentials.json"
  probe
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN"*"login dédié aux pods absent"* ]]
  [[ "$output" == *"CLAUDE_CONFIG_DIR=$HOME/.claude-pods claude auth login"* ]]
  [[ "$output" == *"relancer"* ]]
}

@test "login du siège absent : avertit aussi, le siège sera refusé, et nomme son geste" {
  mkdir -p "$HOME/.claude-pods"
  : > "$HOME/.claude-pods/.credentials.json"
  probe
  [ "$status" -eq 0 ]
  [[ "$output" == *"login dédié aux pods présent"* ]]
  [[ "$output" == *"WARN"*"siège absentes"*"/login"* ]]
}
