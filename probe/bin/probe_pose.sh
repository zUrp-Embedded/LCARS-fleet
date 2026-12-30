#!/usr/bin/env bash
# pose l'agent d'une probe : sur Linux son compte, son sudo, ses fichiers, son unité ; sur macOS et Windows, dans la session de l'humain
#
# USAGE  sudo probe_pose.sh <nom>          Linux : pose (ou repose) l'agent de la probe <nom>
#        probe_pose.sh <nom>               macOS : idem, SOUS LE COMPTE DE L'HUMAIN, sans sudo (elle le
#                                          demande pour le seul sudoers) ; Windows : idem, sous Git
#                                          Bash, sans élévation
#        probe_pose.sh --unit <nom>        imprime l'unité systemd (Linux), le LaunchAgent (macOS) ou la
#                                          fenêtre du dossier Démarrage (Windows) que la pose écrit,
#                                          sans rien poser
#        probe_pose.sh --sudoers <nom>     imprime la ligne sudoers que la pose écrit, sans rien poser
#                                          (Windows : refusé, il n'y a pas de sudo)
#   <nom>   le nom de la probe, [a-z0-9-]{1,32} : le même que son jeton forge `probe-<nom>` ; la
#           session de l'agent s'appelle `probe-<nom>` dans la messagerie
#
# Ce que la pose écrit sur Linux, et rien d'autre :
#   - le compte `lcars-agent` (son groupe, son home /home/lcars-agent), créé s'il n'existe pas ;
#   - /etc/sudoers.d/lcars-agent : `lcars-agent ALL=(ALL) NOPASSWD: ALL` (D28, sans liste), validé
#     par `visudo -c` avant d'être posé ;
#   - dans le home : ~/.cap-profile.json, ~/.lcars/settings.json, ~/.lcars/system-prompt.md,
#     ~/.mcp-fleet.json (copies de probe/agent/), ~/work (le cwd de l'agent), ~/.lcars/state ;
#   - /etc/systemd/system/lcars-agent.service, activée et démarrée ;
#   - le Syncthing de la probe, sous le compte de l'agent : probe/bin/probe_syncthing_pose.sh (le
#     binaire de la version figée, vérifié par son sha256, et l'unité lcars-syncthing) — sur macOS son
#     LaunchAgent, sous Windows sa fenêtre du dossier Démarrage. Sous Linux, LCARS_PROBE_SANS_SYNCTHING=1
#     le laisse à qui joue la pose (probe.sh, après la pose du superviseur : ci-dessous).
# Sur macOS (`uname -s` = Darwin), l'agent tourne sous le compte de l'humain, dans sa session
# graphique — le choix du capitaine (README, « Sur macOS ») —, et la pose écrit :
#   - /etc/sudoers.d/lcars-agent : `<humain> ALL=(ALL) NOPASSWD: ALL` (D28 appliqué au compte de
#     l'humain, voulu), validé par `visudo -c`, et posé seulement si /etc/sudoers inclut sudoers.d ;
#   - dans le home de l'humain, qui est le HOME de l'agent et le pod_dir de claude_launch.sh : les
#     mêmes fichiers que sous Linux, le prompt venant de probe/agent/system-prompt-macos.md. La
#     machine est un banc, pas le poste de l'humain (décision du capitaine, 2026-11-29) : l'agent
#     partage sa configuration et son login Claude, et claude_launch.sh réécrit ~/.claude.json à
#     chaque lancement — celui d'avant l'agent est d'abord copié en ~/.lcars/claude.json.avant-agent ;
#   - ~/Library/LaunchAgents/lcars-agent.plist, validé par `plutil -lint`, chargé dans le domaine
#     gui/<uid> de l'humain.
# Sur Windows (`uname -s` = MINGW*, MSYS* ou CYGWIN* : jouée sous Git Bash), l'agent tourne aussi sous
# le compte de l'humain, dans sa session, et SANS ÉLÉVATION — le compte est un administrateur sous UAC,
# et une invite bloquerait la pose comme le démarrage (README, « Sur Windows »). Elle écrit :
#   - dans le profil de l'humain (USERPROFILE), le HOME de l'agent et son pod_dir : les mêmes fichiers
#     et la même copie de .claude.json que sous macOS, le prompt venant de
#     probe/agent/system-prompt-windows.md ;
#   - lcars-agent.cmd dans le dossier Démarrage de l'humain (APPDATA\Microsoft\Windows\Start
#     Menu\Programs\Startup) : à sa connexion, il ouvre la fenêtre console de l'agent, où le bash de
#     Git, nommé par son chemin, joue probe_tenir.sh. Ni sudoers, ni tâche planifiée, ni service.
#   Chemins et binaires viennent de l'environnement de la pose, jamais d'une valeur écrite ici : le
#   profil de USERPROFILE, le dossier Démarrage d'APPDATA, le bash de Git de la racine que `cygpath -w
#   /` rend, claude et jq des variables ci-dessous.
# Sur macOS et Windows, le login de l'agent est celui du compte : la pose le demande à claude
# (`claude auth status`), ne dit une commande de login que s'il manque, et ne lit ni ne copie le
# trousseau ni `.credentials.json` — un refresh token copié tourne et invalide la machine d'où il
# vient (#129).
#
# LA REPRISE D'UNE PROBE POSÉE AVANT (macOS, Windows) — l'agent y avait un HOME à part,
# ~/.lcars-agent, avec son propre login. Rejouée (par update), la pose arrête l'agent qui y tourne
# encore (le LaunchAgent déchargé ; la fenêtre de son ancien verrou arrêtée), puis déplace dans le home
# du compte ce que l'agent y retrouve : son état (HALT, compteur, boot), son journal, son répertoire
# de travail et les conversations de son cwd. Rien n'écrase ce qui est déjà à sa place : ce qui ne
# trouve pas sa place reste dans ~/.lcars-agent, et la pose le dit. Le reste — l'ancien login, la
# configuration Claude de l'agent — n'est plus lu ; ~/.lcars-agent/LISEZMOI.txt le dit, marque la
# reprise faite, et le répertoire peut être retiré. Sur macOS, l'entrée `lcars-seat-key` qui attachait
# l'ancienne socket tmux est reposée (probe_seat_key.py), à chaque pose qui la trouve.
# Elle n'installe ni paquet, ni le CLI du vendor, ni login : tmux, jq et `~/.local/bin/claude` sont
# des prérequis (posés par probe.sh, K ; sur macOS aussi, par brew : tmux, bash, flock, et jq quand
# macOS n'en porte pas ; sur Windows, Git, jq et `claude.exe`, W3), et le login se fait à la main
# (`claude auth login`, D13) — sur macOS et Windows, celui que le compte a déjà.
# Le checkout d'où elle est jouée est celui que l'unité (le LaunchAgent) lance : il doit rester en
# place, lisible par le compte de l'agent.
#
# REJOUÉE, ELLE NE CASSE RIEN NI NE DUPLIQUE RIEN : un fichier identique n'est pas réécrit, le compte
# existant est gardé, le sudoers et l'unité sont des fichiers entiers (jamais une ligne ajoutée), et
# un agent qui tourne n'est pas relancé (`systemctl start` sur une unité active ne fait rien ; sur
# macOS, un LaunchAgent chargé et inchangé n'est pas rechargé — changé, il l'est, et l'agent relancé ;
# sur Windows, une fenêtre qui tient l'agent n'est pas rouverte — la fenêtre changée, elle l'est).
#
# PENDANT UNE MESURE DÉCLARÉE PAR L'AGENT, ELLE NE TOUCHE À RIEN (probe/superviseur/mesure_garde.sh) :
# la pose sort en échec sur la ligne qui nomme la mesure, avant d'avoir écrit quoi que ce soit — même
# quand elle ne relancerait pas l'agent : réécrire son profil, son prompt ou son unité en pleine
# mesure n'est pas un geste sans effet. Une probe neuve n'a pas d'état de mesure : sa première pose passe.
#
# ENV    LCARS_PROBE_ROOT   la racine sous laquelle /etc et les homes sont écrits, et l'état de mesure
#                           lu (sous Linux) — vide sur une machine ; un témoin y pose une racine factice, et ses doublures des
#                           commandes privilégiées (useradd, getent, chown, visudo, systemctl ; sur
#                           macOS sudo, launchctl, plutil)
#        LCARS_PROBE_SANS_SYNCTHING  Linux : 1, la pose ne joue pas probe_syncthing_pose.sh — probe.sh
#                           la joue lui-même après la pose du superviseur, qui crée l'échange
#                           (/var/lib/lcars-probe/syncthing, 2770 lcars-probe:lcars-agent) où le
#                           `tenir` écrit appareil.json dès son démarrage ; vide, elle le joue
#        LCARS_PROBE_BREW   macOS : le préfixe de brew, d'où le LaunchAgent prend bash et tmux
#                           (défaut : celui du brew du PATH — celui du LaunchAgent du superviseur quand
#                           update rejoue la pose —, sinon /opt/homebrew, celui d'un Mac Apple silicon)
#        macOS, lues à la pose et écrites dans le LaunchAgent :
#        LCARS_JQ_BIN       le jq que le lanceur lit (défaut : celui de macOS s'il en porte un, sinon
#                           <brew>/bin/jq — macOS n'en porte pas toujours) ; probe.sh le passe
#        LCARS_PROBE_JQ_MACOS  le jq de macOS, cherché d'abord (défaut /usr/bin/jq ; un témoin le pose
#                           ailleurs)
#        Windows, lues à la pose et écrites dans la fenêtre :
#        LCARS_CLAUDE_BIN   le claude.exe de l'humain (défaut <profil>\.local\bin\claude.exe, où
#                           l'installeur natif le pose, hors du PATH)
#        LCARS_JQ_BIN       le jq.exe (défaut : celui du PATH ; Git Bash n'en a pas, et sans jq la
#                           pose refuse — la fenêtre bouclerait sur un lanceur qui ne peut pas démarrer)
#        LCARS_PROBE_GIT_BASH  le bash.exe de Git (défaut <racine de Git>\bin\bash.exe) : jamais le
#                           `bash` du PATH de Windows, celui de WSL sur winbench2
#        LCARS_PROBE_PYTHON l'interpréteur de la veille (défaut `py -3`), écrit seulement s'il est posé
#        USERPROFILE, APPDATA, COMSPEC : le profil, le dossier Démarrage, cmd.exe — ceux de Windows
# EXIT   0 posé · 1 refus (nom, privilège, sudoers invalide, mesure en cours ; Windows : profil, jq ;
#        macOS et Windows : l'ancien agent qui ne s'arrête pas, un .claude.json illisible à copier)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
AGENT_FILES="$REPO/probe/agent"
# shellcheck source=../superviseur/mesure_garde.sh
source "$REPO/probe/superviseur/mesure_garde.sh"

