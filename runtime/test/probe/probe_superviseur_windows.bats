#!/usr/bin/env bats
# témoins du superviseur d'une probe sous Windows — probe_superviseur_pose.sh, probe_superviseur_tenir.sh,
# probe_fenetre.sh et le python3 du pont dans probe_launch.sh, sur un PC factice
#
# Le PC factice est celui des témoins de l'agent (support/probe_decor, « Windows factice ») : `uname -s`
# rend MINGW64_NT, cygpath et cmd.exe ont leurs doublures, le PATH est celui de Git Bash du relevé de
# winbench2 (le bash de WSL derrière lui, qui note son appel), et l'agent y est déjà posé par le vrai
# probe_pose.sh — le superviseur se pose après lui, sous le compte de l'humain, sans élévation. La
# fenêtre du superviseur est jouée comme Windows la jouerait (lance_sv : les `set` et le `start` du .cmd
# posé, sous env -i), avec le vrai probe_superviseur_tenir.sh et un python factice. Le superviseur
# lui-même sous Windows est épinglé par probe_superviseur_windows_test.py ; ce que Windows en fait est le
# § 17 de probe/protocole.md.

load ../support/refute
load ../support/probe_decor

setup() {
  probe_win_decor
  POSE_SV="$PROBE_REPO/probe/superviseur/probe_superviseur_pose.sh"
  FENETRE_SH="$PROBE_REPO/probe/superviseur/probe_fenetre.sh"
  E="$HUMAIN_HOME/.lcars-probe"
  CMD_SV="$STARTUP/lcars-probe.cmd"
  SV_ARGV="$BATS_TEST_TMPDIR/sv.argv" SV_VIT="$BATS_TEST_TMPDIR/sv.vit" SV_PID="$BATS_TEST_TMPDIR/sv.pid"
  # le python factice du superviseur : il note son argv et son dossier, puis vit (SV_VIT) ou sort en 3
  PY_SV="$BATS_TEST_TMPDIR/py-sv"
  cat > "$PY_SV" <<D
#!/usr/bin/env bash
printf '%s|%s\n' "\$PWD" "\$*" >> "$SV_ARGV"
echo "\$\$" > "$SV_PID"
[[ -e "$SV_VIT" ]] && exec sleep 300
exit 3
D
  chmod +x "$PY_SV"
  POSE_ENV=(LCARS_PROBE_PYTHON="$PY_SV")
  HPID="" LPID=""
  HORS_PROFIL="$(cd "$R" && find . -path ./Users -prune -o -printf '%p %m\n' | LC_ALL=C sort)"
  : > "$CALLS"
}

teardown() {
  [[ -z "$HPID" ]] || kill "$HPID" 2>/dev/null
  [[ -z "$LPID" ]] || kill "$LPID" 2>/dev/null
  rm -f "$SV_VIT" "$FAKE_HOLD_FILE"
  [[ -s "$SV_PID" ]] && kill "$(cat "$SV_PID")" 2>/dev/null
  probe_teardown
  return 0
}

# la pose du superviseur, jouée comme l'humain dans Git Bash (la forme de pose_windows)
pose_sv() {
  local -a envs=()
  mapfile -t envs < <(win_session)
  env -i "${envs[@]}" HOME="$HUMAIN_HOME" "${POSE_ENV[@]}" "$GITBIN/bash" "$POSE_SV" "$@"
}

# un geste de la fenêtre de l'agent, joué comme le superviseur le joue : par le bash de Git, sous
# l'environnement de la session de l'humain
fenetre_sh() {
  local -a envs=()
  mapfile -t envs < <(win_session)
  env -i "${envs[@]}" LCARS_PROBE_FENETRE_ATTENTE=1 "$GITBIN/bash" "$FENETRE_SH" "$@"
}

