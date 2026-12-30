#!/usr/bin/env bash
# pose le Syncthing d'une probe : le binaire de la version figée, vérifié par son sha256, et son service sous le compte de l'agent, lancé et relancé comme l'agent
#
# USAGE  sudo probe_syncthing_pose.sh <nom>     Linux — jouée par probe_pose.sh, après sa garde de mesure ;
#                                               par probe.sh, après la pose du superviseur (l'échange)
#        probe_syncthing_pose.sh <nom>          macOS, sous le compte de l'humain ; Windows, sous Git Bash,
#                                               sans élévation (probe_pose.sh la joue de même)
#        probe_syncthing_pose.sh --unit <nom>   imprime l'unité (Linux), le LaunchAgent (macOS) ou la
#                                               fenêtre du dossier Démarrage (Windows), sans rien poser
#   <nom>   le nom de la probe, [a-z0-9-]{1,32} : son Syncthing s'appelle `probe-<nom>`
#
# LE BINAIRE : la version figée dans probe/syncthing.json — l'archive de la publication officielle et son
# sha256, par plateforme —, posée par `probe_syncthing.py installer` sous la racine du système, à
# <racine>/<version>/syncthing (syncthing.exe sous Windows). Une somme fausse arrête la pose (sortie 1),
# avec la somme lue et l'attendue : rien n'est posé. Déjà posé, rien n'est téléchargé. Une plateforme
# sans archive figée (ni linux-amd64, ni linux-arm64, ni macos-arm64, ni windows-amd64) est dite, et rien
# n'est posé : l'agent vit sans Syncthing. Changer de version est un commit de probe/syncthing.json ; la
# pose rejouée (update) pose la nouvelle, et le `tenir` qui tourne y passe de lui-même.
#
# LE SERVICE tourne SOUS LE COMPTE DE L'AGENT, qui lit et écrit la boîte, par le mécanisme qui tient
# l'agent :
#   - Linux : /etc/systemd/system/lcars-syncthing.service, User=lcars-agent, Restart=always,
#     RestartSec=5, 5 démarrages au plus en 60 s (le gabarit de l'agent), WantedBy=multi-user.target :
#     activée et démarrée ; changée, redémarrée. Le binaire sous /opt/lcars-probe/syncthing, à root ;
#   - macOS : ~/Library/LaunchAgents/lcars-syncthing.plist dans gui/<uid> — RunAtLoad, KeepAlive
#     SuccessfulExit=false, ThrottleInterval 5, la session Aqua de l'humain, comme l'agent : validé par
#     `plutil -lint` et chargé ; changé, rechargé. Le binaire sous ~/.lcars/binaires/syncthing ;
#   - Windows : lcars-syncthing.cmd dans le dossier Démarrage de l'humain, qui ouvre à sa connexion la
#     fenêtre `lcars-syncthing` (réduite), où `probe_syncthing.py tenir --boucle` relance Syncthing
#     lui-même, comme probe_tenir.sh l'agent. Ouverte si rien ne tient Syncthing pour ce compte ; changée,
#     l'ancienne est arrêtée (`probe_syncthing.py arreter`) et la nouvelle ouverte. Le binaire sous
#     %USERPROFILE%\.lcars\binaires\syncthing. Aucune élévation.
# Sous macOS et Windows, un redémarrage attend que l'humain ouvre sa session, comme l'agent. Un `tenir`
# figé, son gardien le tue : l'unité ou le LaunchAgent le relance (une sortie par un signal n'est pas un
# succès) ; sous Windows, le gardien le relance dans la fenêtre (probe/README.md, « La reprise »).
#
# REJOUÉE, ELLE NE CASSE RIEN : le binaire déjà posé n'est pas retéléchargé, un fichier identique n'est
# pas réécrit, et un Syncthing qui tourne sur un service inchangé n'est pas relancé.
#
# ENV    LCARS_PROBE_ROOT   la racine sous laquelle /etc et /opt sont écrits (Linux) — vide sur une
#                           machine ; un témoin y pose une racine factice, et ses doublures (systemctl…)
#        LCARS_PROBE_SYNCTHING_FIGE  un autre fichier de version figée (un témoin : une archive factice)
#        LCARS_PROBE_PYTHON Windows : l'interpréteur (défaut `py -3`)
#        USERPROFILE, APPDATA, COMSPEC : Windows
# EXIT   0 posé (ou plateforme sans archive figée, dite) · 1 refus ou échec (sa ligne le dit : la somme
#        fausse, l'archive non téléchargée, le profil absent)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
ST_PY="$REPO/probe/bin/probe_syncthing.py"

