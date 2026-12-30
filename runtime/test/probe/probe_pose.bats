#!/usr/bin/env bats
# témoins de probe/bin/probe_pose.sh — le geste qui pose l'agent d'une probe, et l'unité qu'il écrit
#
# La pose se joue sous une racine factice ($LCARS_PROBE_ROOT), avec des doublures des commandes
# privilégiées (support/probe_decor) : les portes refusent root, et un témoin ne crée pas de compte
# sur la machine qui le joue. Ce que systemd fait de l'unité (compter les morts, ne pas relancer un
# login absent) est le protocole sur machine réelle de probe/protocole.md ; ici, l'unité est lue.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_doubles
  AGENT_HOME="$R/home/lcars-agent"
  UNIT_FILE="$R/etc/systemd/system/lcars-agent.service"
}

# l'état de la racine factice : chaque chemin, son mode, et le contenu de chaque fichier
etat() {
  ( cd "$R" && find . -printf '%p %m %y\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort )
}

# ─── idempotence ───────────────────────────────────────────────────────────────────────────────────

@test "pose rejouée deux fois : même état, aucun compte, sudoers ni unité en double" {
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  premier="$(etat)"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  [ "$(grep -c '^useradd ' "$CALLS")" -eq 1 ]
  [ "$(grep -c '^lcars-agent:' "$R/etc/passwd")" -eq 1 ]
  [ "$(ls "$R/etc/sudoers.d")" = "lcars-agent" ]
  [ "$(ls "$R/etc/systemd/system")" = "$(printf 'lcars-agent.service\nlcars-syncthing.service')" ]
  [ "$(wc -l < "$R/etc/sudoers.d/lcars-agent")" -eq 1 ]
}

@test "sudo : le compte de l'agent reçoit NOPASSWD: ALL, validé par visudo, posé 0440 root" {
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(cat "$R/etc/sudoers.d/lcars-agent")" = "lcars-agent ALL=(ALL) NOPASSWD: ALL" ]
  [ "$(stat -c %a "$R/etc/sudoers.d/lcars-agent")" = 440 ]
  grep -qE '^visudo -cf ' "$CALLS"
  grep -qxF "chown root:root -- $R/etc/sudoers.d/lcars-agent" "$CALLS"
}

@test "sudo : une ligne que visudo refuse n'est pas posée, et la pose s'arrête" {
  export VISUDO_REFUSE=1
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"visudo refuse"* ]]
  [ ! -e "$R/etc/sudoers.d/lcars-agent" ]
  [ ! -e "$UNIT_FILE" ]
}

@test "fichiers : profil, settings et prompt posés tels quels là où claude_launch.sh les lit, au compte de l'agent" {
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  cmp "$PROBE_REPO/probe/agent/cap-profile.json" "$AGENT_HOME/.cap-profile.json"
  cmp "$PROBE_REPO/probe/agent/settings.json" "$AGENT_HOME/.lcars/settings.json"
  cmp "$PROBE_REPO/probe/agent/system-prompt.md" "$AGENT_HOME/.lcars/system-prompt.md"
  cmp "$PROBE_REPO/probe/agent/mcp-fleet.json" "$AGENT_HOME/.mcp-fleet.json"
  grep -qxF "chown lcars-agent: -- $AGENT_HOME/.mcp-fleet.json" "$CALLS"
  [ ! -e "$AGENT_HOME/.claude/settings.json" ]
  [ -d "$AGENT_HOME/work" ]
  grep -qxF "chown lcars-agent: -- $AGENT_HOME/.lcars/settings.json" "$CALLS"
}

@test "fichiers : un fichier changé à la main est reposé, un fichier identique n'est pas réécrit" {
  bash "$PROBE_POSE" essai >/dev/null
  echo '{}' > "$AGENT_HOME/.lcars/settings.json"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  cmp "$PROBE_REPO/probe/agent/settings.json" "$AGENT_HOME/.lcars/settings.json"
  [ "$(grep -c '^chown ' "$CALLS")" -eq 1 ]
}