# la fenêtre du superviseur, jouée comme Windows la jouerait : ses `set`, puis son `start` — le bash et
# le script qu'il nomme, dans son dossier —, sous `env -i` avec l'environnement de session.
# Il finit par exec : à jouer dans un sous-shell (run, &)
lance_sv() {
  local l k v
  local -a envs=() start=()
  mapfile -t envs < <(win_session)
  while IFS= read -r l; do
    l="${l%$'\r'}"
    if [[ "$l" =~ ^set\ \"([A-Za-z_][A-Za-z0-9_]*)=(.*)\"$ ]]; then
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]//%%/%}"
      [[ "$k" != LCARS_PROBE_PYTHON ]] || v="$("$WDOUBLES/cygpath" -u "$v")"
      envs+=("$k=$v")
    elif [[ "$l" =~ ^start\ \"([^\"]*)\"\ /d\ \"([^\"]*)\"\ /min\ /low\ \"([^\"]*)\"\ \"([^\"]*)\"\ ([a-z0-9-]+)$ ]]; then
      start=("${BASH_REMATCH[@]:1}")
    fi
  done < "$CMD_SV"
  [[ "${#start[@]}" -eq 5 ]] || { echo "lance_sv : pas de ligne start lisible dans $CMD_SV" >&2; return 1; }
  cd "$("$WDOUBLES/cygpath" -u "${start[1]}")" || return 1
  exec env -i "${envs[@]}" "$("$WDOUBLES/cygpath" -u "${start[2]}")" "${start[3]}" "${start[4]}"
}

# la fenêtre du superviseur en arrière-plan, le superviseur tenu en vie
sv_fond() {
  : > "$SV_VIT"
  lance_sv >"$BATS_TEST_TMPDIR/sv-fenetre.log" 2>&1 3>&- &
  HPID=$!
  wait_for 10 test -s "$E/run/tenir"
  wait_for 10 test -s "$SV_ARGV"
}

# une variable de l'environnement que le faux claude.exe a vu (la forme de probe_windows.bats)
vu() { grep -m1 "^$1=" "$FAKE_ENV" | cut -d= -f2-; }

# la fenêtre de l'agent en arrière-plan, claude tenu en vie (la forme de probe_windows.bats)
fenetre_fond() {
  : > "$FAKE_HOLD_FILE"
  lance_fenetre >"$BATS_TEST_TMPDIR/fenetre.log" 2>&1 3>&- &
  LPID=$!
  wait_for 10 test -s "$FAKE_PID"
  wait_for 10 test -s "$AGENT_DIR/.lcars/run/tenir"
}

# l'état que la pose écrit : chaque chemin du profil sous .lcars-probe, et le contenu de chaque fichier
etat_sv() {
  ( cd "$HUMAIN_HOME" && find .lcars-probe -path .lcars-probe/log -prune -o -path .lcars-probe/run -prune \
      -o -printf '%p %y\n' | LC_ALL=C sort &&
    find .lcars-probe/etc -type f -exec sha256sum {} + && sha256sum "$CMD_SV" )
}

# ─── la pose ───────────────────────────────────────────────────────────────────────────────────────

@test "pose Windows du superviseur : sous le profil de l'humain, sans élévation ; la fenêtre posée dans le dossier Démarrage et ouverte par cmd.exe" {
  run pose_sv essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"compte : celui de l'humain, sg, sans élévation"* ]]
  for d in mesure courrier syncthing master outils miroirs environnements log run etc; do [ -d "$E/$d" ]; done
  # le rôle master ne se pose pas sous Windows : pas de dépôt, master/ ne reçoit que le master de la fleet
  for d in depot partage depots; do [ ! -e "$E/$d" ]; done
  [ "$(cat "$E/etc/superviseur.json")" = '{"deck": "", "fleet": ""}' ]
  [[ "$output" == *"jeton à poser : $(win "$E/etc/token")"* ]]
  [ -f "$CMD_SV" ]
  grep -qxF "cmd.exe //d //c $(win "$CMD_SV")" "$CALLS"
  [[ "$output" == *"fenêtre lcars-probe : ouverte, et posée dans le dossier Démarrage de l'humain"* ]]
  refute grep -qE '^(sudo|runas|schtasks|powershell|powershell\.exe|net|reg|useradd|systemctl|visudo|launchctl|chown|bash-wsl) ' "$CALLS"
  # rien hors du profil : ni /etc, ni sudoers, ni unité, ni avahi
  [ "$(cd "$R" && find . -path ./Users -prune -o -printf '%p %m\n' | LC_ALL=C sort)" = "$HORS_PROFIL" ]
}

# Git Bash exporte TMP et TEMP (WIN_TEMP, dans la session du décor) : une pose qui nommerait TMP son
# dossier de travail remplacerait la valeur exportée, et le superviseur, lancé derrière le cmd //c,
# hériterait d'un dossier temporaire que la pose supprime en sortant
@test "pose Windows du superviseur : la fenêtre lcars-probe reçoit le TMP et le TEMP de la session, jamais le dossier de travail de la pose" {
  run pose_sv essai
  [ "$status" -eq 0 ]
  e="$CMD_ENVS/lcars-probe.cmd.env"
  [ -s "$e" ]
  [ "$(grep -m1 '^TMP=' "$e")" = "TMP=$WIN_TEMP" ]
  [ "$(grep -m1 '^TEMP=' "$e")" = "TEMP=$WIN_TEMP" ]
  refute grep -E '/probe-(syncthing|superviseur)\.' "$e"
}

@test "pose Windows du superviseur : l'agent n'est pas touché — sa fenêtre et ses fichiers restent tels quels" {
  avant="$(sha256sum "$CMD_FILE" "$AGENT_DIR/.mcp-fleet.json" "$AGENT_DIR/.cap-profile.json")"
  run pose_sv essai
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$CMD_FILE" "$AGENT_DIR/.mcp-fleet.json" "$AGENT_DIR/.cap-profile.json")" = "$avant" ]
  [ "$(ls "$STARTUP" | LC_ALL=C sort)" = "$(printf 'lcars-agent.cmd\nlcars-probe.cmd\nlcars-syncthing.cmd')" ]
}

