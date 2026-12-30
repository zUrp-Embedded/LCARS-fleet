#!/usr/bin/env bats
# témoins de l'agent d'une probe sous Windows — probe_pose.sh, probe_tenir.sh et probe_launch.sh sur un PC factice
#
# La CI tourne sous Linux : le PC est factice (support/probe_decor, « Windows factice ») — `uname -s`
# y rend MINGW64_NT, cygpath et cmd.exe ont leurs doublures, et le PATH est celui de Git Bash d'après
# le relevé de winbench2 : ni flock, ni setsid, ni tmux, ni jq, et le bash de WSL derrière lui. La
# pose est la vraie, jouée sous le compte de l'humain ; la fenêtre est jouée comme Windows la jouerait
# (lance_fenetre : les `set` et le `start` du .cmd posé, sous env -i), avec le vrai probe_tenir.sh, le
# vrai probe_launch.sh, le vrai claude_launch.sh, le vrai wake_hook.sh, un faux claude.exe et un jq.exe
# qui écrit en CRLF. Ce que Windows, claude.exe et la messagerie font vraiment est le § 16 de
# probe/protocole.md.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_win_decor
  LOG="$AGENT_DIR/.lcars/log/agent.log"
  LPID=""
}

teardown() {
  [[ -z "$LPID" ]] || kill "$LPID" 2>/dev/null
  rm -f "$FAKE_HOLD_FILE"
  probe_teardown
  [[ -s "$VEILLE_PID" ]] && kill "$(cat "$VEILLE_PID")" 2>/dev/null
  return 0
}

UUID4_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'

# une variable de l'environnement que le faux claude.exe a vu
vu() { grep -m1 "^$1=" "$FAKE_ENV" | cut -d= -f2-; }

# l'état que la pose écrit : chaque fichier posé, son contenu
etat() {
  sha256sum "$AGENT_DIR/.cap-profile.json" "$AGENT_DIR/.lcars/settings.json" \
    "$AGENT_DIR/.lcars/system-prompt.md" "$AGENT_DIR/.mcp-fleet.json" "$CMD_FILE"
}

# la fenêtre en arrière-plan, claude tenu en vie
fenetre_fond() { # sans argument : la fenêtre posée telle quelle
  : > "$FAKE_HOLD_FILE"
  lance_fenetre >"$BATS_TEST_TMPDIR/fenetre.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 test -s "$FAKE_PID"
}

# Git Bash qui refuse de changer les droits du répertoire d'exécution, comme sur winbench2 : `install`
# le crée puis échoue sur son mode, `chmod` échoue ; tout autre chemin passe aux vrais outils
droits_refuses() {
  local o vrai
  for o in install chmod; do
    vrai="$(readlink "$GITBIN/$o")"
    rm -f "$GITBIN/$o"
    cat > "$GITBIN/$o" <<D
#!$(type -P bash)
for a in "\$@"; do
  case "\$a" in
    */.lcars/run | */.lcars/run/)
      [[ "$o" != install ]] || "$(type -P mkdir)" -p -- "\$a"
      echo "$o: cannot change permissions of ‘\$a’: Permission denied" >&2
      exit 1 ;;
  esac
done
exec "$vrai" "\$@"
D
    "$(type -P chmod)" +x "$GITBIN/$o"
  done
}

# probe_tenir.sh joué dans la fenêtre, ses arguments donnés tels quels, sous le HOME de l'agent
tenir() {
  local -a envs=()
  mapfile -t envs < <(win_session)
  run env -i "${envs[@]}" HOME="${TENIR_HOME:-$AGENT_DIR}" "$GITBIN/bash" "$PROBE_REPO/probe/bin/probe_tenir.sh" "$@"
}

# ─── la pose ───────────────────────────────────────────────────────────────────────────────────────

@test "pose Windows : sans élévation — ni sudo, ni runas, ni tâche planifiée, ni registre ; la fenêtre ouverte par cmd.exe" {
  grep -qxF "cmd.exe //d //c $(win "$CMD_FILE")" "$CALLS"
  refute grep -qE '^(sudo|runas|schtasks|powershell|powershell\.exe|net|reg|useradd|systemctl|visudo|launchctl) ' "$CALLS"
  [ ! -e "$R/etc/sudoers.d" ]
  run pose_windows --sudoers essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"pas de sudo sous Windows"* ]]
}

@test "pose Windows rejouée : même état, aucun « posé : », rien de dupliqué dans le dossier Démarrage" {
  premier="$(etat)"
  run pose_windows essai
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  printf '%s\n' "$output" | refute_out 'posé :'
  [ "$(ls "$STARTUP")" = "$(printf 'lcars-agent.cmd\nlcars-syncthing.cmd')" ]
  [[ "$output" == *"agent de la probe essai posé (fenêtre lcars-agent, session probe-essai)"* ]]
}

@test "pose Windows rejouée : la fenêtre qui tient l'agent n'est pas rouverte, et l'agent pas relancé" {
  fenetre_fond
  cpid="$(cat "$FAKE_PID")"
  : > "$CALLS"
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"l'agent y tourne déjà (pid $(cut -d" " -f1 "$AGENT_DIR/.lcars/run/tenir")), il n'est pas relancé"* ]]
  refute grep -q '^cmd.exe .*lcars-agent\.cmd' "$CALLS"
  kill -0 "$cpid"
}

@test "pose Windows : la fenêtre changée est réécrite ; celle qui tient l'agent est arrêtée (claude avec), la nouvelle ouverte" {
  fenetre_fond
  cpid="$(cat "$FAKE_PID")"
  : > "$CALLS"
  run pose_windows autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"posé : $CMD_FILE"* ]]
  [[ "$output" == *"l'ancienne est arrêtée, l'agent est relancé dans la nouvelle"* ]]
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
  grep -qxF "cmd.exe //d //c $(win "$CMD_FILE")" "$CALLS"
  grep -q ' autre'$'\r''$' "$CMD_FILE"
}

@test "pose Windows : --unit imprime la fenêtre que la pose écrit, sans rien poser" {
  cmp <(pose_windows --unit essai) "$CMD_FILE"
  rm -rf "$AGENT_DIR/.lcars" "$CMD_FILE"
  : > "$CALLS"
  run pose_windows --unit essai
  [ "$status" -eq 0 ]
  [ ! -e "$AGENT_DIR/.lcars" ]
  [ ! -e "$CMD_FILE" ]
  [ ! -s "$CALLS" ]
}

