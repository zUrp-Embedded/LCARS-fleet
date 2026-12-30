#!/usr/bin/env bats
# témoins de probe/bin/probe_syncthing_pose.sh — le Syncthing d'une probe, posé par la pose de l'agent
# (probe_pose.sh) sur chaque système : le binaire de la version figée, vérifié par son sha256, et son
# service sous le compte de l'agent, lancé et relancé par le mécanisme qui tient l'agent.
#
# La version figée est celle du décor (support/probe_decor, syncthing_factice) : ses archives sont
# servies en file://, et leur somme est la vraie — un témoin la fausse. Ce que systemd, launchd et
# Windows font de l'unité, du LaunchAgent et de la fenêtre — les relancer, les reprendre après un
# redémarrage — est le § 21 de probe/protocole.md ; ici, ils sont lus, et comparés à ceux de l'agent.

load ../support/refute
load ../support/probe_decor

teardown() {
  probe_teardown
  [[ -n "${TIENT:-}" ]] && kill "$TIENT" 2>/dev/null
  return 0
}

# une ligne de l'unité de Syncthing, et la même de l'unité de l'agent
directive() { grep -m1 "^$1=" "$2" || true; }

plist_de() {
  python3 -c 'import json, plistlib, sys; p = plistlib.load(open(sys.argv[1], "rb")); print(json.dumps(eval(sys.argv[2])))' "$1" "$2"
}

# fausse_somme — la version figée du décor, la somme de <plateforme> remplacée
fausse_somme() {
  python3 - "$LCARS_PROBE_SYNCTHING_FIGE" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["plateformes"][sys.argv[2]]["sha256"] = "0" * 64
json.dump(d, open(sys.argv[1], "w"))
PY
}

# ─── Linux ─────────────────────────────────────────────────────────────────────────────────────────

@test "Linux : la pose de l'agent pose le binaire de la version figée, vérifié, sous /opt/lcars-probe/syncthing" {
  probe_doubles
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  b="$R/opt/lcars-probe/syncthing/v9.9.9/syncthing"
  [ -x "$b" ]
  [ "$(cat "$b")" = "$(printf '%s' "$ST_BINAIRE")" ]
  [[ "$output" == *"syncthing v9.9.9 ("linux-*") posé : $b — sha256 de syncthing-linux-"*"-v9.9.9.tar.gz vérifié"* ]]
  [[ "$output" == *"Syncthing de la probe essai posé (unité lcars-syncthing, appareil probe-essai, sous lcars-agent)"* ]]
}

@test "Linux : une somme fausse fait échouer la pose, qui dit pourquoi — ni binaire ni unité" {
  probe_doubles
  case "$(uname -m)" in aarch64 | arm64) p=linux-arm64 ;; *) p=linux-amd64 ;; esac
  fausse_somme "$p"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"somme sha256 fausse pour syncthing-$p-v9.9.9.tar.gz : lue "*", attendue 0000000000000000000000000000000000000000000000000000000000000000"* ]]
  [[ "$output" == *"probe_pose: ÉCHEC — Syncthing n'est pas posé"* ]]
  [ ! -e "$R/opt/lcars-probe/syncthing/v9.9.9/syncthing" ]
  [ ! -e "$R/etc/systemd/system/lcars-syncthing.service" ]
}

@test "Linux : l'unité tourne sous le compte de l'agent, relancée comme l'agent (Restart=always, 5 démarrages en 60 s), au démarrage de la machine" {
  probe_doubles
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  u="$R/etc/systemd/system/lcars-syncthing.service"
  a="$R/etc/systemd/system/lcars-agent.service"
  cmp <(bash "$PROBE_REPO/probe/bin/probe_syncthing_pose.sh" --unit essai) "$u"
  grep -qxF "User=lcars-agent" "$u"
  grep -qxF "ExecStart=/usr/bin/python3 -I -B $PROBE_REPO/probe/bin/probe_syncthing.py tenir essai /opt/lcars-probe/syncthing" "$u"
  for d in User Restart RestartSec StartLimitIntervalSec StartLimitBurst WantedBy WorkingDirectory; do
    [ -n "$(directive "$d" "$u")" ]
    [ "$(directive "$d" "$u")" = "$(directive "$d" "$a")" ]
  done
  grep -qxF "Restart=always" "$u"
  grep -qxF "WantedBy=multi-user.target" "$u"
  grep -qxF "systemctl enable lcars-syncthing.service" "$CALLS"
  grep -qxF "systemctl restart lcars-syncthing.service" "$CALLS"
}