@test "fenêtre du superviseur : UTF-8 d'abord, le bash de Git par son chemin, minimisée en priorité basse — l'inverse de l'agent —, en CRLF" {
  pose_sv essai >/dev/null
  [ "$(head -2 "$CMD_SV")" = $'@echo off\r\nchcp 65001 >nul\r' ]
  [ "$(grep -c $'\r$' "$CMD_SV")" -eq "$(wc -l < "$CMD_SV")" ]
  grep -qxF "set \"LCARS_PROBE_GIT_BASH=$(win "$GITROOT")\\bin\\bash.exe\""$'\r' "$CMD_SV"
  grep -qxF "set \"LCARS_PROBE_PYTHON=/$PY_SV\""$'\r' "$CMD_SV"
  grep -qxF "start \"lcars-probe essai\" /d \"$(win "$E")\" /min /low \"$(win "$GITROOT")\\bin\\bash.exe\" \"/$PROBE_REPO/probe/superviseur/probe_superviseur_tenir.sh\" essai"$'\r' "$CMD_SV"
  refute grep -qE '/normal|/high|/realtime|/abovenormal' "$CMD_SV"
  grep -q ' /normal ' "$CMD_FILE"
  cmp <(pose_sv --unit essai) "$CMD_SV"
}

@test "fenêtre du superviseur : sans LCARS_PROBE_PYTHON posé, aucun interpréteur n'est écrit (py -3, le défaut)" {
  POSE_ENV=()
  run pose_sv --unit essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'LCARS_PROBE_PYTHON'
}

@test "pose Windows du superviseur rejouée : même état, aucun « posé : », la fenêtre qui le tient n'est pas rouverte" {
  pose_sv essai >/dev/null
  premier="$(etat_sv)"
  sv_fond
  spid="$(cut -d' ' -f1 "$E/run/tenir")"
  : > "$CALLS"
  run pose_sv essai
  [ "$status" -eq 0 ]
  [ "$(etat_sv)" = "$premier" ]
  printf '%s\n' "$output" | refute_out 'posé :'
  [[ "$output" == *"configuration : déjà là (non touchée)"* ]]
  [[ "$output" == *"le superviseur y tourne déjà (pid $spid), il n'est pas relancé"* ]]
  refute grep -q '^cmd.exe ' "$CALLS"
  kill -0 "$HPID"
  [ "$(wc -l < "$SV_ARGV")" -eq 1 ]
}

