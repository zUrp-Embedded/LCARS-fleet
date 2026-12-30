#!/usr/bin/env bash
# la fenêtre de l'agent d'une probe sous Windows, lue et pilotée par son superviseur et par update — les gestes du pilotage de W1
#
# Sous Windows, l'agent vit dans la fenêtre que lcars-agent.cmd ouvre (le dossier Démarrage de
# l'humain, probe/bin/probe_pose.sh), où probe_tenir.sh le tient ; son verrou, ~/.lcars/run/tenir
# du profil de l'humain (le HOME de l'agent), porte le pid Git Bash de probe_tenir.sh et le boot (la
# ligne `btime` de /proc/stat). Ce script joue les gestes de probe/README.md (« Sur Windows », « Le
# pilotage »), sous Git Bash, avec la sémantique de probe_pose.sh (`fenetre_vivante`) :
#
# USAGE  probe_fenetre.sh etat       « tenue <pid> » quand la fenêtre tient l'agent sur ce boot,
#                                    « fermee » sinon
#        probe_fenetre.sh ouvrir     ouvre la fenêtre (lcars-agent.cmd, par cmd), sauf si elle tient déjà
#                                    l'agent ; puis attend qu'elle le tienne, LCARS_PROBE_FENETRE_ATTENTE s
#                                    au plus — une fenêtre qui se referme (HALT, login absent) n'est pas
#                                    un échec : son état le dit, et la cause est dans agent.log
#        probe_fenetre.sh arreter    SIGTERM à probe_tenir.sh, qui arrête le lanceur et claude (sortie 0,
#                                    rien n'est relancé) ; attend sa fin, autant au plus
#        probe_fenetre.sh relancer   arreter, puis ouvrir
# Le superviseur (`superviseur.py`, sous Windows) le joue par le bash de Git NOMMÉ PAR SON CHEMIN :
# le pid du verrou est un pid de Git Bash, que seul un process de Git Bash sait tuer ou sonder.
#
# Rien n'y est écrit en dur : le profil vient de USERPROFILE, le dossier Démarrage d'APPDATA, cmd de
# COMSPEC — ceux de la session de l'humain, que le superviseur hérite.
#
# ENV    USERPROFILE, APPDATA, COMSPEC   ceux de Windows
#        LCARS_PROBE_STAT_FILE           défaut /proc/stat (un témoin y pose le sien)
#        LCARS_PROBE_FENETRE_ATTENTE     l'attente d'ouvrir et d'arreter, en secondes (défaut 10)
# EXIT   0 fait · 1 échec (sa ligne le dit) · 2 usage
set -euo pipefail

ATTENTE="${LCARS_PROBE_FENETRE_ATTENTE:-10}"

die() { echo "probe_fenetre: ÉCHEC — $*" >&2; exit 1; }

[[ $# -eq 1 && "$1" =~ ^(etat|ouvrir|arreter|relancer)$ ]] ||
  { echo "usage : $0 etat | ouvrir | arreter | relancer" >&2; exit 2; }
[[ "$ATTENTE" =~ ^[0-9]+$ ]] || { echo "LCARS_PROBE_FENETRE_ATTENTE « $ATTENTE » n'est pas un nombre de secondes" >&2; exit 2; }
[[ -n "${USERPROFILE:-}" ]] || die "USERPROFILE absent — le profil de l'humain, sous lequel la fenêtre de l'agent tient son verrou"
[[ -n "${APPDATA:-}" ]] || die "APPDATA absent — le dossier Démarrage de l'humain en dérive"

TENIR="$(cygpath -u "$USERPROFILE")/.lcars/run/tenir"
CMD_FILE="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Startup/lcars-agent.cmd"

# le pid de probe_tenir.sh, s'il tient l'agent sur ce boot (probe_pose.sh, `fenetre_vivante`)
vivante() {
  local pid="" boot="" boot_ici
  [[ -s "$TENIR" ]] || return 1
  read -r pid boot <"$TENIR" || true
  boot_ici="$(awk '$1 == "btime" { print $2; exit }' "${LCARS_PROBE_STAT_FILE:-/proc/stat}" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ && "$boot" == "$boot_ici" ]] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}

etat() {
  local pid
  if pid="$(vivante)"; then echo "tenue $pid"; else echo "fermee"; fi
}

ouvrir() {
  local pid n
  if pid="$(vivante)"; then
    echo "la fenêtre tient déjà l'agent (pid $pid) : elle n'est pas rouverte"
    echo "tenue $pid"
    return 0
  fi
  [[ -f "$CMD_FILE" ]] || die "$CMD_FILE absent : pose d'abord l'agent (probe/bin/probe_pose.sh)"
  "${COMSPEC:-cmd.exe}" //d //c "$(cygpath -w "$CMD_FILE")" || die "cmd n'a pas ouvert $(cygpath -w "$CMD_FILE")"
  n=$(( ATTENTE * 10 ))
  while (( n-- > 0 )); do
    pid="$(vivante)" && break
    sleep 0.1
  done
  if pid="$(vivante)"; then
    echo "fenêtre ouverte : elle tient l'agent (pid $pid)"
  else
    echo "fenêtre ouverte, mais elle ne tient pas l'agent après ${ATTENTE} s : HALT, login absent ou lanceur en échec — la cause est dans ~/.lcars/log/agent.log"
  fi
  etat
}

arreter() {
  local pid n
  if ! pid="$(vivante)"; then
    echo "la fenêtre n'est pas ouverte : l'agent est déjà arrêté"
    echo "fermee"
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  n=$(( ATTENTE * 10 ))
  while (( n-- > 0 )); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  ! kill -0 "$pid" 2>/dev/null || die "la fenêtre de l'agent (pid $pid) ne s'est pas arrêtée en ${ATTENTE} s"
  echo "fenêtre arrêtée (pid $pid) : le lanceur et claude avec elle"
  echo "fermee"
}

case "$1" in
  etat) etat ;;
  ouvrir) ouvrir ;;
  arreter) arreter ;;
  relancer) arreter && ouvrir ;;
esac
