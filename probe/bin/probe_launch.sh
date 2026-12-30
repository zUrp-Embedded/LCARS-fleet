#!/usr/bin/env bash
# lance l'agent d'une probe dans un PTY tmux et le tient, sous Linux ou macOS — et sous Windows dans la console — fork de runtime/bin/host_launch.sh
#
# FORKÉ DE runtime/bin/host_launch.sh : le PTY tmux sur un socket à lui, `claude_launch.sh` comme
# commande de la session, et un HOLDER dont le trap tue le serveur tmux. Ce qui diffère de l'origine,
# et pourquoi :
#   - pas de spawner : l'environnement que le spawner posait (session, label, cwd) se calcule ici ;
#   - RETIRÉ, le bloc LCARS_POD_OWN_HOME : aucun identifiant n'est lié depuis un autre compte ou une
#     autre machine. Le login est celui que `claude auth login` écrit sous ce compte (D13) : un
#     refresh token copié tourne et invalide la machine d'où il vient (#129) ;
#   - RETIRÉS, le plugin des skills du catalogue et `fleet.feed` : la probe n'a pas de catalogue ni
#     de fleet qui lui écrit ;
#   - AJOUTÉES, la garde du login, l'attente du réseau, le choix de la conversation et le message de
#     reprise ; et le veilleur du courrier (`superviseur.py courrier veille`), qui réveille l'agent par
#     turn.flag quand un courrier arrive dans la boîte, à son chemin fixé (~/boite_a_agents) ;
#   - AJOUTÉ, le prompt et les outils de ce lancement (probe_reprise.py) : ce que le spawner fait par
#     PromptPins et ToolPins avant de reprendre un pod ;
#   - le HOLDER n'est plus `sleep infinity` : il sort quand le serveur tmux meurt, pour que l'unité
#     systemd relance l'agent (Restart=always) et compte ses morts (le HALT, StartLimitBurst).
#   - AJOUTÉ, macOS (`uname -s` = Darwin) : le LaunchAgent de la session de l'humain (probe_pose.sh,
#     plist_body) remplace l'unité. Ce qui y diffère est marqué « macOS » plus bas : la garde demande
#     à claude s'il se voit connecté (le login n'est pas forcément dans un fichier), le HALT est tenu
#     ici (launchd n'a pas StartLimitBurst), la veille d'inactivité est tenue par `caffeinate -i`,
#     le boot se lit à `kern.bootsessionuuid`, et les sorties sans relance valent 0, la seule que
#     KeepAlive SuccessfulExit=false ne relance pas.
#   - AJOUTÉ, Windows (`uname -s` = MINGW*, MSYS* ou CYGWIN* : Git Bash) : la fenêtre console que le
#     dossier Démarrage de l'humain ouvre (probe_pose.sh, cmd_body) et probe_tenir.sh, qui relance,
#     remplacent l'unité. Ce qui y diffère est marqué « Windows » plus bas : pas de tmux, claude tourne
#     dans la console de la fenêtre et le holder l'attend ; la garde, le HALT et les sorties sont
#     ceux de macOS ; le boot se lit à la ligne `btime` du /proc/stat de Git Bash ; la veille est
#     tenue par probe_veille.py ; claude, binaire natif, voit les chemins sous leur forme Windows.
# Quand l'origine change, runtime/test/probe/ dit si ce fork doit suivre.
#
# `claude_launch.sh` n'est PAS forké : il est pris tel quel dans le checkout, à côté de ce fichier
# (runtime/bin/), avec `wake_hook.sh` (runtime/priv/spawner/). Le pod_dir qu'il reçoit est le HOME
# de ce compte : `.claude.json`, `.claude/projects`, `.cap-profile.json` et `.lcars/` y sont. Sur
# macOS, le HOME que le LaunchAgent pose est celui de l'humain, et sous Windows le HOME que la fenêtre
# pose est son profil, le USERPROFILE où claude.exe prend sa configuration, que rien ne redéfinit :
# la machine est un banc (décision du capitaine, 2026-11-29), l'agent y partage la configuration et
# le login Claude du compte, et claude_launch.sh réécrit son `.claude.json` à chaque lancement (la
# pose en a gardé la copie d'avant l'agent).
#
# USAGE  probe_launch.sh <nom>      sous le compte de l'agent, lancé par l'unité lcars-agent (macOS :
#                                  sous le compte de l'humain, par le LaunchAgent lcars-agent ;
#                                  Windows : sous Git Bash, par probe_tenir.sh, dans la fenêtre)
#   <nom>   le nom de la probe, [a-z0-9-]{1,32} ; la session s'appelle probe-<nom> dans la messagerie
#
# ENV    HOME                      le home du compte de l'agent (posé par systemd, User=) ; macOS :
#                                  celui de l'humain (posé par le LaunchAgent) ; Windows : son profil
#                                  (posé par la fenêtre)
#        USERPROFILE               Windows : le profil de l'humain, celui de sa session — lu par
#                                  claude.exe, jamais redéfini ; un USERPROFILE qui n'est pas HOME est
#                                  dit au journal
#        LCARS_CLAUDE_BIN          le binaire du vendor (défaut $HOME/.local/bin/claude : le PATH
#                                  d'une unité systemd ne porte pas ~/.local/bin) ; macOS : posé par
#                                  le LaunchAgent, au même binaire du compte
#        LCARS_JQ_BIN              défaut /usr/bin/jq ; LCARS_TMUX_BIN défaut /usr/bin/tmux (macOS :
#                                  l'un et l'autre posés par le LaunchAgent — le jq que la pose a
#                                  retenu, celui d'Apple ou de brew, et le tmux de brew). Windows :
#                                  Git Bash n'a pas de jq, la fenêtre pose son chemin ; tmux n'est pas lu
#        LCARS_PROBE_BOOT_ID_FILE  défaut /proc/sys/kernel/random/boot_id (un témoin y pose le sien) ;
#                                  macOS : non lu, le boot est `sysctl -n kern.bootsessionuuid`
#        LCARS_PROBE_STAT_FILE     Windows : défaut /proc/stat (celui de Git Bash), dont la ligne
#                                  `btime` est l'heure du démarrage de la machine (un témoin y pose le
#                                  sien)
#        LCARS_PROBE_GIT_BASH      Windows : le bash.exe de Git, chemin Windows, que claude.exe prend
#                                  pour ses hooks et son outil Bash (CLAUDE_CODE_GIT_BASH_PATH) —
#                                  posé par la fenêtre ; défaut <racine de Git>\bin\bash.exe, la
#                                  racine lue par `cygpath -w /`. Jamais le `bash` du PATH de
#                                  Windows : sur winbench2, c'est celui de WSL
#        LCARS_PROBE_PYTHON        Windows : l'interpréteur de probe_veille.py et du pont des outils (défaut
#                                  `py -3`), que ~/.lcars/bin/python3 joue pour ~/.mcp-fleet.json
#        LCARS_PROBE_RESEAU_*      la cible, la borne et le pas de l'attente du réseau, lus par
#                                  probe_reseau.sh (son en-tête)
#
# EXIT   0   arrêt demandé (SIGTERM : systemctl stop/restart), le serveur tmux est tué
#        1   erreur de mise en place (argument, HOME, binaire, checkout incomplet)
#        2   tmux absent
#        3   la session de l'agent est morte (claude sorti ou tué) : l'unité relance
#        78  login Claude absent : claude n'est pas lancé, et l'unité ne relance pas ni ne compte
#            un échec (SuccessExitStatus et RestartPreventExitStatus, probe_pose.sh)
#   macOS : 0 aussi pour le login absent et le HALT — claude n'est pas lancé, et le LaunchAgent
#   (KeepAlive SuccessfulExit=false) ne relance pas ; la cause est dans le journal
#   (~/.lcars/log/agent.log), et le HALT dans ~/.lcars/state/halt. 1, 2 et 3 sont relancés.
#   Windows : les sorties de macOS, lues par probe_tenir.sh — 0 n'est pas relancé, les autres le
#   sont ; 2 ne sort pas (tmux n'est pas lu). Le journal est le même fichier, et la fenêtre le montre.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CLAUDE_LAUNCH="$REPO/runtime/bin/claude_launch.sh"
WAKE_HOOK="$REPO/runtime/priv/spawner/wake_hook.sh"
RESEAU="$HERE/probe_reseau.sh"
OUTILS="$REPO/probe/superviseur/superviseur.py"
VEILLE_PY="$HERE/probe_veille.py"
REPRISE_PY="$HERE/probe_reprise.py"
JQ_SANS_CR="$HERE/probe_jq.sh"