@test "pose Windows : sans jq (Git Bash n'en a pas), refusée, et rien n'est posé" {
  rm -rf "$AGENT_DIR/.lcars" "$CMD_FILE"
  : > "$CALLS"
  local -a envs=()
  mapfile -t envs < <(win_session)
  run env -i "${envs[@]}" HOME="$HUMAIN_HOME" "$GITBIN/bash" "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"jq introuvable"*"LCARS_JQ_BIN"* ]]
  [ ! -e "$AGENT_DIR/.lcars" ]
  [ ! -e "$CMD_FILE" ]
  [ ! -s "$CALLS" ]
}

# ⚖ capitaine, 2026-11-29 : la machine est un banc — l'agent tourne sous le profil du compte, et se
# sert de son login Claude
@test "fichiers Windows : profil, settings, le prompt Windows et la configuration MCP posés dans le profil de l'humain, le HOME de l'agent — plus de .lcars-agent" {
  [ "$AGENT_DIR" = "$HUMAIN_HOME" ]
  cmp "$PROBE_REPO/probe/agent/cap-profile.json" "$HUMAIN_HOME/.cap-profile.json"
  cmp "$PROBE_REPO/probe/agent/settings.json" "$HUMAIN_HOME/.lcars/settings.json"
  cmp "$PROBE_REPO/probe/agent/system-prompt-windows.md" "$HUMAIN_HOME/.lcars/system-prompt.md"
  cmp "$PROBE_REPO/probe/agent/mcp-fleet.json" "$HUMAIN_HOME/.mcp-fleet.json"
  [ -d "$HUMAIN_HOME/work" ]
  [ -d "$HUMAIN_HOME/.lcars/log" ]
  [ ! -e "$HUMAIN_HOME/.lcars-agent" ]
}

# ─── la fenêtre rendue ─────────────────────────────────────────────────────────────────────────────

@test "fenêtre : UTF-8 d'abord, HOME au profil de l'humain et USERPROFILE laissé, claude, jq et le bash de Git par leur chemin, en CRLF" {
  [ "$(head -2 "$CMD_FILE")" = $'@echo off\r\nchcp 65001 >nul\r' ]
  [ "$(grep -c $'\r$' "$CMD_FILE")" -eq "$(wc -l < "$CMD_FILE")" ]
  grep -qxF "set \"HOME=/$HUMAIN_HOME\""$'\r' "$CMD_FILE"
  # la fenêtre ne pose HOME qu'une fois, au profil, et ne redéfinit pas USERPROFILE
  [ "$(grep -c '^set "HOME=' "$CMD_FILE")" -eq 1 ]
  refute grep -qi '^set "USERPROFILE=' "$CMD_FILE"
  refute grep -qF '.lcars-agent' "$CMD_FILE"
  grep -qxF "set \"LCARS_CLAUDE_BIN=/$HUMAIN_HOME/.local/bin/claude.exe\""$'\r' "$CMD_FILE"
  grep -qxF "set \"LCARS_JQ_BIN=/$JQ_EXE\""$'\r' "$CMD_FILE"
  grep -qxF "set \"LCARS_PROBE_GIT_BASH=$(win "$GITROOT")\\bin\\bash.exe\""$'\r' "$CMD_FILE"
  grep -qxF "start \"probe-essai\" /d \"$(win "$AGENT_DIR")\" /normal \"$(win "$GITROOT")\\bin\\bash.exe\" \"/$PROBE_REPO/probe/bin/probe_tenir.sh\" essai"$'\r' "$CMD_FILE"
}

@test "fenêtre : un % d'un chemin est doublé, cmd le lirait comme une variable" {
  mkdir -p "$R/a%b"
  ln -s "$JQ_EXE" "$R/a%b/jq.exe"
  local -a envs=()
  mapfile -t envs < <(win_session)
  run env -i "${envs[@]}" HOME="$HUMAIN_HOME" LCARS_JQ_BIN="$R/a%b/jq.exe" "$GITBIN/bash" "$PROBE_POSE" --unit essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"set \"LCARS_JQ_BIN=/$R/a%%b/jq.exe\""* ]]
}

@test "rien en dur : un autre profil, un autre dossier Démarrage — la fenêtre et le répertoire de l'agent les suivent" {
  autre="$R/Profils/quelqu-un"
  mkdir -p "$autre/AppData/Roaming"
  local -a envs=()
  mapfile -t envs < <(win_session | sed -E "s#^USERPROFILE=.*#USERPROFILE=$(win "$autre" | sed 's/\\/\\\\/g')#; s#^APPDATA=.*#APPDATA=$(win "$autre/AppData/Roaming" | sed 's/\\/\\\\/g')#")
  run env -i "${envs[@]}" HOME="$autre" LCARS_JQ_BIN="$JQ_EXE" "$GITBIN/bash" "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  c="$autre/AppData/Roaming/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd"
  grep -qxF "set \"HOME=/$autre\""$'\r' "$c"
  grep -qxF "set \"LCARS_CLAUDE_BIN=/$autre/.local/bin/claude.exe\""$'\r' "$c"
  [ -s "$autre/.lcars/system-prompt.md" ]
}

@test "rien en dur : ni lettre de lecteur, ni Program Files, ni profil, ni machine dans le code de Windows" {
  for f in probe/bin/probe_pose.sh probe/bin/probe_launch.sh probe/bin/probe_tenir.sh probe/bin/probe_jq.sh \
    probe/bin/probe_veille.py runtime/priv/spawner/wake_hook.sh; do
    code="$(grep -vE '^[[:space:]]*#' "$PROBE_REPO/$f")"
    printf '%s\n' "$code" | refute_out -i '(^|[^A-Za-z])[a-z]:[\\/]|program files|/c/users|users[\\/]|winbench|\bsg\b'
  done
}

# ─── la configuration et le login Claude du compte ─────────────────────────────────────────────────
# ⚖ capitaine, 2026-11-29 : la machine est un banc, pas le poste de l'humain — l'agent partage sa
# configuration et son login Claude ; le .claude.json d'avant l'agent est gardé, une fois

@test "compte Windows : la garde puis claude.exe tournent sous le profil du compte — HOME et USERPROFILE ceux de la session, que ni la fenêtre ni le lanceur ne redéfinissent" {
  : > "$AUTH_HOME"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME $(win "$HUMAIN_HOME")" ]
  [ "$(vu HOME)" = "$HUMAIN_HOME" ]
  [ "$(vu USERPROFILE)" = "$(win "$HUMAIN_HOME")" ]
  # le .claude.json que claude_launch.sh réécrit est celui du profil, celui que claude.exe lit
  [ "$(jq -r '.projects | keys[]' "$HUMAIN_HOME/.claude.json")" = "/$HUMAIN_HOME/work" ]
  # HOME et USERPROFILE d'accord : rien à dire au journal
  refute grep -qF "n'est pas HOME" "$LOG"
}

