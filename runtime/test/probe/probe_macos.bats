#!/usr/bin/env bats
# témoins de l'agent d'une probe sur macOS — probe_pose.sh et probe_launch.sh sur un Mac factice
#
# La CI tourne sous Linux : le Mac est factice (support/probe_decor, « macOS factice ») — `uname -s`
# y rend Darwin, l'humain a son home et sa configuration Claude témoin, sudo, launchctl, plutil,
# sysctl, uuidgen et caffeinate ont leurs doublures. La pose est la vraie, jouée sous le compte de
# l'humain ; le lanceur est joué comme launchd le jouerait (lance_launchd : le ProgramArguments et
# les seules EnvironmentVariables du plist posé, sous env -i), avec le vrai claude_launch.sh, le vrai
# wake_hook.sh, un vrai tmux et un faux claude. Ce que launchd, le trousseau et la messagerie font
# vraiment est le § 11 de probe/protocole.md.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_mac_decor
  PLIST="$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist"
  SUDOERS="$R/etc/sudoers.d/lcars-agent"
}

teardown() {
  probe_teardown
  [[ -s "$CAFE_PID" ]] && kill "$(cat "$CAFE_PID")" 2>/dev/null
  return 0
}

UUID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

# plist <expression python sur p> — une valeur du LaunchAgent posé, lue par plistlib
plist() {
  python3 -c 'import json, plistlib, sys; p = plistlib.load(open(sys.argv[1], "rb")); print(json.dumps(eval(sys.argv[2])))' "$PLIST" "$1"
}

# plist_de <expression python sur p> — une valeur du plist lu sur l'entrée (la sortie de --unit)
plist_de() {
  python3 -c 'import json, plistlib, sys; p = plistlib.loads(sys.stdin.buffer.read()); print(json.dumps(eval(sys.argv[1])))' "$1"
}

# l'état du Mac factice que la pose écrit : chaque chemin, son mode, et le contenu de chaque fichier
etat() {
  ( cd "$R" && find . -path ./launchd -prune -o -printf '%p %m %y\n' | LC_ALL=C sort &&
    find . -path ./launchd -prune -o -type f -exec sha256sum {} + | LC_ALL=C sort )
}

# ─── la pose ───────────────────────────────────────────────────────────────────────────────────────

@test "pose macOS rejouée : même état, un sudoers, un LaunchAgent, chargé une fois, l'agent pas relancé" {
  premier="$(etat)"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  printf '%s\n' "$output" | refute_out 'posé :'
  [[ "$output" == *"déjà chargé, l'agent n'est pas relancé"* ]]
  refute grep -qE '^launchctl (bootstrap|bootout|kickstart|kill)' "$CALLS"
  [ "$(ls "$R/etc/sudoers.d")" = "lcars-agent" ]
  [ "$(ls "$HUMAIN_HOME/Library/LaunchAgents")" = "$(printf 'lcars-agent.plist\nlcars-syncthing.plist')" ]
  [ "$(wc -l < "$SUDOERS")" -eq 1 ]
}

@test "pose macOS : la première pose active et charge le LaunchAgent dans gui/<uid>, sans useradd ni systemctl" {
  rm -rf "$R/launchd"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  grep -qxF "launchctl enable gui/$(id -u)/lcars-agent" "$CALLS"
  grep -qxF "launchctl bootstrap gui/$(id -u) $PLIST" "$CALLS"
  refute grep -qE '^(useradd|systemctl) ' "$CALLS"
}

@test "pose macOS : un LaunchAgent changé est rechargé, et la pose le dit" {
  : > "$CALLS"
  run bash "$PROBE_POSE" autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"changé : rechargé, l'agent est relancé"* ]]
  [ "$(grep '^launchctl boot' "$CALLS" | grep -v lcars-syncthing)" = "$(printf 'launchctl bootout gui/%s/lcars-agent\nlaunchctl bootstrap gui/%s %s' "$(id -u)" "$(id -u)" "$PLIST")" ]
  [ "$(plist 'p["ProgramArguments"][2]')" = '"autre"' ]
}

@test "mesure déclarée : la pose qui rechargerait l'agent (son LaunchAgent changé) sort en échec sur la ligne qui la nomme, et ne touche à rien" {
  mkdir -p "$HUMAIN_HOME/.lcars-probe/mesure"
  printf '{"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"}\n' > "$HUMAIN_HOME/.lcars-probe/mesure/en-cours"
  avant="$(etat)"
  : > "$CALLS"
  run bash "$PROBE_POSE" autre
  [ "$status" -eq 1 ]
  [[ "$output" == *"ÉCHEC — mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)"* ]]
  [ "$(etat)" = "$avant" ]
  [ ! -s "$CALLS" ]
  rm "$HUMAIN_HOME/.lcars-probe/mesure/en-cours"
  run bash "$PROBE_POSE" autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"changé : rechargé, l'agent est relancé"* ]]
}

@test "sudo macOS : le compte de l'humain reçoit NOPASSWD: ALL, validé par visudo sous sudo, posé 0440 root:wheel" {
  [ "$(cat "$SUDOERS")" = "$(id -un) ALL=(ALL) NOPASSWD: ALL" ]
  [ "$(stat -c %a "$SUDOERS")" = 440 ]
  grep -qE '^sudo visudo -cf ' "$CALLS"
  grep -qxF "chown root:wheel $SUDOERS" "$CALLS"
  [ "$(bash "$PROBE_POSE" --sudoers essai)" = "$(id -un) ALL=(ALL) NOPASSWD: ALL" ]
}

@test "chown et chmod de BSD : un « -- » après le premier opérande est un fichier, refusé — avant lui, il clôt les options" {
  f="$BATS_TEST_TMPDIR/bsd"
  : > "$f"
  chmod 0644 "$f"
  run "$DOUBLES/chown" root:wheel -- "$f"
  [ "$status" -eq 1 ]
  [ "$output" = "chown: --: No such file or directory" ]
  run "$DOUBLES/chmod" 0600 -- "$f"
  [ "$status" -eq 1 ]
  [ "$output" = "chmod: --: No such file or directory" ]
  run "$DOUBLES/chmod" 0600 "$f"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$f")" = 600 ]
  run "$DOUBLES/chmod" -- 0640 "$f"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$f")" = 640 ]
  run "$DOUBLES/chown" root:wheel "$f"
  [ "$status" -eq 0 ]
}

@test "sudo macOS : une ligne que visudo refuse n'est pas posée, ni rien d'autre" {
  rm -rf "$R/etc/sudoers.d" "$HUMAIN_HOME/Library" "$AGENT_DIR/.lcars" "$AGENT_DIR/work"
  export VISUDO_REFUSE=1
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"visudo refuse"* ]]
  [ ! -e "$SUDOERS" ]
  [ ! -e "$PLIST" ]
  [ ! -e "$AGENT_DIR/.lcars" ]
  [ ! -e "$AGENT_DIR/work" ]
}