@test "unité : activée et démarrée après daemon-reload" {
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(grep '^systemctl ' "$CALLS" | head -3)" = "$(printf 'systemctl daemon-reload\nsystemctl enable lcars-agent.service\nsystemctl start lcars-agent.service')" ]
  cmp <(bash "$PROBE_POSE" --unit essai) "$UNIT_FILE"
}

@test "refus : un nom hors de [a-z0-9-]{1,32}, rien n'est posé" {
  for nom in "" "Essai" "a_b" "../x" "$(printf 'a%.0s' {1..33})"; do
    run bash "$PROBE_POSE" "$nom"
    [ "$status" -eq 1 ]
  done
  [ ! -s "$CALLS" ]
  [ ! -e "$R/etc/sudoers.d" ]
}

@test "refus : sans root ni racine factice, la pose ne touche à rien" {
  [ "$(id -u)" -ne 0 ]
  unset LCARS_PROBE_ROOT
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"en root"* ]]
  [ ! -s "$CALLS" ]
}

# ─── la garde de mesure ────────────────────────────────────────────────────────────────────────────

@test "mesure déclarée : la pose rejouée sort en échec sur la ligne qui la nomme, et ne touche à rien" {
  bash "$PROBE_POSE" essai >/dev/null
  mkdir -p "$R/var/lib/lcars-probe/mesure"
  printf '{"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"}\n' > "$R/var/lib/lcars-probe/mesure/en-cours"
  echo '{}' > "$AGENT_HOME/.lcars/settings.json"
  avant="$(etat)"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"ÉCHEC — mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)"* ]]
  [ "$(etat)" = "$avant" ]
  [ ! -s "$CALLS" ]
}

@test "sans mesure : un répertoire de mesure vide ne refuse rien, la mesure levée la pose repasse" {
  mkdir -p "$R/var/lib/lcars-probe/mesure"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  printf '{}\n' > "$R/var/lib/lcars-probe/mesure/en-cours"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  rm "$R/var/lib/lcars-probe/mesure/en-cours"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
}

# ─── l'unité rendue : le HALT, la priorité, la garde du login ──────────────────────────────────────

@test "unité : 5 démarrages au plus en 60 s, Restart=always, comme le gabarit de 64-services.sh" {
  run bash "$PROBE_POSE" --unit essai
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nStartLimitIntervalSec=60\n'* ]]
  [[ "$output" == *$'\nStartLimitBurst=5\n'* ]]
  [[ "$output" == *$'\nRestart=always\n'* ]]
  # les bornes de démarrage sont dans [Unit], où systemd les lit
  sed -n '/^\[Unit\]/,/^\[Service\]/p' <<<"$output" | grep -qx 'StartLimitBurst=5'
}

@test "unité : la priorité de l'agent n'est pas baissée — ni Nice positif, ni idle/batch, ni E/S idle" {
  run bash "$PROBE_POSE" --unit essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out -i '^Nice=[[:space:]]*\+?[1-9]'
  printf '%s\n' "$output" | refute_out -i '^CPUSchedulingPolicy=[[:space:]]*(idle|batch)'
  printf '%s\n' "$output" | refute_out -i '^IOSchedulingClass=[[:space:]]*(idle|3)'
}

@test "unité : le login absent (78) ne compte ni comme un échec ni comme une relance" {
  run bash "$PROBE_POSE" --unit essai
  [[ "$output" == *$'\nSuccessExitStatus=78\n'* ]]
  [[ "$output" == *$'\nRestartPreventExitStatus=78\n'* ]]
}

@test "unité : lance le lanceur de ce checkout sous le compte de l'agent, avec le nom de la probe" {
  run bash "$PROBE_POSE" --unit essai
  [[ "$output" == *$'\nUser=lcars-agent\n'* ]]
  [[ "$output" == *$'\nExecStart='"$PROBE_REPO"$'/probe/bin/probe_launch.sh essai\n'* ]]
  [ -x "$PROBE_REPO/probe/bin/probe_launch.sh" ]
  [[ "$output" == *$'\nWantedBy=multi-user.target'* ]]
}