@test "compte Windows : un USERPROFILE qui n'est pas le HOME de la fenêtre est gardé tel quel, et dit au journal" {
  run lance_fenetre --lanceur USERPROFILE='W:\ailleurs'
  [ "$status" -eq 3 ]
  [ "$(vu USERPROFILE)" = 'W:\ailleurs' ]
  grep -qF "probe: ⚠ USERPROFILE « W:\ailleurs » n'est pas HOME ($(win "$HUMAIN_HOME"))" "$LOG"
}

@test "compte Windows : le lanceur ne pose ni HOME ni USERPROFILE" {
  grep -vE '^[[:space:]]*#' "$PROBE_LAUNCH" | refute_out '^[[:space:]]*(export[[:space:]]+)?(USERPROFILE|HOME)=|export[[:space:]]+(USERPROFILE|HOME)([[:space:]]|$)'
}

@test "compte Windows : la pose garde, une fois, le .claude.json d'avant l'agent — le lanceur le réécrit ensuite" {
  avant="$BATS_TEST_TMPDIR/claude.json.humain"
  cp "$HUMAIN_HOME/.claude.json" "$avant"
  copie="$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  cmp "$avant" "$copie"
  grep -qF "$JETON_HUMAIN" "$copie"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  refute cmp -s "$avant" "$HUMAIN_HOME/.claude.json"
  run pose_windows essai
  [ "$status" -eq 0 ]
  cmp "$avant" "$copie"
  [ "$(cat "$HUMAIN_HOME/.claude/settings.json")" = '{"model": "celui de l humain"}' ]
}

# chaque chemin du PC factice, son mode, sa taille et sa date : ce qu'un fichier illisible laisse voir
# de lui, et qui bouge s'il est déplacé ou réécrit
etat_meta() {
  ( cd "$R" && find . -printf '%p %m %y %s %T@\n' | LC_ALL=C sort )
}

@test "copie Windows : un .claude.json illisible arrête la première pose avant toute écriture — le fichier, son propriétaire, son mode et le geste, rien de son contenu ; réparé, la pose va au bout" {
  [[ "$(id -u)" -ne 0 ]] || skip "root lit un fichier en mode 000 : le témoin se joue sous un compte sans privilège"
  rm -rf "$AGENT_DIR/.lcars" "$AGENT_DIR/work" "$AGENT_DIR/.cap-profile.json" "$AGENT_DIR/.mcp-fleet.json" "$CMD_FILE"
  avant="$BATS_TEST_TMPDIR/claude.json.humain"
  cp "$HUMAIN_HOME/.claude.json" "$avant"
  chmod 000 "$HUMAIN_HOME/.claude.json"
  proprio="$(stat -c %U:%G "$HUMAIN_HOME/.claude.json")"
  vu_win="$(win "$HUMAIN_HOME/.claude.json")"
  premier="$(etat_meta)"
  : > "$CALLS"
  run pose_windows essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe_pose: ÉCHEC — $vu_win est illisible par le compte sg (propriétaire $proprio, mode ----------"* ]]
  [[ "$output" == *"Le geste qui le répare : dans une console administrateur, « takeown /f \"$vu_win\" », puis « icacls \"$vu_win\" /grant \"sg:F\" » — puis rejoue la pose"* ]]
  printf '%s\n' "$output" | refute_out '^cp:|Permission denied'
  printf '%s\n' "$output" | refute_out "$JETON_HUMAIN|témoin|oauthAccount"
  # rien d'écrit ni de déplacé : ni home, ni fenêtre ; ni cmd.exe, ni élévation
  [ "$(etat_meta)" = "$premier" ]
  [ ! -e "$AGENT_DIR/.lcars" ]
  [ ! -e "$CMD_FILE" ]
  [ ! -s "$CALLS" ]
  chmod u+rw "$HUMAIN_HOME/.claude.json"
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"copie du .claude.json d'avant l'agent"* ]]
  [[ "$output" == *"agent de la probe essai posé (fenêtre lcars-agent, session probe-essai)"* ]]
  cmp "$avant" "$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  [ -s "$CMD_FILE" ]
}

@test "copie Windows : sans .claude.json, rien à copier ; une copie déjà faite, rien à lire — la pose va au bout sans refus" {
  copie="$HUMAIN_HOME/.lcars/claude.json.avant-agent"
  gardee="$BATS_TEST_TMPDIR/copie"
  cp "$copie" "$gardee"
  [[ "$(id -u)" -eq 0 ]] || chmod 000 "$HUMAIN_HOME/.claude.json"
  run pose_windows essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'illisible|copie du .claude.json|ÉCHEC'
  cmp "$gardee" "$copie"
  rm -f "$HUMAIN_HOME/.claude.json" "$copie"
  run pose_windows essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'illisible|copie du .claude.json|ÉCHEC'
  [ ! -e "$copie" ]
}

@test "compte Windows : la pose dit le login du compte quand il est là, et ne demande de login que s'il manque — sans HOME ni USERPROFILE posés" {
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"login Claude : celui du compte, déjà là — l'agent s'en sert"* ]]
  printf '%s\n' "$output" | refute_out 'auth login|USERPROFILE=|HOME='
  win_login false
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"login Claude du compte absent"*"« \"$(win "$HUMAIN_HOME/.local/bin/claude.exe")\" auth login »"* ]]
  printf '%s\n' "$output" | refute_out 'USERPROFILE=|HOME='
}

# ─── la garde du login ─────────────────────────────────────────────────────────────────────────────

@test "garde Windows : claude.exe, sous le profil du compte, ne se voit pas connecté — rien n'est lancé, sortie 0, la fenêtre ne relance pas" {
  win_login false
  : > "$AUTH_HOME"
  run lance_fenetre
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_ARGV" ]
  [ "$(wc -l < "$AUTH_HOME")" -eq 1 ]
  [ "$(cat "$AUTH_HOME")" = "$HUMAIN_HOME $(win "$HUMAIN_HOME")" ]
  grep -qF "login Claude du compte absent (« claude auth status » sous HOME=$HUMAIN_HOME et USERPROFILE=$(win "$HUMAIN_HOME")" "$LOG"
  grep -qF "« \"$(win "$HUMAIN_HOME/.local/bin/claude.exe")\" auth login »" "$LOG"
  refute grep -qF 'set "USERPROFILE=' "$LOG"
  [[ "$output" == *"le lanceur est sorti en 0"*"la fenêtre ne le relance pas"* ]]
}

