#!/usr/bin/env bash
# tient l'agent d'une probe sous Windows, dans sa fenêtre console : ce que l'unité systemd et le LaunchAgent font ailleurs
#
# Sous Windows, ni systemd ni launchd : la fenêtre que le dossier Démarrage de l'humain ouvre à sa
# connexion (lcars-agent.cmd, probe_pose.sh) joue ce script par le bash de Git, et il relance
# probe_launch.sh avec la sémantique du LaunchAgent de macOS (KeepAlive SuccessfulExit=false,
# ThrottleInterval 5) :
#   - une sortie 0 du lanceur — login absent, HALT, arrêt demandé — n'est pas relancée : ce script
#     sort en 0, et la fenêtre se ferme ; la cause est dans le journal (~/.lcars/log/agent.log) ;
#   - toute autre sortie (3, la session morte ; 1, une erreur de mise en place) l'est, après
#     LCARS_PROBE_RELANCE_PAUSE secondes. Le HALT, au-delà de 5 démarrages en 60 s, est tenu par le
#     lanceur, comme sur macOS.
# Le lanceur tourne en arrière-plan puis `wait`, son entrée rendue à la console (une commande en
# arrière-plan lirait /dev/null, et claude n'aurait pas de terminal) : un SIGTERM n'attend pas sa fin,
# il le lui passe, et ce script sort en 0 après lui.
#
# UNE FENÊTRE PAR MACHINE : ~/.lcars/run/tenir porte le pid de celle qui tient l'agent et le boot
# (la ligne `btime` du /proc/stat de Git Bash). Une seconde fenêtre, quand la première vit sur ce
# boot, sort en 0 sans rien lancer ; probe_pose.sh y lit qu'un agent tourne ; et probe_launch.sh
# refuse d'être joué à la main à côté d'elle. Le fichier d'un autre boot, ou d'un pid mort, ne compte
# pas.
#
# LE RÉPERTOIRE D'EXÉCUTION, ~/.lcars/run, est créé sans mode POSIX : sous Windows, il est protégé par
# les droits du profil de l'humain, qui est le HOME de l'agent, et un mode 0700 n'y ajouterait rien (le raisonnement du superviseur, probe/superviseur/README.md, « Sur Windows »). Git
# Bash peut refuser de changer les droits de ce répertoire (winbench2 : « install: cannot change
# permissions … Permission denied ») : ce refus n'arrête pas l'agent, parce qu'aucun chmod n'est tenté.
#
# CHAQUE SORTIE DIT SA CAUSE dans la fenêtre ET au journal (~/.lcars/log/agent.log) — une fenêtre se
# ferme dès que ce script sort, et ce qu'elle montrait est perdu : une erreur de mise en place, une
# seconde fenêtre, la sortie 0 du lanceur, un arrêt demandé, une interruption, et l'échec d'une commande
# (set -e), nommée avec sa ligne. Seule exception, le journal qui ne peut pas être ouvert (HOME absent,
# son répertoire qui ne se crée pas) : la cause ne va alors que sur la sortie d'erreur.
#
# USAGE  probe_tenir.sh <nom>     sous Git Bash, dans la fenêtre lcars-agent.cmd ; HOME est le
#                                 profil de l'humain, le HOME de l'agent (posé par la fenêtre)
# ENV    LCARS_PROBE_RELANCE_PAUSE  l'attente avant une relance, en secondes (défaut 5)
#        LCARS_PROBE_STAT_FILE      défaut /proc/stat (un témoin y pose le sien)
#        et ce que probe_launch.sh lit, qu'il hérite
# EXIT   0 le lanceur est sorti en 0, ou une autre fenêtre tient déjà l'agent, ou arrêt demandé ·
#        1 erreur de mise en place (argument, HOME, journal, checkout incomplet, une commande en échec) ·
#        130 interrompue (Ctrl-C dans la fenêtre)
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAUNCH="$HERE/probe_launch.sh"
PAUSE="${LCARS_PROBE_RELANCE_PAUSE:-5}"
STAT_FILE="${LCARS_PROBE_STAT_FILE:-/proc/stat}"

LOG=""      # le journal, une fois ouvert
VERROU=""   # le verrou de la fenêtre, une fois son chemin connu
ENFANT=""   # le lanceur qui tourne
DITE=0      # la cause de la sortie est déjà dite
ECHEC=""    # la commande dont l'échec (set -e) arrête ce script