AGENT="lcars-agent"
UNIT="lcars-syncthing"
RACINE_LINUX="/opt/lcars-probe/syncthing"
RACINE_AILLEURS=".lcars/binaires/syncthing"

OS="$(uname -s)"
case "$OS" in MINGW* | MSYS* | CYGWIN*) OS=Windows ;; esac

die() { echo "probe_syncthing_pose: ÉCHEC — $*" >&2; exit 1; }
say() { echo "probe_syncthing_pose: $*"; }

valide_nom() {
  [[ "$1" =~ ^[a-z0-9-]{1,32}$ ]] || die "nom de probe « $1 » hors de [a-z0-9-]{1,32}"
}

# la plateforme de cette machine, sous la forme des clés de probe/syncthing.json
plateforme() {
  case "$OS:$(uname -m)" in
    Linux:x86_64 | Linux:amd64) echo linux-amd64 ;;
    Linux:aarch64 | Linux:arm64) echo linux-arm64 ;;
    Darwin:arm64) echo macos-arm64 ;;
    Windows:x86_64 | Windows:amd64) echo windows-amd64 ;;
    *) return 1 ;;
  esac
}

# une valeur dans le XML du plist
xml() { local s="${1//&/&amp;}"; s="${s//</&lt;}"; printf '%s' "${s//>/&gt;}"; }
# une valeur dans le .cmd
pct() { printf '%s' "${1//%/%%}"; }

# L'UNITÉ — celle de l'agent pour la relance (Restart=always, 5 démarrages au plus en 60 s), sous son
# compte ; le `tenir` sort avec le code de Syncthing quand celui-ci sort, et l'unité le relance
unit_body() { # unit_body <nom>
  local nom="$1"
  printf '[Unit]\n'
  printf "Description=LCARS — le Syncthing de la probe %s (sous %s, appareil probe-%s)\n" "$nom" "$AGENT" "$nom"
  printf 'Documentation=file://%s/probe/README.md\n' "$REPO"
  printf 'After=network-online.target\nWants=network-online.target\n'
  printf 'StartLimitIntervalSec=60\nStartLimitBurst=5\n'
  printf '[Service]\nType=simple\nUser=%s\nWorkingDirectory=~\n' "$AGENT"
  printf 'Environment=LANG=C.UTF-8\n'
  printf 'ExecStart=/usr/bin/python3 -I -B %s tenir %s %s\n' "$ST_PY" "$nom" "$RACINE_LINUX"
  printf 'Restart=always\nRestartSec=5\n'
  printf '[Install]\nWantedBy=multi-user.target\n'
}

# LE LAUNCHAGENT — celui de l'agent pour la relance et la session (KeepAlive SuccessfulExit=false,
# ThrottleInterval 5, Aqua) ; python3 d'Apple, comme le superviseur ; le journal sous ~/.lcars/log
plist_body() { # plist_body <nom> — sous le compte de l'humain
  local nom="$1" a="$HOME"
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$UNIT</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>-I</string>
    <string>-B</string>
    <string>$(xml "$ST_PY")</string>
    <string>tenir</string>
    <string>$nom</string>
    <string>$(xml "$a/$RACINE_AILLEURS")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>$(xml "$a")</string>
    <key>LANG</key>
    <string>en_US.UTF-8</string>
  </dict>
  <key>WorkingDirectory</key>
  <string>$(xml "$a")</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>ThrottleInterval</key>
  <integer>5</integer>
  <key>StandardOutPath</key>
  <string>$(xml "$a/.lcars/log/syncthing.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$a/.lcars/log/syncthing.log")</string>
</dict>
</plist>
PLIST
}

# Windows : le profil, le dossier Démarrage, l'interpréteur — de l'environnement de la pose
windows_valeurs() {
  [[ -n "${USERPROFILE:-}" ]] || die "USERPROFILE absent — le profil de l'humain, le HOME de l'agent (la pose se joue sous Git Bash, dans sa session)"
  [[ -n "${APPDATA:-}" ]] || die "APPDATA absent — le dossier Démarrage de l'humain en dérive"
  PROFIL="$(cygpath -u "$USERPROFILE")"
  [[ -d "$PROFIL" ]] || die "le profil « $USERPROFILE » n'existe pas"
  DEMARRAGE="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Startup"
  CMD_FILE="$DEMARRAGE/$UNIT.cmd"
  if [[ -n "${LCARS_PROBE_PYTHON:-}" ]]; then PY=("$LCARS_PROBE_PYTHON"); else PY=(py -3); fi
}