@test "garde Windows : une sortie de « auth status » qui n'est pas du JSON vaut absent ; le login fait après coup suffit" {
  win_login autre
  run lance_fenetre --lanceur
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_ARGV" ]
  win_login true
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
}

@test "garde Windows : le login absent ne compte pas comme un démarrage du HALT" {
  win_login false
  for _ in 1 2 3 4 5 6 7; do
    run lance_fenetre --lanceur
    [ "$status" -eq 0 ]
  done
  [ ! -e "$AGENT_DIR/.lcars/state/halt" ]
  win_login true
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
}

# ─── le lanceur ────────────────────────────────────────────────────────────────────────────────────

@test "lanceur Windows : le vrai claude_launch.sh sans tmux, label probe-<nom>, le prompt Windows, append malgré le jq en CRLF, un UUID v4 neuf" {
  # le PATH de la fenêtre est celui de Git Bash du relevé
  ( PATH="$WDOUBLES:$GITBIN:$SYSTEM32"
    for o in flock setsid tmux jq; do refute command -v "$o"; done )
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  argv_pair --append-system-prompt-file "$AGENT_DIR/.lcars/system-prompt.md"
  argv_pair --permission-mode bypassPermissions
  argv_pair --settings "$AGENT_DIR/.lcars/settings.json"
  argv_pair --allowedTools "$(jq -r '.spec.scope.allowedTools | join(",")' "$PROBE_REPO/probe/agent/cap-profile.json")"
  [[ "$(argv_value --session-id)" =~ $UUID4_RE ]]
  refute grep -q $'\r' "$FAKE_ARGV"
  [ "$(vu LCARS_JQ_BIN)" -ef "$PROBE_REPO/probe/bin/probe_jq.sh" ]
  [ -z "$(vu TMUX)" ]
  refute grep -q '^bash-wsl ' "$CALLS"
}

@test "lanceur Windows : claude.exe voit les chemins sous leur forme Windows — USERPROFILE, le bash de Git, le cwd et le pod dir" {
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  [ "$(vu USERPROFILE)" = "$(win "$AGENT_DIR")" ]
  [ "$(vu CLAUDE_CODE_GIT_BASH_PATH)" = "$(win "$GITROOT")\\bin\\bash.exe" ]
  [ "$(vu LCARS_POD_CWD)" = "/$AGENT_DIR/work" ]
  [ "$(vu LCARS_POD_DIR)" = "/$AGENT_DIR" ]
  # le .claude.json que claude_launch.sh réécrit est celui de l'agent, sa clé le cwd que claude.exe voit
  [ "$(jq -r '.projects | keys[]' "$AGENT_DIR/.claude.json")" = "/$AGENT_DIR/work" ]
  # le bash que trouvent ses hooks et son MCP est celui de Git, devant celui de WSL
  [ "$(PATH="$(vu PATH)" type -P bash)" = "$GITBIN/bash" ]
}

# ⚖ capitaine, 2026-11-29 : ni consigne « Bash d'abord », ni session en arrière-plan — à valeur fixe.
@test "lanceur Windows : claude.exe voit CLAUDE_CODE_THRIFTY_SONIC=0 et CLAUDE_CODE_DISABLE_AGENT_VIEW=1, même posées autrement par la fenêtre" {
  run lance_fenetre --lanceur CLAUDE_CODE_THRIFTY_SONIC=1 CLAUDE_CODE_DISABLE_AGENT_VIEW=0
  [ "$status" -eq 3 ]
  [ -s "$FAKE_ENV" ]
  [ "$(vu CLAUDE_CODE_THRIFTY_SONIC)" = 0 ]
  [ "$(vu CLAUDE_CODE_DISABLE_AGENT_VIEW)" = 1 ]
}

@test "lanceur Windows : claude a la console de la fenêtre — son entrée est celle de la fenêtre, pas /dev/null" {
  : > "$FAKE_STDIN_ON"
  echo "frappé dans la console" | lance_fenetre --lanceur >/dev/null 2>&1 || true
  [ "$(cat "$FAKE_STDIN")" = "frappé dans la console" ]
  rm -f "$FAKE_STDIN"
  echo "frappé dans la fenêtre" | lance_fenetre >/dev/null 2>&1 &
  LPID=$!
  wait_for 10 test -s "$FAKE_STDIN"
  [ "$(cat "$FAKE_STDIN")" = "frappé dans la fenêtre" ]
}

@test "holder Windows : claude tué, le lanceur sort en 3, la fenêtre le relance après sa pause, sur la même conversation" {
  transcript 11111111-2222-4333-8444-555555555555 1
  fenetre_fond
  premier="$(cat "$FAKE_PID")"
  kill "$premier"
  wait_for 10 eval '[ "$(cat "$FAKE_PID")" != "'"$premier"'" ]'
  kill -0 "$(cat "$FAKE_PID")"
  argv_pair --resume 11111111-2222-4333-8444-555555555555
  grep -q "la session de l'agent est terminée (claude est sorti ou a été tué) — sa fenêtre la relance" "$LOG"
  grep -q "le lanceur est sorti en 3 — relancé dans 0.1 s" "$LOG"
}

@test "holder Windows : SIGTERM à la fenêtre arrête le lanceur et claude, sort en 0, et retire son verrou" {
  fenetre_fond
  cpid="$(cat "$FAKE_PID")"
  [ "$(cut -d' ' -f1 "$AGENT_DIR/.lcars/run/tenir")" = "$LPID" ]
  kill -TERM "$LPID"
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
  [ ! -e "$AGENT_DIR/.lcars/run/tenir" ]
  # la fenêtre se ferme : sa cause reste au journal
  grep -qF "probe: arrêt demandé (SIGTERM) : le lanceur et claude sont arrêtés — la fenêtre se ferme" "$LOG"
}

@test "un agent par machine : une seconde fenêtre ne lance rien, et le lanceur joué à la main à côté d'elle refuse" {
  fenetre_fond
  cpid="$(cat "$FAKE_PID")"
  run lance_fenetre
  [ "$status" -eq 0 ]
  [[ "$output" == *"déjà tenu par une autre fenêtre (pid $(cut -d" " -f1 "$AGENT_DIR/.lcars/run/tenir"))"* ]]
  run lance_fenetre --lanceur
  [ "$status" -eq 0 ]
  [[ "$output" == *"l'agent est déjà tenu par sa fenêtre (probe_tenir.sh, pid $LPID)"* ]]
  [ "$(cat "$FAKE_PID")" = "$cpid" ]
  # le verrou d'un autre boot ne compte pas
  printf '%s 1600000000\n' "$LPID" > "$AGENT_DIR/.lcars/run/tenir"
  rm -f "$FAKE_HOLD_FILE"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
}