@test "sudo macOS : un /etc/sudoers qui n'inclut pas sudoers.d arrête la pose — la ligne y serait ignorée" {
  rm -rf "$R/etc/sudoers.d" "$HUMAIN_HOME/Library"
  printf '## sans includedir\n' > "$R/etc/sudoers"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"n'inclut pas /etc/sudoers.d"* ]]
  [ ! -e "$SUDOERS" ]
  [ ! -e "$PLIST" ]
}

@test "pose macOS : refusée en root — elle se joue sous le compte de l'humain" {
  rm -rf "$R/etc/sudoers.d" "$HUMAIN_HOME/Library" "$AGENT_DIR/.lcars" "$AGENT_DIR/work"
  : > "$CALLS"
  export FAKE_ROOT=1
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"sous le compte de l'humain"* ]]
  [ ! -s "$CALLS" ]
  [ ! -e "$AGENT_DIR/.lcars" ]
}

# ⚖ capitaine, 2026-11-29 : la machine est un banc — l'agent tourne sous le HOME du compte, et se sert
# de son login Claude
@test "fichiers macOS : profil, settings, le prompt macOS et la configuration MCP posés dans le home de l'humain, le HOME de l'agent — plus de HOME à part" {
  [ "$AGENT_DIR" = "$HUMAIN_HOME" ]
  cmp "$PROBE_REPO/probe/agent/cap-profile.json" "$HUMAIN_HOME/.cap-profile.json"
  cmp "$PROBE_REPO/probe/agent/settings.json" "$HUMAIN_HOME/.lcars/settings.json"
  cmp "$PROBE_REPO/probe/agent/system-prompt-macos.md" "$HUMAIN_HOME/.lcars/system-prompt.md"
  cmp "$PROBE_REPO/probe/agent/mcp-fleet.json" "$HUMAIN_HOME/.mcp-fleet.json"
  refute cmp -s "$PROBE_REPO/probe/agent/system-prompt.md" "$HUMAIN_HOME/.lcars/system-prompt.md"
  [ -d "$HUMAIN_HOME/work" ]
  [ -d "$HUMAIN_HOME/.lcars/log" ]
  [ ! -e "$HUMAIN_HOME/.lcars-agent" ]
}

# ─── le LaunchAgent rendu ──────────────────────────────────────────────────────────────────────────

@test "LaunchAgent : celui de --unit, validé par plutil, lance le lanceur de ce checkout par le bash de brew" {
  cmp <(bash "$PROBE_POSE" --unit essai) "$PLIST"
  grep -qE '^plutil -lint ' "$CALLS"
  [ "$(plist 'p["Label"]')" = '"lcars-agent"' ]
  [ "$(plist 'p["ProgramArguments"]')" = "[\"$BREW/bin/bash\", \"$PROBE_REPO/probe/bin/probe_launch.sh\", \"essai\"]" ]
  [ "$(plist 'p["LimitLoadToSessionType"]')" = '"Aqua"' ]
  [ "$(plist 'p["RunAtLoad"]')" = true ]
}

@test "LaunchAgent : HOME est celui du compte de l'humain, sans HOME détourné ; claude, tmux et brew par chemin" {
  [ "$(plist 'p["EnvironmentVariables"]["HOME"]')" = "\"$HUMAIN_HOME\"" ]
  [ "$(plist 'p["WorkingDirectory"]')" = "\"$HUMAIN_HOME\"" ]
  [ "$(plist 'p["EnvironmentVariables"]["LCARS_CLAUDE_BIN"]')" = "\"$HUMAIN_HOME/.local/bin/claude\"" ]
  [ "$(plist 'p["EnvironmentVariables"]["LCARS_TMUX_BIN"]')" = "\"$BREW/bin/tmux\"" ]
  [ "$(plist 'p["EnvironmentVariables"]["PATH"].split(":")[0]')" = "\"$BREW/bin\"" ]
  [ "$(plist 'p["StandardOutPath"]')" = "\"$HUMAIN_HOME/.lcars/log/agent.log\"" ]
  [ "$(plist 'p["StandardErrorPath"]')" = "\"$HUMAIN_HOME/.lcars/log/agent.log\"" ]
  # aucune valeur du plist ne nomme l'ancien HOME à part
  refute grep -qF '.lcars-agent' "$PLIST"
}

