#!/usr/bin/env bash
# pose le superviseur d'une probe : son compte, son sudo restreint, sa configuration, l'état de mesure,
# sa déclaration mDNS, son unité
#
# USAGE  sudo probe_superviseur_pose.sh <nom>             pose (ou repose) le superviseur de la probe <nom>
#        probe_superviseur_pose.sh --unit <nom>           imprime l'unité systemd que la pose écrit
#        probe_superviseur_pose.sh --avahi <nom>          imprime la déclaration de service mDNS qu'elle écrit
#   <nom>   le nom de la probe, [a-z0-9-]{1,32} : celui de la pose de l'agent (probe/bin/probe_pose.sh)
#           et de son jeton forge `probe-<nom>`
#
# Ce que la pose écrit, et rien d'autre :
#   - le compte système `lcars-probe` (son groupe, son home /var/lib/lcars-probe), créé s'il n'existe pas ;
#   - /etc/sudoers.d/lcars-probe : start, stop, restart de lcars-agent.service, et probe_update.sh <nom>
#     — rien d'autre ; validé par `visudo -c` avant d'être posé ;
#   - /etc/lcars-probe/ (0750 root:lcars-probe) et superviseur.json, `{"deck": "", "fleet": ""}`, s'il
#     n'existe pas. Une configuration présente n'est JAMAIS réécrite ici : le deck, la fleet et le jeton
#     (/etc/lcars-probe/token) sont tirés de l'enregistrement par code par probe.sh (K), après cette pose ;
#   - /var/lib/lcars-probe/mesure (2770 lcars-probe:lcars-agent) : l'agent y déclare une mesure ;
#   - /var/lib/lcars-probe/courrier (2770 lcars-probe:lcars-agent) : le veilleur du courrier de l'agent
#     y tient ce qu'il a signalé ; le superviseur le lit pour /info ;
#   - /var/lib/lcars-probe/syncthing (2770 lcars-probe:lcars-agent) : l'échange avec le Syncthing de
#     l'agent — le superviseur y range les pairs que le deck donne (pairs.json), le Syncthing de l'agent
#     y écrit son appareil (appareil.json) ;
#   - /var/lib/lcars-probe/master (2770 lcars-probe:lcars-agent) : l'agent y pose le rôle master (role),
#     le superviseur y range ce que le deck dit du master de la fleet (fleet.json) ;
#   - /var/lib/lcars-probe/depot (2775 lcars-probe:lcars-agent) : le dépôt que sert la probe quand elle
#     porte le rôle — le superviseur y écrit ce qu'on y dépose, l'agent y fait le ménage ;
#   - les répertoires des outils de l'agent : outils/ (2750 lcars-probe:lcars-agent, la socket du
#     serveur, que l'agent joint par son groupe), miroirs/ (0755 lcars-probe, les miroirs des dépôts
#     lus : le superviseur y lit la forge, le pont de l'agent y clone),
#     environnements/ (2770 lcars-probe:lcars-agent, les environnements de référence des projets : le
#     pont de l'agent les construit, le superviseur lit leur empreinte) ;
#   - /etc/avahi/services/lcars-probe.service : `_lcars-probe._tcp` sur le port du superviseur, que
#     avahi-daemon publie de lui-même (le superviseur ne fait tourner aucun annonceur) ;
#   - /etc/systemd/system/lcars-probe.service, activée et démarrée.
# Elle ne touche pas à l'agent : ni son compte, ni son unité, ni ses fichiers. Elle le demande posé
# (probe/bin/probe_pose.sh) : le répertoire de mesure et la socket des outils appartiennent à son
# groupe.
#
# Sur macOS (`uname -s` = Darwin), le superviseur tourne SOUS LE COMPTE DE L'HUMAIN, dans sa session,
# comme l'agent (probe/README.md, « Sur macOS ») : la pose se joue sous ce compte, sans sudo, et écrit
# sous son home, et rien d'autre :
#   - ~/.lcars-probe (l'état : mesure/, courrier/, syncthing/, master/, depot/, les outils de l'agent —
#     outils/, miroirs/, environnements/ —, log/) et ~/.lcars-probe/etc
#     (0700 : la configuration et le jeton), superviseur.json (0600) s'il n'existe pas, jamais réécrit ;
#   - ~/Library/LaunchAgents/lcars-probe.plist, validé par `plutil -lint`, chargé dans gui/<uid>.
# Ni compte, ni sudoers (les ordres pilotent un LaunchAgent du même compte), ni déclaration avahi :
# l'annonce est le `dns-sd -R` que le superviseur tient. `--avahi` n'a rien à imprimer. `--unit <nom>`
# imprime le LaunchAgent.
#
# Sous Windows (`uname -s` = MINGW*, MSYS* ou CYGWIN* : jouée sous Git Bash), le superviseur tourne
# aussi SOUS LE COMPTE DE L'HUMAIN, dans sa session, SANS ÉLÉVATION, lancé comme l'agent de W1
# (probe/README.md, « Sur Windows ») ; la pose écrit sous son profil (USERPROFILE), et rien d'autre :
#   - .lcars-probe (l'état, les mêmes répertoires que sur un Mac sans depot/ — le rôle master ne s'y
#     pose pas, master/ n'y reçoit que ce que le deck dit du master de la fleet —, plus run/ : le verrou
#     de la fenêtre)
#     et .lcars-probe/etc (la configuration et le jeton), superviseur.json s'il n'existe pas, jamais
#     réécrit ;
#   - lcars-probe.cmd dans le dossier Démarrage de l'humain (APPDATA\Microsoft\Windows\Start
#     Menu\Programs\Startup), à côté de lcars-agent.cmd : à sa connexion, il ouvre la fenêtre du
#     superviseur, minimisée, en priorité basse, où le bash de Git, nommé par son chemin, joue
#     probe_superviseur_tenir.sh ; puis la pose l'ouvre.
# Ni compte, ni sudoers, ni service, ni tâche planifiée, ni annonce mDNS (absente : ni dns-sd ni
# avahi) ; `--avahi` n'a rien à imprimer. `--unit <nom>` imprime la fenêtre. Chemins et binaires viennent de l'environnement de la pose, jamais d'une valeur écrite ici.
#
# REJOUÉE, ELLE NE CASSE RIEN NI NE DUPLIQUE RIEN : un fichier identique n'est pas réécrit, le compte
# existant est gardé, la configuration présente n'est pas lue, et un superviseur qui tourne n'est
# relancé que si son unité a changé (sur macOS : un LaunchAgent chargé et inchangé n'est pas rechargé ;
# changé, il l'est, `bootout` puis `bootstrap` — launchd ne relit pas un plist chargé ; sous Windows,
# une fenêtre qui tient le superviseur n'est pas rouverte — changée, l'ancienne est arrêtée et la
# nouvelle ouverte).
# LCARS_PROBE_RELANCE change cette dernière règle, pour l'ordre `update` (probe_update.sh) :
#   differee   un superviseur qui tourne n'est JAMAIS relancé ni rechargé : son unité changée est
#              posée (et `daemon-reload`), et il la prend à sa propre relance. C'est la pose que joue
#              update lancé par le superviseur — le relancer tuerait update avec lui. Sous Windows, la
#              fenêtre changée est posée et n'est pas rouverte : sa fenêtre relance le superviseur sur
#              le code à jour, et la fenêtre posée prend effet à sa prochaine ouverture ;
#   toujours   le superviseur est relancé même si son unité n'a pas changé (sur macOS, `kickstart -k`
#              d'un LaunchAgent chargé et inchangé ; sous Windows, sa fenêtre arrêtée et rouverte) : la
#              pose que joue update lancé à la main.
#
# PENDANT UNE MESURE DÉCLARÉE PAR L'AGENT, ELLE NE TOUCHE À RIEN (mesure_garde.sh) : la pose sort en
# échec sur la ligne qui nomme la mesure, avant d'avoir écrit quoi que ce soit — qu'elle relance le
# superviseur ou non : une pose qui réécrit l'état d'une probe en pleine mesure n'est pas une pose
# sans effet. Une probe neuve n'a pas d'état de mesure : sa première pose passe.
#
# ENV    LCARS_PROBE_ROOT   la racine sous laquelle /etc et /var/lib sont écrits — vide sur une machine ;
#                           un témoin y pose une racine factice, et ses doublures des commandes
#                           privilégiées (useradd, getent, chown, visudo, systemctl ; sur macOS,
#                           launchctl et plutil, le home étant celui de $HOME)
#        LCARS_PROBE_BREW   macOS : le préfixe de brew, mis en tête du PATH du LaunchAgent pour le bash
#                           de l'update (la pose de l'agent est tenue à bash 5) ; défaut : celui du brew
#                           du PATH (rejouée par update, ce PATH-là), sinon /opt/homebrew
#        Windows, lues à la pose et écrites dans la fenêtre (celles de W1, probe/bin/probe_pose.sh) :
#        LCARS_PROBE_GIT_BASH  le bash.exe de Git (défaut <racine de Git>\bin\bash.exe) : jamais le
#                           `bash` du PATH de Windows, celui de WSL sur winbench2
#        LCARS_PROBE_PYTHON l'interpréteur (défaut `py -3`), écrit seulement s'il est posé
#        USERPROFILE, APPDATA, COMSPEC : le profil, le dossier Démarrage, cmd.exe — ceux de Windows
#        LCARS_PROBE_RELANCE   vide (la règle ci-dessus), `differee` ou `toujours` : ce que la pose fait
#                           d'un superviseur qui tourne (ci-dessus)
# EXIT   0 posé · 1 refus (nom, privilège, agent non posé, checkout, sudoers invalide, mesure en cours,
#        LCARS_PROBE_RELANCE inconnue)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"