AGENT="lcars-agent"
UNIT="lcars-agent"
# le code de sortie de la garde du login dans probe_launch.sh : l'unité ne le relance pas et ne le
# compte pas comme un échec
LOGIN_MANQUANT=78

OS="$(uname -s)"
case "$OS" in MINGW* | MSYS* | CYGWIN*) OS=Windows ;; esac
# macOS : le préfixe de brew — celui que nomme LCARS_PROBE_BREW, sinon celui du brew du PATH : rejouée
# par update, la pose a le PATH du LaunchAgent du superviseur, que sa pose a mis en tête de brew
brew_prefixe() {
  local b
  b="$(command -v brew 2>/dev/null || true)"
  if [[ "$b" == /*/bin/brew ]]; then printf '%s' "${b%/bin/brew}"; else printf '%s' /opt/homebrew; fi
}
BREW="${LCARS_PROBE_BREW:-$(brew_prefixe)}"
BREW="${BREW%/}"
# macOS et Windows : l'ancien HOME de l'agent, sous le home (le profil) de l'humain — repris, puis
# laissé (« la reprise d'une probe posée avant », en-tête)
ANCIEN=".lcars-agent"
ANCIEN_LISEZMOI="LISEZMOI.txt"
# macOS et Windows : la copie du .claude.json de l'humain, faite avant que le lanceur ne le réécrive
AVANT_AGENT=".lcars/claude.json.avant-agent"

die() { echo "probe_pose: ÉCHEC — $*" >&2; exit 1; }
say() { echo "probe_pose: $*"; }

valide_nom() {
  [[ "$1" =~ ^[a-z0-9-]{1,32}$ ]] || die "nom de probe « $1 » hors de [a-z0-9-]{1,32}"
}

# L'UNITÉ — le gabarit de deploy/modules.d/64-services.sh (unit_body) : 5 démarrages au plus en 60 s,
# Restart=always ; au-delà, l'unité passe en `failed`, et c'est le HALT. Aucune priorité baissée : ni
# Nice, ni classe d'ordonnancement idle/batch, ni E/S idle — ce que l'agent lance en hérite, et les
# bancs ont mesuré un facteur 4,7 de lenteur en classe d'arrière-plan. C'est le superviseur qui doit
# être léger, pas l'agent. LANG en UTF-8 : sans lui tmux dessine l'interface du vendor en `_`.
unit_body() { # unit_body <nom>
  local nom="$1"
  printf '[Unit]\n'
  printf "Description=LCARS — l'agent de la probe %s (claude sous %s, session probe-%s)\n" "$nom" "$AGENT" "$nom"
  printf 'Documentation=file://%s/probe/README.md\n' "$REPO"
  printf 'After=network-online.target\nWants=network-online.target\n'
  printf 'StartLimitIntervalSec=60\nStartLimitBurst=5\n'
  printf '[Service]\nType=simple\nUser=%s\nWorkingDirectory=~\n' "$AGENT"
  printf 'Environment=LANG=C.UTF-8\n'
  printf 'ExecStart=%s/probe/bin/probe_launch.sh %s\n' "$REPO" "$nom"
  printf 'Restart=always\nRestartSec=5\n'
  printf 'SuccessExitStatus=%s\nRestartPreventExitStatus=%s\n' "$LOGIN_MANQUANT" "$LOGIN_MANQUANT"
  printf '[Install]\nWantedBy=multi-user.target\n'
}

# macOS : le jq que le LaunchAgent nomme au lanceur (LCARS_JQ_BIN) — le lanceur n'en cherche pas
# d'autre que /usr/bin/jq, que macOS ne porte pas toujours, et brew n'est pas dans le PATH d'un job
jq_mac() {
  local macos="${LCARS_PROBE_JQ_MACOS:-/usr/bin/jq}"
  if [[ -n "${LCARS_JQ_BIN:-}" ]]; then
    printf '%s' "$LCARS_JQ_BIN"
  elif [[ -x "$macos" ]]; then
    printf '%s' "$macos"
  elif [[ -x "$BREW/bin/jq" ]]; then
    printf '%s' "$BREW/bin/jq"
  else
    printf '%s' "$macos"
  fi
}

# une valeur dans le XML du plist
xml() { local s="${1//&/&amp;}"; s="${s//</&lt;}"; printf '%s' "${s//>/&gt;}"; }

# LE LAUNCHAGENT — l'équivalent macOS de l'unité, dans la session graphique de l'humain (Aqua) :
#   - bash et tmux par leur chemin brew : /opt/homebrew/bin n'est pas dans le PATH d'un job launchd, et
#     le bash d'Apple (3.2) n'est pas celui que la CI joue — claude_launch.sh, commun à la fleet, n'est
#     tenu qu'à bash 5. Le PATH du job met brew en tête : le `bash` que tmux lance est le même ;
#   - HOME est celui de l'humain, écrit : le HOME de l'agent et son pod_dir — avec lui, claude trouve
#     le login du compte dans le trousseau de la session, sans alerte ; LCARS_CLAUDE_BIN est le binaire
#     du compte, LCARS_JQ_BIN le jq retenu (jq_mac) ;
#   - KeepAlive SuccessfulExit=false : relancé sur une sortie non nulle (la session morte, 3), jamais
#     sur 0 — la garde du login, le HALT et l'arrêt demandé sortent en 0. launchd n'a ni
#     RestartPreventExitStatus ni StartLimitBurst : le lanceur porte le HALT (probe_launch.sh) ;
#   - ThrottleInterval 5 : le RestartSec de l'unité ;
#   - ProcessType Interactive : sans lui, launchd bride le job (CPU et E/S) ; en QoS d'arrière-plan,
#     un processus part sur les cœurs E (facteur 4,7 mesuré). Ni Nice, ni LowPriorityIO ;
#   - le journal, en l'absence de journald : ~/.lcars/log/agent.log.
plist_body() { # plist_body <nom> — sous le compte de l'humain : HOME est le sien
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
    <string>$(xml "$BREW/bin/bash")</string>
    <string>$(xml "$REPO/probe/bin/probe_launch.sh")</string>
    <string>$nom</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>$(xml "$a")</string>
    <key>PATH</key>
    <string>$(xml "$BREW/bin"):/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>LANG</key>
    <string>en_US.UTF-8</string>
    <key>LCARS_CLAUDE_BIN</key>
    <string>$(xml "$HOME/.local/bin/claude")</string>
    <key>LCARS_TMUX_BIN</key>
    <string>$(xml "$BREW/bin/tmux")</string>
    <key>LCARS_JQ_BIN</key>
    <string>$(xml "$(jq_mac)")</string>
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
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>$(xml "$a/.lcars/log/agent.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$a/.lcars/log/agent.log")</string>
</dict>
</plist>
PLIST
}

# LA FENÊTRE, Windows — l'équivalent du LaunchAgent, posé en lcars-agent.cmd dans le dossier Démarrage
# de l'humain, que Windows joue à sa connexion, sans élévation :
#   - chcp 65001 d'abord : cmd lit la suite du fichier en UTF-8 (un profil accentué), et la console de
#     l'agent est en UTF-8 ;
#   - HOME est le profil de l'humain, écrit : celui où claude.exe prend sa configuration (USERPROFILE,
#     que ni la fenêtre ni le lanceur ne redéfinissent), et où le lanceur range l'état de l'agent — un
#     HOME posé ailleurs dans l'environnement de Windows n'y entre pas ; claude, jq et le bash de Git
#     par leur chemin ;
#   - `start` ouvre la fenêtre de l'agent, sa propre console — claude a besoin d'un vrai terminal, et
#     tmux n'existe pas ici —, en priorité NORMAL (/normal, écrit : ni /low ni /belownormal, le
#     facteur 4,7 des bancs), puis rend la main : ce fichier ne tourne plus pendant que l'agent vit, et
#     la pose peut le réécrire. probe_tenir.sh y tient l'agent, et le relance ;
#   - ses valeurs sont calculées à la pose, comme celles du plist : la reposer les recalcule. Un `%`
#     y est doublé (cmd le lirait comme une variable) ; un `"` ne peut pas être dans un chemin Windows.
windows_valeurs() {
  [[ -n "${USERPROFILE:-}" ]] || die "USERPROFILE absent — le profil de l'humain, le HOME de l'agent (la pose se joue sous Git Bash, dans sa session)"
  [[ -n "${APPDATA:-}" ]] || die "APPDATA absent — le dossier Démarrage de l'humain en dérive"
  PROFIL="$(cygpath -u "$USERPROFILE")"
  [[ -d "$PROFIL" ]] || die "le profil « $USERPROFILE » n'existe pas"
  H_WIN="$PROFIL"
  DEMARRAGE="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Startup"
  CMD_FILE="$DEMARRAGE/$UNIT.cmd"
  CLAUDE_WIN="$(cygpath -m "${LCARS_CLAUDE_BIN:-$PROFIL/.local/bin/claude.exe}")"
  local jq="${LCARS_JQ_BIN:-$(command -v jq 2>/dev/null || true)}"
  [[ -n "$jq" ]] || die "jq introuvable : Git Bash n'en a pas — pose jq.exe, puis rejoue la pose avec LCARS_JQ_BIN=<son chemin> (ou jq dans le PATH) ; sans lui, l'agent ne peut pas démarrer"
  JQ_WIN="$(cygpath -m "$jq")"
  if [[ -n "${LCARS_PROBE_GIT_BASH:-}" ]]; then
    GIT_BASH="$(cygpath -w "$LCARS_PROBE_GIT_BASH")"
  else
    local racine
    racine="$(cygpath -w /)"
    GIT_BASH="${racine%\\}\\bin\\bash.exe"
  fi
}

# une valeur dans le .cmd
pct() { printf '%s' "${1//%/%%}"; }

cmd_body() { # cmd_body <nom> — après windows_valeurs
  local nom="$1"
  {
    printf '@echo off\n'
    printf 'chcp 65001 >nul\n'
    printf "rem LCARS — l'agent de la probe %s (claude dans la session de l'humain, session probe-%s).\n" "$nom" "$nom"
    printf 'rem Posé par probe/bin/probe_pose.sh, dont il est la sortie de --unit ; la doc : probe/README.md, « Sur Windows ».\n'
    printf 'set "HOME=%s"\n' "$(pct "$(cygpath -m "$H_WIN")")"
    printf 'set "LANG=C.UTF-8"\n'
    printf 'set "LCARS_CLAUDE_BIN=%s"\n' "$(pct "$CLAUDE_WIN")"
    printf 'set "LCARS_JQ_BIN=%s"\n' "$(pct "$JQ_WIN")"
    printf 'set "LCARS_PROBE_GIT_BASH=%s"\n' "$(pct "$GIT_BASH")"
    [[ -z "${LCARS_PROBE_PYTHON:-}" ]] ||
      printf 'set "LCARS_PROBE_PYTHON=%s"\n' "$(pct "$(cygpath -m "$LCARS_PROBE_PYTHON")")"
    printf 'start "probe-%s" /d "%s" /normal "%s" "%s" %s\n' "$nom" "$(pct "$(cygpath -w "$H_WIN")")" \
      "$(pct "$GIT_BASH")" "$(pct "$(cygpath -m "$REPO/probe/bin/probe_tenir.sh")")" "$nom"
  } | sed 's/$/\r/'
}

# la fenêtre qui tient l'agent, si elle vit sur ce boot : son pid (probe_tenir.sh, ~/.lcars/run/tenir ;
# sous l'ancien HOME de l'agent, quand <home> le nomme)
fenetre_vivante() { # fenetre_vivante [<home>]
  local f="${1:-$H_WIN}/.lcars/run/tenir" pid="" boot="" boot_ici
  [[ -s "$f" ]] || return 1
  read -r pid boot <"$f" || true
  boot_ici="$(awk '$1 == "btime" { print $2; exit }' "${LCARS_PROBE_STAT_FILE:-/proc/stat}" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ && "$boot" == "$boot_ici" ]] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}

# arrete_fenetre <pid> — SIGTERM à probe_tenir.sh, qui arrête le lanceur et claude ; 10 s au plus
arrete_fenetre() {
  kill -TERM "$1" 2>/dev/null || true
  for _ in $(seq 100); do
    kill -0 "$1" 2>/dev/null || break
    sleep 0.1
  done
  ! kill -0 "$1" 2>/dev/null || die "la fenêtre de l'agent (pid $1) ne s'est pas arrêtée en 10 s : ferme-la, puis rejoue la pose"
}

# LE LOGIN DU COMPTE, macOS et Windows — demandé à claude sous le HOME de l'agent, celui de l'humain
# (`claude auth status`, `loggedIn` à true), comme la garde du lanceur : rien n'est lu ni copié. Vrai
# quand il est là ; faux quand il manque, ou que claude ou jq manquent (la pose les dit à part).
login_present() { # login_present <claude> <jq>
  [[ -x "$1" && -x "$2" ]] || return 1
  "$1" auth status </dev/null 2>/dev/null | "$2" -e '.loggedIn == true' >/dev/null 2>&1
}

# LA COPIE DU .claude.json DE L'HUMAIN, macOS et Windows — claude_launch.sh le réécrit à chaque lancement
# (le pod_dir est le home de l'humain) : la pose le copie d'abord, une fois. Une copie déjà là n'est pas
# remplacée — le fichier d'alors est peut-être déjà celui du lanceur.
sauvegarde_claude_json() {
  local copie="$H/$AVANT_AGENT"
  [[ -f "$H/.claude.json" && ! -e "$copie" ]] || return 0
  cp -p -- "$H/.claude.json" "$copie"
  say "copie du .claude.json d'avant l'agent : ${copie#"$R"} — le lanceur réécrit ${H#"$R"}/.claude.json à chaque lancement"
}

# LA GARDE DE CETTE COPIE, macOS et Windows — jouée dès que H est connu, avant toute écriture (le
# sudoers, le home, la reprise, le LaunchAgent ou la fenêtre) : un .claude.json que le compte de la pose
# ne peut pas lire (posé par root, par exemple) ne se copie pas, et sans sa copie le lanceur réécrirait
# un fichier qu'on n'a pas gardé. La pose refuse alors, et ne contourne pas : elle dit le fichier, son
# propriétaire et son mode (ceux de `ls -ld`, le même sur macOS, Linux et Git Bash — rien du contenu),
# et le geste qui le répare, sans le jouer : elle tourne sous le compte de l'humain, sans élévation.
# Une copie déjà faite n'a plus rien à lire : la garde ne dit rien, comme la copie.
garde_claude_json() { # garde_claude_json <compte>
  local f="$H/.claude.json" compte="$1" mode="?" proprio="?" groupe="?" vu geste
  [[ -f "$f" && ! -e "$H/$AVANT_AGENT" && ! -r "$f" ]] || return 0
  read -r mode _ proprio groupe _ < <(LC_ALL=C ls -ld -- "$f" 2>/dev/null) || true
  vu="${f#"$R"}"
  if [[ "$OS" == Windows ]]; then
    vu="$(cygpath -w "$f")"
    geste="dans une console administrateur, « takeown /f \"$vu\" », puis « icacls \"$vu\" /grant \"$compte:F\" »"
  elif [[ "$proprio" == "$compte" ]]; then
    geste="« chmod u+rw $vu »"
  else
    geste="« sudo chown $compte $vu && chmod u+rw $vu »"
  fi
  die "$vu est illisible par le compte $compte (propriétaire $proprio:$groupe, mode $mode) : la pose doit le copier en ${H#"$R"}/$AVANT_AGENT avant que le lanceur ne le réécrive, et n'a rien touché. Le geste qui le répare : $geste — puis rejoue la pose"
}

# deplace <source> <cible> — la source déplacée sous ce nom si la place est libre ; sinon elle reste, et
# son nom est noté dans GARDES (la reprise le dit)
GARDES=()
deplace() {
  [[ -e "$1" || -L "$1" ]] || return 0
  if [[ -e "$2" || -L "$2" ]]; then
    GARDES+=("${1#"$A/"}")
    return 0
  fi
  mv -- "$1" "$2"
}

# deplace_contenu <répertoire source> <répertoire cible> — chaque entrée, une à une (deplace)
deplace_contenu() {
  local e
  [[ -d "$1" ]] || return 0
  mkdir -p -- "$2"
  for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [[ -e "$e" || -L "$e" ]] || continue
    deplace "$e" "$2/${e##*/}"
  done
}

# le dossier où le vendor range les transcripts d'un cwd : son chemin, tel que claude le voit, chaque
# caractère hors [A-Za-z0-9] remplacé par `-` (probe_launch.sh, « la conversation »)
projets_du_cwd() { # projets_du_cwd <home> <cwd vu par claude>
  printf '%s/.claude/projects/%s' "$1" "${2//[^A-Za-z0-9]/-}"
}

# LA REPRISE, macOS et Windows (« la reprise d'une probe posée avant », en-tête) — après les fichiers
# posés, avant le LaunchAgent ou la fenêtre : l'agent de l'ancien HOME arrêté, ce qu'il retrouve
# déplacé, puis LISEZMOI.txt. Faite une fois : LISEZMOI.txt présent, elle ne rejoue rien.
A=""
reprise() {
  local vu_ancien vu_neuf pid
  A="$H/$ANCIEN"
  [[ -d "$A" && ! -e "$A/$ANCIEN_LISEZMOI" ]] || return 0
  say "reprise : ${A#"$R"} est l'ancien HOME de l'agent — son état, son journal, son travail et ses conversations passent sous ${H#"$R"}"
  if [[ "$OS" == Darwin ]]; then
    if launchctl print "gui/$(id -u)/$UNIT" >/dev/null 2>&1; then
      launchctl bootout "gui/$(id -u)/$UNIT" || true
      say "reprise : l'agent de l'ancien HOME est arrêté (LaunchAgent $UNIT déchargé)"
    fi
    vu_ancien="$A/work" vu_neuf="$H/work"
  else
    if pid="$(fenetre_vivante "$A")"; then
      arrete_fenetre "$pid"
      say "reprise : la fenêtre de l'ancien HOME est arrêtée (pid $pid), l'agent avec elle"
    fi
    vu_ancien="$(cygpath -m "$A/work")" vu_neuf="$(cygpath -m "$H/work")"
  fi
  GARDES=()
  deplace_contenu "$A/.lcars/state" "$H/.lcars/state"
  deplace "$A/.lcars/log/agent.log" "$H/.lcars/log/agent.log"
  deplace_contenu "$A/work" "$H/work"
  deplace_contenu "$(projets_du_cwd "$A" "$vu_ancien")" "$(projets_du_cwd "$H" "$vu_neuf")"
  {
    printf "L'ancien HOME de l'agent LCARS de cette probe (probe/README.md).\n\n"
    printf "Repris le %s par probe/bin/probe_pose.sh : l'agent tourne sous le HOME du compte, avec le\n" "$(date '+%Y-%m-%d %H:%M:%S')"
    printf "login Claude du compte. Son état, son journal, son répertoire de travail et ses conversations\n"
    printf "sont passés sous %s.\n\n" "${H#"$R"}"
    printf "Plus rien ici n'est lu : ni l'ancien login de l'agent (.claude/), ni sa configuration Claude\n"
    printf "(.claude.json), ni ses fichiers de lanceur. Ce répertoire peut être retiré.\n"
    if (( ${#GARDES[@]} )); then
      printf "\nGardé ici, la place étant prise sous %s :\n" "${H#"$R"}"
      printf '  %s\n' "${GARDES[@]}"
    fi
  } >"$A/$ANCIEN_LISEZMOI"
  if (( ${#GARDES[@]} )); then
    say "⚠ reprise : gardé dans ${A#"$R"}, la place étant prise : ${GARDES[*]}"
  fi
  say "reprise faite : ${A#"$R"} n'est plus lu, il peut être retiré (${A#"$R"}/$ANCIEN_LISEZMOI)"
}

# LA CLÉ DU SIÈGE, macOS — une entrée `lcars-seat-key` posée avant la reprise attache l'ancienne socket
# (~/.lcars-agent/.lcars/run/tmux.sock) : probe_seat_key.py la repose sur celle du HOME de l'agent,
# depuis l'enregistrement de la probe, que probe.sh range sous ~/.lcars-probe/etc. Une entrée à jour,
# ou pas d'entrée, n'appelle rien. Son échec n'arrête pas la pose : il est dit.
cle_siege_reprise() {
  local ak="$HOME/.ssh/authorized_keys" enr="$HOME/.lcars-probe/etc/enrollment.json" rc=0
  [[ -f "$ak" ]] && grep -qF -- "/$ANCIEN/.lcars/run/tmux.sock" "$ak" || return 0
  python3 -I -B "$REPO/probe/bin/probe_seat_key.py" --macos "$HOME" "$BREW/bin/tmux" --enrollment "$enr" >/dev/null || rc=$?
  if [[ "$rc" == 0 ]]; then
    say "clé du siège : l'entrée lcars-seat-key attache la socket du HOME de l'agent (~/.lcars/run/tmux.sock)"
  else
    say "⚠ clé du siège : l'entrée lcars-seat-key attache encore l'ancienne socket (probe_seat_key.py, sortie $rc) — le terminal du deck ne joindra pas l'agent ; rejouer probe.sh la repose"
  fi
}

# le compte que la ligne sudoers nomme : celui de l'agent sous Linux, celui de l'humain sous macOS
compte_sudo() { if [[ "$OS" == Darwin ]]; then id -un; else echo "$AGENT"; fi; }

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
if [[ "${1:-}" == "--sudoers" ]]; then
  [[ $# -eq 2 ]] || die "usage : $0 --sudoers <nom>"
  valide_nom "$2"
  [[ "$OS" != Windows ]] || die "pas de sudo sous Windows : l'agent n'a que les droits de l'humain, sans élévation (README, « Sur Windows »)"
  printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$(compte_sudo)"
  exit 0
fi
[[ $# -eq 1 ]] || die "usage : $0 <nom>  |  $0 --unit <nom>  |  $0 --sudoers <nom>"
NOM="$1"
valide_nom "$NOM"

R="${LCARS_PROBE_ROOT:-}"
if [[ "$OS" == Darwin ]]; then
  [[ "$(id -u)" -ne 0 ]] || die "sur macOS, la pose se joue sous le compte de l'humain, sans sudo : l'agent vit dans sa session graphique, et elle demande sudo pour le seul sudoers"
  [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le home de l'humain, le HOME de l'agent"
elif [[ "$OS" == Windows ]]; then
  windows_valeurs
else
  [[ "$(id -u)" -eq 0 || -n "$R" ]] || die "la pose crée un compte et écrit sous /etc : elle se joue en root (sudo)"
fi
PROMPTS=(system-prompt.md)
[[ "$OS" != Darwin ]] || PROMPTS=(system-prompt-macos.md)
[[ "$OS" != Windows ]] || PROMPTS=(system-prompt-windows.md)
for f in cap-profile.json settings.json "${PROMPTS[@]}" mcp-fleet.json; do
  [[ -s "$AGENT_FILES/$f" ]] || die "$AGENT_FILES/$f absent — le checkout de lcars-fleet est incomplet"
done
# la garde : pendant une mesure déclarée, la pose n'écrit rien — rien n'a été écrit jusqu'ici
if mesure_declaree; then
  die "$MESURE_DIT : la pose de l'agent ne touche à rien tant qu'elle est déclarée — ni fichier, ni unité, ni relance. L'agent la lève (« superviseur.py mesure leve », ou l'outil mesure)"
fi

# pose <source> <cible> <mode> <propriétaire> — un fichier identique n'est pas réécrit ; sans
# propriétaire (macOS : tout est à l'humain qui joue la pose), aucun chown
pose() {
  if cmp -s -- "$1" "$2"; then
    return 0
  fi
  install -m "$3" -- "$1" "$2"
  [[ -z "$4" ]] || chown "$4" -- "$2"
  say "posé : ${2#"$R"}"
}

TMP_SUDOERS="$(mktemp "${TMPDIR:-/tmp}/probe-sudoers.XXXXXX")"
trap 'rm -f -- "$TMP_SUDOERS"' EXIT
printf '%s ALL=(ALL) NOPASSWD: ALL\n' "$(compte_sudo)" > "$TMP_SUDOERS"
SUDOERS="$R/etc/sudoers.d/$AGENT"

if [[ "$OS" == Windows ]]; then
  # 1. pas de compte à créer, ni de sudo : l'agent tourne sous le compte de l'humain, non élevé
  H="$H_WIN"
  PROPRIO=""
  say "compte : celui de l'humain, ${USERNAME:-$(id -un)}, sans élévation ; HOME de l'agent : son profil, $(cygpath -w "$H")"
  garde_claude_json "${USERNAME:-$(id -un)}"
elif [[ "$OS" == Darwin ]]; then
  # 1. pas de compte à créer : l'agent tourne sous celui de l'humain, sous son HOME
  HUMAIN="$(id -un)"
  H="$HOME"
  PROPRIO=""
  say "compte : celui de l'humain, $HUMAIN ; HOME de l'agent : le sien, ${H#"$R"}"
  # avant le sudoers : rien n'est écrit tant que le .claude.json du compte n'est pas lisible
  garde_claude_json "$HUMAIN"

  # 2. sudo sans mot de passe pour ce compte (D28) — validé avant d'être posé, et seulement si
  # /etc/sudoers lit sudoers.d (macOS l'inclut par `#includedir /private/etc/sudoers.d`) : sinon la
  # ligne serait posée et ignorée. Le fichier posé est à root, illisible de l'humain : comparé sous sudo.
  sudo visudo -cf "$TMP_SUDOERS" >/dev/null || die "visudo refuse la ligne sudoers de $HUMAIN"
  sudo grep -qE '^[#@]includedir[[:space:]]+(/private)?/etc/sudoers\.d/?[[:space:]]*$' "$R/etc/sudoers" ||
    die "/etc/sudoers n'inclut pas /etc/sudoers.d : la ligne de $HUMAIN y serait ignorée"
  if ! sudo cmp -s -- "$TMP_SUDOERS" "$SUDOERS"; then
    [[ -d "$R/etc/sudoers.d" ]] || sudo install -d -m 0755 "$R/etc/sudoers.d"
    sudo install -m 0440 -- "$TMP_SUDOERS" "$SUDOERS"
    # chown de BSD : ses options s'arrêtent au premier opérande, un « -- » placé après serait lu
    # comme un fichier (« chown: --: No such file or directory »). Le chemin est absolu.
    sudo chown root:wheel "$SUDOERS"
    say "posé : ${SUDOERS#"$R"}"
  fi
else
  PROPRIO="$AGENT:"
  # 1. le compte
  if getent passwd "$AGENT" >/dev/null; then
    say "compte $AGENT : déjà là"
  else
    useradd --create-home --home-dir "/home/$AGENT" --shell /bin/bash --user-group "$AGENT"
    say "compte $AGENT : créé"
  fi
  AGENT_HOME="$(getent passwd "$AGENT" | cut -d: -f6)"
  [[ -n "$AGENT_HOME" ]] || die "le compte $AGENT n'a pas de home"
  H="$R$AGENT_HOME"
  [[ -d "$H" ]] || die "le home $AGENT_HOME du compte $AGENT n'existe pas"

  # 2. sudo sans mot de passe, sans liste (D28) — validé avant d'être posé : un sudoers.d invalide
  # casse sudo pour toute la machine
  visudo -cf "$TMP_SUDOERS" >/dev/null || die "visudo refuse la ligne sudoers de $AGENT"
  install -d -m 0750 "$R/etc/sudoers.d"
  pose "$TMP_SUDOERS" "$SUDOERS" 0440 root:root
fi

# 3. le home : ses répertoires, puis les fichiers statiques de probe/agent/
DIRS=("$H/.lcars" "$H/.lcars/state" "$H/work")
[[ "$OS" != Darwin && "$OS" != Windows ]] || DIRS+=("$H/.lcars/log")
for d in "${DIRS[@]}"; do
  if [[ ! -d "$d" ]]; then
    install -d -m 0755 "$d"
    [[ -z "$PROPRIO" ]] || chown "$PROPRIO" -- "$d"
  fi
done
pose "$AGENT_FILES/cap-profile.json" "$H/.cap-profile.json" 0644 "$PROPRIO"
pose "$AGENT_FILES/settings.json" "$H/.lcars/settings.json" 0644 "$PROPRIO"
if [[ "$OS" == Darwin ]]; then
  pose "$AGENT_FILES/system-prompt-macos.md" "$H/.lcars/system-prompt.md" 0644 "$PROPRIO"
elif [[ "$OS" == Windows ]]; then
  pose "$AGENT_FILES/system-prompt-windows.md" "$H/.lcars/system-prompt.md" 0644 "$PROPRIO"
else
  pose "$AGENT_FILES/system-prompt.md" "$H/.lcars/system-prompt.md" 0644 "$PROPRIO"
fi
pose "$AGENT_FILES/mcp-fleet.json" "$H/.mcp-fleet.json" 0644 "$PROPRIO"
if [[ "$OS" == Darwin || "$OS" == Windows ]]; then
  sauvegarde_claude_json
  reprise
fi
[[ "$OS" != Darwin ]] || cle_siege_reprise

if [[ "$OS" == Windows ]]; then
  # 4. la fenêtre, posée dans le dossier Démarrage ; puis ouverte, sauf si elle tient déjà l'agent —
  # changée, l'ancienne est arrêtée (SIGTERM à probe_tenir.sh, qui arrête le lanceur et claude) et la
  # nouvelle ouverte. Sans login, la garde rend la main en 0 et la fenêtre se ferme : le journal le dit.
  TMP_CMD="$(mktemp "${TMPDIR:-/tmp}/probe-cmd.XXXXXX")"
  trap 'rm -f -- "$TMP_SUDOERS" "$TMP_CMD"' EXIT
  cmd_body "$NOM" > "$TMP_CMD"
  [[ -d "$DEMARRAGE" ]] || install -d -m 0755 "$DEMARRAGE"
  CHANGE=0
  cmp -s -- "$TMP_CMD" "$CMD_FILE" || CHANGE=1
  pose "$TMP_CMD" "$CMD_FILE" 0644 ""
  COMSPEC_BIN="${COMSPEC:-cmd.exe}"
  if PID_FENETRE="$(fenetre_vivante)"; then
    if [[ "$CHANGE" == 1 ]]; then
      arrete_fenetre "$PID_FENETRE"
      "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
      say "fenêtre $UNIT changée : l'ancienne est arrêtée, l'agent est relancé dans la nouvelle"
    else
      say "fenêtre $UNIT : l'agent y tourne déjà (pid $PID_FENETRE), il n'est pas relancé"
    fi
  else
    "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
    say "fenêtre $UNIT : ouverte, et posée dans le dossier Démarrage de l'humain"
  fi

  [[ -x "$(cygpath -u "$CLAUDE_WIN")" ]] || say "⚠ $CLAUDE_WIN absent : l'agent ne démarrera pas tant que le CLI du vendor n'y est pas"
  [[ -f "$(cygpath -u "$GIT_BASH")" ]] || say "⚠ $GIT_BASH absent : la fenêtre ne peut pas lancer l'agent (LCARS_PROBE_GIT_BASH)"
  [[ -x "$(cygpath -u "$JQ_WIN")" ]] || say "⚠ $JQ_WIN absent ou non exécutable : l'agent ne démarrera pas sans lui"
  PY_VEILLE="${LCARS_PROBE_PYTHON:-py}"
  command -v "$PY_VEILLE" >/dev/null 2>&1 || say "⚠ $PY_VEILLE introuvable : l'agent démarrera, mais la veille d'inactivité ne sera pas tenue"
  if login_present "$(cygpath -u "$CLAUDE_WIN")" "$(cygpath -u "$JQ_WIN")"; then
    say "login Claude : celui du compte, déjà là — l'agent s'en sert"
  else
    say "login Claude du compte absent (« claude auth status » ne rend pas loggedIn: true) : dans une console de ta session, « \"$(cygpath -w "$CLAUDE_WIN")\" auth login », puis rouvre l'agent : « $(cygpath -w "$CMD_FILE") »"
  fi
  # 5. son Syncthing, sous le même compte, tenu par sa propre fenêtre du dossier Démarrage
  "$BASH" "$HERE/probe_syncthing_pose.sh" "$NOM" || die "Syncthing n'est pas posé (probe_syncthing_pose.sh, ci-dessus)"
  say "agent de la probe $NOM posé (fenêtre $UNIT, session probe-$NOM)"
  exit 0
fi

if [[ "$OS" == Darwin ]]; then
  # 4. le LaunchAgent, validé puis chargé dans la session de l'humain — sans login, la garde rend la
  # main en 0 et le job reste « not running » jusqu'au `launchctl kickstart` qui suit le login
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST="$PLIST_DIR/$UNIT.plist"
  TMP_PLIST="$(mktemp "${TMPDIR:-/tmp}/probe-plist.XXXXXX")"
  trap 'rm -f -- "$TMP_SUDOERS" "$TMP_PLIST"' EXIT
  plist_body "$NOM" > "$TMP_PLIST"
  plutil -lint "$TMP_PLIST" >/dev/null || die "plutil refuse le LaunchAgent rendu"
  [[ -d "$PLIST_DIR" ]] || install -d -m 0755 "$PLIST_DIR"
  CHANGE=0
  cmp -s -- "$TMP_PLIST" "$PLIST" || CHANGE=1
  pose "$TMP_PLIST" "$PLIST" 0644 ""
  DOMAINE="gui/$(id -u)"
  if launchctl print "$DOMAINE/$UNIT" >/dev/null 2>&1; then
    if [[ "$CHANGE" == 1 ]]; then
      launchctl bootout "$DOMAINE/$UNIT" || true
      launchctl bootstrap "$DOMAINE" "$PLIST"
      say "LaunchAgent $UNIT changé : rechargé, l'agent est relancé"
    else
      say "LaunchAgent $UNIT : déjà chargé, l'agent n'est pas relancé"
    fi
  else
    launchctl enable "$DOMAINE/$UNIT"
    launchctl bootstrap "$DOMAINE" "$PLIST"
    say "LaunchAgent $UNIT : chargé dans $DOMAINE"
  fi

  [[ -x "$HOME/.local/bin/claude" ]] || say "⚠ ~/.local/bin/claude absent : l'agent ne démarrera pas tant que le CLI du vendor n'y est pas"
  for outil in bash tmux flock; do
    [[ -x "$BREW/bin/$outil" ]] || say "⚠ $BREW/bin/$outil absent (brew install $outil) : l'agent ne démarrera pas sans lui"
  done
  JQ_MAC="$(jq_mac)"
  [[ -x "$JQ_MAC" ]] || say "⚠ $JQ_MAC absent : l'agent ne démarrera pas sans lui (brew install jq, ou LCARS_JQ_BIN=<son chemin> à la pose)"
  if login_present "$HOME/.local/bin/claude" "$JQ_MAC"; then
    say "login Claude : celui du compte, déjà là — l'agent s'en sert"
  else
    say "login Claude du compte absent (« claude auth status » ne rend pas loggedIn: true) : dans ta session, « ~/.local/bin/claude auth login », puis « launchctl kickstart -k $DOMAINE/$UNIT »"
  fi
  # 5. son Syncthing, sous le même compte, par son propre LaunchAgent
  "$BASH" "$HERE/probe_syncthing_pose.sh" "$NOM" || die "Syncthing n'est pas posé (probe_syncthing_pose.sh, ci-dessus)"
  say "agent de la probe $NOM posé (LaunchAgent $UNIT, session probe-$NOM)"
  exit 0
fi

# 4. l'unité, activée et démarrée — sans login, la garde rend la main en 78 et l'unité reste
# « inactive » jusqu'au `systemctl restart` qui suit le login
TMP_UNIT="$(mktemp "${TMPDIR:-/tmp}/probe-unit.XXXXXX")"
trap 'rm -f -- "$TMP_SUDOERS" "$TMP_UNIT"' EXIT
unit_body "$NOM" > "$TMP_UNIT"
install -d -m 0755 "$R/etc/systemd/system"
pose "$TMP_UNIT" "$R/etc/systemd/system/$UNIT.service" 0644 root:root
systemctl daemon-reload
systemctl enable "$UNIT.service"
systemctl start "$UNIT.service"

[[ -x "$H/.local/bin/claude" ]] || say "⚠ $AGENT_HOME/.local/bin/claude absent : l'agent ne démarrera pas tant que le CLI du vendor n'y est pas"
command -v tmux >/dev/null 2>&1 || say "⚠ tmux absent : l'agent ne démarrera pas sans lui"
command -v jq >/dev/null 2>&1 || say "⚠ jq absent : l'agent ne démarrera pas sans lui"
[[ -f "$H/.claude/.credentials.json" ]] ||
  say "login à faire, sous le compte $AGENT : « claude auth login », puis « sudo systemctl restart $UNIT »"
# 5. son Syncthing, sous le compte de l'agent, par sa propre unité — ou par qui joue cette pose, après
# celle du superviseur (probe.sh) : l'échange où le `tenir` écrit appareil.json n'existe qu'après elle
if [[ "${LCARS_PROBE_SANS_SYNCTHING:-}" == 1 ]]; then
  say "Syncthing : posé après le superviseur, qui crée l'échange (LCARS_PROBE_SANS_SYNCTHING)"
else
  "$BASH" "$HERE/probe_syncthing_pose.sh" "$NOM" || die "Syncthing n'est pas posé (probe_syncthing_pose.sh, ci-dessus)"
fi
say "agent de la probe $NOM posé (unité $UNIT, session probe-$NOM)"