@test "LaunchAgent : le jq du lanceur — celui de macOS, sinon celui de brew, sinon LCARS_JQ_BIN ; un jq absent est dit par son chemin" {
  local sans="$BATS_TEST_TMPDIR/pas-de-jq-de-macos" vrai_jq
  vrai_jq="$(command -v jq)"
  # celui de macOS, quand il est là
  [ "$(LCARS_PROBE_JQ_MACOS="$vrai_jq" bash "$PROBE_POSE" --unit essai | plist_de 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$vrai_jq\"" ]
  # macOS n'en porte pas : celui de brew
  ln -s "$vrai_jq" "$BREW/bin/jq"
  [ "$(LCARS_PROBE_JQ_MACOS="$sans" bash "$PROBE_POSE" --unit essai | plist_de 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$BREW/bin/jq\"" ]
  # nommé à la pose (probe.sh le passe), il l'emporte
  [ "$(LCARS_JQ_BIN=/ailleurs/jq bash "$PROBE_POSE" --unit essai | plist_de 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = '"/ailleurs/jq"' ]
  # ni l'un ni l'autre : la pose avertit sur celui qu'elle a retenu
  rm "$BREW/bin/jq"
  LCARS_PROBE_JQ_MACOS="$sans" run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠ $sans absent : l'agent ne démarrera pas sans lui"* ]]
  [ "$(plist 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$sans\"" ]
}

@test "LaunchAgent : le lanceur lit le jq que le LaunchAgent nomme — celui de brew, quand macOS n'en porte pas" {
  local vrai_jq
  vrai_jq="$(command -v jq)"
  ln -s "$vrai_jq" "$BREW/bin/jq"
  LCARS_PROBE_JQ_MACOS="$BATS_TEST_TMPDIR/pas-de-jq-de-macos" bash "$PROBE_POSE" essai >/dev/null
  [ "$(plist 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$BREW/bin/jq\"" ]
  # le jq de brew, seul, le sait : il note son appel
  rm "$BREW/bin/jq"
  printf '#!/usr/bin/env bash\necho "jq-brew $*" >> "%s"\nexec %q "$@"\n' "$CALLS" "$vrai_jq" > "$BREW/bin/jq"
  chmod +x "$BREW/bin/jq"
  : > "$CALLS"
  run lance_launchd
  grep -q '^jq-brew ' "$CALLS"
}

@test "LaunchAgent : sans LCARS_PROBE_BREW, le préfixe de brew est celui du brew du PATH — celui que le superviseur donne à update" {
  local autre="$BATS_TEST_TMPDIR/un-autre-brew"
  mkdir -p "$autre/bin"
  printf '#!/bin/sh\nexit 0\n' > "$autre/bin/brew"
  chmod +x "$autre/bin/brew"
  [ "$(env -u LCARS_PROBE_BREW PATH="$autre/bin:$PATH" bash "$PROBE_POSE" --unit essai | plist_de 'p["ProgramArguments"][0]')" = "\"$autre/bin/bash\"" ]
  # sans brew dans le PATH : /opt/homebrew, celui d'un Mac Apple silicon
  if ! command -v brew >/dev/null; then
    [ "$(env -u LCARS_PROBE_BREW bash "$PROBE_POSE" --unit essai | plist_de 'p["ProgramArguments"][0]')" = '"/opt/homebrew/bin/bash"' ]
  fi
}

@test "LaunchAgent : relancé sur une sortie non nulle seulement, au plus toutes les 5 s" {
  [ "$(plist 'p["KeepAlive"]')" = '{"SuccessfulExit": false}' ]
  [ "$(plist 'p["ThrottleInterval"]')" = 5 ]
}

@test "LaunchAgent : ni arrière-plan ni priorité baissée — ProcessType Interactive, ni Nice, ni E/S basses" {
  [ "$(plist 'p["ProcessType"]')" = '"Interactive"' ]
  [ "$(plist '[k for k in p if k in ("Nice", "LowPriorityIO", "LowPriorityBackgroundIO")]')" = '[]' ]
}

# ─── la configuration et le login Claude du compte ─────────────────────────────────────────────────
# ⚖ capitaine, 2026-11-29 : la machine est un banc, pas le poste de l'humain — l'agent partage sa
# configuration et son login Claude ; le .claude.json d'avant l'agent est gardé, une fois

@test "compte macOS : la garde puis claude tournent sous le HOME du compte, sans HOME détourné — le login déjà là suffit" {
  : > "$AUTH_HOME"
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  # claude n'a vu que le HOME du compte, pour sa garde comme pour sa session
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME" ]
  [ "$(cat "$FAKE_HOME")" = "$HUMAIN_HOME" ]
  [ "$(grep -m1 '^HOME=' "$FAKE_ENV")" = "HOME=$HUMAIN_HOME" ]
  # le .claude.json que claude_launch.sh réécrit est celui du compte, sa clé le cwd ~/work
  [ "$(jq -r '.projects | keys[]' "$HUMAIN_HOME/.claude.json")" = "$HUMAIN_HOME/work" ]
  # le trousseau n'est jamais appelé par la probe, et le login n'est copié nulle part
  refute grep -q '^security ' "$CALLS"
  [ "$(find "$R" -name .credentials.json)" = "$HUMAIN_HOME/.claude/.credentials.json" ]
}

@test "compte macOS : la pose garde, une fois, le .claude.json d'avant l'agent — le lanceur le réécrit ensuite" {
  avant="$BATS_TEST_TMPDIR/claude.json.humain"
  cp "$HUMAIN_HOME/.claude.json" "$avant"
  copie="$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  cmp "$avant" "$copie"
  grep -qF "$JETON_HUMAIN" "$copie"
  run lance_launchd
  [ "$status" -eq 3 ]
  refute cmp -s "$avant" "$HUMAIN_HOME/.claude.json"
  # rejouée, la pose ne remplace pas la copie par le fichier du lanceur
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  cmp "$avant" "$copie"
  printf '%s\n' "$output" | refute_out "copie du .claude.json"
  # le reste de la configuration Claude du compte n'est pas touché
  [ "$(cat "$HUMAIN_HOME/.claude/settings.json")" = '{"model": "celui de l humain"}' ]
}

# chaque chemin du Mac factice, son mode, sa taille et sa date : ce qu'un fichier illisible laisse voir
# de lui, et qui bouge s'il est déplacé ou réécrit
etat_meta() {
  ( cd "$R" && find . -path ./launchd -prune -o -printf '%p %m %y %s %T@\n' | LC_ALL=C sort )
}

# un .claude.json que le compte ne lit pas : la pose le disait par l'erreur brute de `cp`, sous set -e,
# après le sudoers et les fichiers du home et avant le LaunchAgent (macbenth, le 04/12, un fichier à root)

@test "copie macOS : un .claude.json illisible arrête la première pose avant toute écriture — le fichier, son propriétaire, son mode et le geste, rien de son contenu ; réparé, la pose va au bout" {
  [[ "$(id -u)" -ne 0 ]] || skip "root lit un fichier en mode 000 : le témoin se joue sous un compte sans privilège"
  rm -rf "$R/etc/sudoers.d" "$HUMAIN_HOME/Library" "$R/launchd" "$AGENT_DIR/.lcars" "$AGENT_DIR/work" \
    "$AGENT_DIR/.cap-profile.json" "$AGENT_DIR/.mcp-fleet.json"
  avant="$BATS_TEST_TMPDIR/claude.json.humain"
  cp "$HUMAIN_HOME/.claude.json" "$avant"
  chmod 000 "$HUMAIN_HOME/.claude.json"
  moi="$(id -un)"
  proprio="$(stat -c %U:%G "$HUMAIN_HOME/.claude.json")"
  premier="$(etat)" premier_meta="$(etat_meta)"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe_pose: ÉCHEC — /Users/sg/.claude.json est illisible par le compte $moi (propriétaire $proprio, mode ----------"* ]]
  [[ "$output" == *"Le geste qui le répare : « chmod u+rw /Users/sg/.claude.json » — puis rejoue la pose"* ]]
  # plus l'erreur brute de cp, et rien du contenu du fichier
  printf '%s\n' "$output" | refute_out '^cp:|Permission denied'
  printf '%s\n' "$output" | refute_out "$JETON_HUMAIN|témoin|oauthAccount"
  # rien d'écrit ni de déplacé : ni sudoers, ni home, ni LaunchAgent ; ni sudo, ni launchctl appelés
  [ "$(etat)" = "$premier" ]
  [ "$(etat_meta)" = "$premier_meta" ]
  [ ! -e "$SUDOERS" ]
  [ ! -e "$PLIST" ]
  [ ! -e "$AGENT_DIR/.lcars" ]
  [ ! -s "$CALLS" ]
  # le geste joué, la pose rejouée va au bout, et garde le .claude.json tel qu'il était
  chmod u+rw "$HUMAIN_HOME/.claude.json"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"copie du .claude.json d'avant l'agent : /Users/sg/.lcars/claude.json.avant-agent"* ]]
  [[ "$output" == *"agent de la probe essai posé (LaunchAgent lcars-agent, session probe-essai)"* ]]
  cmp "$avant" "$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  [ -e "$SUDOERS" ]
  [ -e "$PLIST" ]
  grep -qxF "launchctl bootstrap gui/$(id -u) $PLIST" "$CALLS"
}