# une ligne dans la fenêtre et, quand il est ouvert, dans le journal ; elle n'échoue jamais
dit() {
  printf 'probe: %s\n' "$*" >&2 || true
  [[ -z "$LOG" ]] || printf 'probe: %s\n' "$*" >>"$LOG" 2>/dev/null || true
}
# sortie <code> <cause> — la cause dite, puis la sortie
sortie() {
  local rc="$1"
  shift
  dit "$*"
  DITE=1
  exit "$rc"
}

# fait <commande…> — jouée ; en échec, la fenêtre sort en 1, la commande et son erreur dites
fait() {
  local err
  err="$({ "$@" >/dev/null; } 2>&1)" && return 0
  sortie 1 "ERR: « $* » a échoué${err:+ : $err}"
}

fin() {
  local rc=$?
  [[ -z "$ENFANT" ]] || kill "$ENFANT" 2>/dev/null || true
  # le verrou n'est retiré que s'il est encore le nôtre
  if [[ -n "$VERROU" ]]; then
    local pid=""
    read -r pid _ 2>/dev/null <"$VERROU" || true
    [[ "$pid" != "$$" ]] || rm -f -- "$VERROU"
  fi
  [[ "$DITE" == 1 ]] || dit "ERR: la fenêtre sort en $rc${ECHEC:+ — échec de $ECHEC}"
}
arret() {
  if [[ -n "$ENFANT" ]]; then
    kill -TERM "$ENFANT" 2>/dev/null || true
    wait "$ENFANT" 2>/dev/null || true
    ENFANT=""
  fi
  sortie 0 "arrêt demandé (SIGTERM) : le lanceur et claude sont arrêtés — la fenêtre se ferme"
}
trap 'ECHEC="« $BASH_COMMAND » (ligne $LINENO, sortie $?)"' ERR
trap arret TERM
trap 'sortie 130 "interrompue (Ctrl-C) — la fenêtre se ferme"' INT
trap fin EXIT

# le journal d'abord : sans lui, aucune cause ne survivrait à la fenêtre
[[ -n "${HOME:-}" && -d "$HOME" ]] || sortie 1 "ERR: HOME « ${HOME:-} » absent — le profil de l'humain, le HOME de l'agent, posé par la fenêtre"
if ! { mkdir -p "$HOME/.lcars/log" && : >>"$HOME/.lcars/log/agent.log"; } 2>/dev/null; then
  sortie 1 "ERR: le journal $HOME/.lcars/log/agent.log ne s'ouvre pas en écriture"
fi
LOG="$HOME/.lcars/log/agent.log"

[[ $# -eq 1 ]] || sortie 1 "ERR: usage: $0 <nom>"
NOM="$1"
[[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || sortie 1 "ERR: nom de probe « $NOM » hors de [a-z0-9-]{1,32}"
[[ "$PAUSE" =~ ^[0-9]+(\.[0-9]+)?$ ]] || sortie 1 "ERR: LCARS_PROBE_RELANCE_PAUSE « $PAUSE » n'est pas un nombre de secondes"
[[ -f "$LAUNCH" ]] || sortie 1 "ERR: $LAUNCH absent — le checkout de lcars-fleet est incomplet"

RUN_DIR="$HOME/.lcars/run"
# sans mode POSIX : les droits du profil le protègent (en-tête)
fait mkdir -p "$RUN_DIR"
VERROU="$RUN_DIR/tenir"

BOOT="$(awk '$1 == "btime" { print $2; exit }' "$STAT_FILE" 2>/dev/null || true)"
if [[ -s "$VERROU" ]]; then
  TENEUR="" TENEUR_BOOT=""
  read -r TENEUR TENEUR_BOOT <"$VERROU" || true
  if [[ "$TENEUR" =~ ^[0-9]+$ && "$TENEUR" != "$$" && "$TENEUR_BOOT" == "$BOOT" ]] &&
    kill -0 "$TENEUR" 2>/dev/null; then
    sortie 0 "l'agent de la probe $NOM est déjà tenu par une autre fenêtre (pid $TENEUR) — celle-ci ne lance rien"
  fi
fi
printf '%s %s\n' "$$" "$BOOT" >"$VERROU.tmp"
fait mv -f -- "$VERROU.tmp" "$VERROU"

while :; do
  bash "$LAUNCH" "$NOM" <&0 &
  ENFANT=$!
  rc=0
  wait "$ENFANT" || rc=$?
  ENFANT=""
  if [[ "$rc" == 0 ]]; then
    sortie 0 "le lanceur est sorti en 0 (login absent, HALT ou arrêt demandé : sa cause est dans $LOG) — la fenêtre ne le relance pas"
  fi
  dit "le lanceur est sorti en $rc — relancé dans $PAUSE s"
  sleep "$PAUSE"
done
