#!/usr/bin/env bats
# témoins de probe/superviseur/probe_superviseur_pose.sh sur macOS — la pose du superviseur sur un Mac
# factice, sous le compte de l'humain
#
# Le Mac factice est celui des témoins de l'agent (support/probe_decor, « macOS factice ») : `uname -s`
# rend Darwin, l'humain a son home sous la racine factice, launchctl et plutil ont leurs doublures, et
# l'agent y est déjà posé par le vrai probe_pose.sh — le superviseur se pose après lui. Ce que launchd
# fait du LaunchAgent, dns-sd de l'annonce et le deck de la probe est le § 12 de probe/protocole.md.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_mac_decor
  POSE_SV="$PROBE_REPO/probe/superviseur/probe_superviseur_pose.sh"
  E="$HUMAIN_HOME/.lcars-probe"
  PLIST_SV="$HUMAIN_HOME/Library/LaunchAgents/lcars-probe.plist"
  # ce que la pose de l'agent a laissé hors du home : le superviseur n'y ajoute rien
  HORS_HOME="$(cd "$R" && find . -path ./Users -prune -o -path ./launchd -prune -o -printf '%p %m\n' | LC_ALL=C sort)"
  : > "$CALLS"
}

teardown() {
  probe_teardown
}

# une valeur du LaunchAgent du superviseur, lue par plistlib
plist_sv() {
  python3 -c 'import json, plistlib, sys; p = plistlib.load(open(sys.argv[1], "rb")); print(json.dumps(eval(sys.argv[2])))' "$PLIST_SV" "$1"
}

# l'état du home que la pose écrit : chaque chemin, son mode, et le contenu de chaque fichier
etat_sv() {
  ( cd "$HUMAIN_HOME" && find .lcars-probe Library/LaunchAgents -printf '%p %m %y\n' | LC_ALL=C sort &&
    find .lcars-probe Library/LaunchAgents -type f -exec sha256sum {} + | LC_ALL=C sort )
}

@test "pose macOS : sous le compte de l'humain, l'état et la configuration sous son home, le LaunchAgent chargé dans gui/<uid>" {
  run bash "$POSE_SV" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"compte : celui de l'humain, $(id -un)"* ]]
  for d in mesure courrier syncthing master depot outils miroirs environnements log; do [ -d "$E/$d" ]; done
  for d in partage depots; do [ ! -e "$E/$d" ]; done
  [ "$(stat -c %a "$E/etc")" = 700 ]
  [ "$(cat "$E/etc/superviseur.json")" = '{"deck": "", "fleet": ""}' ]
  [ "$(stat -c %a "$E/etc/superviseur.json")" = 600 ]
  [[ "$output" == *"jeton à poser : $E/etc/token"* ]]
  grep -qE '^plutil -lint ' "$CALLS"
  grep -qxF "launchctl enable gui/$(id -u)/lcars-probe" "$CALLS"
  grep -qxF "launchctl bootstrap gui/$(id -u) $PLIST_SV" "$CALLS"
  [[ "$output" == *"LaunchAgent lcars-probe : chargé dans gui/$(id -u)"* ]]
}

@test "pose macOS : ni compte, ni sudo, ni chown, ni systemd, ni avahi — rien hors du home ; l'agent n'est pas touché" {
  agent_avant="$(sha256sum "$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist")"
  run bash "$POSE_SV" essai
  [ "$status" -eq 0 ]
  refute grep -qE '^(useradd|visudo|systemctl|chown|sudo) ' "$CALLS"
  refute grep -q 'lcars-agent' "$CALLS"
  [ "$(cd "$R" && find . -path ./Users -prune -o -path ./launchd -prune -o -printf '%p %m\n' | LC_ALL=C sort)" = "$HORS_HOME" ]
  [ "$(sha256sum "$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist")" = "$agent_avant" ]
}