# LA FENÊTRE, Windows — l'entrée du dossier Démarrage, comme celle de l'agent : HOME au profil (Python
# sous Windows ne lit pas HOME de lui-même : `tenir` le prend là), puis `start` ouvre la fenêtre
# `lcars-syncthing`, réduite, et rend la main
cmd_body() { # cmd_body <nom> — après windows_valeurs
  local nom="$1" py
  if [[ -n "${LCARS_PROBE_PYTHON:-}" ]]; then
    py="\"$(pct "$(cygpath -m "$LCARS_PROBE_PYTHON")")\""
  else
    py="py -3"
  fi
  {
    printf '@echo off\n'
    printf 'chcp 65001 >nul\n'
    printf "rem LCARS — le Syncthing de la probe %s (sous le compte de l'humain, comme l'agent ; appareil probe-%s).\n" "$nom" "$nom"
    printf 'rem Posé par probe/bin/probe_syncthing_pose.sh, dont il est la sortie de --unit ; la doc : probe/README.md, « Syncthing ».\n'
    printf 'set "HOME=%s"\n' "$(pct "$(cygpath -m "$PROFIL")")"
    printf 'start "%s" /d "%s" /min %s -X utf8 -I -B "%s" tenir %s "%s" --boucle --journal "%s"\n' "$UNIT" \
      "$(pct "$(cygpath -w "$PROFIL")")" "$py" "$(pct "$(cygpath -m "$ST_PY")")" "$nom" \
      "$(pct "$(cygpath -m "$PROFIL/$RACINE_AILLEURS")")" "$(pct "$(cygpath -m "$PROFIL/.lcars/log/syncthing.log")")"
  } | sed 's/$/\r/'
}

# pose <source> <cible> <mode> <propriétaire> — un fichier identique n'est pas réécrit ; dit s'il l'a été
POSE=0
pose() {
  POSE=0
  cmp -s -- "$1" "$2" && return 0
  install -m "$3" -- "$1" "$2"
  [[ -z "$4" ]] || chown "$4" -- "$2"
  POSE=1
  say "posé : ${2#"$R"}"
}