UNIT="lcars-agent"
LOGIN_MANQUANT=78
SESSION_MORTE=3

OS="$(uname -s)"
case "$OS" in MINGW* | MSYS* | CYGWIN*) OS=Windows ;; esac
# macOS et Windows : l'agent vit dans la session de l'humain, sous son compte, et rien ne compte ses
# morts ni ne garde une sortie à part — la garde du login, le HALT et le message de reprise y sont
# ceux de macOS
SESSION_HUMAIN=0
[[ "$OS" != Darwin && "$OS" != Windows ]] || SESSION_HUMAIN=1
# macOS (et Windows) : la sortie que le LaunchAgent ne relance pas, celle du login absent et du HALT
ARRET=0
# macOS (et Windows) : le HALT, la sémantique de StartLimitIntervalSec=60 et StartLimitBurst=5 de l'unité — au plus
# 5 démarrages en 60 s, le sixième ne lance rien et l'agent n'est plus relancé
HALT_RAFALE=5
HALT_FENETRE=60

TMUX_BIN="${LCARS_TMUX_BIN:-/usr/bin/tmux}"
JQ_BIN="${LCARS_JQ_BIN:-/usr/bin/jq}"
BOOT_ID_FILE="${LCARS_PROBE_BOOT_ID_FILE:-/proc/sys/kernel/random/boot_id}"
STAT_FILE="${LCARS_PROBE_STAT_FILE:-/proc/stat}"

