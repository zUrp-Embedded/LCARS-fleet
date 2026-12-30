#!/usr/bin/env bash
# le jq que claude_launch.sh reçoit sous Windows : le jq.exe natif, ses fins de ligne CRLF ramenées à LF
#
# Sous Git Bash, jq est un binaire Windows (Git n'en fournit pas) : il écrit `\r\n` en fin de ligne,
# et claude_launch.sh, commun à la fleet, compare ce qu'il en lit — `append\r` n'est pas `append`, et
# le lanceur refuse le mode du profil. probe_launch.sh le lui passe en LCARS_JQ_BIN, à la place du
# jq lui-même, et ne le fork pas. Les CR sont retirés de la sortie, le code de sortie de jq est
# gardé (`-e`). Un jq qui n'écrit pas de CR passe tel quel.
#
# USAGE  probe_jq.sh <arguments de jq>…
# ENV    LCARS_PROBE_JQ   le jq.exe appelé (posé par probe_launch.sh, depuis son LCARS_JQ_BIN)
# EXIT   celui de jq ; 1 quand LCARS_PROBE_JQ manque
set -o pipefail

JQ="${LCARS_PROBE_JQ:-}"
[[ -n "$JQ" ]] || { echo "ERR: probe_jq.sh : LCARS_PROBE_JQ absent — le jq que probe_launch.sh vérifie" >&2; exit 1; }
"$JQ" "$@" | tr -d '\r'