@test "copie macOS : un .claude.json à root — le geste est le chown au compte, que la pose dit sans le jouer" {
  [[ "$(id -u)" -ne 0 ]] || skip "root lit un fichier en mode 000 : le témoin se joue sous un compte sans privilège"
  rm -f "$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  chmod 600 "$SUDOERS"
  printf 'une ligne qui diffère\n' > "$SUDOERS"
  chmod 000 "$HUMAIN_HOME/.claude.json"
  # le `ls -ld` de macOS sur un fichier que root a posé : root:staff, un attribut étendu (@)
  vrai_ls="$(type -P ls)"
  cat > "$DOUBLES/ls" <<D
#!/usr/bin/env bash
if [[ "\$*" == "-ld -- $HUMAIN_HOME/.claude.json" ]]; then
  echo "-rw-------@ 1 root  staff  4242 Dec  4 09:12 $HUMAIN_HOME/.claude.json"
  exit 0
fi
exec "$vrai_ls" "\$@"
D
  chmod +x "$DOUBLES/ls"
  moi="$(id -un)"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"/Users/sg/.claude.json est illisible par le compte $moi (propriétaire root:staff, mode -rw-------@)"* ]]
  [[ "$output" == *"Le geste qui le répare : « sudo chown $moi /Users/sg/.claude.json && chmod u+rw /Users/sg/.claude.json » — puis rejoue la pose"* ]]
  # aucune élévation tentée, et le sudoers qui diffère n'est pas réécrit
  [ ! -s "$CALLS" ]
  [ "$(cat "$SUDOERS")" = "une ligne qui diffère" ]
  [ ! -e "$HUMAIN_HOME/.lcars/claude.json.avant-agent" ]
}

@test "copie macOS : une copie déjà faite n'a plus rien à lire — un .claude.json illisible ne change rien à la pose" {
  [[ "$(id -u)" -ne 0 ]] || skip "root lit un fichier en mode 000 : le témoin se joue sous un compte sans privilège"
  copie="$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  gardee="$BATS_TEST_TMPDIR/copie"
  cp "$copie" "$gardee"
  chmod 000 "$HUMAIN_HOME/.claude.json"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'illisible|copie du .claude.json|ÉCHEC'
  cmp "$gardee" "$copie"
}

@test "copie macOS : sans .claude.json, rien à copier — la pose va au bout sans copie ni refus" {
  rm -f "$HUMAIN_HOME/.claude.json" "$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  rm -rf "$HUMAIN_HOME/Library" "$R/launchd"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'illisible|copie du .claude.json|ÉCHEC'
  [ ! -e "$HUMAIN_HOME/.lcars/claude.json.avant-agent" ]
  [ ! -e "$HUMAIN_HOME/.claude.json" ]
  [ -e "$PLIST" ]
}

@test "compte macOS : la pose dit le login du compte quand il est là, et ne demande de login que s'il manque — jamais sous un autre HOME" {
  : > "$AUTH_HOME"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"login Claude : celui du compte, déjà là — l'agent s'en sert"* ]]
  printf '%s\n' "$output" | refute_out 'auth login|HOME='
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME" ]
  mac_login false
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"login Claude du compte absent"*"« ~/.local/bin/claude auth login »"*"launchctl kickstart -k gui/$(id -u)/lcars-agent"* ]]
  printf '%s\n' "$output" | refute_out 'HOME='
}

@test "compte macOS : ni la pose ni le lanceur ne lisent le trousseau" {
  for f in probe/bin/probe_pose.sh probe/bin/probe_launch.sh probe/bin/probe_reseau.sh; do
    code="$(grep -vE '^[[:space:]]*#' "$PROBE_REPO/$f")"
    printf '%s\n' "$code" | refute_out '(^|[^a-z-])security[[:space:]]|generic-password|Claude Code-credentials'
  done
}

# ─── la garde du login ─────────────────────────────────────────────────────────────────────────────

garde_refuse_mac() {
  rm -f "$FAKE_ARGV"
  run lance_launchd
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == *"login Claude du compte absent"*"auth status"*"HOME=$HUMAIN_HOME ne rend pas"*"« $HUMAIN_HOME/.local/bin/claude auth login »"*"launchctl kickstart"*"lcars-agent"* ]]
  [ ! -e "$FAKE_ARGV" ]
  refute tmux -S "$SOCK" has-session
}

@test "garde macOS : claude, sous le HOME du compte, ne se voit pas connecté — rien n'est lancé, sortie 0 (non relancée)" {
  mac_login false
  : > "$AUTH_HOME"
  garde_refuse_mac
  [ "$(plist 'p["KeepAlive"]["SuccessfulExit"]')" = false ]
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME" ]
}

@test "garde macOS : une sortie de « auth status » qui n'est pas du JSON vaut absent" {
  mac_login autre
  garde_refuse_mac
}

@test "garde macOS : ne suppose pas .credentials.json — connecté sans lui, claude est lancé ; le login fait après coup suffit" {
  # le login du compte est dans le trousseau, pas dans un fichier
  rm -f "$AGENT_DIR/.claude/.credentials.json"
  mac_login false
  garde_refuse_mac
  mac_login true
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  [ ! -e "$AGENT_DIR/.claude/.credentials.json" ]
}

@test "garde macOS : le login absent ne compte pas comme un démarrage du HALT" {
  mac_login false
  for _ in 1 2 3 4 5 6 7; do
    run lance_launchd
    [ "$status" -eq 0 ]
  done
  [ ! -e "$AGENT_DIR/.lcars/state/halt" ]
  mac_login true
  run lance_launchd
  [ "$status" -eq 3 ]
}

# ─── le lanceur ────────────────────────────────────────────────────────────────────────────────────

@test "lanceur macOS : le vrai claude_launch.sh, label probe-<nom>, le prompt macOS, un UUID neuf en minuscules" {
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  argv_pair --append-system-prompt-file "$AGENT_DIR/.lcars/system-prompt.md"
  argv_pair --permission-mode bypassPermissions
  argv_pair --settings "$AGENT_DIR/.lcars/settings.json"
  [[ "$(argv_value --session-id)" =~ $UUID_RE ]]
  refute grep -qx -- '--resume' "$FAKE_ARGV"
  # le .claude.json que claude_launch.sh réécrit est celui de l'agent
  [ -s "$AGENT_DIR/.claude.json" ]
}