@test "pose Windows du superviseur : une configuration et un jeton posés sont gardés" {
  pose_sv essai >/dev/null
  printf '{"deck": "http://siege:10000", "fleet": "capitaine"}\n' > "$E/etc/superviseur.json"
  printf 'f00df00d\n' > "$E/etc/token"
  avant="$(sha256sum "$E/etc/superviseur.json" "$E/etc/token")"
  run pose_sv essai
  [ "$status" -eq 0 ]
  [ "$(sha256sum "$E/etc/superviseur.json" "$E/etc/token")" = "$avant" ]
  printf '%s\n' "$output" | refute_out 'jeton à poser'
}

@test "pose Windows du superviseur : la fenêtre changée est réécrite ; celle qui le tient est arrêtée (le superviseur avec), la nouvelle ouverte" {
  pose_sv essai >/dev/null
  sv_fond
  spid="$(cat "$SV_PID")"
  : > "$CALLS"
  run pose_sv autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"posé : $CMD_SV"* ]]
  [[ "$output" == *"l'ancienne est arrêtée, le superviseur est relancé dans la nouvelle"* ]]
  rc=0; wait "$HPID" || rc=$?
  HPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$spid"' 2>/dev/null'
  [ ! -e "$E/run/tenir" ]
  grep -qxF "cmd.exe //d //c $(win "$CMD_SV")" "$CALLS"
  grep -q ' autre'$'\r''$' "$CMD_SV"
}

@test "pose Windows du superviseur en relance différée (update joué par le superviseur) : la fenêtre qui le tient n'est jamais arrêtée, même changée" {
  pose_sv essai >/dev/null
  sv_fond
  : > "$CALLS"
  POSE_ENV=(LCARS_PROBE_PYTHON="$PY_SV" LCARS_PROBE_RELANCE=differee)
  run pose_sv autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"posé : $CMD_SV"* ]]
  [[ "$output" == *"prend effet à sa prochaine ouverture"* ]]
  kill -0 "$HPID"
  refute grep -q '^cmd.exe ' "$CALLS"
  grep -q ' autre'$'\r''$' "$CMD_SV"
  run pose_sv autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"il n'est pas relancé ici (relance différée)"* ]]
  kill -0 "$HPID"
}

@test "pose Windows du superviseur en relance toujours (update à la main) : la fenêtre inchangée est arrêtée et rouverte" {
  pose_sv essai >/dev/null
  sv_fond
  : > "$CALLS"
  POSE_ENV=(LCARS_PROBE_PYTHON="$PY_SV" LCARS_PROBE_RELANCE=toujours)
  run pose_sv essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'posé :'
  [[ "$output" == *"arrêtée et rouverte, le superviseur est relancé"* ]]
  rc=0; wait "$HPID" || rc=$?
  HPID=""
  [ "$rc" -eq 0 ]
  grep -qxF "cmd.exe //d //c $(win "$CMD_SV")" "$CALLS"
}

@test "pose Windows du superviseur : pendant une mesure déclarée sous le profil, refusée — rien n'est écrit ni relancé" {
  pose_sv essai >/dev/null
  printf '{"depuis": "2026-11-25T09:00:00+0100", "raison": "campagne"}\n' > "$E/mesure/en-cours"
  avant="$(etat_sv)"
  : > "$CALLS"
  run pose_sv autre
  [ "$status" -eq 1 ]
  [[ "$output" == *"mesure en cours"*"ne touche à rien"* ]]
  [ "$(etat_sv)" = "$avant" ]
  [ ! -s "$CALLS" ]
  rm "$E/mesure/en-cours"
  run pose_sv autre
  [ "$status" -eq 0 ]
}

@test "pose Windows du superviseur : sans l'agent posé, refusée — rien n'est posé" {
  rm -f "$CMD_FILE"
  run pose_sv essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"pose d'abord l'agent"* ]]
  [ ! -e "$E" ]
  [ ! -e "$CMD_SV" ]
  [ ! -s "$CALLS" ]
}

@test "Windows : --avahi n'a rien à imprimer — l'annonce mDNS est absente" {
  run pose_sv --avahi essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"aucune annonce mDNS"* ]]
  [ ! -e "$R/etc/avahi" ]
  [ ! -s "$CALLS" ]
}

# ─── la fenêtre du superviseur : probe_superviseur_tenir.sh ─────────────────────────────────────────