@test "Linux : rejouée, rien n'est retéléchargé ni relancé — l'unité changée relance Syncthing" {
  probe_doubles
  bash "$PROBE_POSE" essai >/dev/null
  mv "$ST_SOURCE" "$ST_SOURCE.ailleurs"
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"syncthing v9.9.9 ("linux-*") déjà en place"* ]]
  refute grep -q "restart lcars-syncthing" "$CALLS"
  grep -qxF "systemctl start lcars-syncthing.service" "$CALLS"
  : > "$CALLS"
  run bash "$PROBE_POSE" autre
  [ "$status" -eq 0 ]
  grep -qxF "systemctl restart lcars-syncthing.service" "$CALLS"
  grep -q "tenir autre /opt/lcars-probe/syncthing$" "$R/etc/systemd/system/lcars-syncthing.service"
}

@test "Linux : une plateforme sans archive figée est dite, rien n'est posé, l'agent l'est" {
  probe_doubles
  vrai="$(command -v uname)"
  printf '#!/usr/bin/env bash\n[[ "$*" == -m ]] && { echo riscv64; exit 0; }\nexec %q "$@"\n' "$vrai" > "$DOUBLES/uname"
  chmod +x "$DOUBLES/uname"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠ Linux riscv64 : aucune archive de Syncthing n'est figée pour cette plateforme"* ]]
  [ ! -e "$R/etc/systemd/system/lcars-syncthing.service" ]
  [ -e "$R/etc/systemd/system/lcars-agent.service" ]
}

# ─── macOS ─────────────────────────────────────────────────────────────────────────────────────────

@test "macOS : le binaire macos-arm64 sous ~/.lcars/binaires/syncthing, le LaunchAgent lcars-syncthing chargé sous le compte de l'humain" {
  probe_mac_decor
  b="$HUMAIN_HOME/.lcars/binaires/syncthing/v9.9.9/syncthing"
  [ -x "$b" ]
  [ "$(cat "$b")" = "$(printf '%s' "$ST_BINAIRE")" ]
  p="$HUMAIN_HOME/Library/LaunchAgents/lcars-syncthing.plist"
  [ "$(plist_de "$p" 'p["ProgramArguments"]')" = "[\"/usr/bin/python3\", \"-I\", \"-B\", \"$PROBE_REPO/probe/bin/probe_syncthing.py\", \"tenir\", \"essai\", \"$HUMAIN_HOME/.lcars/binaires/syncthing\"]" ]
  [ "$(plist_de "$p" 'p["EnvironmentVariables"]["HOME"]')" = "\"$HUMAIN_HOME\"" ]
  grep -qxF "launchctl bootstrap gui/$(id -u) $p" "$CALLS"
  grep -qxF "launchctl enable gui/$(id -u)/lcars-syncthing" "$CALLS"
  refute grep -qE '^sudo .*syncthing' "$CALLS"
}

@test "macOS : relancé et repris comme l'agent — RunAtLoad, KeepAlive SuccessfulExit=false, ThrottleInterval, la session Aqua" {
  probe_mac_decor
  p="$HUMAIN_HOME/Library/LaunchAgents/lcars-syncthing.plist"
  a="$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist"
  [ "$(plist_de "$p" 'p["RunAtLoad"]')" = true ]
  [ "$(plist_de "$p" 'p["KeepAlive"]')" = '{"SuccessfulExit": false}' ]
  for k in RunAtLoad KeepAlive ThrottleInterval LimitLoadToSessionType; do
    [ "$(plist_de "$p" "p[\"$k\"]")" = "$(plist_de "$a" "p[\"$k\"]")" ]
  done
  cmp <(bash "$PROBE_REPO/probe/bin/probe_syncthing_pose.sh" --unit essai) "$p"
}

@test "macOS : rejouée, le LaunchAgent inchangé n'est pas rechargé ; changé, il l'est" {
  probe_mac_decor
  : > "$CALLS"
  run bash "$PROBE_POSE" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"LaunchAgent lcars-syncthing : déjà chargé, Syncthing n'est pas relancé"* ]]
  refute grep -qE '^launchctl (bootstrap|bootout) .*lcars-syncthing' "$CALLS"
  : > "$CALLS"
  run bash "$PROBE_POSE" autre
  [ "$status" -eq 0 ]
  grep -qxF "launchctl bootout gui/$(id -u)/lcars-syncthing" "$CALLS"
  [[ "$output" == *"LaunchAgent lcars-syncthing changé : rechargé, Syncthing est relancé"* ]]
}

