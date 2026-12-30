#!/usr/bin/env bash
# le réseau de l'agent d'une probe : l'attendre avant de démarrer claude, et relancer claude démarré sans lui
#
# Au boot, `network-online.target` peut être atteinte avant que le Wi-Fi monte (NetworkManager,
# mesuré sur linbench le 2026-11-22) : claude démarré sans réseau ouvre un Remote Control qui ne se
# reconnecte pas de lui-même — l'agent vit, mais la messagerie ne le joint plus (HTTP 409) jusqu'à
# une relance. Ce script porte les deux remèdes que probe_launch.sh enchaîne, hors de son texte :
# le lanceur n'a qu'une attente bloquante, son holder (runtime/test/probe/probe_launch.bats).
#
# LA CIBLE est sur le chemin de la messagerie, pas sur le LAN : hors du LAN, la messagerie passe par
# Internet et c'est le seul canal de pilotage (D27), alors que le deck et la forge ne répondent que
# sur le LAN (D22). « Joignable » = le nom se résout et une connexion TCP s'ouvre (bash /dev/tcp,
# sous `timeout` : rien hors de la distribution). Aucun octet n'est échangé. Windows : le `timeout` de
# Git Bash et son /dev/tcp servent comme sous Linux.
#
# macOS : l'essai est `nc -z` (/usr/bin/nc, celui de macOS), qui essaie chaque adresse du nom tour à
# tour. Le /dev/tcp du bash de brew, lui, reste bloqué sur un nom dont la première adresse est en
# IPv6 sans route (api.anthropic.com sur macbenth, macOS 27.2.1, mesuré le 2026-11-28), alors que la
# même cible répond en IPv4. macOS n'a pas `timeout` : l'essai y est borné par un garde, un `sleep`
# en arrière-plan, et le premier des deux qui finit décide (`wait -n`, bash ≥ 4.3 : celui de brew,
# que le LaunchAgent nomme) — quel que soit le nombre d'adresses que nc essaie, l'essai dure au plus
# DELAI secondes.
#
# USAGE
#        probe_reseau.sh attendre
#          rend la main dès que la cible répond (0), ou quand la borne est passée (1). Silencieux quand
#          la cible répond au premier essai — le cas d'une machine allumée ; sinon le journal dit
#          l'attente et son issue.
#        probe_reseau.sh relancer <tmux> <socket> <marqueur> <cause>
#          pour un claude démarré sans réseau, en arrière-plan : attend la cible, sans borne, puis
#          écrit <cause> dans <marqueur> et tue le serveur tmux <socket> — le holder sort, l'unité
#          relance, et le lanceur lit le marqueur pour que le message de reprise dise la vraie cause
#          (un reboot reste un reboot). Une relance au plus par vie.
#        probe_reseau.sh relancer --pid <pid> <marqueur> <cause>
#          la même, sous Windows, où claude tourne sans tmux : le processus <pid> (celui de claude) est
#          tué au lieu du serveur tmux, et un <pid> déjà mort ne l'est pas.
#
# ENV    LCARS_PROBE_RESEAU_CIBLE   hôte:port joint (défaut api.anthropic.com:443, l'API du vendor
#                                   que le client et son Remote Control joignent)
#        LCARS_PROBE_RESEAU_BORNE   l'attente au plus, en secondes (défaut 120 ; linbench : 55 s)
#        LCARS_PROBE_RESEAU_PAS     l'intervalle entre deux essais, en secondes (défaut 5)
#
# EXIT   0 joignable (attendre), relancé ou serveur déjà mort (relancer)
#        1 la borne est passée sans réponse (attendre)
#        2 usage, ou une valeur de l'environnement hors de sa forme
set -euo pipefail

CIBLE="${LCARS_PROBE_RESEAU_CIBLE:-api.anthropic.com:443}"
BORNE="${LCARS_PROBE_RESEAU_BORNE:-120}"
PAS="${LCARS_PROBE_RESEAU_PAS:-5}"
# le délai d'un essai : une cible qui ne répond rien (paquets perdus) ne retient pas plus longtemps
DELAI=5
OS="$(uname -s)"