@test "pose macOS rejouée : même état, aucune ligne « posé : », le LaunchAgent ni rechargé ni relancé" {
  bash "$POSE_SV" essai >/dev/null
  premier="$(etat_sv)"
  : > "$CALLS"
  run bash "$POSE_SV" essai
  [ "$status" -eq 0 ]
  [ "$(etat_sv)" = "$premier" ]
  printf '%s\n' "$output" | refute_out 'posé :'
  [[ "$output" == *"configuration : déjà là (non touchée)"* ]]
  [[ "$output" == *"déjà chargé, le superviseur n'est pas relancé"* ]]
  refute grep -qE '^launchctl (bootstrap|bootout|kickstart|kill|enable)' "$CALLS"
  [ "$(ls "$HUMAIN_HOME/Library/LaunchAgents")" = "$(printf 'lcars-agent.plist\nlcars-probe.plist\nlcars-syncthing.plist')" ]
}

@test "pose macOS : un LaunchAgent changé (un autre nom) est rechargé, bootout puis bootstrap" {
  bash "$POSE_SV" essai >/dev/null
  : > "$CALLS"
  run bash "$POSE_SV" autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"changé : rechargé, le superviseur est relancé"* ]]
  [ "$(grep '^launchctl boot' "$CALLS")" = "$(printf 'launchctl bootout gui/%s/lcars-probe\nlaunchctl bootstrap gui/%s %s' "$(id -u)" "$(id -u)" "$PLIST_SV")" ]
  [ "$(plist_sv 'p["ProgramArguments"][5]')" = '"autre"' ]
}

@test "mesure déclarée : la pose qui rechargerait le superviseur (son LaunchAgent changé) sort en échec sur la ligne qui la nomme, et ne touche à rien" {
  bash "$POSE_SV" essai >/dev/null
  printf '{"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"}\n' > "$E/mesure/en-cours"
  avant="$(etat_sv)"
  : > "$CALLS"
  for relance in "" differee toujours; do
    LCARS_PROBE_RELANCE="$relance" run bash "$POSE_SV" autre
    [ "$status" -eq 1 ]
    [[ "$output" == *"ÉCHEC — mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)"* ]]
  done
  [ "$(etat_sv)" = "$avant" ]
  [ ! -s "$CALLS" ]
}

@test "pose macOS en LCARS_PROBE_RELANCE=differee : un LaunchAgent changé est posé, ni rechargé ni relancé ; en toujours, inchangé, kickstart -k" {
  bash "$POSE_SV" essai >/dev/null
  : > "$CALLS"
  LCARS_PROBE_RELANCE=differee run bash "$POSE_SV" autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"relance (différée)"* ]]
  refute grep -qE '^launchctl (bootstrap|bootout|kickstart|kill)' "$CALLS"
  [ "$(plist_sv 'p["ProgramArguments"][5]')" = '"autre"' ]
  : > "$CALLS"
  LCARS_PROBE_RELANCE=toujours run bash "$POSE_SV" autre
  [ "$status" -eq 0 ]
  [ "$(grep -E '^launchctl (bootstrap|bootout|kickstart|kill)' "$CALLS")" = "launchctl kickstart -k gui/$(id -u)/lcars-probe" ]
}

@test "pose macOS : une configuration et un jeton posés à la main sont gardés" {
  bash "$POSE_SV" essai >/dev/null
  printf '{"deck": "http://siege:10000", "fleet": "capitaine"}\n' > "$E/etc/superviseur.json"
  printf 'f00df00d\n' > "$E/etc/token"
  avant="$(sha256sum "$E/etc/superviseur.json" "$E/etc/token")"
  run bash "$POSE_SV" essai
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$E/etc/superviseur.json" "$E/etc/token")" = "$avant" ]
  printf '%s\n' "$output" | refute_out 'jeton à poser'
}

@test "pose macOS : refusée en root, et sans l'agent posé — rien n'est posé" {
  export FAKE_ROOT=1
  run bash "$POSE_SV" essai
  unset FAKE_ROOT
  [ "$status" -eq 1 ]
  [[ "$output" == *"sous le compte de l'humain"* ]]
  rm "$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist"
  run bash "$POSE_SV" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"pose d'abord l'agent"* ]]
  [ ! -e "$E" ]
  [ ! -e "$PLIST_SV" ]
  [ ! -s "$CALLS" ]
}

