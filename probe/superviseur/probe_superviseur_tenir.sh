#!/usr/bin/env bash
# tient le superviseur d'une probe sous Windows, dans sa fenêtre console : ce que l'unité systemd et le LaunchAgent font ailleurs
#
# Sous Windows, ni systemd ni launchd : la fenêtre que le dossier Démarrage de l'humain ouvre à sa
# connexion (lcars-probe.cmd, probe_superviseur_pose.sh) joue ce script par le bash de Git, et il
# relance le superviseur avec la sémantique de son unité (Restart=always, RestartSec=10) et de son
# LaunchAgent (KeepAlive, ThrottleInterval 10) : TOUTE sortie est relancée, après
# LCARS_PROBE_RELANCE_PAUSE secondes — un superviseur mort ne se pilote plus. Un SIGTERM arrête le
# superviseur et ce script, en 0, sans relance.
#
# Le superviseur tourne en arrière-plan puis `wait` : bash diffère un trap tant qu'un enfant au premier
# plan tourne. Son journal, en l'absence de journald, est ~/.lcars-probe/log/superviseur.log (le profil
# de l'humain), que rien ne fait tourner.
#
# UN SUPERVISEUR PAR MACHINE : ~/.lcars-probe/run/tenir porte le pid de la fenêtre qui le tient et le
# boot (la ligne `btime` du /proc/stat de Git Bash). Une seconde fenêtre, quand la première vit sur ce
# boot, sort en 0 sans rien lancer ; probe_superviseur_pose.sh y lit qu'un superviseur tourne. Le
# fichier d'un autre boot, ou d'un pid mort, ne compte pas. (Le port 10090, pris en exclusivité par le
# premier, le dirait aussi : un second superviseur ne l'ouvrirait pas.)
#
# USAGE  probe_superviseur_tenir.sh <nom>   sous Git Bash, dans la fenêtre lcars-probe.cmd
# ENV    USERPROFILE                 le profil de l'humain (celui de Windows)
#        LCARS_PROBE_PYTHON          l'interpréteur (défaut `py -3`, le lanceur de Python sous Windows)
#        LCARS_PROBE_RELANCE_PAUSE   l'attente avant une relance, en secondes (défaut 10)
#        LCARS_PROBE_STAT_FILE       défaut /proc/stat (un témoin y pose le sien)
# EXIT   0 arrêt demandé, ou une autre fenêtre tient déjà le superviseur · 1 erreur de mise en place
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUPERVISEUR="$HERE/superviseur.py"
PORT=10090
PAUSE="${LCARS_PROBE_RELANCE_PAUSE:-10}"
STAT_FILE="${LCARS_PROBE_STAT_FILE:-/proc/stat}"

[[ $# -eq 1 ]] || { echo "ERR: usage: $0 <nom>" >&2; exit 1; }
NOM="$1"
[[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || { echo "ERR: nom de probe « $NOM » hors de [a-z0-9-]{1,32}" >&2; exit 1; }
[[ "$PAUSE" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "ERR: LCARS_PROBE_RELANCE_PAUSE « $PAUSE » n'est pas un nombre de secondes" >&2; exit 1; }
[[ -n "${USERPROFILE:-}" ]] || { echo "ERR: USERPROFILE absent — le profil de l'humain, sous lequel le superviseur vit" >&2; exit 1; }
[[ -f "$SUPERVISEUR" ]] || { echo "ERR: $SUPERVISEUR absent — le checkout de lcars-fleet est incomplet" >&2; exit 1; }
if [[ -n "${LCARS_PROBE_PYTHON:-}" ]]; then PY=("$LCARS_PROBE_PYTHON"); else PY=(py -3); fi

E="$(cygpath -u "$USERPROFILE")/.lcars-probe"
LOG="$E/log/superviseur.log"
VERROU="$E/run/tenir"
mkdir -p "${LOG%/*}" "${VERROU%/*}"

# une ligne dans la fenêtre et dans le journal
dit() { printf 'probe_superviseur_tenir: %s\n' "$*" | tee -a "$LOG" >&2; }

BOOT="$(awk '$1 == "btime" { print $2; exit }' "$STAT_FILE" 2>/dev/null || true)"
if [[ -s "$VERROU" ]]; then
  TENEUR="" TENEUR_BOOT=""
  read -r TENEUR TENEUR_BOOT <"$VERROU" || true
  if [[ "$TENEUR" =~ ^[0-9]+$ && "$TENEUR" != "$$" && "$TENEUR_BOOT" == "$BOOT" ]] &&
    kill -0 "$TENEUR" 2>/dev/null; then
    dit "le superviseur de la probe $NOM est déjà tenu par une autre fenêtre (pid $TENEUR) — celle-ci ne lance rien"
    exit 0
  fi
fi
printf '%s %s\n' "$$" "$BOOT" >"$VERROU.tmp"
mv -f -- "$VERROU.tmp" "$VERROU"

ENFANT=""
fin() {
  [[ -z "$ENFANT" ]] || kill "$ENFANT" 2>/dev/null || true
  local pid=""
  read -r pid _ 2>/dev/null <"$VERROU" || true
  [[ "$pid" != "$$" ]] || rm -f -- "$VERROU"
}
arret() {
  if [[ -n "$ENFANT" ]]; then
    kill -TERM "$ENFANT" 2>/dev/null || true
    wait "$ENFANT" 2>/dev/null || true
    ENFANT=""
  fi
  dit "arrêt demandé : le superviseur de la probe $NOM est arrêté, et n'est pas relancé"
  exit 0
}
trap arret TERM
trap 'exit 130' INT
trap fin EXIT

cd "$E"
while :; do
  # -X utf8 : le journal et les fichiers en UTF-8, quelle que soit la page de code ; -I -B : ni
  # l'environnement PYTHON*, ni __pycache__ (la forme de l'unité)
  "${PY[@]}" -X utf8 -I -B "$SUPERVISEUR" run "$NOM" --port "$PORT" </dev/null >>"$LOG" 2>&1 &
  ENFANT=$!
  rc=0
  wait "$ENFANT" || rc=$?
  ENFANT=""
  dit "le superviseur est sorti en $rc — relancé dans $PAUSE s"
  sleep "$PAUSE"
done