# ─── le répertoire d'exécution, et la cause de chaque sortie de la fenêtre ─────────────────────────

@test "droits Windows : Git Bash refuse de changer les droits de ~/.lcars/run (winbench2) — le lanceur et la fenêtre démarrent quand même l'agent" {
  droits_refuses
  # le refus est bien celui du relevé, et il ne touche que ce répertoire
  run env PATH="$GITBIN" install -d -m 0700 "$BATS_TEST_TMPDIR/x/.lcars/run"
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot change permissions of ‘$BATS_TEST_TMPDIR/x/.lcars/run’: Permission denied"* ]]
  env PATH="$GITBIN" install -d -m 0700 "$BATS_TEST_TMPDIR/y"
  # le répertoire absent : le lanceur le crée, et claude est lancé
  rm -rf "$AGENT_DIR/.lcars/run"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --remote-control probe-essai
  [ -d "$AGENT_DIR/.lcars/run" ]
  # le répertoire présent : la fenêtre tient l'agent, et son verrou est posé
  rm -f "$FAKE_PID"
  fenetre_fond
  kill -0 "$(cat "$FAKE_PID")"
  [ "$(cut -d' ' -f1 "$AGENT_DIR/.lcars/run/tenir")" = "$LPID" ]
  refute grep -qF "Permission denied" "$LOG" "$BATS_TEST_TMPDIR/fenetre.log"
}

@test "journal de la fenêtre : chaque erreur de mise en place de probe_tenir.sh y laisse sa cause, et la fenêtre aussi" {
  : > "$LOG"
  tenir
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERR: usage: "*"probe_tenir.sh <nom>"* ]]
  grep -qF "probe: ERR: usage: " "$LOG"
  tenir Essai
  [ "$status" -eq 1 ]
  grep -qF "probe: ERR: nom de probe « Essai » hors de [a-z0-9-]{1,32}" "$LOG"
  run lance_fenetre LCARS_PROBE_RELANCE_PAUSE=bientot
  [ "$status" -eq 1 ]
  [[ "$output" == *"LCARS_PROBE_RELANCE_PAUSE « bientot » n'est pas un nombre de secondes"* ]]
  grep -qF "probe: ERR: LCARS_PROBE_RELANCE_PAUSE « bientot » n'est pas un nombre de secondes" "$LOG"
  # le répertoire d'exécution qui ne se crée pas : la commande et son erreur sont dites
  rm -rf "$AGENT_DIR/.lcars/run"
  : > "$AGENT_DIR/.lcars/run"
  run lance_fenetre
  [ "$status" -eq 1 ]
  grep -qF "probe: ERR: « mkdir -p $AGENT_DIR/.lcars/run » a échoué : " "$LOG"
  # toute autre commande en échec (set -e) : nommée, avec sa ligne et sa sortie
  rm -f "$AGENT_DIR/.lcars/run"
  mkdir -p "$AGENT_DIR/.lcars/run/tenir.tmp"
  run lance_fenetre
  [ "$status" -eq 1 ]
  grep -qE '^probe: ERR: la fenêtre sort en 1 — échec de « printf .* » \(ligne [0-9]+, sortie 1\)$' "$LOG"
  [ ! -e "$FAKE_ARGV" ]
  # chaque sortie, une ligne, et une seule
  [ "$(wc -l < "$LOG")" -eq 5 ]
}

@test "journal de la fenêtre : le journal qui ne s'ouvre pas, ou HOME absent — la cause sur la sortie d'erreur seule" {
  TENIR_HOME="$R/nulle-part" tenir essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERR: HOME « $R/nulle-part » absent"* ]]
  [ ! -e "$R/nulle-part" ]
  rm -rf "$AGENT_DIR/.lcars/log"
  : > "$AGENT_DIR/.lcars/log"
  tenir essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"ERR: le journal $AGENT_DIR/.lcars/log/agent.log ne s'ouvre pas en écriture"* ]]
  [ ! -e "$FAKE_ARGV" ]
}

@test "conversation Windows : le transcript du dossier que claude.exe nomme d'après son cwd est repris par --resume" {
  transcript aaaaaaaa-0000-4000-8000-000000000001 1 "2026-01-01 00:00"
  transcript cccccccc-0000-4000-8000-000000000003 1
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --resume cccccccc-0000-4000-8000-000000000003
  # le dossier dérive du cwd vu par claude.exe, pas du chemin de Git Bash
  [ "$PROJECTS" != "$AGENT_DIR/.claude/projects/$(printf '%s' "$AGENT_DIR/work" | sed 's/[^A-Za-z0-9]/-/g')" ]
}

# ─── le prompt et les outils de ce lancement ───────────────────────────────────────────────────────
# Les règles du geste ont leurs témoins dans probe_reprise_test.py.

@test "prompt et outils Windows : périmés dans le transcript, ils en sont retirés avant claude ; la conversation est reprise entière" {
  id=11111111-2222-4333-8444-555555555555
  outils_servis
  transcript_vendor "$id" perime
  [ "$(enregistrements "$id")" = "$(printf 'prompt=true outils=-\nprompt=true outils=5')" ]
  avant="$(autres_lignes "$id")"
  run lance_fenetre --lanceur LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(enregistrements "$id")" = "$(printf 'prompt=false outils=-\nprompt=false outils=0')" ]
  [ "$(autres_lignes "$id")" = "$avant" ]
  [[ "$output" == *"2 enregistrement(s) du prompt système retiré(s)"*"1 enregistrement(s) d'outils vidé(s) (une définition servie a changé)"* ]]
  # par py -3, le transcript sous la forme que le python natif lit
  grep -qE "^py -3 -I -B /+${PROBE_REPO#/}/probe/bin/probe_reprise\.py essai /$AGENT_DIR /$PROJECTS/$id\.jsonl$" "$CALLS"
  grep -q "du prompt système retiré(s)" "$LOG"
}