# ─── Windows ───────────────────────────────────────────────────────────────────────────────────────

@test "Windows : sans élévation, le binaire windows-amd64 sous le profil, la fenêtre lcars-syncthing dans le dossier Démarrage, ouverte" {
  probe_win_decor
  b="$HUMAIN_HOME/.lcars/binaires/syncthing/v9.9.9/syncthing.exe"
  [ -f "$b" ]
  [ "$(cat "$b")" = "$(printf '%s' "$ST_BINAIRE")" ]
  c="$STARTUP/lcars-syncthing.cmd"
  grep -qxF "set \"HOME=/$HUMAIN_HOME\""$'\r' "$c"
  grep -qxF "start \"lcars-syncthing\" /d \"$(win "$HUMAIN_HOME")\" /min py -3 -X utf8 -I -B \"/$PROBE_REPO/probe/bin/probe_syncthing.py\" tenir essai \"/$HUMAIN_HOME/.lcars/binaires/syncthing\" --boucle --journal \"/$HUMAIN_HOME/.lcars/log/syncthing.log\""$'\r' "$c"
  grep -qxF "cmd.exe //d //c $(win "$c")" "$CALLS"
  refute grep -qE '^(sudo|runas|schtasks|powershell|powershell\.exe|net|reg) ' "$CALLS"
}

# Git Bash exporte TMP et TEMP (WIN_TEMP, dans la session du décor) : une pose qui nommerait TMP son
# dossier de travail remplacerait la valeur exportée, et Syncthing, lancé derrière le cmd //c, écrirait
# ses fichiers temporaires dans un dossier que la pose supprime en sortant
@test "Windows : la fenêtre lcars-syncthing reçoit le TMP et le TEMP de la session, jamais le dossier de travail de la pose" {
  probe_win_decor
  e="$CMD_ENVS/lcars-syncthing.cmd.env"
  [ -s "$e" ]
  [ "$(grep -m1 '^TMP=' "$e")" = "TMP=$WIN_TEMP" ]
  [ "$(grep -m1 '^TEMP=' "$e")" = "TEMP=$WIN_TEMP" ]
  # ni elle, ni la fenêtre de l'agent que probe_pose.sh ouvre : aucune valeur ne nomme un dossier de
  # travail de pose (probe-syncthing.XXXXXX, probe-superviseur.XXXXXX)
  [ -s "$CMD_ENVS/lcars-agent.cmd.env" ]
  refute grep -E '/probe-(syncthing|superviseur)\.' "$CMD_ENVS"/*.env
}

@test "Windows : Syncthing déjà tenu, la fenêtre n'est pas rouverte ; changée, l'ancien est arrêté, la nouvelle ouverte" {
  probe_win_decor
  # un `tenir` qui tient le verrou du compte, et s'arrête à la demande d'arrêt, comme le vrai
  python3 - "$HUMAIN_HOME/.lcars/run" <<'PY' 3>&- &
import fcntl, os, sys, time
d = sys.argv[1]
os.makedirs(d, exist_ok=True)
fh = open(os.path.join(d, "syncthing.verrou"), "a+b")
fcntl.flock(fh.fileno(), fcntl.LOCK_EX)
while not os.path.exists(os.path.join(d, "syncthing.arret")):
    time.sleep(0.05)
os.unlink(os.path.join(d, "syncthing.arret"))
PY
  TIENT=$!
  wait_for 5 test -e "$HUMAIN_HOME/.lcars/run/syncthing.verrou"
  sleep 0.3
  : > "$CALLS"
  run pose_windows essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"fenêtre lcars-syncthing : Syncthing y tourne déjà, il n'est pas relancé"* ]]
  refute grep -q '^cmd.exe .*lcars-syncthing\.cmd' "$CALLS"
  kill -0 "$TIENT"
  run pose_windows autre
  [ "$status" -eq 0 ]
  [[ "$output" == *"fenêtre lcars-syncthing changée : l'ancienne est arrêtée, Syncthing est relancé dans la nouvelle"* ]]
  wait_for 5 eval '! kill -0 "$TIENT" 2>/dev/null'
  grep -q '^cmd.exe .*lcars-syncthing\.cmd' "$CALLS"
}