COMPTE="lcars-probe"
AGENT="lcars-agent"
UNIT="lcars-probe"
AGENT_UNIT="lcars-agent.service"
PORT=10090
MDNS_TYPE="_lcars-probe._tcp"
SYSTEMCTL="/usr/bin/systemctl"
ETAT="/var/lib/lcars-probe"
OS="$(uname -s)"
case "$OS" in MINGW* | MSYS* | CYGWIN*) OS=Windows ;; esac
# macOS : le préfixe de brew — celui que nomme LCARS_PROBE_BREW, sinon celui du brew du PATH : rejouée
# par update, la pose a le PATH de ce LaunchAgent, en tête duquel elle a mis brew
brew_prefixe() {
  local b
  b="$(command -v brew 2>/dev/null || true)"
  if [[ "$b" == /*/bin/brew ]]; then printf '%s' "${b%/bin/brew}"; else printf '%s' /opt/homebrew; fi
}
BREW="${LCARS_PROBE_BREW:-$(brew_prefixe)}"
BREW="${BREW%/}"
# macOS : l'état sous le home de l'humain, la configuration dans son etc/ (superviseur.py, MAC_CHEMINS)
MAC_DIR=".lcars-probe"

die() { echo "probe_superviseur_pose: ÉCHEC — $*" >&2; exit 1; }
say() { echo "probe_superviseur_pose: $*"; }

valide_nom() {
  [[ "$1" =~ ^[a-z0-9-]{1,32}$ ]] || die "nom de probe « $1 » hors de [a-z0-9-]{1,32}"
}

# un chemin écrit tel quel dans le sudoers et l'unité : ni espace, ni virgule, ni deux-points (Windows :
# ni sudoers ni unité, la fenêtre cite ses chemins)
[[ "$OS" == Windows || "$REPO" =~ ^/[A-Za-z0-9/._-]+$ ]] || die "le checkout $REPO porte un caractère que sudoers et l'unité ne prennent pas tel quel"

R="${LCARS_PROBE_ROOT:-}"
RELANCE="${LCARS_PROBE_RELANCE:-}"
# shellcheck source=mesure_garde.sh
source "$HERE/mesure_garde.sh"

# L'UNITÉ — l'inverse de celle de l'agent : le superviseur PASSE APRÈS TOUT (06-DEBRIEF §2 point 3).
# Nice=19 et des E/S en classe idle ; pas de swap ; une mémoire bornée. Restart=always sans limite de
# démarrages : un superviseur mort ne se pilote plus, et sa relance ne coûte qu'un process python.
# SupplementaryGroups=video quand le groupe existe : `vcgencmd` ouvre /dev/vchiq, du groupe video sur
# Raspberry Pi OS ; un groupe absent ferait échouer le démarrage (216/GROUP), d'où la condition.
# MemoryMax compte aussi le git des miroirs des outils de l'agent, lancé par le superviseur dans son
# groupe de contrôle : un index-pack de lcars-fleet (76 449 objets, un pack de 44,6 Mio) ne tient pas
# dans 64 Mio avec le python à côté. 256 Mio est un plafond, pas une consommation : hors lecture d'un
# dépôt, le superviseur reste le python seul (protocole, § 7.7.2).
unit_body() { # unit_body <nom>
  local nom="$1"
  printf '[Unit]\n'
  printf "Description=LCARS — le superviseur de la probe %s (sous %s : ordres du deck, GET /info, mDNS, outils de l'agent)\n" "$nom" "$COMPTE"
  printf 'Documentation=file://%s/probe/superviseur/README.md\n' "$REPO"
  printf 'After=network-online.target\nWants=network-online.target\n'
  printf 'StartLimitIntervalSec=0\n'
  printf '[Service]\nType=simple\nUser=%s\nGroup=%s\n' "$COMPTE" "$COMPTE"
  if getent group video >/dev/null 2>&1; then
    printf 'SupplementaryGroups=video\n'
  fi
  printf 'WorkingDirectory=%s\n' "$ETAT"
  printf 'Environment=LANG=C.UTF-8\n'
  printf 'ExecStart=/usr/bin/python3 -I -B %s/probe/superviseur/superviseur.py run %s --port %s\n' "$REPO" "$nom" "$PORT"
  printf 'Restart=always\nRestartSec=10\n'
  printf 'Nice=19\nIOSchedulingClass=idle\n'
  printf 'MemoryMax=256M\nMemorySwapMax=0\n'
  printf '[Install]\nWantedBy=multi-user.target\n'
}

# LA DÉCLARATION mDNS — avahi-daemon lit /etc/avahi/services/ et la publie tant qu'il tourne : rien de
# plus ne tourne sur la probe pour l'annonce. Le TXT porte le nom de la probe et la route.
avahi_body() { # avahi_body <nom>
  local nom="$1"
  printf '<?xml version="1.0" standalone="no"?>\n'
  printf '<!DOCTYPE service-group SYSTEM "avahi-service.dtd">\n'
  printf '<!-- posé par probe/superviseur/probe_superviseur_pose.sh, servi par lcars-probe.service -->\n'
  printf '<service-group>\n'
  printf '  <name replace-wildcards="yes">lcars-probe %s sur %%h</name>\n' "$nom"
  printf '  <service>\n'
  printf '    <type>%s</type>\n' "$MDNS_TYPE"
  printf '    <port>%s</port>\n' "$PORT"
  printf '    <txt-record>name=%s</txt-record>\n' "$nom"
  printf '    <txt-record>path=/info</txt-record>\n'
  printf '  </service>\n'
  printf '</service-group>\n'
}

# LE SUDO DU SUPERVISEUR — ce que ses ordres demandent, et rien d'autre. D28 dit que ce n'est pas un mur
# (l'agent a NOPASSWD: ALL) ; c'est une organisation : le superviseur pilote l'agent, il n'administre
# pas la machine.
sudoers_body() { # sudoers_body <nom>
  local nom="$1" c
  c="$SYSTEMCTL start $AGENT_UNIT, $SYSTEMCTL stop $AGENT_UNIT, $SYSTEMCTL restart $AGENT_UNIT"
  printf '%s ALL=(root) NOPASSWD: %s, %s/probe/superviseur/probe_update.sh %s\n' "$COMPTE" "$c" "$REPO" "$nom"
}

# une valeur dans le XML du plist
xml() { local s="${1//&/&amp;}"; s="${s//</&lt;}"; printf '%s' "${s//>/&gt;}"; }

# LE LAUNCHAGENT (macOS) — l'équivalent de l'unité, dans la session de l'humain, sous son compte :
#   - /usr/bin/python3, celui d'Apple : brew n'est pas un prérequis du superviseur ;
#   - KeepAlive : Restart=always ; ThrottleInterval 10 : RestartSec=10 ;
#   - le superviseur PASSE APRÈS TOUT : ProcessType Background (launchd bride le job, CPU et E/S), Nice
#     19 et LowPriorityIO — l'inverse de l'agent, Interactive. launchd ne borne pas la mémoire : le
#     MemoryMax de l'unité n'a pas d'équivalent ici ;
#   - HOME est celui de l'humain (le superviseur y lit sa configuration) ; brew en tête du PATH pour
#     le bash de probe_update.sh, qui rejoue la pose de l'agent ;
#   - le journal, en l'absence de journald : ~/.lcars-probe/log/superviseur.log.
plist_body() { # plist_body <nom> — sous le compte de l'humain : HOME est le sien
  local nom="$1" e="$HOME/$MAC_DIR"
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
    <string>$(xml "$REPO/probe/superviseur/superviseur.py")</string>
    <string>run</string>
    <string>$nom</string>
    <string>--port</string>
    <string>$PORT</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>$(xml "$HOME")</string>
    <key>PATH</key>
    <string>$(xml "$BREW/bin"):/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>LANG</key>
    <string>en_US.UTF-8</string>
  </dict>
  <key>WorkingDirectory</key>
  <string>$(xml "$e")</string>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>ThrottleInterval</key>
  <integer>10</integer>
  <key>ProcessType</key>
  <string>Background</string>
  <key>Nice</key>
  <integer>19</integer>
  <key>LowPriorityIO</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml "$e/log/superviseur.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$e/log/superviseur.log")</string>
</dict>
</plist>
PLIST
}

# LA FENÊTRE DU SUPERVISEUR, Windows — l'équivalent de l'unité et du LaunchAgent, posé en
# lcars-probe.cmd dans le dossier Démarrage de l'humain, que Windows joue à sa connexion, sans
# élévation, comme celui de l'agent (probe/bin/probe_pose.sh) :
#   - chcp 65001 d'abord (un profil accentué) ; le bash de Git par son chemin, LCARS_PROBE_GIT_BASH,
#     que le superviseur garde : il joue par lui les gestes de la fenêtre de l'agent et update ;
#   - `start` ouvre la fenêtre du superviseur, MINIMISÉE (/min), en priorité BASSE (/low, la classe
#     IDLE, dont ses fils héritent : le Nice=19 de l'unité) — l'inverse de l'agent, /normal ; ses E/S
#     passent en arrière-plan par le superviseur lui-même. Puis le .cmd rend la main ;
#   - probe_superviseur_tenir.sh y relance le superviseur, toujours (Restart=always) ;
#   - ses valeurs sont calculées à la pose : la reposer les recalcule. Un `%` y est doublé.
windows_valeurs() {
  [[ -n "${USERPROFILE:-}" ]] || die "USERPROFILE absent — le profil de l'humain, sous lequel le superviseur est posé (la pose se joue sous Git Bash, dans sa session)"
  [[ -n "${APPDATA:-}" ]] || die "APPDATA absent — le dossier Démarrage de l'humain en dérive"
  PROFIL="$(cygpath -u "$USERPROFILE")"
  [[ -d "$PROFIL" ]] || die "le profil « $USERPROFILE » n'existe pas"
  E="$PROFIL/$MAC_DIR"
  DEMARRAGE="$(cygpath -u "$APPDATA")/Microsoft/Windows/Start Menu/Programs/Startup"
  CMD_FILE="$DEMARRAGE/$UNIT.cmd"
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
    printf "rem LCARS — le superviseur de la probe %s (sous le compte de l'humain : ordres du deck, GET /info, outils de l'agent).\n" "$nom"
    printf 'rem Posé par probe/superviseur/probe_superviseur_pose.sh, dont il est la sortie de --unit ; la doc : probe/superviseur/README.md, « Sur Windows ».\n'
    printf 'set "LANG=C.UTF-8"\n'
    printf 'set "LCARS_PROBE_GIT_BASH=%s"\n' "$(pct "$GIT_BASH")"
    [[ -z "${LCARS_PROBE_PYTHON:-}" ]] ||
      printf 'set "LCARS_PROBE_PYTHON=%s"\n' "$(pct "$(cygpath -m "$LCARS_PROBE_PYTHON")")"
    printf 'start "%s %s" /d "%s" /min /low "%s" "%s" %s\n' "$UNIT" "$nom" "$(pct "$(cygpath -w "$E")")" \
      "$(pct "$GIT_BASH")" "$(pct "$(cygpath -m "$HERE/probe_superviseur_tenir.sh")")" "$nom"
  } | sed 's/$/\r/'
}

# la fenêtre qui tient le superviseur, si elle vit sur ce boot : son pid (probe_superviseur_tenir.sh)
fenetre_vivante() {
  local f="$E/run/tenir" pid="" boot="" boot_ici
  [[ -s "$f" ]] || return 1
  read -r pid boot <"$f" || true
  boot_ici="$(awk '$1 == "btime" { print $2; exit }' "${LCARS_PROBE_STAT_FILE:-/proc/stat}" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ && "$boot" == "$boot_ici" ]] && kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}

if [[ "${1:-}" == "--unit" || "${1:-}" == "--avahi" ]]; then
  [[ $# -eq 2 ]] || die "usage : $0 $1 <nom>"
  valide_nom "$2"
  if [[ "$OS" == Windows && "$1" == "--avahi" ]]; then
    die "sous Windows, aucune annonce mDNS (ni dns-sd ni avahi) : rien à imprimer"
  elif [[ "$OS" == Windows ]]; then
    windows_valeurs
    cmd_body "$2"
  elif [[ "$OS" == Darwin && "$1" == "--avahi" ]]; then
    die "sur macOS, aucune déclaration avahi : l'annonce est le dns-sd -R que le superviseur tient"
  elif [[ "$OS" == Darwin ]]; then
    [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le LaunchAgent se calcule depuis le home de l'humain"
    plist_body "$2"
  elif [[ "$1" == "--unit" ]]; then unit_body "$2"; else avahi_body "$2"; fi
  exit 0
fi
[[ $# -eq 1 ]] || die "usage : $0 <nom>  |  $0 --unit <nom>  |  $0 --avahi <nom>"
NOM="$1"
valide_nom "$NOM"

if [[ "$OS" == Windows ]]; then
  windows_valeurs
  for f in superviseur.py probe_update.sh probe_superviseur_tenir.sh probe_fenetre.sh; do
    [[ -s "$HERE/$f" ]] || die "$HERE/$f absent — le checkout de lcars-fleet est incomplet"
  done
  [[ -f "$DEMARRAGE/$AGENT.cmd" ]] ||
    die "la fenêtre de l'agent ($(cygpath -w "$DEMARRAGE/$AGENT.cmd")) n'existe pas : pose d'abord l'agent ($REPO/probe/bin/probe_pose.sh $NOM)"
fi

if [[ "$OS" == Darwin ]]; then
  [[ "$(id -u)" -ne 0 ]] || die "sur macOS, la pose se joue sous le compte de l'humain, sans sudo : le superviseur vit dans sa session, comme l'agent"
  [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le home de l'humain, sous lequel le superviseur est posé"
  for f in superviseur.py probe_update.sh; do
    [[ -s "$HERE/$f" ]] || die "$HERE/$f absent — le checkout de lcars-fleet est incomplet"
  done
  [[ -e "$HOME/Library/LaunchAgents/$AGENT.plist" ]] ||
    die "le LaunchAgent de l'agent ($HOME/Library/LaunchAgents/$AGENT.plist) n'existe pas : pose d'abord l'agent ($REPO/probe/bin/probe_pose.sh $NOM)"
fi

[[ "$OS" == Darwin || "$OS" == Windows || "$(id -u)" -eq 0 || -n "$R" ]] || die "la pose crée un compte et écrit sous /etc : elle se joue en root (sudo)"
if [[ "$OS" != Darwin && "$OS" != Windows ]]; then
  for f in superviseur.py probe_update.sh; do
    [[ -s "$HERE/$f" ]] || die "$HERE/$f absent — le checkout de lcars-fleet est incomplet"
  done
  getent group "$AGENT" >/dev/null ||
    die "le groupe $AGENT n'existe pas : pose d'abord l'agent (sudo $REPO/probe/bin/probe_pose.sh $NOM)"
fi

case "$RELANCE" in
  ""|differee|toujours) ;;
  *) die "LCARS_PROBE_RELANCE « $RELANCE » inconnue (vide, differee ou toujours)" ;;
esac
# la garde : pendant une mesure déclarée, la pose n'écrit rien — rien n'a été écrit jusqu'ici
if mesure_declaree; then
  die "$MESURE_DIT : la pose du superviseur ne touche à rien tant qu'elle est déclarée — ni fichier, ni unité, ni relance. L'agent la lève (« superviseur.py mesure leve », ou l'outil mesure)"
fi

# le dossier de travail de la pose, supprimé en sortant — jamais nommé TMP ni TEMP : Git Bash les
# exporte, l'affectation remplacerait la valeur exportée, et la fenêtre que la pose ouvre (cmd //c,
# puis start) hériterait d'un dossier temporaire mort
TRAVAIL="$(mktemp -d "${TMPDIR:-/tmp}/probe-superviseur.XXXXXX")"
trap 'rm -rf -- "$TRAVAIL"' EXIT

# pose <source> <cible> <mode> <propriétaire> — un fichier identique n'est pas réécrit ; POSE vaut 1
# quand il l'a été, 0 sinon (un code de retour ne le dirait pas : `pose … || …` couperait errexit).
# Sans propriétaire (macOS : tout est à l'humain qui joue la pose), aucun chown — de même pour
# `repertoire`
POSE=0
pose() {
  POSE=0
  if cmp -s -- "$1" "$2"; then
    return 0
  fi
  install -m "$3" -- "$1" "$2"
  [[ -z "$4" ]] || chown "$4" -- "$2"
  POSE=1
  say "posé : ${2#"$R"}"
}

# repertoire <chemin> <mode> <propriétaire> — créé s'il manque, son mode remis
repertoire() {
  if [[ ! -d "$1" ]]; then
    install -d -m "$2" -- "$1"
    [[ -z "$3" ]] || chown "$3" -- "$1"
  fi
  # chmod de BSD : ses options s'arrêtent au premier opérande (le mode), un « -- » placé après serait
  # lu comme un fichier (« chmod: --: No such file or directory ») ; ailleurs, la forme de toujours
  if [[ "$OS" == Darwin ]]; then
    chmod "$2" "$1"
  else
    chmod "$2" -- "$1"
  fi
}

if [[ "$OS" == Windows ]]; then
  say "compte : celui de l'humain, ${USERNAME:-$(id -un)}, sans élévation ; état du superviseur $(cygpath -w "$E")"
  # 1. l'état et la configuration, sous le profil de l'humain — que Windows ne laisse lire qu'à son
  # compte (et aux administrateurs) : les modes n'y ajoutent rien, la configuration porte le jeton
  repertoire "$E" 0755 ""
  for d in mesure courrier syncthing master outils miroirs environnements log run; do repertoire "$E/$d" 0755 ""; done
  repertoire "$E/etc" 0700 ""
  CONF="$E/etc/superviseur.json"
  if [[ -e "$CONF" ]]; then
    say "configuration : déjà là (non touchée)"
  else
    printf '{"deck": "", "fleet": ""}\n' > "$TRAVAIL/conf"
    pose "$TRAVAIL/conf" "$CONF" 0600 ""
  fi
  [[ -s "$E/etc/token" ]] ||
    say "jeton à poser : $(cygpath -w "$E/etc/token"), puis deck et fleet dans $(cygpath -w "$CONF") — le geste est au protocole (probe/protocole.md)"

  # 2. la fenêtre, posée dans le dossier Démarrage, puis ouverte — sauf si elle tient déjà le
  # superviseur ; changée (ou en `toujours`), l'ancienne est arrêtée (SIGTERM à
  # probe_superviseur_tenir.sh, qui arrête le superviseur) et la nouvelle ouverte ; en `differee`, une
  # fenêtre qui tient le superviseur n'est jamais arrêtée — elle porte l'update qui joue cette pose
  cmd_body "$NOM" > "$TRAVAIL/cmd"
  [[ -d "$DEMARRAGE" ]] || install -d -m 0755 "$DEMARRAGE"
  pose "$TRAVAIL/cmd" "$CMD_FILE" 0644 ""
  COMSPEC_BIN="${COMSPEC:-cmd.exe}"
  if PID_FENETRE="$(fenetre_vivante)"; then
    if [[ "$RELANCE" == differee ]]; then
      if [[ "$POSE" -eq 1 ]]; then
        say "fenêtre $UNIT changée : posée, elle prend effet à sa prochaine ouverture ; le superviseur se relance lui-même (relance différée)"
      else
        say "fenêtre $UNIT : le superviseur y tourne (pid $PID_FENETRE), il n'est pas relancé ici (relance différée)"
      fi
    elif [[ "$POSE" -eq 1 || "$RELANCE" == toujours ]]; then
      kill -TERM "$PID_FENETRE" 2>/dev/null || true
      for _ in $(seq 100); do
        kill -0 "$PID_FENETRE" 2>/dev/null || break
        sleep 0.1
      done
      ! kill -0 "$PID_FENETRE" 2>/dev/null || die "la fenêtre du superviseur (pid $PID_FENETRE) ne s'est pas arrêtée en 10 s : ferme-la, puis rejoue la pose"
      "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
      if [[ "$POSE" -eq 1 ]]; then
        say "fenêtre $UNIT changée : l'ancienne est arrêtée, le superviseur est relancé dans la nouvelle"
      else
        say "fenêtre $UNIT : arrêtée et rouverte, le superviseur est relancé"
      fi
    else
      say "fenêtre $UNIT : le superviseur y tourne déjà (pid $PID_FENETRE), il n'est pas relancé"
    fi
  else
    "$COMSPEC_BIN" //d //c "$(cygpath -w "$CMD_FILE")"
    say "fenêtre $UNIT : ouverte, et posée dans le dossier Démarrage de l'humain"
  fi

  [[ -f "$(cygpath -u "$GIT_BASH")" ]] || say "⚠ $GIT_BASH absent : la fenêtre ne peut pas lancer le superviseur (LCARS_PROBE_GIT_BASH)"
  PY_SV="${LCARS_PROBE_PYTHON:-py}"
  command -v "$PY_SV" >/dev/null 2>&1 || say "⚠ $PY_SV introuvable : le superviseur ne démarrera pas sans Python (LCARS_PROBE_PYTHON)"
  command -v git >/dev/null 2>&1 || say "⚠ git introuvable dans le PATH : les outils de l'agent ne liront aucun dépôt, et update échouera"
  say "superviseur de la probe $NOM posé (fenêtre $UNIT, compte ${USERNAME:-$(id -un)}, GET /info sur le port $PORT)"
  exit 0
fi

if [[ "$OS" == Darwin ]]; then
  E="$HOME/$MAC_DIR"
  say "compte : celui de l'humain, $(id -un) ; état du superviseur $E"
  # 1. l'état et la configuration, au seul compte de l'humain : la configuration porte le jeton
  repertoire "$E" 0755 ""
  # les outils de l'agent (H1) : la socket (outils/), les miroirs lus (miroirs/), les environnements de
  # référence des projets (environnements/, H3) — l'agent est le même compte, aucun groupe à partager
  for d in mesure courrier syncthing master depot outils miroirs environnements log; do repertoire "$E/$d" 0755 ""; done
  repertoire "$E/etc" 0700 ""
  CONF="$E/etc/superviseur.json"
  if [[ -e "$CONF" ]]; then
    say "configuration : déjà là (non touchée)"
  else
    printf '{"deck": "", "fleet": ""}\n' > "$TRAVAIL/conf"
    pose "$TRAVAIL/conf" "$CONF" 0600 ""
  fi
  [[ -s "$E/etc/token" ]] ||
    say "jeton à poser : $E/etc/token (0600), puis deck et fleet dans $CONF — le geste est au protocole (probe/protocole.md)"

  # 2. le LaunchAgent, validé puis chargé ; changé, rechargé (launchd ne relit pas un plist chargé)
  PLIST_DIR="$HOME/Library/LaunchAgents"
  PLIST="$PLIST_DIR/$UNIT.plist"
  plist_body "$NOM" > "$TRAVAIL/plist"
  plutil -lint "$TRAVAIL/plist" >/dev/null || die "plutil refuse le LaunchAgent rendu"
  [[ -d "$PLIST_DIR" ]] || install -d -m 0755 "$PLIST_DIR"
  pose "$TRAVAIL/plist" "$PLIST" 0644 ""
  DOMAINE="gui/$(id -u)"
  if launchctl print "$DOMAINE/$UNIT" >/dev/null 2>&1; then
    if [[ "$POSE" -eq 1 && "$RELANCE" == differee ]]; then
      say "LaunchAgent $UNIT changé : posé, le superviseur le recharge à sa relance (différée)"
    elif [[ "$POSE" -eq 1 ]]; then
      launchctl bootout "$DOMAINE/$UNIT" || true
      launchctl bootstrap "$DOMAINE" "$PLIST"
      say "LaunchAgent $UNIT changé : rechargé, le superviseur est relancé"
    elif [[ "$RELANCE" == toujours ]]; then
      launchctl kickstart -k "$DOMAINE/$UNIT"
      say "LaunchAgent $UNIT : déjà chargé, le superviseur est relancé (kickstart -k)"
    elif [[ "$RELANCE" == differee ]]; then
      say "LaunchAgent $UNIT : déjà chargé, le superviseur n'est pas relancé ici (relance différée)"
    else
      say "LaunchAgent $UNIT : déjà chargé, le superviseur n'est pas relancé"
    fi
  else
    launchctl enable "$DOMAINE/$UNIT"
    launchctl bootstrap "$DOMAINE" "$PLIST"
    say "LaunchAgent $UNIT : chargé dans $DOMAINE"
  fi

  [[ -x /usr/bin/python3 ]] || say "⚠ /usr/bin/python3 absent : le superviseur ne démarrera pas sans lui (les outils de ligne de commande de Xcode le portent)"
  [[ -x /usr/bin/dns-sd ]] || say "⚠ /usr/bin/dns-sd absent : la probe ne s'annoncera pas en mDNS"
  say "superviseur de la probe $NOM posé (LaunchAgent $UNIT, compte $(id -un), GET /info sur le port $PORT)"
  exit 0
fi

# 1. le compte, système, sans shell ; son home est le répertoire d'état
if getent passwd "$COMPTE" >/dev/null; then
  say "compte $COMPTE : déjà là"
else
  useradd --system --user-group --no-create-home --home-dir "$ETAT" --shell /usr/sbin/nologin "$COMPTE"
  say "compte $COMPTE : créé"
fi
repertoire "$R$ETAT" 0755 "$COMPTE:$COMPTE"
# le répertoire de mesure : l'agent y crée et y retire son fichier (groupe lcars-agent, setgid), le
# superviseur le lit (propriétaire)
repertoire "$R$ETAT/mesure" 2770 "$COMPTE:$AGENT"
# le courrier : le veilleur de l'agent y écrit ce qu'il a signalé (groupe, setgid), le superviseur le
# lit pour /info (propriétaire)
repertoire "$R$ETAT/courrier" 2770 "$COMPTE:$AGENT"
# l'échange avec le Syncthing de l'agent : le superviseur y range les pairs que le deck donne
# (propriétaire), le Syncthing de l'agent y écrit son appareil (groupe, setgid)
repertoire "$R$ETAT/syncthing" 2770 "$COMPTE:$AGENT"
# le rôle master : l'agent y pose son rôle (groupe, setgid), le superviseur y range ce que le deck dit
# du master de la fleet (propriétaire)
repertoire "$R$ETAT/master" 2770 "$COMPTE:$AGENT"
# le dépôt du master : le superviseur y écrit ce qu'on y dépose (propriétaire), l'agent y fait le
# ménage (groupe, setgid) ; le LAN le lit par le superviseur
repertoire "$R$ETAT/depot" 2775 "$COMPTE:$AGENT"
# les outils de l'agent : la socket (le groupe de l'agent la joint), les miroirs (l'agent les lit, ne
# les écrit pas)
repertoire "$R$ETAT/outils" 2750 "$COMPTE:$AGENT"
repertoire "$R$ETAT/miroirs" 0755 "$COMPTE:$COMPTE"
# les environnements de référence des projets : le pont de l'agent les construit (groupe, setgid), le
# superviseur y lit leur empreinte (propriétaire)
repertoire "$R$ETAT/environnements" 2770 "$COMPTE:$AGENT"

# 2. sudo restreint, validé avant d'être posé : un sudoers.d invalide casse sudo pour toute la machine
sudoers_body "$NOM" > "$TRAVAIL/sudoers"
visudo -cf "$TRAVAIL/sudoers" >/dev/null || die "visudo refuse la ligne sudoers de $COMPTE"
install -d -m 0750 "$R/etc/sudoers.d"
pose "$TRAVAIL/sudoers" "$R/etc/sudoers.d/$COMPTE" 0440 root:root

# 3. la configuration : créée vide, jamais réécrite
repertoire "$R/etc/lcars-probe" 0750 "root:$COMPTE"
CONF="$R/etc/lcars-probe/superviseur.json"
if [[ -e "$CONF" ]]; then
  say "configuration : déjà là (non touchée)"
else
  printf '{"deck": "", "fleet": ""}\n' > "$TRAVAIL/conf"
  pose "$TRAVAIL/conf" "$CONF" 0640 "root:$COMPTE"
fi
[[ -s "$R/etc/lcars-probe/token" ]] ||
  say "jeton à poser : /etc/lcars-probe/token (0640 root:$COMPTE), puis deck et fleet dans /etc/lcars-probe/superviseur.json — probe.sh les tire de l'enregistrement par code (/etc/lcars-probe/enrollment.json)"

# 4. la déclaration mDNS ; avahi-daemon relit le répertoire de lui-même
avahi_body "$NOM" > "$TRAVAIL/avahi"
install -d -m 0755 "$R/etc/avahi" "$R/etc/avahi/services"
pose "$TRAVAIL/avahi" "$R/etc/avahi/services/$UNIT.service" 0644 root:root
command -v avahi-daemon >/dev/null 2>&1 ||
  say "⚠ avahi-daemon absent : la probe ne s'annonce pas en mDNS (apt install avahi-daemon avahi-utils)"

# 5. l'unité : relancée si elle a changé, démarrée sinon (`start` sur une unité active ne fait rien) ;
# en `differee`, jamais relancée — rechargée si elle a changé, le superviseur la prend à sa relance ;
# en `toujours`, relancée même inchangée
unit_body "$NOM" > "$TRAVAIL/unit"
install -d -m 0755 "$R/etc/systemd/system"
pose "$TRAVAIL/unit" "$R/etc/systemd/system/$UNIT.service" 0644 root:root
[[ "$POSE" -eq 0 ]] || systemctl daemon-reload
systemctl enable "$UNIT.service"
if [[ "$RELANCE" == toujours || ( "$POSE" -eq 1 && "$RELANCE" != differee ) ]]; then
  systemctl restart "$UNIT.service"
  [[ -z "$RELANCE" ]] || say "superviseur relancé ($UNIT.service)"
else
  systemctl start "$UNIT.service"
  [[ "$RELANCE" != differee ]] ||
    say "superviseur : pas relancé ici (relance différée) — il prend son code et son unité à jour à sa propre relance"
fi

command -v python3 >/dev/null 2>&1 || say "⚠ python3 absent : le superviseur ne démarrera pas sans lui"
command -v sudo >/dev/null 2>&1 || say "⚠ sudo absent : les ordres start, stop, restart et update échoueront"
say "superviseur de la probe $NOM posé (unité $UNIT, compte $COMPTE, GET /info sur le port $PORT)"