@test "tenir : le superviseur lancé par l'interpréteur de la fenêtre — -X utf8 -I -B superviseur.py run <nom> --port 10090, dans son état" {
  pose_sv essai >/dev/null
  sv_fond
  # le chemin du script est celui que la fenêtre nomme (sa forme mixte, `//…` sous la doublure de cygpath)
  [ "$(sed 's#//*#/#g' "$SV_ARGV")" = "$E|-X utf8 -I -B $PROBE_REPO/probe/superviseur/superviseur.py run essai --port 10090" ]
  grep -qx 'PORT_DEFAUT = 10090' "$PROBE_REPO/probe/superviseur/superviseur.py"
}

@test "tenir : toute sortie du superviseur est relancée après la pause (Restart=always), et le journal le dit" {
  pose_sv essai >/dev/null
  lance_sv >"$BATS_TEST_TMPDIR/sv-fenetre.log" 2>&1 3>&- &
  HPID=$!
  wait_for 10 eval '[ "$(wc -l < "$SV_ARGV" 2>/dev/null || echo 0)" -ge 3 ]'
  kill -0 "$HPID"
  grep -q 'le superviseur est sorti en 3 — relancé dans 0.1 s' "$E/log/superviseur.log"
}

@test "tenir : un superviseur par machine — une seconde fenêtre ne lance rien ; SIGTERM l'arrête, sans relance, et retire son verrou" {
  pose_sv essai >/dev/null
  sv_fond
  # la seconde fenêtre en arrière-plan : si elle lançait quelque chose, elle ne rendrait pas la main
  lance_sv >"$BATS_TEST_TMPDIR/seconde.log" 2>&1 3>&- &
  seconde=$!
  wait_for 5 eval '! kill -0 '"$seconde"' 2>/dev/null' || { kill "$seconde"; false; }
  rc=0; wait "$seconde" || rc=$?
  [ "$rc" -eq 0 ]
  grep -qF "déjà tenu par une autre fenêtre (pid $(cut -d' ' -f1 "$E/run/tenir"))" "$BATS_TEST_TMPDIR/seconde.log"
  [ "$(wc -l < "$SV_ARGV")" -eq 1 ]
  kill -TERM "$HPID"
  rc=0; wait "$HPID" || rc=$?
  HPID=""
  [ "$rc" -eq 0 ]
  [ ! -e "$E/run/tenir" ]
  [ "$(wc -l < "$SV_ARGV")" -eq 1 ]
  grep -q "arrêt demandé" "$E/log/superviseur.log"
  wait_for 3 eval '! kill -0 '"$(cat "$SV_PID")"' 2>/dev/null'
}

# ─── la fenêtre de l'agent, vue et pilotée : probe_fenetre.sh ──────────────────────────────────────

@test "probe_fenetre.sh : etat dit la fenêtre de l'agent qui le tient ; arreter l'arrête, claude avec ; fermée, elle est dite fermée" {
  fenetre_fond
  cpid="$(cat "$FAKE_PID")"
  run fenetre_sh etat
  [ "$status" -eq 0 ]
  [ "$output" = "tenue $(cut -d' ' -f1 "$AGENT_DIR/.lcars/run/tenir")" ]
  run fenetre_sh arreter
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = fermee ]
  rc=0; wait "$LPID" || rc=$?
  LPID=""
  [ "$rc" -eq 0 ]
  wait_for 3 eval '! kill -0 '"$cpid"' 2>/dev/null'
  run fenetre_sh etat
  [ "$output" = fermee ]
  run fenetre_sh arreter
  [ "$status" -eq 0 ]
  [[ "$output" == *"déjà arrêté"* ]]
}

@test "probe_fenetre.sh : ouvrir joue lcars-agent.cmd par cmd ; une fenêtre qui se referme (HALT, login absent) n'est pas un échec, son état le dit" {
  run fenetre_sh ouvrir
  [ "$status" -eq 0 ]
  grep -qxF "cmd.exe //d //c $(win "$CMD_FILE")" "$CALLS"
  [[ "$output" == *"ne tient pas l'agent après 1 s"*"agent.log"* ]]
  [ "${lines[-1]}" = fermee ]
  # une fenêtre qui tient l'agent n'est pas rouverte
  fenetre_fond
  : > "$CALLS"
  run fenetre_sh ouvrir
  [ "$status" -eq 0 ]
  [[ "$output" == *"tient déjà l'agent"* ]]
  refute grep -q '^cmd.exe ' "$CALLS"
}