@test "prompt et outils Windows : ceux de ce lancement, le transcript n'est pas touché ; incompris, il reste intact et le journal dit la cause" {
  id=11111111-2222-4333-8444-555555555555
  outils_servis
  transcript_vendor "$id" courant
  avant="$(sha256sum "$PROJECTS/$id.jsonl")"
  run lance_fenetre --lanceur LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(sha256sum "$PROJECTS/$id.jsonl")" = "$avant" ]
  [[ "$output" == *"transcript non touché"* ]]
  transcript_vendor "$id" perime
  printf '{"type":"assistant","mess' >> "$PROJECTS/$id.jsonl"
  avant="$(sha256sum "$PROJECTS/$id.jsonl")"
  run lance_fenetre --lanceur LCARS_PROBE_ROOT="$R"
  [ "$status" -eq 3 ]
  argv_pair --resume "$id"
  [ "$(sha256sum "$PROJECTS/$id.jsonl")" = "$avant" ]
  [[ "$output" == *"laissé intact"*"la ligne 8 n'est pas du JSON"* ]]
}

# ─── le message de reprise, remis par le vrai wake_hook.sh sans flock ─────────────────────────────

@test "reprise Windows après reboot (btime changé) : le message dit reboot et de vérifier les tâches détachées, remis sans flock" {
  run lance_fenetre --lanceur
  transcript 11111111-2222-4333-8444-555555555555 1
  printf 'btime 1700000999\n' > "$LCARS_PROBE_STAT_FILE"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --resume 11111111-2222-4333-8444-555555555555
  win_livre SessionStart
  [ "$status" -eq 0 ]
  [ "$(jq -r '.hookSpecificOutput.watchPaths[0]' <<<"$output")" = "/$AGENT_DIR/turn.flag" ]
  win_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" =~ ^RÉVEIL\ LCARS\ \([0-9]{2}:[0-9]{2}:[0-9]{2}\)\ :\ reprise\ après\ un\ reboot\ de\ la\ machine ]]
  [[ "$output" == *"vérifie lesquelles tournent encore"*"journal de travail"* ]]
  [ "$(cat "$AGENT_DIR/turn.flag.seen")" = "$(cat "$AGENT_DIR/turn.flag")" ]
  [ ! -e "$AGENT_DIR/turn.flag.lock.d" ]
  [ "$(cat "$AGENT_DIR/.lcars/state/boot_id")" = 1700000999 ]
  # remis une fois : un second FileChanged sur le même jeton se tait
  win_livre FileChanged
  [ "$status" -eq 0 ]
  refute grep -q '^bash-wsl ' "$CALLS"
}

@test "reprise Windows après relance (même btime) : le message dit relance, pas reboot" {
  run lance_fenetre --lanceur
  transcript 11111111-2222-4333-8444-555555555555 1
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  win_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent, la machine n'a pas redémarré"* ]]
  printf '%s\n' "$output" | refute_out 'reboot'
}

@test "wake_hook sans flock : un verrou tenu fait attendre puis renoncer ; un verrou laissé par un mort (plus de 3 s) est repris" {
  run lance_fenetre --lanceur
  transcript 11111111-2222-4333-8444-555555555555 1
  run lance_fenetre --lanceur
  # un détenteur vivant : son verrou reste frais tout le temps de l'attente
  mkdir "$AGENT_DIR/turn.flag.lock.d"
  ( for _ in $(seq 70); do touch "$AGENT_DIR/turn.flag.lock.d"; sleep 0.1; done ) 3>&- &
  frais=$!
  debut=$(date +%s)
  win_livre FileChanged
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ $(( $(date +%s) - debut )) -ge 4 ]
  [ ! -e "$AGENT_DIR/turn.flag.seen" ]
  kill "$frais" 2>/dev/null; wait "$frais" 2>/dev/null || true
  [ -d "$AGENT_DIR/turn.flag.lock.d" ]
  touch -d '-10 seconds' "$AGENT_DIR/turn.flag.lock.d"
  win_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent"* ]]
  [ ! -e "$AGENT_DIR/turn.flag.lock.d" ]
}

# la conversation continuée dans une autre session (architecte d'als-app, 2026-11-28) : le processus de
# la première vit encore, avec les mêmes hooks, sur le même turn.flag. claude.exe donne au hook le
# chemin Windows de son transcript : le hook le relit par cygpath, et sans flock
@test "réveil Windows d'une conversation continuée : la session vivante prend le jeton, la parquée ni avant ni après, et ne marque rien livré" {
  run lance_fenetre --lanceur
  transcript 11111111-2222-4333-8444-555555555555 1
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  parquee=11111111-2222-4333-8444-555555555555
  vivante=22222222-3333-4444-8555-666666666666
  continuee "$parquee" "$vivante"
  [[ "$(win "$PROJECTS/$parquee.jsonl")" == W:*\\* ]]
  # la parquée d'abord : elle se tait et ne marque rien livré
  win_livre FileChanged "$(evenement "$parquee" "$(win "$PROJECTS/$parquee.jsonl")")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$AGENT_DIR/turn.flag.seen" ]
  win_livre FileChanged "$(evenement "$vivante" "$(win "$PROJECTS/$vivante.jsonl")")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"reprise après une relance de l'agent"* ]]
  [ "$(cat "$AGENT_DIR/turn.flag.seen")" = "$(cat "$AGENT_DIR/turn.flag")" ]
  [ ! -e "$AGENT_DIR/turn.flag.lock.d" ]
  # la vivante d'abord, sur un jeton neuf : la parquée ne le reprend pas
  printf 'tok-2 info : #543 LIVRÉE\n' > "$AGENT_DIR/turn.flag"
  win_livre FileChanged "$(evenement "$vivante" "$(win "$PROJECTS/$vivante.jsonl")")"
  [ "$status" -eq 2 ]
  [[ "$output" == *": info : #543 LIVRÉE"* ]]
  win_livre FileChanged "$(evenement "$parquee" "$(win "$PROJECTS/$parquee.jsonl")")"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(cat "$AGENT_DIR/turn.flag.seen")" = "tok-2 info : #543 LIVRÉE" ]
  refute grep -q '^bash-wsl ' "$CALLS"
}

# ─── le réseau ─────────────────────────────────────────────────────────────────────────────────────

@test "réseau Windows : démarré sans réseau, claude est relancé par son pid quand la cible répond, et la cause est gardée" {
  port="$(reseau_port_libre)"
  : > "$FAKE_HOLD_FILE"
  lance_fenetre --lanceur LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$port" LCARS_PROBE_RESEAU_BORNE=1 \
    >"$BATS_TEST_TMPDIR/lanceur.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 test -s "$FAKE_PID"
  cpid="$(cat "$FAKE_PID")"
  reseau_ouvre "$port"
  wait_for 10 eval '! kill -0 '"$LPID"' 2>/dev/null'
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 3 ]
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
  grep -q "l'agent, démarré sans lui, est relancé pour rejoindre la messagerie" "$LOG"
  [ -s "$AGENT_DIR/.lcars/state/relance_reseau" ]
}