# ⚖ capitaine, 2026-11-29 : ni consigne « Bash d'abord », ni session en arrière-plan — à valeur fixe,
# posées par le lanceur et non par le plist (ses EnvironmentVariables restent ce qu'elles sont).
@test "lanceur macOS : claude voit CLAUDE_CODE_THRIFTY_SONIC=0 et CLAUDE_CODE_DISABLE_AGENT_VIEW=1, même posées autrement par qui le lance" {
  run lance_launchd CLAUDE_CODE_THRIFTY_SONIC=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=0
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ENV" ]
  [ "$(grep -m1 '^CLAUDE_CODE_THRIFTY_SONIC=' "$FAKE_ENV")" = CLAUDE_CODE_THRIFTY_SONIC=0 ]
  [ "$(grep -m1 '^CLAUDE_CODE_DISABLE_AGENT_VIEW=' "$FAKE_ENV")" = CLAUDE_CODE_DISABLE_AGENT_VIEW=1 ]
}

@test "lanceur macOS : la session tmux sur le socket de l'agent ; claude tué, le lanceur sort en 3 (relancé)" {
  : > "$FAKE_HOLD_FILE"
  lance_launchd >"$BATS_TEST_TMPDIR/launch.log" 2>&1 3>&- &
  lpid=$!
  wait_for 10 test -s "$FAKE_PID"
  tmux -S "$SOCK" has-session -t lcars-agent
  kill "$(cat "$FAKE_PID")"
  wait_for 5 eval '! kill -0 '"$lpid"' 2>/dev/null'
  rc=0; wait "$lpid" || rc=$?
  [ "$rc" -eq 3 ]
  grep -q "la session de l'agent est terminée" "$BATS_TEST_TMPDIR/launch.log"
}

@test "lanceur macOS : le répertoire d'exécution, où vit la socket tmux, est créé en 0700" {
  rm -rf "$AGENT_DIR/.lcars/run"
  run lance_launchd
  [ "$status" -eq 3 ]
  [ "$(stat -c %a "$AGENT_DIR/.lcars/run")" = 700 ]
  [ "${SOCK%/*}" = "$AGENT_DIR/.lcars/run" ]
}

@test "lanceur macOS : de deux échanges, le plus récent est repris (ls -t, le find de macOS n'a pas -printf)" {
  transcript aaaaaaaa-0000-4000-8000-000000000001 1 "2026-01-01 00:00"
  transcript cccccccc-0000-4000-8000-000000000003 1
  transcript bbbbbbbb-0000-4000-8000-000000000002 0
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --resume cccccccc-0000-4000-8000-000000000003
}

# ─── le prompt et les outils de ce lancement ───────────────────────────────────────────────────────
# Les règles du geste ont leurs témoins dans probe_reprise_test.py.

@test "prompt et outils macOS : périmés dans le transcript, ils en sont retirés avant claude ; la conversation est reprise entière" {
  id=11111111-2222-4333-8444-555555555555
  outils_servis
  transcript_vendor "$id" perime
  [ "$(enregistrements "$id")" = "$(printf 'prompt=true outils=-\nprompt=true outils=5')" ]
  avant="$(autres_lignes "$id")"
  run lance_launchd LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(enregistrements "$id")" = "$(printf 'prompt=false outils=-\nprompt=false outils=0')" ]
  [ "$(autres_lignes "$id")" = "$avant" ]
  [[ "$output" == *"2 enregistrement(s) du prompt système retiré(s)"*"1 enregistrement(s) d'outils vidé(s) (une définition servie a changé)"* ]]
}

@test "prompt et outils macOS : ceux de ce lancement, le transcript n'est pas touché ; incompris, il reste intact et le journal dit la cause" {
  id=11111111-2222-4333-8444-555555555555
  outils_servis
  transcript_vendor "$id" courant
  avant="$(sha256sum "$PROJECTS/$id.jsonl")"
  run lance_launchd LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(sha256sum "$PROJECTS/$id.jsonl")" = "$avant" ]
  [[ "$output" == *"transcript non touché"* ]]
  transcript_vendor "$id" perime
  printf '{"type":"assistant","mess' >> "$PROJECTS/$id.jsonl"
  avant="$(sha256sum "$PROJECTS/$id.jsonl")"
  run lance_launchd LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(sha256sum "$PROJECTS/$id.jsonl")" = "$avant" ]
  [[ "$output" == *"laissé intact"*"la ligne 8 n'est pas du JSON"* ]]
}

@test "reprise macOS après reboot (kern.bootsessionuuid changé) : le message dit reboot, et de vérifier les tâches détachées" {
  run lance_launchd
  transcript 11111111-2222-4333-8444-555555555555 1
  echo "BOOT-B" > "$MAC_BOOT"
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --resume 11111111-2222-4333-8444-555555555555
  mac_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" =~ ^RÉVEIL\ LCARS\ \([0-9]{2}:[0-9]{2}:[0-9]{2}\)\ :\ reprise\ après\ un\ reboot\ de\ la\ machine ]]
  [[ "$output" == *"nohup"*"setsid"*"&"*"vérifie lesquelles tournent encore"*"journal de travail"* ]]
  [ "$(cat "$AGENT_DIR/.lcars/state/boot_id")" = "BOOT-B" ]
}

@test "reprise macOS après relance (même boot, une déconnexion de l'humain comprise) : le message dit relance, pas reboot" {
  run lance_launchd
  transcript 11111111-2222-4333-8444-555555555555 1
  run lance_launchd
  [ "$status" -eq 3 ]
  premier="$(cat "$AGENT_DIR/turn.flag")"
  mac_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent, la machine n'a pas redémarré"* ]]
  printf '%s\n' "$output" | refute_out 'reboot'
  # un jeton neuf à chaque lancement
  run lance_launchd
  [ "$(cat "$AGENT_DIR/turn.flag")" != "$premier" ]
  mac_livre FileChanged
  [ "$status" -eq 2 ]
}

