# shellcheck shell=bash disable=SC2034 # MESURE_DIT est lue par les scripts qui sourcent cette garde
# la garde de mesure des gestes root d'une probe — lue (`source`) par probe_update.sh,
# probe_superviseur_pose.sh et probe/bin/probe_pose.sh ; rien n'est joué à la lecture
#
#   mesure_fichier     imprime le chemin du fichier de mesure en cours : celui que l'agent pose et lève
#                      (`superviseur.py mesure pose|leve`, l'outil `mesure`) et que le superviseur lit
#                      (superviseur.py, MESURE et lire_mesure) — sous Linux
#                      $LCARS_PROBE_ROOT/var/lib/lcars-probe/mesure/en-cours, sous macOS
#                      ~/.lcars-probe/mesure/en-cours (MAC_CHEMINS : l'état sous le home de l'humain).
#                      Sous Windows (Git Bash), .lcars-probe\mesure\en-cours sous le profil de l'humain
#                      (USERPROFILE : le HOME d'un bash de la fenêtre de l'agent est le répertoire de
#                      l'agent, pas le profil) — l'état du superviseur de W2
#   mesure_declaree    vrai quand une mesure est déclarée ; MESURE_DIT reçoit alors la ligne qui la
#                      nomme, « mesure en cours (depuis <depuis>, raison : <raison>) »
#
# C'est l'état que l'agent déclare déjà, et aucun autre : l'existence du fichier décide (un lien
# pendant compris), son contenu informe, comme lire_mesure. La garde ne lève rien et n'a pas d'option
# « forcer » : lever une mesure reste le geste de l'agent.

mesure_fichier() {
  local os
  os="$(uname -s)"
  if [[ "$os" == Darwin ]]; then
    printf '%s/.lcars-probe/mesure/en-cours\n' "${HOME:-}"
  elif [[ "$os" == MINGW* || "$os" == MSYS* || "$os" == CYGWIN* ]]; then
    printf '%s/.lcars-probe/mesure/en-cours\n' "$(cygpath -u "${USERPROFILE:-}")"
  else
    printf '%s/var/lib/lcars-probe/mesure/en-cours\n' "${LCARS_PROBE_ROOT:-}"
  fi
}

MESURE_DIT=""
mesure_declaree() {
  local f lu depuis="?" raison="non dite"
  f="$(mesure_fichier)"
  [[ -e "$f" || -L "$f" ]] || return 1
  # depuis et raison, lus comme lire_mesure les lit (4 Kio au plus, JSON) ; illisibles, ils se disent
  # inconnus — la mesure n'en est pas moins déclarée
  # sous Windows, le python de la probe (`py -3`, ou LCARS_PROBE_PYTHON) : `python3` y est l'alias du
  # Microsoft Store
  local -a py=(python3)
  case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) if [[ -n "${LCARS_PROBE_PYTHON:-}" ]]; then py=("$LCARS_PROBE_PYTHON"); else py=(py -3); fi ;;
  esac
  if command -v "${py[0]}" >/dev/null 2>&1; then
    lu="$("${py[@]}" -I -c '
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        d = json.loads(fh.read(4096))
except (OSError, ValueError):
    d = None
d = d if isinstance(d, dict) else {}
print("\t".join(" ".join(d[k][:500].split()) if isinstance(d.get(k), str) and d[k].strip() else "" for k in ("depuis", "raison")))
' "$f" 2>/dev/null)" || lu=""
    if [[ "$lu" == *$'\t'* ]]; then
      [[ -z "${lu%%$'\t'*}" ]] || depuis="${lu%%$'\t'*}"
      [[ -z "${lu#*$'\t'}" ]] || raison="${lu#*$'\t'}"
    fi
  fi
  MESURE_DIT="mesure en cours (depuis $depuis, raison : $raison)"
  return 0
}
