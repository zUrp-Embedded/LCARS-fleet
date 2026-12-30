#!/usr/bin/env bash
# l'ordre `update` d'une probe : le harnais depuis la forge, les poses de l'agent et du superviseur rejouées, l'un et l'autre relancés sur le code à jour (D7)
#
# USAGE  sudo probe_update.sh <nom>      Linux
#        probe_update.sh <nom>           macOS, sous le compte de l'humain ; Windows, sous Git Bash
#   <nom>   le nom de la probe, [a-z0-9-]{1,32} — celui de sa pose
#
# Joué en root par le superviseur (`sudo -n`, la seule ligne de /etc/sudoers.d/lcars-probe qui le
# permet, avec ce nom-là), ou à la main en root. La garde d'abord, puis quatre gestes, dans cet ordre ;
# le premier qui échoue arrête les suivants :
#   0. LA GARDE DE MESURE (mesure_garde.sh) : une mesure déclarée par l'agent, et update sort en échec
#      sur la ligne qui la nomme, sans avoir rien touché — ni fetch, ni reset, ni pose, ni relance.
#      Qu'il soit joué par le superviseur (qui refuse déjà l'ordre) ou à la main en root ;
#   1. le checkout d'où ce script est lancé suit `main` de son remote `origin` (D14 : le dépôt est public,
#      lu sans jeton) — `fetch` puis `reset --hard` : une modification locale du checkout est perdue ;
#   2. probe/bin/probe_pose.sh <nom>, celui du checkout À JOUR (la pose de l'agent, rejouable) ;
#   3. l'agent relancé, systemctl restart lcars-agent.service : la pose ne relance pas un agent qui
#      tourne, update si ;
#   4. probe/superviseur/probe_superviseur_pose.sh <nom>, celui du checkout À JOUR : ses répertoires,
#      son sudo, son unité, tels que cette version du harnais les pose (les outils de l'agent de H1
#      n'arrivent pas autrement) ; puis le superviseur relancé sur le code à jour :
#        - JOUÉ PAR LE SUPERVISEUR, il n'est pas relancé ici : le relancer tuerait ce script avec lui
#          (l'unité tue tout son groupe de contrôle, où ce script tourne ; launchd, le groupe de
#          process du job), et l'ordre perdrait son résultat. La pose est jouée en
#          LCARS_PROBE_RELANCE=differee (son unité changée est rechargée, rien n'est relancé), et le
#          superviseur se relance lui-même, une fois ce résultat rendu au deck (superviseur.py,
#          « la relance après update ») ;
#        - JOUÉ À LA MAIN, la pose est jouée en LCARS_PROBE_RELANCE=toujours : elle relance le
#          superviseur, que son unité ait changé ou non.
#      Joué à la main sur une machine où le superviseur n'est pas posé (ni son unité, ni son
#      LaunchAgent), ce geste n'est pas joué : update n'installe pas ce qu'on ne lui a pas demandé.
# Joué par le superviseur : sous Linux, sudo pose SUDO_USER=lcars-probe (le compte du superviseur) ;
# sous macOS, le superviseur passe LCARS_PROBE_PAR_SUPERVISEUR=1. La ligne sudoers ne change pas pour
# autant : ce que ce script fait en root, il le fait lui-même.
#
# Sur macOS (`uname -s` = Darwin), le superviseur le joue SOUS LE COMPTE DE L'HUMAIN, sans sudo — en
# root, il refuse : le LaunchAgent est celui de la session de l'humain. Les gestes 2 et 4 sont les poses
# sur macOS (les mêmes), le geste 3 `launchctl kickstart -k gui/<uid>/lcars-agent` (probe/README.md,
# « Le pilotage ») ; à la main, la pose du geste 4 relance `gui/<uid>/lcars-probe` (`kickstart -k`, ou
# `bootout` puis `bootstrap` quand son LaunchAgent a changé). Le fetch du geste 1 passe par l'accès
# « Réseau local » de ce bash, que l'humain lui accorde une fois (probe/README.md, « Sur macOS ») :
# refusé, il échoue, et sa ligne d'échec dit cette cause et le geste — seule, quand le curl de macOS
# joint la forge ; avec celle d'une forge qui ne répond pas, sinon.
#
# Sous Windows (`uname -s` = MINGW*, MSYS* ou CYGWIN*), le superviseur le joue sous le compte de
# l'humain, par le bash de Git nommé par son chemin, et passe LCARS_PROBE_PAR_SUPERVISEUR=1. Les poses
# des gestes 2 et 4 sont jouées par CE bash (`$BASH`, jamais le `bash` du PATH, celui de WSL sur
# winbench2) ; celle de l'agent avec les valeurs de sa pose d'origine, celles que sa fenêtre porte
# (LCARS_CLAUDE_BIN, LCARS_JQ_BIN, LCARS_PROBE_GIT_BASH, LCARS_PROBE_PYTHON, ses `set`) — la fenêtre
# reposée est la même. Le geste 3 est « relancer » la fenêtre de l'agent (probe_fenetre.sh : l'arrêter,
# puis l'ouvrir). Au geste 4, la fenêtre du superviseur (lcars-probe.cmd) est ce qui dit qu'il est posé ;
# joué par lui, il se relance lui-même et sa fenêtre (probe_superviseur_tenir.sh) le relance.
#
# ⚠ TOUT LE CORPS EST ENTRE ACCOLADES, jusqu'à son `exit`. Le geste 1 réécrit ce fichier pendant que bash
# le lit ; bash lit une liste `{ … }` entière avant de l'exécuter, et ne relit rien après l'`exit`.
#
# ENV    LCARS_PROBE_ROOT   la racine sous laquelle l'état (la mesure) et l'unité du superviseur se
#                           lisent sous Linux, et que les poses reçoivent — vide sur une machine ; un
#                           témoin y pose une racine factice
#        LCARS_PROBE_CURL_MACOS  macOS : le curl qui dit si la forge répond quand le fetch échoue
#                           (défaut /usr/bin/curl, celui de macOS ; un témoin le pose ailleurs)
# EXIT   0 fait · 1 refus (mesure en cours, nom, compte) ou geste en échec (sa ligne le dit)
{
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
UNIT="lcars-agent.service"
SV_UNIT="lcars-probe"
R="${LCARS_PROBE_ROOT:-}"
CURL_MACOS="${LCARS_PROBE_CURL_MACOS:-/usr/bin/curl}"
# shellcheck source=mesure_garde.sh
source "$HERE/mesure_garde.sh"

die() { echo "probe_update: ÉCHEC — $*" >&2; exit 1; }

# macOS : la cause d'un fetch en échec. Le git de l'update passe par l'accès « Réseau local » du bash
# qui le lance (celui-ci, $BASH), que l'humain accorde une fois ; refusé, git échoue comme devant une
# forge éteinte (« Couldn't connect to server »). Le curl de macOS, lui, joint la forge sans cet accès
# (mesuré sur macbenth, 2026-11-29) : il la dit vivante, et le refus est alors la cause. Sans réponse
# de curl, ou d'un remote qui n'est pas http(s), les deux causes sont dites, avec le geste.
reseau_local_dit() {
  local url code="" geste
  geste="Réglages Système → Confidentialité et sécurité → Réseau local → bash ($BASH), autorisé, puis rejouer update"
  url="$(git -C "$REPO" remote get-url origin 2>/dev/null || true)"
  if [[ "$url" =~ ^https?:// ]]; then
    code="$("$CURL_MACOS" -s -o /dev/null -m 5 -w '%{http_code}' "${url%/}/info/refs?service=git-upload-pack" 2>/dev/null || true)"
  fi
  if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    printf '%s' "la forge répond (curl, HTTP $code) mais git n'y passe pas : macOS refuse au bash de la probe ($BASH) l'accès « Réseau local ». Le geste, une fois, sur le Mac : $geste"
  else
    printf '%s' "deux causes possibles : la forge ne répond pas, ou macOS refuse au bash de la probe ($BASH) l'accès « Réseau local ». Si la forge tourne, le geste, une fois, sur le Mac : $geste"
  fi
}

[[ $# -eq 1 ]] || die "usage : $0 <nom>"
NOM="$1"
[[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || die "nom de probe « $NOM » hors de [a-z0-9-]{1,32}"
OS="$(uname -s)"
case "$OS" in MINGW* | MSYS* | CYGWIN*) OS=Windows ;; esac
[[ "$OS" != Darwin || "$(id -u)" -ne 0 ]] ||
  die "sur macOS, update se joue sous le compte de l'humain, sans sudo : l'agent vit dans sa session"

# 0. la garde : rien n'est touché pendant une mesure déclarée
if mesure_declaree; then
  die "$MESURE_DIT : update ne touche à rien tant qu'elle est déclarée — ni fetch, ni reset, ni pose, ni relance. L'agent la lève (« superviseur.py mesure leve », ou l'outil mesure)"
fi

# le bash qui joue les poses : sous Windows, celui-ci, nommé par son chemin
POSE_BASH=bash
if [[ "$OS" == Darwin ]]; then
  PAR_SUPERVISEUR="${LCARS_PROBE_PAR_SUPERVISEUR:-0}"
  SV_POSE="$HOME/Library/LaunchAgents/$SV_UNIT.plist"
elif [[ "$OS" == Windows ]]; then
  PAR_SUPERVISEUR="${LCARS_PROBE_PAR_SUPERVISEUR:-0}"
  POSE_BASH="$BASH"
  [[ -n "${APPDATA:-}" ]] || die "APPDATA absent — le dossier Démarrage de l'humain, où sont les fenêtres de l'agent et du superviseur"
  DEMARRAGE="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Startup"
  SV_POSE="$DEMARRAGE/$SV_UNIT.cmd"
  FENETRE="$DEMARRAGE/lcars-agent.cmd"
  [[ -f "$FENETRE" ]] || die "$FENETRE absent : l'agent n'est pas posé"
else
  PAR_SUPERVISEUR=0
  [[ "${SUDO_USER:-}" != "$SV_UNIT" ]] || PAR_SUPERVISEUR=1
  SV_POSE="$R/etc/systemd/system/$SV_UNIT.service"
fi

# 1. le harnais
avant="$(git -C "$REPO" rev-parse --short=12 HEAD)" || die "$REPO n'est pas un checkout git"
git -C "$REPO" remote get-url origin >/dev/null || die "le checkout $REPO n'a pas de remote origin"
if ! git -C "$REPO" fetch --quiet origin main; then
  [[ "$OS" != Darwin ]] || die "fetch de main depuis la forge (remote origin) en échec — $(reseau_local_dit)"
  die "fetch de main depuis la forge (remote origin) en échec"
fi
git -C "$REPO" reset --quiet --hard FETCH_HEAD || die "le checkout n'a pas pu suivre main"
apres="$(git -C "$REPO" rev-parse --short=12 HEAD)"
if [[ "$avant" == "$apres" ]]; then
  echo "harnais : déjà à jour ($apres, main)"
else
  echo "harnais : $avant → $apres (main)"
fi

# 2. la pose de l'agent — sous Windows, avec les valeurs de sa pose d'origine, telles que sa fenêtre
# les a écrites (`%%` y est `%`)
if [[ "$OS" == Windows ]]; then
  while IFS= read -r ligne; do
    ligne="${ligne%$'\r'}"
    if [[ "$ligne" =~ ^set\ \"(LCARS_CLAUDE_BIN|LCARS_JQ_BIN|LCARS_PROBE_GIT_BASH|LCARS_PROBE_PYTHON)=(.*)\"$ ]]; then
      export "${BASH_REMATCH[1]}=${BASH_REMATCH[2]//%%/%}"
    fi
  done < "$FENETRE"
fi
"$POSE_BASH" "$REPO/probe/bin/probe_pose.sh" "$NOM" || die "la pose de l'agent (probe_pose.sh $NOM) a échoué"

# 3. l'agent relancé
if [[ "$OS" == Darwin ]]; then
  JOB="gui/$(id -u)/lcars-agent"
  launchctl kickstart -k "$JOB" || die "launchctl kickstart -k $JOB a échoué"
  echo "agent relancé ($JOB)"
elif [[ "$OS" == Windows ]]; then
  "$POSE_BASH" "$HERE/probe_fenetre.sh" relancer || die "la fenêtre de l'agent ne s'est pas relancée (probe_fenetre.sh relancer)"
  echo "agent relancé (fenêtre lcars-agent)"
else
  systemctl restart "$UNIT" || die "systemctl restart $UNIT a échoué"
  echo "agent relancé ($UNIT)"
fi

# 4. la pose du superviseur, et sa relance
if [[ "$PAR_SUPERVISEUR" == 1 ]]; then
  LCARS_PROBE_RELANCE=differee "$POSE_BASH" "$REPO/probe/superviseur/probe_superviseur_pose.sh" "$NOM" ||
    die "la pose du superviseur (probe_superviseur_pose.sh $NOM) a échoué"
  echo "superviseur reposé ; il se relance lui-même sur le code à jour, une fois ce résultat rendu au deck"
elif [[ -e "$SV_POSE" ]]; then
  LCARS_PROBE_RELANCE=toujours "$POSE_BASH" "$REPO/probe/superviseur/probe_superviseur_pose.sh" "$NOM" ||
    die "la pose du superviseur (probe_superviseur_pose.sh $NOM) a échoué"
  echo "superviseur reposé et relancé sur le code à jour"
else
  echo "superviseur : pas posé sur cette machine (${SV_POSE#"$R"} absent) — ni posé ni relancé par update"
fi
exit 0
}