# la conversation continuée dans une autre session (architecte d'als-app, 2026-11-28) : le processus de
# la première vit encore, avec les mêmes hooks, sur le même turn.flag
@test "réveil macOS d'une conversation continuée : la session vivante prend le jeton, la parquée ni avant ni après, et ne marque rien livré" {
  run lance_launchd
  transcript 11111111-2222-4333-8444-555555555555 1
  run lance_launchd
  [ "$status" -eq 3 ]
  parquee=11111111-2222-4333-8444-555555555555
  vivante=22222222-3333-4444-8555-666666666666
  continuee "$parquee" "$vivante"
  # la parquée d'abord : elle se tait et ne marque rien livré
  mac_livre FileChanged "$(evenement "$parquee")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$AGENT_DIR/turn.flag.seen" ]
  mac_livre FileChanged "$(evenement "$vivante")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent"* ]]
  [ "$(cat "$AGENT_DIR/turn.flag.seen")" = "$(cat "$AGENT_DIR/turn.flag")" ]
  # la vivante d'abord, sur un jeton neuf : la parquée ne le reprend pas
  printf 'tok-2 info : #543 LIVRÉE\n' > "$AGENT_DIR/turn.flag"
  mac_livre FileChanged "$(evenement "$vivante")"
  [ "$status" -eq 2 ]
  [[ "$output" == *": info : #543 LIVRÉE"* ]]
  mac_livre FileChanged "$(evenement "$parquee")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$AGENT_DIR/turn.flag.seen")" = "tok-2 info : #543 LIVRÉE" ]
}

@test "réseau macOS : sans timeout, l'attente bornée tient — injoignable, claude démarre après la borne" {
  port="$(reseau_port_libre)"
  run lance_launchd LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=1
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  [[ "$output" == *"réseau toujours injoignable"*"après 1 s — l'agent démarre sans lui"* ]]
}

@test "réseau macOS : joignable au premier essai, rien n'est journalisé" {
  run lance_launchd
  [ "$status" -eq 3 ]
  printf '%s\n' "$output" | refute_out 'réseau'
}

# Le nom de macbenth (2026-11-28) : sa première adresse est en IPv6 sans route, la suivante en IPv4
# répond. Le /dev/tcp du bash de brew reste bloqué sur ce nom (la doublure bash de mac_resolution),
# nc essaie l'adresse suivante. Le DELAI d'un essai est celui de probe_reseau.sh : 5 s.

# mac_reseau <sous-commande> [args…] — probe_reseau.sh joué par le bash de brew, sous le PATH du
# LaunchAgent (les doublures en tête), avec la cible du témoin ; borné à 30 s, pour qu'un guetteur
# qui ne sortirait pas ne survive pas au témoin
mac_reseau() {
  timeout 30 env -i USER="$(id -un)" HOME="$AGENT_DIR" PATH="$DOUBLES:$BREW/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    LCARS_PROBE_RESEAU_CIBLE="$LCARS_PROBE_RESEAU_CIBLE" LCARS_PROBE_RESEAU_PAS="$LCARS_PROBE_RESEAU_PAS" \
    LCARS_PROBE_RESEAU_BORNE="${LCARS_PROBE_RESEAU_BORNE:-120}" \
    "$BREW/bin/bash" "$PROBE_REPO/probe/bin/probe_reseau.sh" "$@"
}

@test "réseau macOS : un nom résolu d'abord en IPv6 sans route, puis en IPv4 qui répond, est joignable — l'agent démarre sans attendre" {
  port="${LCARS_PROBE_RESEAU_CIBLE##*:}"
  mac_resolution api.exemple.test 2001:db8::10=sans-route 127.0.0.1
  run lance_launchd LCARS_PROBE_RESEAU_CIBLE="api.exemple.test:$port" LCARS_PROBE_RESEAU_BORNE=0
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
  printf '%s\n' "$output" | refute_out 'réseau'
  # le même essai, seul : joignable (0), en silence
  LCARS_PROBE_RESEAU_CIBLE="api.exemple.test:$port" LCARS_PROBE_RESEAU_BORNE=0 run mac_reseau attendre
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "réseau macOS : une cible qui ne répond pas reste injoignable, en DELAI secondes au plus — chacune de ses adresses perdue" {
  # nc borne chaque adresse à -w : deux adresses perdues le retiendraient 2 × DELAI sans le garde
  mac_resolution perdu.exemple.test 192.0.2.1=perdu 192.0.2.2=perdu
  debut=$(date +%s%N)
  LCARS_PROBE_RESEAU_CIBLE=perdu.exemple.test:443 LCARS_PROBE_RESEAU_BORNE=0 run mac_reseau attendre
  duree_ms=$(( ($(date +%s%N) - debut) / 1000000 ))
  [ "$status" -eq 1 ]
  [[ "$output" == *"réseau injoignable (perdu.exemple.test:443)"*"réseau toujours injoignable (perdu.exemple.test:443) après 0 s"* ]]
  [ "$duree_ms" -lt 6000 ]
}

@test "réseau macOS : le guetteur s'arrête dès que le nom répond par son IPv4 — le marqueur écrit, le serveur tmux tué" {
  port="$(reseau_port_libre)"
  mac_resolution api.exemple.test 2001:db8::10=sans-route 127.0.0.1
  mkdir -p "${SOCK%/*}"
  "$BREW/bin/tmux" -f /dev/null -S "$SOCK" new-session -d -s lcars-agent sleep 300
  marqueur="$BATS_TEST_TMPDIR/relance_reseau"
  LCARS_PROBE_RESEAU_CIBLE="api.exemple.test:$port" \
    mac_reseau relancer "$BREW/bin/tmux" "$SOCK" "$marqueur" "la cause gardée" \
    >"$BATS_TEST_TMPDIR/relancer.log" 2>&1 3>&- &
  gpid=$!
  # injoignable tant que rien n'écoute : le guetteur attend, l'agent vit
  sleep 1
  kill -0 "$gpid"
  "$BREW/bin/tmux" -S "$SOCK" has-session
  [ ! -e "$marqueur" ]
  reseau_ouvre "$port"
  wait_for 10 eval '! kill -0 '"$gpid"' 2>/dev/null'
  rc=0; wait "$gpid" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(cat "$marqueur")" = "la cause gardée" ]
  refute "$BREW/bin/tmux" -S "$SOCK" has-session 2>/dev/null
  grep -q "l'agent, démarré sans lui, est relancé pour rejoindre la messagerie" "$BATS_TEST_TMPDIR/relancer.log"
}

# ─── le courrier ───────────────────────────────────────────────────────────────────────────────────
# Le lanceur, tel que le LaunchAgent posé le joue, lance le veilleur du courrier par le python3 de son
# PATH. La CI tourne sous Linux : le python du veilleur y lit l'état sous la racine du témoin
# (LCARS_PROBE_ROOT) ; ses chemins sous ~/.lcars-probe d'un vrai Mac sont épinglés par
# probe_courrier_test.py.

@test "courrier macOS : le veilleur, lancé par le LaunchAgent avec l'agent, le réveille par turn.flag — remis par le vrai wake_hook.sh" {
  sv="$PROBE_REPO/probe/superviseur/superviseur.py"
  mkdir -p "$R/var/lib/lcars-probe/courrier"
  # la boîte à son chemin fixe, tel que le python du veilleur la calcule sous Linux (la CI) : sous la
  # racine du témoin, le home de l'agent de Linux — celle d'un vrai Mac ou d'un vrai Windows, sous le
  # home du compte, est épinglée par probe_courrier_test.py
  dossier="$R/home/lcars-agent/boite_a_agents/courrier/essai"
  mkdir -p "$dossier"
  [ "$(LCARS_PROBE_ROOT="$R" python3 "$sv" courrier passe essai "$AGENT_DIR/turn.flag" 2>/dev/null | jq -r .passe)" = base ]
  echo "# une question" > "$dossier/20261209T101500Z-als-app.md"
  : > "$FAKE_HOLD_FILE"
  lance_launchd LCARS_PROBE_ROOT="$R" >"$BATS_TEST_TMPDIR/launch.log" 2>&1 3>&- &
  lpid=$!
  wait_for 10 grep -q ' info : courrier' "$AGENT_DIR/turn.flag"
  wait_for 10 test -s "$FAKE_ENV"
  grep -qx 'LCARS_PROBE_NOM=essai' "$FAKE_ENV"
  mac_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == "RÉVEIL LCARS ("??:??:??") : info : courrier — 1 arrivé dans $dossier : 20261209T101500Z-als-app.md. "* ]]
  [ "$(LCARS_PROBE_ROOT="$R" python3 "$sv" courrier passe essai "$AGENT_DIR/turn.flag" 2>/dev/null | jq -r .passe)" = rien ]
  launcher="$(pgrep -f -- "probe/bin/probe_launch.sh essai" | head -1)"
  [ -n "$launcher" ]
  kill -TERM "$launcher"
  rc=0; wait "$lpid" || rc=$?
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! pgrep -f -- "superviseur.py courrier veille essai" >/dev/null'
}