@test "LaunchAgent : celui de --unit ; python d'Apple, run <nom> --port 10090, sous le HOME de l'humain" {
  bash "$POSE_SV" essai >/dev/null
  cmp <(bash "$POSE_SV" --unit essai) "$PLIST_SV"
  [ "$(plist_sv 'p["Label"]')" = '"lcars-probe"' ]
  [ "$(plist_sv 'p["ProgramArguments"]')" = "[\"/usr/bin/python3\", \"-I\", \"-B\", \"$PROBE_REPO/probe/superviseur/superviseur.py\", \"run\", \"essai\", \"--port\", \"10090\"]" ]
  [ "$(plist_sv 'p["EnvironmentVariables"]["HOME"]')" = "\"$HUMAIN_HOME\"" ]
  [ "$(plist_sv 'p["WorkingDirectory"]')" = "\"$E\"" ]
  [ "$(plist_sv 'p["StandardErrorPath"]')" = "\"$E/log/superviseur.log\"" ]
  [ "$(plist_sv 'p["LimitLoadToSessionType"]')" = '"Aqua"' ]
  # le port du LaunchAgent est celui que l'annonce publie (superviseur.py, PORT_DEFAUT)
  grep -qx 'PORT_DEFAUT = 10090' "$PROBE_REPO/probe/superviseur/superviseur.py"
}

@test "LaunchAgent : sans LCARS_PROBE_BREW, le brew en tête du PATH est celui du PATH de la pose — update la rejoue sous celui-là" {
  local autre="$BATS_TEST_TMPDIR/un-autre-brew"
  mkdir -p "$autre/bin"
  printf '#!/bin/sh\nexit 0\n' > "$autre/bin/brew"
  chmod +x "$autre/bin/brew"
  [[ "$(env -u LCARS_PROBE_BREW PATH="$autre/bin:$PATH" bash "$POSE_SV" --unit essai)" == *"<string>$autre/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>"* ]]
  [[ "$(bash "$POSE_SV" --unit essai)" == *"<string>$BREW/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>"* ]]
}

@test "LaunchAgent : il passe après tout — Background, Nice 19, E/S basses ; relancé toujours, au plus toutes les 10 s" {
  bash "$POSE_SV" essai >/dev/null
  [ "$(plist_sv 'p["ProcessType"]')" = '"Background"' ]
  [ "$(plist_sv 'p["Nice"]')" = 19 ]
  [ "$(plist_sv 'p["LowPriorityIO"]')" = true ]
  [ "$(plist_sv 'p["KeepAlive"]')" = true ]
  [ "$(plist_sv 'p["ThrottleInterval"]')" = 10 ]
  [ "$(plist_sv 'p["RunAtLoad"]')" = true ]
  # l'agent, lui, garde la priorité d'un process de premier plan (N2)
  [ "$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["ProcessType"])' "$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist")" = Interactive ]
}

@test "macOS : --avahi n'a rien à imprimer — l'annonce est le dns-sd du superviseur" {
  run bash "$POSE_SV" --avahi essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"dns-sd -R"* ]]
  [ ! -e "$R/etc/avahi" ]
  [ ! -s "$CALLS" ]
}

@test "compte : rien n'est écrit en dur pour un utilisateur — le LaunchAgent prend le home de \$HOME, et le domaine de id -u" {
  bash "$POSE_SV" essai >/dev/null
  # un autre home, la même pose : le LaunchAgent le suit
  autre="$BATS_TEST_TMPDIR/un-autre-home"
  mkdir -p "$autre"
  [[ "$(HOME="$autre" bash "$POSE_SV" --unit essai)" == *"<string>$autre/.lcars-probe/log/superviseur.log</string>"* ]]
  code="$(grep -vhE '^[[:space:]]*#' "$POSE_SV" "$PROBE_REPO/probe/superviseur/probe_update.sh")"
  printf '%s\n' "$code" | refute_out '/Users/|gui/[0-9]'
}