if [[ "${1:-}" == "--unit" ]]; then
  [[ $# -eq 2 ]] || die "usage : $0 --unit <nom>"
  valide_nom "$2"
  if [[ "$OS" == Darwin ]]; then
    [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le LaunchAgent se calcule depuis le home de l'humain"
    plist_body "$2"
  elif [[ "$OS" == Windows ]]; then
    windows_valeurs
    cmd_body "$2"
  else
    unit_body "$2"
  fi
  exit 0
fi
[[ $# -eq 1 ]] || die "usage : $0 <nom>  |  $0 --unit <nom>"
NOM="$1"
valide_nom "$NOM"
R="${LCARS_PROBE_ROOT:-}"
[[ -f "$ST_PY" ]] || die "$ST_PY absent — le checkout de lcars-fleet est incomplet"

if ! PLATEFORME="$(plateforme)"; then
  say "⚠ $OS $(uname -m) : aucune archive de Syncthing n'est figée pour cette plateforme (probe/syncthing.json : linux-amd64, linux-arm64, macos-arm64, windows-amd64) — Syncthing n'est pas posé, l'agent vit sans la boîte"
  exit 0
fi

# le dossier de travail de la pose, supprimé en sortant — jamais nommé TMP ni TEMP : Git Bash les
# exporte, l'affectation remplacerait la valeur exportée, et la fenêtre que la pose ouvre (cmd //c,
# puis start) hériterait d'un dossier temporaire mort
TRAVAIL="$(mktemp -d "${TMPDIR:-/tmp}/probe-syncthing.XXXXXX")"
trap 'rm -rf -- "$TRAVAIL"' EXIT

if [[ "$OS" == Windows ]]; then
  windows_valeurs
  RACINE="$PROFIL/$RACINE_AILLEURS"
  # 1. le binaire, sous le profil, sans élévation
  "${PY[@]}" -X utf8 -I -B "$(cygpath -m "$ST_PY")" installer "$PLATEFORME" "$(cygpath -m "$RACINE")" ||
    die "Syncthing n'est pas posé (probe_syncthing.py installer, ci-dessus)"
  mkdir -p -- "$PROFIL/.lcars/log"
  # 2. la fenêtre, dans le dossier Démarrage ; ouverte si rien ne tient Syncthing pour ce compte —
  # changée, l'ancienne est arrêtée d'abord
  cmd_body "$NOM" > "$TRAVAIL/cmd"
  [[ -d "$DEMARRAGE" ]] || install -d -m 0755 "$DEMARRAGE"
  pose "$TRAVAIL/cmd" "$CMD_FILE" 0644 ""
  COMSPEC_BIN="${COMSPEC:-cmd.exe}"
  st() { HOME="$(cygpath -m "$PROFIL")" "${PY[@]}" -X utf8 -I -B "$(cygpath -m "$ST_PY")" "$@"; }
  if st tenu; then
    if [[ "$POSE" == 1 ]]; then
      st arreter || die "le Syncthing tenu ne s'est pas arrêté : ferme la fenêtre $UNIT, puis rejoue la pose"
      "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
      say "fenêtre $UNIT changée : l'ancienne est arrêtée, Syncthing est relancé dans la nouvelle"
    else
      say "fenêtre $UNIT : Syncthing y tourne déjà, il n'est pas relancé"
    fi
  else
    "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
    say "fenêtre $UNIT : ouverte, et posée dans le dossier Démarrage de l'humain"
  fi
  say "Syncthing de la probe $NOM posé (fenêtre $UNIT, appareil probe-$NOM, sous le compte de l'humain)"
  exit 0
fi

if [[ "$OS" == Darwin ]]; then
  [[ "$(id -u)" -ne 0 ]] || die "sur macOS, la pose se joue sous le compte de l'humain, sans sudo"
  [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le home de l'humain, le HOME de l'agent"
  RACINE="$HOME/$RACINE_AILLEURS"
  python3 -I -B "$ST_PY" installer "$PLATEFORME" "$RACINE" ||
    die "Syncthing n'est pas posé (probe_syncthing.py installer, ci-dessus)"
  mkdir -p -- "$HOME/.lcars/log"
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST="$PLIST_DIR/$UNIT.plist"
  plist_body "$NOM" > "$TRAVAIL/plist"
  plutil -lint "$TRAVAIL/plist" >/dev/null || die "plutil refuse le LaunchAgent rendu"
  [[ -d "$PLIST_DIR" ]] || install -d -m 0755 "$PLIST_DIR"
  pose "$TRAVAIL/plist" "$PLIST" 0644 ""
  DOMAINE="gui/$(id -u)"
  if launchctl print "$DOMAINE/$UNIT" >/dev/null 2>&1; then
    if [[ "$POSE" == 1 ]]; then
      launchctl bootout "$DOMAINE/$UNIT" || true
      launchctl bootstrap "$DOMAINE" "$PLIST"
      say "LaunchAgent $UNIT changé : rechargé, Syncthing est relancé"
    else
      say "LaunchAgent $UNIT : déjà chargé, Syncthing n'est pas relancé"
    fi
  else
    launchctl enable "$DOMAINE/$UNIT"
    launchctl bootstrap "$DOMAINE" "$PLIST"
    say "LaunchAgent $UNIT : chargé dans $DOMAINE"
  fi
  [[ -x /usr/bin/python3 ]] || say "⚠ /usr/bin/python3 absent : Syncthing ne démarrera pas sans lui (les outils de ligne de commande de Xcode le portent)"
  say "Syncthing de la probe $NOM posé (LaunchAgent $UNIT, appareil probe-$NOM)"
  exit 0
fi

[[ "$(id -u)" -eq 0 || -n "$R" ]] || die "la pose écrit sous /etc et /opt : elle se joue en root (sudo)"
# 1. le binaire, à root, lisible de tous
[[ -d "$R/opt/lcars-probe" ]] || install -d -m 0755 "$R/opt/lcars-probe"
python3 -I -B "$ST_PY" installer "$PLATEFORME" "$R$RACINE_LINUX" ||
  die "Syncthing n'est pas posé (probe_syncthing.py installer, ci-dessus)"
# 2. l'unité, sous le compte de l'agent ; changée, Syncthing est relancé sur elle
unit_body "$NOM" > "$TRAVAIL/unit"
install -d -m 0755 "$R/etc/systemd/system"
pose "$TRAVAIL/unit" "$R/etc/systemd/system/$UNIT.service" 0644 root:root
systemctl daemon-reload
systemctl enable "$UNIT.service"
if [[ "$POSE" == 1 ]]; then
  systemctl restart "$UNIT.service"
  say "unité $UNIT posée : Syncthing (re)lancé sous $AGENT"
else
  systemctl start "$UNIT.service"
fi
command -v python3 >/dev/null 2>&1 || say "⚠ python3 absent : Syncthing ne démarrera pas sans lui"
say "Syncthing de la probe $NOM posé (unité $UNIT, appareil probe-$NOM, sous $AGENT)"