# ─── la veille ─────────────────────────────────────────────────────────────────────────────────────

@test "veille macOS : caffeinate -i tient la veille d'inactivité tant que le lanceur vit, ni -d ni -s ; SIGTERM la lâche" {
  : > "$FAKE_HOLD_FILE"
  lance_launchd >"$BATS_TEST_TMPDIR/launch.log" 2>&1 3>&- &
  lpid=$!
  wait_for 10 test -s "$FAKE_PID"
  wait_for 5 test -s "$CAFE_PID"
  # le pid du lanceur : celui que lance_launchd a exec, sous son sous-shell
  launcher="$(pgrep -f -- "probe/bin/probe_launch.sh essai" | head -1)"
  [ -n "$launcher" ]
  [ "$(grep '^caffeinate ' "$CALLS")" = "caffeinate -i -w $launcher" ]
  cafe="$(cat "$CAFE_PID")"
  kill -0 "$cafe"
  kill -TERM "$launcher"
  rc=0; wait "$lpid" || rc=$?
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$cafe"' 2>/dev/null'
  refute tmux -S "$SOCK" has-session
}

# ─── le HALT ───────────────────────────────────────────────────────────────────────────────────────

@test "HALT macOS : cinq démarrages en 60 s passent, le sixième ne lance rien, sort en 0 (non relancé) et pose l'état" {
  for _ in 1 2 3 4 5; do
    run lance_launchd
    [ "$status" -eq 3 ]
  done
  rm -f "$FAKE_ARGV"
  run lance_launchd
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe: HALT — 6 démarrages en moins de 60 s"*"rm $AGENT_DIR/.lcars/state/halt"*"launchctl kickstart"* ]]
  [ ! -e "$FAKE_ARGV" ]
  [ "$(head -1 "$AGENT_DIR/.lcars/state/halt")" = "BOOT-A" ]
  # tant qu'il est là, chaque démarrage sort de même
  run lance_launchd
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe: HALT ("*"6 démarrages en moins de 60 s)"* ]]
  [ ! -e "$FAKE_ARGV" ]
}

@test "HALT macOS : levé par le geste humain (le fichier retiré), puis l'agent repart" {
  for _ in 1 2 3 4 5 6; do run lance_launchd; done
  [ -e "$AGENT_DIR/.lcars/state/halt" ]
  rm "$AGENT_DIR/.lcars/state/halt"
  run lance_launchd
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ARGV" ]
}

@test "HALT macOS : un redémarrage de la machine le lève, comme l'état failed d'une unité" {
  for _ in 1 2 3 4 5 6; do run lance_launchd; done
  [ -e "$AGENT_DIR/.lcars/state/halt" ]
  echo "BOOT-B" > "$MAC_BOOT"
  run lance_launchd
  [ "$status" -eq 3 ]
  [ ! -e "$AGENT_DIR/.lcars/state/halt" ]
}

@test "HALT macOS : les démarrages de plus de 60 s ne comptent pas" {
  ancien=$(( $(date +%s) - 120 ))
  for _ in 1 2 3 4 5 6 7; do echo "$ancien"; done > "$AGENT_DIR/.lcars/state/demarrages"
  run lance_launchd
  [ "$status" -eq 3 ]
  [ "$(wc -l < "$AGENT_DIR/.lcars/state/demarrages")" -eq 1 ]
  [ ! -e "$AGENT_DIR/.lcars/state/halt" ]
}

# ─── la reprise d'une probe posée avec ~/.lcars-agent ─────────────────────────────────────────────
# Avant le 2026-11-29, l'agent avait un HOME à part, ~/.lcars-agent, et son propre login. update rejoue
# la pose : elle reprend la probe, sans geste de l'humain.