# ─── le HALT ───────────────────────────────────────────────────────────────────────────────────────

@test "HALT Windows : la fenêtre relance, le sixième démarrage en 60 s ne lance rien, pose l'état, et la fenêtre se ferme (0)" {
  run lance_fenetre
  [ "$status" -eq 0 ]
  [ "$(grep -c 'probe: probe-essai — session' "$LOG")" -eq 5 ]
  [[ "$output" == *"probe: HALT — 6 démarrages en moins de 60 s"*"rm $AGENT_DIR/.lcars/state/halt"*"rouvrir l'agent (lcars-agent.cmd, dossier Démarrage)"* ]]
  [ "$(head -1 "$AGENT_DIR/.lcars/state/halt")" = 1700000000 ]
  [[ "$output" == *"le lanceur est sorti en 0"* ]]
  # tant qu'il est là, la fenêtre rouverte ne lance rien
  rm -f "$FAKE_ARGV"
  run lance_fenetre
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe: HALT ("*"6 démarrages en moins de 60 s)"* ]]
  [ ! -e "$FAKE_ARGV" ]
}

@test "HALT Windows : levé par son retrait, ou par un redémarrage de la machine (btime changé)" {
  for _ in 1 2 3 4 5 6; do run lance_fenetre --lanceur; done
  [ -e "$AGENT_DIR/.lcars/state/halt" ]
  rm "$AGENT_DIR/.lcars/state/halt"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  for _ in 1 2 3 4 5 6; do run lance_fenetre --lanceur; done
  [ -e "$AGENT_DIR/.lcars/state/halt" ]
  printf 'btime 1700000999\n' > "$LCARS_PROBE_STAT_FILE"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  [ ! -e "$AGENT_DIR/.lcars/state/halt" ]
}

# ─── le courrier ───────────────────────────────────────────────────────────────────────────────────
# Le lanceur, tel que la fenêtre posée le joue, lance le veilleur du courrier par le python de la probe
# (`py -3`, dont la doublure joue ces gestes par le vrai python3), le chemin de turn.flag sous la forme
# que le python natif lit. La CI tourne sous Linux : le python du veilleur y lit l'état sous la racine
# du témoin (LCARS_PROBE_ROOT) ; ses chemins sous le profil d'un vrai Windows sont épinglés par
# probe_courrier_test.py.

@test "courrier Windows : le veilleur par py -3, lancé par la fenêtre avec l'agent, le réveille par turn.flag — remis par le vrai wake_hook.sh" {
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
  lance_fenetre --lanceur LCARS_PROBE_ROOT="$R" >"$BATS_TEST_TMPDIR/lanceur.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 grep -q ' info : courrier' "$AGENT_DIR/turn.flag"
  grep -qE "^py -3 -I -B /+${PROBE_REPO#/}/probe/superviseur/superviseur\.py courrier regler essai /+${AGENT_DIR#/}/turn\.flag$" "$CALLS"
  grep -qE "^py -3 -I -B /+${PROBE_REPO#/}/probe/superviseur/superviseur\.py courrier veille essai /+${AGENT_DIR#/}/turn\.flag$" "$CALLS"
  wait_for 10 test -s "$FAKE_ENV"
  [ "$(vu LCARS_PROBE_NOM)" = essai ]
  win_livre FileChanged
  [ "$status" -eq 2 ]
  [[ "$output" == "RÉVEIL LCARS ("??:??:??") : info : courrier — 1 arrivé dans $dossier : 20261209T101500Z-als-app.md. "* ]]
  refute grep -q '^bash-wsl ' "$CALLS"
  kill -TERM "$LPID"
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! pgrep -f -- "superviseur.py courrier veille essai" >/dev/null'
}

# ─── la veille et la priorité ──────────────────────────────────────────────────────────────────────

@test "veille Windows : probe_veille.py par py -3, tenue tant que le lanceur vit, lâchée à son SIGTERM" {
  : > "$FAKE_HOLD_FILE"
  lance_fenetre --lanceur >"$BATS_TEST_TMPDIR/lanceur.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 test -s "$FAKE_PID"
  wait_for 5 test -s "$VEILLE_PID"
  grep -qE "^py -3 -I -B /+${PROBE_REPO#/}/probe/bin/probe_veille\.py$" "$CALLS"
  veille="$(cat "$VEILLE_PID")"
  kill -0 "$veille"
  kill -TERM "$LPID"
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$veille"' 2>/dev/null'
}

@test "veille Windows : le lanceur tué sans trap, la veille tient tant que claude vit, et tombe avec lui" {
  : > "$FAKE_HOLD_FILE"
  lance_fenetre --lanceur >"$BATS_TEST_TMPDIR/lanceur.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 test -s "$FAKE_PID"
  wait_for 5 test -s "$VEILLE_PID"
  veille="$(cat "$VEILLE_PID")" cpid="$(cat "$FAKE_PID")"
  kill -KILL "$LPID"
  wait "$LPID" 2>/dev/null || true
  LPID=""
  sleep 0.5
  kill -0 "$veille"
  kill "$cpid"
  wait_for 3 eval '! kill -0 '"$veille"' 2>/dev/null'
}

@test "veille : probe_veille.py retient ES_CONTINUOUS|ES_SYSTEM_REQUIRED jusqu'à la fin de son entrée, sans l'écran, puis la rend" {
  run python3 -I -c '
import importlib.util, io, sys
spec = importlib.util.spec_from_file_location("veille", sys.argv[1])
v = importlib.util.module_from_spec(spec); spec.loader.exec_module(v)
sys.stderr = io.StringIO()
class K32:
    def __init__(s, rend): s.appels, s.rend = [], rend
    def SetThreadExecutionState(s, f): s.appels.append(f); return s.rend
k = K32(0x80000000)
lu = io.BytesIO(b"x" * 10000)
print(v.tenir(k, lu), [hex(a) for a in k.appels], lu.tell())
k = K32(0)
print(v.tenir(k, io.BytesIO(b"")), [hex(a) for a in k.appels])
' "$PROBE_REPO/probe/bin/probe_veille.py"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "0 ['0x80000001', '0x80000000'] 10000" ]
  [ "${lines[1]}" = "1 ['0x80000001']" ]
  # ni ES_DISPLAY_REQUIRED (2), ni ES_AWAYMODE_REQUIRED (0x40)
  refute grep -qE 'ES_DISPLAY_REQUIRED *=|ES_AWAYMODE_REQUIRED *=' "$PROBE_REPO/probe/bin/probe_veille.py"
}