usage() { echo "ERR: usage: $0 attendre | relancer <tmux> <socket> <marqueur> <cause> | relancer --pid <pid> <marqueur> <cause>" >&2; exit 2; }
[[ "$CIBLE" =~ ^([A-Za-z0-9.-]+|\[[0-9A-Fa-f:]+\]):([0-9]{1,5})$ ]] ||
  { echo "ERR: LCARS_PROBE_RESEAU_CIBLE « $CIBLE » n'a pas la forme hôte:port" >&2; exit 2; }
HOTE="${BASH_REMATCH[1]}"
PORT="${BASH_REMATCH[2]}"
HOTE="${HOTE#\[}"; HOTE="${HOTE%\]}"
[[ "$BORNE" =~ ^[0-9]+$ ]] || { echo "ERR: LCARS_PROBE_RESEAU_BORNE « $BORNE » n'est pas un nombre de secondes" >&2; exit 2; }
[[ "$PAS" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "ERR: LCARS_PROBE_RESEAU_PAS « $PAS » n'est pas un nombre de secondes" >&2; exit 2; }

joignable() {
  if [[ "$OS" != Darwin ]]; then
    timeout "$DELAI" bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$HOTE" "$PORT" 2>/dev/null
    return
  fi
  local essai garde rc=0
  nc -z -w "$DELAI" "$HOTE" "$PORT" </dev/null >/dev/null 2>&1 &
  essai=$!
  sleep "$DELAI" &
  garde=$!
  wait -n || true
  # l'essai fini, ces kill ne touchent plus rien et son code est le sien ; le garde fini d'abord,
  # l'essai est tué et rend un code non nul : injoignable
  kill "$essai" "$garde" 2>/dev/null || true
  wait "$essai" 2>/dev/null || rc=$?
  wait "$garde" 2>/dev/null || true
  return "$rc"
}

attendre() {
  joignable && return 0
  echo "probe: réseau injoignable ($CIBLE) — l'agent attend au plus $BORNE s avant de démarrer" >&2
  local debut=$SECONDS
  while (( SECONDS - debut < BORNE )); do
    sleep "$PAS"
    if joignable; then
      echo "probe: réseau joignable ($CIBLE) après $((SECONDS - debut)) s — l'agent démarre" >&2
      return 0
    fi
  done
  echo "probe: réseau toujours injoignable ($CIBLE) après $BORNE s — l'agent démarre sans lui, et sera relancé dès que $CIBLE répondra" >&2
  return 1
}

relancer() {
  local tmux_bin="$1" sock="$2" marqueur="$3" cause="$4"
  until joignable; do
    sleep "$PAS"
  done
  # le serveur est mort entre-temps (claude sorti, unité arrêtée) : la vie suivante n'est pas la nôtre
  if [[ "$tmux_bin" == --pid ]]; then
    kill -0 "$sock" 2>/dev/null || return 0
  else
    "$tmux_bin" -S "$sock" has-session 2>/dev/null || return 0
  fi
  printf '%s\n' "$cause" > "$marqueur.tmp"
  mv -f -- "$marqueur.tmp" "$marqueur"
  echo "probe: réseau joignable ($CIBLE) — l'agent, démarré sans lui, est relancé pour rejoindre la messagerie" >&2
  if [[ "$tmux_bin" == --pid ]]; then
    kill "$sock" 2>/dev/null || true
  else
    "$tmux_bin" -S "$sock" kill-server 2>/dev/null || true
  fi
}

case "${1:-}" in
  attendre) [[ $# -eq 1 ]] || usage; attendre ;;
  relancer)
    [[ $# -eq 5 ]] || usage
    [[ "$2" != --pid || "$3" =~ ^[0-9]+$ ]] || usage
    relancer "$2" "$3" "$4" "$5"
    ;;
  *) usage ;;
esac