@test "reprise macOS : l'ancien agent déchargé, son état, son journal, son travail et sa conversation passent sous le HOME du compte, puis le LaunchAgent neuf est chargé" {
  ancien_home "$HUMAIN_HOME/.lcars-agent/work"
  # le HALT d'alors, sur ce boot : il tient à sa nouvelle place
  printf 'BOOT-A\nune cause d avant\n' > "$ANCIEN/.lcars/state/halt"
  # le LaunchAgent d'alors, chargé (la doublure de launchd le tient sous $R/launchd), HOME à l'ancien
  python3 -c 'import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
p["EnvironmentVariables"]["HOME"] = p["WorkingDirectory"] = sys.argv[2]
p["StandardOutPath"] = p["StandardErrorPath"] = sys.argv[2] + "/.lcars/log/agent.log"
plistlib.dump(p, open(sys.argv[1], "wb"))' "$PLIST" "$ANCIEN"
  [ -e "$R/launchd/lcars-agent" ]
  humain="$(cat "$HUMAIN_HOME/.claude.json")"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  # l'ancien agent arrêté AVANT le déplacement, le neuf chargé après
  [ "$(grep -E '^launchctl (bootout|enable|bootstrap)' "$CALLS")" = "$(printf 'launchctl bootout gui/%s/lcars-agent\nlaunchctl enable gui/%s/lcars-agent\nlaunchctl bootstrap gui/%s %s' "$(id -u)" "$(id -u)" "$(id -u)" "$PLIST")" ]
  [[ "$output" == *"reprise : l'agent de l'ancien HOME est arrêté (LaunchAgent lcars-agent déchargé)"* ]]
  [ "$(plist 'p["EnvironmentVariables"]["HOME"]')" = "\"$HUMAIN_HOME\"" ]
  # ce que l'agent retrouve, sous le HOME du compte
  [ "$(head -1 "$HUMAIN_HOME/.lcars/state/halt")" = BOOT-A ]
  [ "$(cat "$HUMAIN_HOME/.lcars/state/demarrages")" = 1700000001 ]
  [ "$(cat "$HUMAIN_HOME/.lcars/state/boot_id")" = ancien-boot ]
  grep -qF "une ligne d'avant la reprise" "$HUMAIN_HOME/.lcars/log/agent.log"
  [ "$(cat "$HUMAIN_HOME/work/journal.md")" = "# le journal de travail de l agent" ]
  [ -s "$HUMAIN_HOME/work/un-clone/f" ]
  [ -s "$PROJECTS/99999999-0000-4000-8000-000000000009.jsonl" ]
  [ -s "$PROJECTS/99999999-0000-4000-8000-000000000009/outil.txt" ]
  # rien du profil de l'humain n'est perdu : son .claude.json gardé tel qu'il était
  [ "$(cat "$HUMAIN_HOME/.lcars/claude.json.avant-agent")" = "$humain" ]
  # l'ancien HOME : ni effacé, ni lu — l'ancien login y reste, LISEZMOI.txt dit qu'il peut être retiré
  [ "$(cat "$ANCIEN/.claude/.credentials.json")" = "{\"claudeAiOauth\":{\"accessToken\":\"$ANCIEN_JETON\"}}" ]
  grep -qF "Ce répertoire peut être retiré" "$ANCIEN/LISEZMOI.txt"
  [ -z "$(ls -A "$ANCIEN/.lcars/state")" ]
  [ ! -e "$ANCIEN/work/journal.md" ]
  [[ "$output" == *"reprise faite : ${ANCIEN#"$R"} n'est plus lu, il peut être retiré"* ]]
  # le HALT tient à sa nouvelle place ; levé, l'agent reprend sa conversation, sous le HOME du compte
  run lance_launchd
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe: HALT (une cause d avant)"*"rm $HUMAIN_HOME/.lcars/state/halt"* ]]
  rm "$HUMAIN_HOME/.lcars/state/halt"
  : > "$AUTH_HOME"
  run lance_launchd
  [ "$status" -eq 3 ]
  argv_pair --resume 99999999-0000-4000-8000-000000000009
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME" ]
  [ "$(cat "$FAKE_HOME")" = "$HUMAIN_HOME" ]
  # l'ancien login n'est plus utilisé : rien de lui sous le HOME de l'agent
  refute grep -rqF -- "$ANCIEN_JETON" "$HUMAIN_HOME/.lcars" "$HUMAIN_HOME/.claude" "$HUMAIN_HOME/.claude.json"
}

@test "reprise macOS : faite une fois — rejouée, la pose ne relit pas l'ancien HOME ; ce qui n'avait pas sa place y reste, et elle le dit" {
  ancien_home "$HUMAIN_HOME/.lcars-agent/work"
  # un journal de travail est déjà sous ~/work : celui de l'ancien HOME n'écrase rien
  mkdir -p "$HUMAIN_HOME/work"
  printf 'deja la\n' > "$HUMAIN_HOME/work/journal.md"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(cat "$HUMAIN_HOME/work/journal.md")" = "deja la" ]
  [ -s "$ANCIEN/work/journal.md" ]
  [ -s "$HUMAIN_HOME/work/un-clone/f" ]
  [[ "$output" == *"⚠ reprise : gardé dans ${ANCIEN#"$R"}, la place étant prise : work/journal.md"* ]]
  grep -qxF "  work/journal.md" "$ANCIEN/LISEZMOI.txt"
  premier="$(etat)"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  printf '%s\n' "$output" | refute_out 'reprise'
  refute grep -qE '^launchctl (bootout|bootstrap)' "$CALLS"
}

@test "reprise macOS : l'entrée lcars-seat-key qui attachait l'ancienne socket est reposée sur celle du lanceur ; à jour, elle n'est plus touchée" {
  mkdir -p "$HUMAIN_HOME/.ssh" "$HUMAIN_HOME/.lcars-probe/etc"
  cle="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFacticeDuSiegePourLaReprise0123456789"
  printf '{"seat_key": "%s siege@deck"}\n' "$cle" > "$HUMAIN_HOME/.lcars-probe/etc/enrollment.json"
  opts="restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty"
  # entree <socket> <cible telle qu'écrite> : l'ancienne entrée porte la cible nue, la nouvelle entre apostrophes
  entree() { printf '%s,command="exec %s -u -S %s attach-session -t %s" %s lcars-seat-key\n' "$opts" "$BREW/bin/tmux" "$1" "$2" "$cle"; }
  { echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHumain humain@portable"
    entree "$HUMAIN_HOME/.lcars-agent/.lcars/run/tmux.sock" "=lcars-agent"; } > "$HUMAIN_HOME/.ssh/authorized_keys"
  chmod 600 "$HUMAIN_HOME/.ssh/authorized_keys"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"clé du siège : l'entrée lcars-seat-key attache la socket du HOME de l'agent"* ]]
  # la socket que l'entrée attache est celle que le lanceur ouvre
  [ "$(cat "$HUMAIN_HOME/.ssh/authorized_keys")" = "$(echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHumain humain@portable"; entree "$SOCK" "'=lcars-agent'")" ]
  sha="$(sha256sum < "$HUMAIN_HOME/.ssh/authorized_keys")"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'clé du siège'
  [ "$(sha256sum < "$HUMAIN_HOME/.ssh/authorized_keys")" = "$sha" ]
}

@test "reprise macOS : sans enregistrement, l'entrée de l'ancienne socket ne bloque pas la pose — elle le dit" {
  mkdir -p "$HUMAIN_HOME/.ssh"
  printf 'restrict,pty,command="exec %s -u -S %s/.lcars-agent/.lcars/run/tmux.sock attach-session -t =lcars-agent" ssh-ed25519 AAAAx lcars-seat-key\n' \
    "$BREW/bin/tmux" "$HUMAIN_HOME" > "$HUMAIN_HOME/.ssh/authorized_keys"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠ clé du siège : l'entrée lcars-seat-key attache encore l'ancienne socket (probe_seat_key.py, sortie 3)"* ]]
}