@test "probe_fenetre.sh : un verrou d'un autre boot, ou d'un pid mort, ne tient rien" {
  fenetre_fond
  read -r pid _ < "$AGENT_DIR/.lcars/run/tenir"
  printf '%s 1600000000\n' "$pid" > "$AGENT_DIR/.lcars/run/tenir"
  run fenetre_sh etat
  [ "$output" = fermee ]
  printf '999999 1700000000\n' > "$AGENT_DIR/.lcars/run/tenir"
  run fenetre_sh etat
  [ "$output" = fermee ]
}

# ─── le python du pont, sous le lanceur de l'agent ─────────────────────────────────────────────────

@test "lanceur Windows : ~/.mcp-fleet.json lance « python3 », que le lanceur fait jouer à py -3 — par le bash de Git, jamais celui de WSL" {
  run lance_fenetre --lanceur
  [ "$status" -eq 3 ]
  shim="$AGENT_DIR/.lcars/bin/python3"
  [ -x "$shim" ]
  grep -qxF 'exec py -3 "$@"' "$shim"
  [[ "$(vu PATH)" == "$AGENT_DIR/.lcars/bin:"* ]]
  # la commande de ~/.mcp-fleet.json, jouée comme claude.exe la joue : par le `bash` de son PATH
  cmd="$(jq -r '.mcpServers.probe.args[1]' "$AGENT_DIR/.mcp-fleet.json")"
  [ "$(jq -r '.mcpServers.probe.command' "$AGENT_DIR/.mcp-fleet.json")" = bash ]
  : > "$CALLS"
  local -a envs=()
  mapfile -t envs < <(grep -E '^(PATH|HOME|USERPROFILE)=' "$FAKE_ENV")
  run env -i "${envs[@]}" bash -c "$cmd" </dev/null
  grep -qxF "py -3 -I -B $AGENT_DIR/.lcars/superviseur.py outils" "$CALLS"
  refute grep -q '^bash-wsl ' "$CALLS"
  cmp "$PROBE_REPO/probe/superviseur/superviseur.py" "$AGENT_DIR/.lcars/superviseur.py"
}

@test "lanceur Windows : LCARS_PROBE_PYTHON posé, le python3 de l'agent le joue — le même que celui de la veille" {
  run lance_fenetre --lanceur LCARS_PROBE_PYTHON="$WDOUBLES/py"
  [ "$status" -eq 3 ]
  grep -qxF "exec $WDOUBLES/py \"\$@\"" "$AGENT_DIR/.lcars/bin/python3"
}

# ─── rien en dur ───────────────────────────────────────────────────────────────────────────────────

@test "rien en dur : un autre profil — l'état, la configuration et la fenêtre du superviseur le suivent" {
  autre="$R/Profils/quelqu-un"
  mkdir -p "$autre/AppData/Roaming"
  local -a envs=()
  mapfile -t envs < <(win_session | sed -E "s#^USERPROFILE=.*#USERPROFILE=$(win "$autre" | sed 's/\\/\\\\/g')#; s#^APPDATA=.*#APPDATA=$(win "$autre/AppData/Roaming" | sed 's/\\/\\\\/g')#")
  run env -i "${envs[@]}" HOME="$autre" "$GITBIN/bash" "$POSE_SV" --unit essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"/d \"$(win "$autre/.lcars-probe")\" /min /low"* ]]
}

@test "rien en dur : ni lettre de lecteur, ni profil, ni machine dans le code du superviseur sous Windows" {
  for f in probe/superviseur/probe_superviseur_pose.sh probe/superviseur/probe_superviseur_tenir.sh \
    probe/superviseur/probe_fenetre.sh probe/superviseur/probe_update.sh; do
    code="$(grep -vE '^[[:space:]]*#' "$PROBE_REPO/$f")"
    printf '%s\n' "$code" | refute_out -i '(^|[^A-Za-z])[a-z]:[\\/]|program files|/c/users|users[\\/]|winbench|\bsg\b'
  done
}