if [[ $# -ne 1 ]]; then
  echo "ERR: usage: $0 <nom>" >&2
  exit 1
fi
NOM="$1"
[[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || { echo "ERR: nom de probe « $NOM » hors de [a-z0-9-]{1,32}" >&2; exit 1; }
LABEL="probe-$NOM"

[[ -n "${HOME:-}" && -d "$HOME" ]] || { echo "ERR: HOME « ${HOME:-} » absent — le home du compte de l'agent est son pod_dir" >&2; exit 1; }

# WINDOWS — le journal, la console, et les chemins que voit claude.exe :
#   - le journal est ~/.lcars/log/agent.log, comme sur macOS ; la fenêtre montre les mêmes lignes
#     (tee). claude, lui, garde la console de la fenêtre (CONSOLE_ERR, plus bas) : sans tmux, c'est
#     elle qui lui donne le terminal sans lequel il passe en mode --print ;
#   - claude.exe est un binaire natif : il prend son répertoire de configuration à USERPROFILE (relevé
#     de winbench2), le profil de l'humain, qu'il garde — c'est là qu'il trouve le login du compte —,
#     et le pod_dir est HOME, que la fenêtre pose à ce même profil : les deux différents, le
#     `.claude.json` du lanceur ne serait pas celui que claude.exe lit, et le journal le dit. Il lit
#     les chemins sous leur forme Windows (cygpath) ;
#   - ses hooks et son outil Bash passent par le bash de Git, nommé par CLAUDE_CODE_GIT_BASH_PATH, et
#     le bash de ce lanceur passe en tête du PATH qu'il hérite : le `bash` des hooks et de
#     ~/.mcp-fleet.json est celui de Git, jamais celui de WSL que le PATH de Windows trouve d'abord.
CONSOLE_ERR=""
POD_DIR_VU="$HOME"
if [[ "$OS" == Windows ]]; then
  mkdir -p "$HOME/.lcars/log"
  exec {CONSOLE_ERR}>&2
  exec 2> >(tee -a "$HOME/.lcars/log/agent.log" >&"$CONSOLE_ERR")
  POD_DIR_VU="$(cygpath -m "$HOME")"
  PROFIL_VU="$(cygpath -m "${USERPROFILE:-}" 2>/dev/null || true)"
  if [[ -z "${USERPROFILE:-}" || "${PROFIL_VU,,}" != "${POD_DIR_VU,,}" ]]; then
    echo "probe: ⚠ USERPROFILE « ${USERPROFILE:-} » n'est pas HOME ($(cygpath -w "$HOME")) : claude.exe prend sa configuration et son login à USERPROFILE, le lanceur écrit .claude.json sous HOME — la fenêtre pose HOME au profil (probe_pose.sh)" >&2
  fi
  if [[ -n "${LCARS_PROBE_GIT_BASH:-}" ]]; then
    GIT_BASH="$LCARS_PROBE_GIT_BASH"
  else
    GIT_RACINE="$(cygpath -w /)"
    GIT_BASH="${GIT_RACINE%\\}\\bin\\bash.exe"
  fi
  export CLAUDE_CODE_GIT_BASH_PATH="$GIT_BASH"
  PATH="${BASH%/*}:$PATH"
  # l'interpréteur Python de la probe : celui de la veille (plus bas) et du pont des outils
  if [[ -n "${LCARS_PROBE_PYTHON:-}" ]]; then PY=("$LCARS_PROBE_PYTHON"); else PY=(py -3); fi
  # LE PYTHON DU PONT DES OUTILS — ~/.mcp-fleet.json, le même fichier que sous Linux, lance `python3` ;
  # Python sous Windows est `py -3` (relevé de winbench2), et un `python3`, quand il existe, y est
  # l'alias du Microsoft Store. Un `python3` à l'agent, ~/.lcars/bin/python3, joue cet interpréteur :
  # en tête du PATH que claude hérite, c'est lui que le bash de ~/.mcp-fleet.json trouve (et l'outil
  # Bash de l'agent avec lui). Réécrit à chaque lancement, d'après LCARS_PROBE_PYTHON.
  mkdir -p "$HOME/.lcars/bin"
  { printf '#!/usr/bin/env bash\n# posé par probe/bin/probe_launch.sh à chaque lancement : le python3 de la probe sous Windows\nexec'
    printf ' %q' "${PY[@]}"
    printf ' "$@"\n'; } > "$HOME/.lcars/bin/python3.tmp"
  chmod 0755 "$HOME/.lcars/bin/python3.tmp"
  mv -f -- "$HOME/.lcars/bin/python3.tmp" "$HOME/.lcars/bin/python3"
  PATH="$HOME/.lcars/bin:$PATH"
else
  [[ -x "$TMUX_BIN" ]] || { echo "ERR: tmux absent ou non exécutable : $TMUX_BIN" >&2; exit 2; }
  # le python du veilleur du courrier (plus bas) : celui du PATH, comme le pont des outils
  PY=(python3)
fi
[[ -x "$JQ_BIN" ]] || { echo "ERR: jq absent ou non exécutable : $JQ_BIN (la garde du login et le lanceur le lisent)" >&2; exit 1; }
[[ -f "$CLAUDE_LAUNCH" ]] || { echo "ERR: $CLAUDE_LAUNCH absent — le checkout de lcars-fleet est incomplet" >&2; exit 1; }
[[ -f "$WAKE_HOOK" ]] || { echo "ERR: $WAKE_HOOK absent — le checkout de lcars-fleet est incomplet" >&2; exit 1; }
[[ -f "$RESEAU" ]] || { echo "ERR: $RESEAU absent — le checkout de lcars-fleet est incomplet" >&2; exit 1; }
[[ -f "$OUTILS" ]] || { echo "ERR: $OUTILS absent — le checkout de lcars-fleet est incomplet" >&2; exit 1; }

# LA GARDE DU LOGIN — la sémantique de runtime/lib/fleet/credentials/gate.ex (status/1) : connecté
# quand `.credentials.json` porte un objet `claudeAiOauth` dont `accessToken` est une chaîne non
# vide ; absent, illisible, sans objet ou sans jeton, il ne l'est pas. L'expiration n'est pas lue :
# le vendor rafraîchit, et un login expiré ne reçoit aucun traitement spécial (D20). Sans login,
# claude n'est pas lancé et le lanceur sort en 78, que l'unité ne relance pas et ne compte pas comme
# un échec : une probe posée avant son login reste « inactive », jamais « failed ».
#
# macOS : le login est dans le trousseau de la session, pas forcément dans un fichier (relevé de
# macbenth, 23/11) : la garde ne suppose aucun fichier, elle demande à claude, sous le HOME de l'agent —
# celui du compte —, s'il se voit connecté (`claude auth status`, un objet JSON dont `loggedIn` vaut
# true). Le login est celui du compte, que l'agent partage : la garde ne lit ni ne copie rien, claude
# le trouve. Sans login, la sortie est 0, que le LaunchAgent ne relance pas, et le HALT ne la compte
# pas : il est plus bas.
#
# Windows : la garde de macOS, sous le profil du compte (HOME et USERPROFILE). Le login se fait dans
# une console de la session, comme pour toute session Claude du compte.
if [[ "$SESSION_HUMAIN" == 1 ]]; then
  CLAUDE_BIN="${LCARS_CLAUDE_BIN:-$HOME/.local/bin/claude}"
  [[ -x "$CLAUDE_BIN" ]] || { echo "ERR: binaire du vendor absent ou non exécutable : $CLAUDE_BIN" >&2; exit 1; }
  if ! "$CLAUDE_BIN" auth status </dev/null 2>/dev/null | "$JQ_BIN" -e '.loggedIn == true' >/dev/null 2>&1; then
    if [[ "$OS" == Windows ]]; then
      echo "probe: login Claude du compte absent (« claude auth status » sous HOME=$HOME et USERPROFILE=${USERPROFILE:-} ne rend pas loggedIn: true) — dans une console de la session de ${USERNAME:-${USER:-$(id -un)}} : « \"$(cygpath -w "$CLAUDE_BIN")\" auth login », puis rouvrir l'agent (lcars-agent.cmd, dossier Démarrage) ; claude n'est pas lancé" >&2
    else
      echo "probe: login Claude du compte absent (« claude auth status » sous HOME=$HOME ne rend pas loggedIn: true) — dans la session de ${USER:-$(id -un)} : « $CLAUDE_BIN auth login », puis « launchctl kickstart -k gui/$(id -u)/$UNIT » ; claude n'est pas lancé" >&2
    fi
    exit "$ARRET"
  fi
else
  CREDS="$HOME/.claude/.credentials.json"
  if ! "$JQ_BIN" -e '(.claudeAiOauth | type) == "object"
        and (.claudeAiOauth.accessToken | type) == "string"
        and .claudeAiOauth.accessToken != ""' "$CREDS" >/dev/null 2>&1; then
    echo "probe: login Claude absent ($CREDS sans claudeAiOauth.accessToken) — sous le compte ${USER:-$(id -un)} : « claude auth login », puis « sudo systemctl restart $UNIT » ; claude n'est pas lancé" >&2
    exit "$LOGIN_MANQUANT"
  fi

  CLAUDE_BIN="${LCARS_CLAUDE_BIN:-$HOME/.local/bin/claude}"
  [[ -x "$CLAUDE_BIN" ]] || { echo "ERR: binaire du vendor absent ou non exécutable : $CLAUDE_BIN" >&2; exit 1; }
fi

# Le cwd de l'agent est un sous-répertoire de son home, pas le home : le niveau `project` des
# réglages du vendor y serait `~/.claude/settings.json`, que le vendor écrit lui-même.
WORKDIR="$HOME/work"
STATE="$HOME/.lcars/state"
RUN_DIR="$HOME/.lcars/run"
SOCK="$RUN_DIR/tmux.sock"
mkdir -p "$WORKDIR" "$STATE"
# Le répertoire d'exécution porte la socket tmux : en 0700, nul autre compte ne s'y attache. Windows :
# ni tmux ni socket, et le répertoire est protégé par les droits du profil de l'humain, pas par un mode
# POSIX — il est créé sans mode, Git Bash pouvant refuser de changer ses droits (winbench2 : « install:
# cannot change permissions … Permission denied »), ce qui arrêterait l'agent pour rien.
if [[ "$OS" == Windows ]]; then
  mkdir -p "$RUN_DIR"
else
  install -d -m 0700 "$RUN_DIR"
fi
# Windows : le cwd tel que claude.exe le voit — la clé de `.claude.json` et le nom du dossier de ses
# transcripts en dérivent
CWD_VU="$WORKDIR"
[[ "$OS" != Windows ]] || CWD_VU="$(cygpath -m "$WORKDIR")"

# L'IDENTIFIANT DE BOOT — celui du noyau, qui change à chaque démarrage de la machine ; macOS :
# `kern.bootsessionuuid`, de même sens. Lu ici pour le HALT de macOS, comparé plus bas. Windows :
# l'heure du démarrage, la ligne `btime` du /proc/stat de Git Bash (en secondes). Le démarrage rapide
# de Windows n'en est pas un : un arrêt puis un allumage reprennent le noyau mis en veille, et le
# boot ne change pas — seul un redémarrage le change (README, « Sur Windows »).
if [[ "$OS" == Darwin ]]; then
  BOOT_ID="$(sysctl -n kern.bootsessionuuid 2>/dev/null || true)"
elif [[ "$OS" == Windows ]]; then
  BOOT_ID="$(awk '$1 == "btime" { print $2; exit }' "$STAT_FILE" 2>/dev/null || true)"
else
  BOOT_ID="$(cat "$BOOT_ID_FILE" 2>/dev/null || true)"
fi

# UN AGENT PAR MACHINE, Windows — sans serveur tmux à retrouver et à tuer (plus bas, `cleanup`), un
# lanceur joué à la main pendant que la fenêtre tient l'agent lancerait un second claude sur la même
# conversation : il refuse, en 0, et ne compte pas pour le HALT. La fenêtre (probe_tenir.sh) note son
# pid et le boot dans ~/.lcars/run/tenir ; le lanceur qu'elle lance est son enfant, et passe.
if [[ "$OS" == Windows && -s "$RUN_DIR/tenir" ]]; then
  TENEUR="" TENEUR_BOOT=""
  read -r TENEUR TENEUR_BOOT <"$RUN_DIR/tenir" || true
  if [[ "$TENEUR" =~ ^[0-9]+$ && "$TENEUR" != "$PPID" && "$TENEUR_BOOT" == "$BOOT_ID" ]] &&
    kill -0 "$TENEUR" 2>/dev/null; then
    echo "probe: l'agent est déjà tenu par sa fenêtre (probe_tenir.sh, pid $TENEUR) — ce lanceur n'en lance pas un second ; fermer la fenêtre d'abord" >&2
    exit "$ARRET"
  fi
fi

# LE HALT, macOS — launchd relance sans compter : le lanceur compte ses démarrages dans
# ~/.lcars/state/demarrages, une date par ligne. Au-delà de HALT_RAFALE démarrages dans les
# HALT_FENETRE dernières secondes, il pose ~/.lcars/state/halt (l'identifiant de boot, puis la cause)
# et sort en 0 sans rien lancer : l'agent n'est plus relancé, et le HALT se lit dans ce fichier et
# dans le journal. Tant qu'il est là, chaque démarrage (une connexion de l'humain, un kickstart)
# sort de même : il se lève par un geste humain (le retirer), ou par un redémarrage de la machine,
# comme l'état `failed` d'une unité. Le compteur repart de zéro à chaque HALT. Windows : le même, la
# fenêtre (probe_tenir.sh) ne relançant pas une sortie 0.
if [[ "$SESSION_HUMAIN" == 1 ]]; then
  if [[ "$OS" == Windows ]]; then
    LEVER="rouvrir l'agent (lcars-agent.cmd, dossier Démarrage)"
  else
    LEVER="« launchctl kickstart gui/$(id -u)/$UNIT »"
  fi
  HALT="$STATE/halt"
  DEMARRAGES="$STATE/demarrages"
  if [[ -e "$HALT" ]]; then
    HALT_BOOT=""
    read -r HALT_BOOT <"$HALT" || true
    if [[ -n "$BOOT_ID" && "$HALT_BOOT" != "$BOOT_ID" ]]; then
      rm -f -- "$HALT"
    else
      echo "probe: HALT ($(sed -n 2p "$HALT")) — l'agent n'est pas relancé ; le lever : « rm $HALT », puis $LEVER" >&2
      exit "$ARRET"
    fi
  fi
  MAINTENANT="$(date +%s)"
  : >>"$DEMARRAGES"
  RECENTS="$(awk -v t="$MAINTENANT" -v f="$HALT_FENETRE" '$1 > t - f { n++ } END { print n + 0 }' "$DEMARRAGES")"
  if (( RECENTS >= HALT_RAFALE )); then
    printf '%s\n%s\n' "$BOOT_ID" "$(date '+%Y-%m-%d %H:%M:%S') : $((RECENTS + 1)) démarrages en moins de $HALT_FENETRE s" >"$HALT"
    : >"$DEMARRAGES"
    echo "probe: HALT — $((RECENTS + 1)) démarrages en moins de $HALT_FENETRE s : claude n'est pas lancé, et l'agent n'est plus relancé ; le lever : « rm $HALT », puis $LEVER" >&2
    exit "$ARRET"
  fi
  awk -v t="$MAINTENANT" -v f="$HALT_FENETRE" '$1 > t - f' "$DEMARRAGES" >"$DEMARRAGES.tmp"
  echo "$MAINTENANT" >>"$DEMARRAGES.tmp"
  mv -f -- "$DEMARRAGES.tmp" "$DEMARRAGES"
fi

ATTENTE=""
GUETTEUR=""
VEILLE=""
VEILLE_FD=""
COURRIER=""
COURRIER_FD=""
AGENT_PID=""
cleanup() {
  [[ -z "$ATTENTE" ]] || kill "$ATTENTE" 2>/dev/null || true
  [[ -z "$GUETTEUR" ]] || kill "$GUETTEUR" 2>/dev/null || true
  [[ -z "$VEILLE" ]] || kill "$VEILLE" 2>/dev/null || true
  [[ -z "$VEILLE_FD" ]] || exec {VEILLE_FD}>&-
  [[ -z "$COURRIER" ]] || kill "$COURRIER" 2>/dev/null || true
  [[ -z "$COURRIER_FD" ]] || exec {COURRIER_FD}>&-
  if [[ "$OS" == Windows ]]; then
    [[ -z "$AGENT_PID" ]] || kill "$AGENT_PID" 2>/dev/null || true
  else
    "$TMUX_BIN" -S "$SOCK" kill-server 2>/dev/null || true
  fi
}
# SIGTERM (systemctl stop) → exit 0 → le trap EXIT tue le serveur tmux : sans namespace, tuer le
# holder ne tue pas claude, et c'est ce trap qui le fait (comme host_launch.sh). Posés avant
# l'attente du réseau : un stop pendant l'attente rend la main tout de suite. Windows : le trap tue
# claude lui-même, par son pid.
trap 'exit 0' TERM
trap 'exit 130' INT
trap cleanup EXIT

# LE RÉSEAU — au boot, network-online.target peut précéder le Wi-Fi, et claude démarré sans réseau
# n'est plus joignable par la messagerie (probe_reseau.sh dit pourquoi). Attendu ici, borné : la
# cible répond, ou la borne passe et l'agent démarre quand même (une probe hors LAN vit, D22) — il
# est alors relancé une fois la cible joignable (le guetteur, plus bas). Machine allumée, la cible
# répond au premier essai : rien n'est attendu ni journalisé. En arrière-plan puis `wait`, comme le
# holder : un SIGTERM n'attend pas la fin de l'attente.
SANS_RESEAU=0
bash "$RESEAU" attendre &
ATTENTE=$!
rc=0
wait "$ATTENTE" || rc=$?
ATTENTE=""
case "$rc" in
  0) ;;
  1) SANS_RESEAU=1 ;;
  *) echo "probe: la mesure du réseau a échoué (sortie $rc de $RESEAU) — l'agent démarre sans l'attendre" >&2 ;;
esac

# LA CONVERSATION — la plus récente du cwd qui porte un vrai échange (au moins un enregistrement
# `user` ou `assistant`, le prédicat de `resumable_session` dans claude_launch.sh), reprise par
# `--resume` ; aucune, un UUID neuf et `--session-id`. Un transcript sans échange, plus récent, ne
# cache pas un échange plus ancien. Le dossier est celui où le vendor range les transcripts du cwd :
# le chemin, chaque caractère hors [A-Za-z0-9] remplacé par `-`. Il n'y a pas de « session neuve sur
# demande » (D7) : la règle seule décide, sans fichier d'état de session. macOS : son `find` n'a pas
# `-printf`, `ls -t` y trie de même, le plus récent d'abord (les noms sont des UUID, sans blanc).
# Windows : le `find` de Git Bash est celui de GNU ; le chemin est celui que claude.exe voit (CWD_VU),
# `C:/Users/…/work` donnant `C--Users-…-work`. Sans /proc/sys/kernel/random/uuid ni uuidgen, l'UUID
# neuf se tire de /dev/urandom (version 4).
PROJECTS="$HOME/.claude/projects/${CWD_VU//[^A-Za-z0-9]/-}"
SESSION_ID=""
RESUME=0
transcripts_recents() {
  if [[ "$OS" == Darwin ]]; then
    ls -1t -- "$PROJECTS"/*.jsonl 2>/dev/null || true
  else
    find "$PROJECTS" -maxdepth 1 -type f -name '*.jsonl' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-
  fi
}
if [[ -d "$PROJECTS" ]]; then
  while IFS= read -r f; do
    id="$(basename "$f" .jsonl)"
    [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || continue
    if grep -qE '"type":"(user|assistant)"' "$f"; then
      SESSION_ID="$id"
      RESUME=1
      break
    fi
  done < <(transcripts_recents)
fi
if [[ -z "$SESSION_ID" ]]; then
  if [[ "$OS" == Darwin ]]; then
    # uuidgen rend des majuscules ; claude_launch.sh et le vendor attendent la forme minuscule
    SESSION_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  elif [[ "$OS" == Windows ]]; then
    h="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    SESSION_ID="${h:0:8}-${h:8:4}-4${h:13:3}-$(printf '%x' $(( (16#${h:16:1} & 3) | 8 )))${h:17:3}-${h:20:12}"
  else
    SESSION_ID="$(cat /proc/sys/kernel/random/uuid)"
  fi
fi

# REBOOT OU RELANCE — l'identifiant de boot (BOOT_ID, plus haut) change à chaque démarrage de la
# machine ; le dernier vu est gardé sous ~/.lcars/state. Il est réécrit à chaque lancement, reprise
# ou non. macOS : une déconnexion puis une connexion de l'humain ne changent pas le boot, c'est une
# relance.
DERNIER_BOOT="$(cat "$STATE/boot_id" 2>/dev/null || true)"
if [[ -z "$DERNIER_BOOT" ]]; then
  CAUSE="reprise après un redémarrage dont la cause n'est pas connue (aucun lancement précédent noté sur cette machine)"
elif [[ -n "$BOOT_ID" && "$BOOT_ID" == "$DERNIER_BOOT" ]]; then
  CAUSE="reprise après une relance de l'agent, la machine n'a pas redémarré (claude est sorti, a été tué ou relancé)"
else
  CAUSE="reprise après un reboot de la machine"
fi
printf '%s\n' "$BOOT_ID" > "$STATE/boot_id"
# Relancé par le guetteur du réseau, l'agent n'a vécu que le temps d'attendre le réseau : la cause
# est celle de la vie qu'il remplace (un reboot reste un reboot), notée par le guetteur. Lue une fois.
RELANCE_RESEAU="$STATE/relance_reseau"
if [[ -s "$RELANCE_RESEAU" ]]; then
  CAUSE="$(cat "$RELANCE_RESEAU"), puis une relance quand le réseau a répondu"
fi
rm -f -- "$RELANCE_RESEAU"

# LE MESSAGE DE REPRISE — remis par le véhicule de la fleet, tel quel : `turn.flag` présent au
# démarrage, que `wake_hook.sh` (session-start, puis file-changed) remet à l'agent sans geste humain,
# câblé par les hooks de ~/.lcars/settings.json. Un jeton neuf à chaque reprise : `turn.flag.seen`
# garde le dernier remis, et un jeton déjà remis ne l'est plus. Voulu à CHAQUE reprise, même après un
# simple kill : une conversation reprise reste au repos tant que rien ne lui parle (macbenth, 6 h).
# Un premier lancement ne reprend rien : il ne reçoit rien, et un message resté en attente d'une vie
# précédente est retiré.
#
# macOS : sans le groupe de contrôle de systemd, rien ne tue à coup sûr une tâche détachée quand
# l'agent meurt (un `setsid` sort du groupe de processus que launchd nettoie) : le message ne dit
# pas qu'elles sont mortes, il dit de vérifier. Le `date` de macOS n'a pas `%N` : le jeton y prend
# `$RANDOM` après les secondes. Windows : le message de macOS — rien ne tue les tâches détachées
# quand seul l'agent meurt (une relance) ; le `date` de Git Bash a `%N`.
FLAG="$HOME/turn.flag"
# LE COURRIER EN ATTENTE — le veilleur du courrier (plus bas) écrit lui aussi turn.flag, et un courrier
# n'y compte comme signalé qu'une fois son jeton remis (turn.flag.seen). Le message de reprise, ou le
# retrait d'un premier lancement, va remplacer ce qui est dans turn.flag : le jeton du courrier en
# attente est réglé avant — remis, ses courriers sont signalés ; pas encore remis, ils le seront de
# nouveau, après le message de reprise. Sans ce réglage, un jeton remis juste avant une relance se
# lirait perdu, et son courrier serait signalé deux fois. Windows : le chemin sous la forme que le
# python natif lit.
FLAG_VU="$POD_DIR_VU/turn.flag"
if ! "${PY[@]}" -I -B "$OUTILS" courrier regler "$NOM" "$FLAG_VU" </dev/null >/dev/null; then
  echo "probe: ⚠ le jeton du courrier en attente n'est pas réglé (${PY[*]} superviseur.py courrier regler a échoué) — un courrier déjà signalé pourra l'être une seconde fois" >&2
fi
if [[ "$RESUME" == "1" ]]; then
  if [[ "$SESSION_HUMAIN" == 1 ]]; then
    MESSAGE="$CAUSE : ta conversation a repris. Tes tâches détachées (nohup, setsid, &) sont mortes après un redémarrage de la machine ; après une relance, rien ne les a tuées à coup sûr : vérifie lesquelles tournent encore (ps) avant d'en relancer une. Relis ton journal de travail (~/work/journal.md) et relance ce qui doit l'être avant de reprendre."
  else
    MESSAGE="$CAUSE : ta conversation a repris, mais tes tâches détachées (nohup, setsid, &) sont mortes. Relis ton journal de travail (~/work/journal.md) et relance ce qui doit l'être avant de reprendre."
  fi
  if [[ "$OS" == Darwin ]]; then
    JETON="$(date +%s)$RANDOM"
  else
    JETON="$(date +%s%N)"
  fi
  printf '%s-%s %s\n' "$JETON" "$$" "$MESSAGE" > "$FLAG.tmp"
  mv -f -- "$FLAG.tmp" "$FLAG"
else
  rm -f -- "$FLAG"
fi
# Windows : sans le mode développeur, le `ln -s` de Git Bash copie le fichier au lieu de le lier ; la
# copie est refaite à chaque lancement, et le checkout reste la source.
ln -sfn "$WAKE_HOOK" "$HOME/wake_hook.sh"
# LE PONT DES OUTILS — ~/.mcp-fleet.json (posé par probe_pose.sh, un fichier statique) le lance par
# ce lien, que le checkout soit où il veut : `superviseur.py outils`, sous le compte de l'agent, qui
# relaie chaque appel au serveur des outils du superviseur (probe/superviseur/README.md). Windows : sans
# le mode développeur, c'est une copie, refaite à chaque lancement (le pont ne lit que son propre code) ;
# le pont joint le superviseur par la porte TCP qu'il publie sur l'adresse de bouclage (W2), Python
# n'ayant pas AF_UNIX sous Windows.
ln -sfn "$OUTILS" "$HOME/.lcars/superviseur.py"
# LE GESTE DE SECOURS DE SYNCTHING — `python3 ~/.lcars/probe_syncthing.py secours etat|relancer|reindexer`,
# que les prompts de l'agent et le réveil de Syncthing nomment (probe/README.md, « Le geste de
# secours ») : par ce lien, que le checkout soit où il veut. Windows : une copie, refaite à chaque
# lancement, comme le pont (le geste ne lit que son propre code).
ln -sfn "$HERE/probe_syncthing.py" "$HOME/.lcars/probe_syncthing.py"

# LE JQ DU LANCEUR — celui que ce lanceur vérifie plus haut. Windows : le jq.exe natif écrit ses fins
# de ligne en CRLF, et claude_launch.sh compare ce qu'il en lit (`append\r` n'est pas `append`) :
# il le reçoit par probe_jq.sh, qui retire les CR et garde le code de sortie.
JQ_LANCEUR="$JQ_BIN"
if [[ "$OS" == Windows ]]; then
  export LCARS_PROBE_JQ="$JQ_BIN"
  JQ_LANCEUR="$JQ_SANS_CR"
fi

# Ce que claude_launch.sh lit dans l'environnement, et rien d'autre : l'argv de l'agent vient de son
# profil (~/.cap-profile.json), pas d'une variable restée dans l'environnement de qui le lance.
unset LCARS_POD_HOME LCARS_POD_REMOTE_CONTROL LCARS_PERMISSION_MODE LCARS_SETTING_SOURCES \
  LCARS_SKILLS_PLUGIN_DIR TMUX TMUX_PANE
export LCARS_CLAUDE_BIN="$CLAUDE_BIN"
export LCARS_JQ_BIN="$JQ_LANCEUR"
export LCARS_POD_SESSION_ID="$SESSION_ID"
export LCARS_POD_RESUME="$RESUME"
export LCARS_POD_SESSION_NAME_PREFIX="$LABEL"
export LCARS_POD_CWD="$CWD_VU"
# le hook de wake_hook.sh cherche le pod dir par LCARS_POD_DIR, puis HOME : ici les deux coïncident.
# Windows : sous sa forme mixte (`C:/Users/…`), que le bash des hooks et claude.exe, qui surveille
# le chemin que le hook lui rend, lisent tous deux
export LCARS_POD_DIR="$POD_DIR_VU"
# le nom de la probe, que `superviseur.py courrier etat` lit sous l'agent : l'adresse de son dossier
# courrier/<nom>/ dans la boîte
export LCARS_PROBE_NOM="$NOM"
# les deux comportements du vendor coupés pour toute session que LCARS lance, à valeur fixe — la
# même paire que runtime/bin/bwrap_launch.sh, qui dit pourquoi : ni consigne « Bash d'abord », ni
# session en arrière-plan (un seul claude par agent). Sous Linux et macOS le serveur tmux neuf les
# capture, sous Windows claude.exe les hérite de ce lanceur.
export CLAUDE_CODE_THRIFTY_SONIC=0
export CLAUDE_CODE_DISABLE_AGENT_VIEW=1

echo "probe: $LABEL — session $SESSION_ID ($([[ "$RESUME" == "1" ]] && echo "--resume" || echo "--session-id")), cwd $WORKDIR" >&2

# un serveur resté d'un lancement à la main porterait déjà la session : un agent par machine
cleanup
cd "$WORKDIR"

# LE PROMPT ET LES OUTILS DE CE LANCEMENT — le vendor renvoie à chaque reprise le prompt système et les
# définitions d'outils que le transcript a enregistrés, quoi que ce lanceur passe : probe_reprise.py en
# retire ceux qui ne sont plus ceux de ce lancement, et la conversation reste. Une reprise seulement, et
# après `cleanup` : la session d'avant n'écrit plus. Il n'arrête jamais le lancement : ce qu'il ne
# comprend pas reste intact, et le journal le dit. En arrière-plan puis `wait`, comme l'attente du
# réseau : un SIGTERM n'attend pas sa fin. Windows : les chemins sous la forme que le python natif lit.
if [[ "$RESUME" == 1 ]]; then
  "${PY[@]}" -I -B "$REPRISE_PY" "$NOM" "$POD_DIR_VU" "$POD_DIR_VU${PROJECTS#"$HOME"}/$SESSION_ID.jsonl" >/dev/null &
  ATTENTE=$!
  wait "$ATTENTE" ||
    echo "probe: ⚠ le prompt et les outils enregistrés dans la conversation ne sont pas vérifiés (${PY[*]} probe_reprise.py a échoué) — l'agent peut garder ceux d'un lancement précédent" >&2
  ATTENTE=""
fi

# LA VEILLE, Windows — tant que l'agent tourne, la machine ne se met pas en veille d'inactivité :
# probe_veille.py tient SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED), sans
# ES_DISPLAY_REQUIRED (l'écran peut s'éteindre), le `caffeinate -i` de macOS. Elle la lâche quand son
# entrée se ferme : le dernier qui la tient ouverte, ce lanceur ou claude qui en hérite, est mort,
# même tué sans trap. Posée avant claude, pour qu'il en hérite.
if [[ "$OS" == Windows ]]; then
  if command -v "${PY[0]}" >/dev/null 2>&1; then
    exec {VEILLE_FD}> >(exec "${PY[@]}" -I -B "$VEILLE_PY" >/dev/null)
    VEILLE=$!
  else
    echo "probe: ⚠ ${PY[0]} introuvable (LCARS_PROBE_PYTHON) — la veille d'inactivité n'est pas tenue : la machine peut s'endormir sous l'agent" >&2
  fi
fi

# LE VEILLEUR DU COURRIER — `superviseur.py courrier veille`, sous le compte de l'agent, qui tient la
# boîte Syncthing (probe/README.md, « Le courrier ») : un passage toutes les 30 s dans le dossier
# courrier/<nom>/ de la boîte, à son chemin fixé (~/boite_a_agents, que le Syncthing de la probe tient),
# et un jeton « info : courrier … » dans turn.flag quand un courrier y arrive, que wake_hook.sh remet
# comme le message de reprise. Ni deck, ni forge, ni send-keys. La boîte pas encore créée, il ne
# réveille rien, et le dit. Il n'écrit jamais par-dessus un jeton
# pas encore remis : le message de reprise passe d'abord. Il vit le temps de ce lanceur : le trap le
# tue, et son entrée est un tube dont le lanceur garde l'autre bout — tué sans trap, le tube se ferme
# avec le dernier qui le tient (le lanceur, ou ce qui l'a hérité), et il s'arrête. Windows : par le
# python de la probe (`py -3`), comme la veille.
if command -v "${PY[0]}" >/dev/null 2>&1; then
  exec {COURRIER_FD}> >(exec "${PY[@]}" -I -B "$OUTILS" courrier veille "$NOM" "$FLAG_VU" >/dev/null)
  COURRIER=$!
else
  echo "probe: ⚠ ${PY[0]} introuvable — le courrier n'est pas surveillé : un courrier arrivé ne réveille pas l'agent" >&2
fi

# LA SESSION DE L'AGENT — sous Linux et macOS, une session tmux sur le socket de l'agent, détachée ;
# sous Windows, pas de tmux : claude tourne dans la console de la fenêtre, son entrée et sa sortie
# d'erreur rendues à la console (une commande en arrière-plan lirait /dev/null), et le holder
# l'attend par son pid.
lance() {
  if [[ "$OS" == Windows ]]; then
    "$@" <&0 2>&"$CONSOLE_ERR" &
    AGENT_PID=$!
  else
    "$TMUX_BIN" -S "$SOCK" new-session -d -s "$UNIT" "$@"
  fi
}

lance bash "$CLAUDE_LAUNCH" probe "$LABEL" "$HOME"

# LA VEILLE, macOS — tant que l'agent tourne, la machine ne se met pas en veille d'inactivité :
# `caffeinate -i` tient l'assertion PreventUserIdleSystemSleep, ni -d (la veille de l'écran reste
# permise) ni -s. `-w $$` la lâche quand ce lanceur meurt, même tué sans trap ; le trap la tue aussi.
if [[ "$OS" == Darwin ]]; then
  caffeinate -i -w "$$" </dev/null >/dev/null 2>&1 &
  VEILLE=$!
fi

# LE GUETTEUR — démarré sans réseau, claude est relancé une fois la cible joignable : le guetteur
# note la cause de cette vie pour la suivante, puis tue le serveur tmux, et le holder sort en 3.
# Windows : il tue claude par son pid.
if [[ "$SANS_RESEAU" == 1 ]]; then
  if [[ "$OS" == Windows ]]; then
    bash "$RESEAU" relancer --pid "$AGENT_PID" "$RELANCE_RESEAU" "$CAUSE" &
  else
    bash "$RESEAU" relancer "$TMUX_BIN" "$SOCK" "$RELANCE_RESEAU" "$CAUSE" &
  fi
  GUETTEUR=$!
fi

# LE HOLDER : une attente BLOQUANTE, aucune boucle ni intervalle. `tmux wait-for` sur un canal que
# personne ne signale rend la main quand le serveur meurt — et le serveur meurt avec la dernière
# session, donc avec claude. Il rend 0 alors : la sortie en erreur se décide ici. Mort avant même
# que l'attente ne se branche, il n'y a plus de serveur, et l'attente rend la main tout de suite.
# En arrière-plan puis `wait` : bash diffère un trap tant qu'un enfant au premier plan tourne, et un
# SIGTERM doit tuer le serveur sans attendre. Windows : claude est déjà l'enfant en arrière-plan, et
# `wait` sur son pid rend la main à sa mort, ou au SIGTERM.
if [[ "$OS" == Windows ]]; then
  wait "$AGENT_PID" || true
  AGENT_PID=""
  echo "probe: la session de l'agent est terminée (claude est sorti ou a été tué) — sa fenêtre la relance" >&2
  exit "$SESSION_MORTE"
fi
"$TMUX_BIN" -S "$SOCK" wait-for "$UNIT-fin" &
wait "$!" || true
echo "probe: la session de l'agent est terminée (claude est sorti ou a été tué) — l'unité $UNIT la relance" >&2
exit "$SESSION_MORTE"