@test "priorité Windows : la fenêtre démarre l'agent en /normal ; ni /low, ni /belownormal, ni nice" {
  grep -qE '^start "probe-essai" /d "[^"]*" /normal ' "$CMD_FILE"
  refute grep -qiE '/(low|belownormal|abovenormal|realtime)( |$)' "$CMD_FILE"
  for f in probe/bin/probe_pose.sh probe/bin/probe_launch.sh probe/bin/probe_tenir.sh; do
    grep -vE '^[[:space:]]*#' "$PROBE_REPO/$f" | refute_out '(^|[^a-z_])(nice|renice|ionice)([^a-z_]|$)|BELOW_NORMAL|IDLE_PRIORITY'
  done
}

# ─── le jq du lanceur ──────────────────────────────────────────────────────────────────────────────

@test "probe_jq.sh : les CR du jq natif retirés, son code de sortie gardé" {
  [ "$(printf '{"a":"append"}' | LCARS_PROBE_JQ="$JQ_EXE" "$PROBE_REPO/probe/bin/probe_jq.sh" -r .a | od -c | head -1)" = \
    "$(printf 'append\n' | od -c | head -1)" ]
  run env LCARS_PROBE_JQ="$JQ_EXE" "$PROBE_REPO/probe/bin/probe_jq.sh" -e '.a == "b"' <<<'{"a":"c"}'
  [ "$status" -eq 1 ]
  run env -u LCARS_PROBE_JQ "$PROBE_REPO/probe/bin/probe_jq.sh" .
  [ "$status" -eq 1 ]
}

# ─── la reprise d'une probe posée avec .lcars-agent ───────────────────────────────────────────────
# Avant le 2026-11-29, l'agent avait un HOME à part, .lcars-agent sous le profil, et son propre login.
# update rejoue la pose : elle reprend la probe, sans geste de l'humain.

@test "reprise Windows : la fenêtre de l'ancien HOME arrêtée, son état, son journal, son travail et sa conversation sous le profil du compte, puis la fenêtre neuve ouverte" {
  ancien_home "$("$WDOUBLES/cygpath" -m "$HUMAIN_HOME/.lcars-agent/work")"
  # la fenêtre d'alors : HOME à l'ancien répertoire, et une fenêtre qui le tient, sur ce boot
  sed -i "s#^set \"HOME=/$HUMAIN_HOME\"#set \"HOME=/$ANCIEN\"#" "$CMD_FILE"
  grep -qF "set \"HOME=/$ANCIEN\"" "$CMD_FILE"
  sleep 300 3>&- &
  vieille=$!
  printf '%s 1700000000\n' "$vieille" > "$ANCIEN/.lcars/run/tenir"
  humain="$(cat "$HUMAIN_HOME/.claude.json")"
  : > "$CALLS"
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"reprise : la fenêtre de l'ancien HOME est arrêtée (pid $vieille), l'agent avec elle"* ]]
  refute kill -0 "$vieille" 2>/dev/null
  # la fenêtre neuve : HOME au profil, ouverte une fois
  grep -qxF "set \"HOME=/$HUMAIN_HOME\""$'\r' "$CMD_FILE"
  [ "$(grep -c '^cmd.exe .*lcars-agent\.cmd' "$CALLS")" -eq 1 ]
  grep -qxF "cmd.exe //d //c $(win "$CMD_FILE")" "$CALLS"
  # ce que l'agent retrouve, sous le profil du compte
  [ "$(head -1 "$HUMAIN_HOME/.lcars/state/halt")" = ancien-boot ]
  [ "$(cat "$HUMAIN_HOME/.lcars/state/demarrages")" = 1700000001 ]
  grep -qF "une ligne d'avant la reprise" "$LOG"
  [ "$(cat "$HUMAIN_HOME/work/journal.md")" = "# le journal de travail de l agent" ]
  [ -s "$HUMAIN_HOME/work/un-clone/f" ]
  [ -s "$PROJECTS/99999999-0000-4000-8000-000000000009.jsonl" ]
  [ -s "$PROJECTS/99999999-0000-4000-8000-000000000009/outil.txt" ]
  # rien du profil de l'humain n'est perdu ; l'ancien HOME n'est ni effacé ni lu
  [ "$(cat "$HUMAIN_HOME/.lcars/claude.json.avant-agent")" = "$humain" ]
  [ "$(cat "$ANCIEN/.claude/.credentials.json")" = "{\"claudeAiOauth\":{\"accessToken\":\"$ANCIEN_JETON\"}}" ]
  grep -qF "Ce répertoire peut être retiré" "$ANCIEN/LISEZMOI.txt"
  # la fenêtre neuve reprend la conversation sous le profil du compte — le HALT d'un autre boot levé
  : > "$AUTH_HOME"
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  argv_pair --resume 99999999-0000-4000-8000-000000000009
  [ ! -e "$HUMAIN_HOME/.lcars/state/halt" ]
  [ "$(sort -u "$AUTH_HOME")" = "$HUMAIN_HOME $(win "$HUMAIN_HOME")" ]
  refute grep -rqF -- "$ANCIEN_JETON" "$HUMAIN_HOME/.lcars" "$HUMAIN_HOME/.claude" "$HUMAIN_HOME/.claude.json"
  # rejouée, la pose ne reprend plus rien
  run pose_windows essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'reprise'
}

@test "reprise Windows : la fenêtre de l'ancien HOME qui ne s'arrête pas arrête la pose, avant tout déplacement — un seul agent" {
  ancien_home "$("$WDOUBLES/cygpath" -m "$HUMAIN_HOME/.lcars-agent/work")"
  ( trap '' TERM; exec sleep 300 ) 3>&- &
  tetue=$!
  printf '%s 1700000000\n' "$tetue" > "$ANCIEN/.lcars/run/tenir"
  : > "$CALLS"
  run pose_windows essai
  kill -KILL "$tetue" 2>/dev/null || true
  [ "$status" -eq 1 ]
  [[ "$output" == *"la fenêtre de l'agent (pid $tetue) ne s'est pas arrêtée en 10 s"* ]]
  refute grep -q '^cmd.exe ' "$CALLS"
  [ -s "$ANCIEN/work/journal.md" ]
  [ ! -e "$ANCIEN/LISEZMOI.txt" ]
}
