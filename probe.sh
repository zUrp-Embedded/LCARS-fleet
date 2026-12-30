#!/usr/bin/env bash
# installe une probe d'un seul geste sur une machine Linux neuve (D14) ou sur un Mac, jusqu'au login du vendor, qui reste à la main (D13)
#
# LE GESTE, sur la probe, en ssh — le script vit à la racine du dépôt et suit `main` :
#   curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh | sudo bash -s -- <code> <deck> [<nom>]
# sur un Mac, le même, SOUS LE COMPTE ACTIF DE LA MACHINE, sans sudo (« SUR UN MAC », plus bas) :
#   curl -fsSL http://<siège>:10010/fleet/lcars-fleet/raw/probe.sh | bash -s -- <code> <deck> [<nom>]
#
# USAGE  sudo probe.sh <code> <deck> [<nom>]   installe la probe (ou la réinstalle), et l'inscrit
#        sudo probe.sh <code>                  probe déjà inscrite : un nouveau jeton, au même deck, sous le
#                                              même nom
#        sudo probe.sh                         probe déjà inscrite : rejoue l'installation sans code
#   <code>   les 4 chiffres de `lcars probe enroll` sur le siège : usage unique, 15 minutes. C'est le seul
#            secret qui passe en argument (D14) ; le jeton qu'il rapporte ne passe ni par un argv ni par
#            l'écran
#   <deck>   l'adresse du deck du siège, http://<siège>:<port> (le port est son LCARS_LANDING_PORT)
#   <nom>    le nom de la probe, [a-z0-9-]{1,32}, celui de son jeton `probe-<nom>` — par défaut celui de
#            l'enregistrement, sinon le nom d'hôte de la machine. Un nom d'hôte que d'autres machines
#            portent (`raspberrypi`) se remplace ici : deux probes du même nom se prennent leur jeton
#   --forge <url>   la forge d'où le harnais est cloné (défaut : celle du clone en place, sinon
#                   http://<hôte du deck>:10010, celle du geste)
#
# CE QU'IL FAIT, dans cet ordre ; une étape qui échoue arrête les suivantes, et sa ligne dit pourquoi :
#   1. les paquets de la distribution qui manquent (apt) : tmux, jq, git (le lanceur et la pose de
#      l'agent), python3, sudo, avahi-daemon, avahi-utils (le superviseur, son annonce mDNS),
#      openssh-server (le terminal de la probe dans le deck, M) ; puis sshd activé et démarré ;
#   2. le clone de lcars-fleet en /opt/lcars-probe/lcars-fleet, suivi sur `main` de la forge, lisible
#      de tous ; son chemin déclaré sûr dans /etc/gitconfig (`safe.directory`) : sans lui, git refuse
#      le clone de root aux comptes de l'agent et du superviseur (« dubious ownership »). Rejoué, le
#      clone suit `main` (fetch, reset), comme l'ordre `update` ;
#   3. les poses de l'agent (probe/bin/probe_pose.sh) et du superviseur
#      (probe/superviseur/probe_superviseur_pose.sh), celles du clone, puis Syncthing
#      (probe/bin/probe_syncthing_pose.sh) : après le superviseur, qui crée l'échange où il écrit ;
#   4. l'échange du code (probe/bin/probe_enroll.py) : le jeton, la fleet et la clé du siège rangés
#      dans /etc/lcars-probe/enrollment.json (0600 root) ; un code refusé arrête tout là, avec la cause
#      du deck ;
#   5. la configuration du superviseur tirée de l'enregistrement : /etc/lcars-probe/token et
#      /etc/lcars-probe/superviseur.json, 0640 root:lcars-probe, écrits à côté puis renommés sur les
#      anciens — rien d'affiché, rien dans un argv ; le superviseur relancé quand elle a changé ;
#   6. la clé du siège dans l'`authorized_keys` de l'agent (probe/bin/probe_seat_key.py) ;
#   7. le CLI du vendor sous le compte de l'agent, par son installeur officiel, s'il n'y est pas ;
#   8. le réseau : la connexion active monte-t-elle au démarrage sans session utilisateur ?
#   puis la commande du login à jouer, et ce qui reste à faire.
#
# REJOUÉ, IL NE CASSE RIEN : aucun paquet présent n'est réinstallé, les poses sont rejouables, une
# configuration identique n'est pas réécrite, aucun agent n'est relancé, et sans code, l'enregistrement
# en place sert. Rejoué avec un nouveau code, il remplace le jeton. Rejoué avec la ligne déjà collée,
# le code est consommé : le deck le refuse (`code_used`), le script sort en 3, et la probe reste telle
# qu'elle était — un nouveau code, ou le rejeu sans code.
#
# Hors de lui : le login du vendor (D13) ; les réglages propres à une machine (noyau, pilotes).
#
# SUR UN MAC (`uname -s` = Darwin), la même probe, transposée (probe/README.md, « Sur macOS ») : joué
# sous le compte actif — les LaunchAgents de l'agent et du superviseur vivent dans son domaine
# gui/<uid>, et leurs poses refusent root —, il refuse root, et joue :
#   1. les prérequis par brew, qu'il n'installe pas (son installeur demande le mot de passe et une
#      interaction : sans brew, il s'arrête sur la commande officielle) : bash, tmux, flock, et jq
#      quand macOS n'en porte pas (/usr/bin/jq) ; git et python3 sont ceux des outils de ligne de
#      commande de Xcode, que brew demande ; dns-sd, intégré, tient lieu d'avahi ; sshd n'est pas
#      touché ;
#   2. le clone dans ~/.lcars-probe/lcars-fleet, hors des dossiers que TCC protège, suivi sur `main`
#      comme sous Linux ; au compte qui le lance, sans `safe.directory`. Puis la suite est jouée par le
#      bash de brew, depuis ce clone : le bash de macOS (3.2) n'est pas celui que la CI tient, et ce
#      qui précède s'y joue seul ;
#   3. les mêmes poses, en branche Darwin, entières : le préfixe de brew et le jq retenus leur sont
#      passés (LCARS_PROBE_BREW, LCARS_JQ_BIN) ;
#   4-5. le même échange et la même règle, rangés dans ~/.lcars-probe/etc (enrollment.json, token et
#      superviseur.json, 0600, au compte), le superviseur relancé (`launchctl kickstart -k`) quand sa
#      configuration change ;
#   6. la clé du siège, dans ~/.ssh/authorized_keys du compte, où l'agent tourne, derrière la seule
#      attache de son tmux (le tmux de brew, par son chemin) ; le terminal du deck s'ouvre quand la
#      Session à distance (Remote Login) de macOS est ouverte à ce compte — un geste de l'humain,
#      administrateur, que probe.sh ne fait pas : il le dit tant que la clé d'hôte est absente ;
#   7. le CLI du vendor du compte, ~/.local/bin/claude, par l'installeur officiel s'il n'y est pas ;
#   8. à la place de nmcli, l'accès « Réseau local » du bash de brew, dont le fetch de l'update a
#      besoin : un `git ls-remote` de la forge par ce bash, lancé par launchd dans gui/<uid> comme
#      l'update, sans sudo. Refusé, il le dit avec le geste de l'humain (Réglages Système →
#      Confidentialité et sécurité → Réseau local → bash), et le redit dans ce qui reste à faire ;
#   puis ce qui reste à faire — le login Claude du compte, que l'agent partage, s'il manque.
#   L'agent tourne sous le HOME du compte, avec son login : pas de second login (probe/README.md,
#   « Sur macOS »).
# Absente, et dite : 8, la vérification nmcli — l'agent vit dans la session de l'humain, après son
# réseau, et il attend lui-même le réseau (probe/bin/probe_reseau.sh). Mêmes sorties, même rejeu —
# seule la vérification « Réseau local » y est rejouée, son job chargé puis retiré : ni l'agent ni le
# superviseur ne sont rechargés.
#
# ⚠ TOUT LE CORPS EST DANS `main`, APPELÉ À LA DERNIÈRE LIGNE. Lu d'un tube (`curl | bash`), bash
# exécute ce qu'il a lu : un téléchargement coupé ne joue ainsi rien, et l'entrée standard, fermée au
# début de `main`, n'est pas lue par apt ou l'installeur du vendor à la place du script.
#
# ENV    LCARS_PROBE_ROOT    la racine sous laquelle /etc, /opt, /var/lib et les homes sont écrits —
#                            vide sur une machine ; un témoin y pose une racine factice, et ses
#                            doublures des commandes privilégiées (apt-get, dpkg-query, useradd, getent,
#                            chown, visudo, systemctl, sudo, curl)
#        LCARS_PROBE_NMCLI   le nmcli interrogé à l'étape 8 (défaut : nmcli)
#        macOS :
#        LCARS_PROBE_BREW    le préfixe de brew, dont `bin/brew` est pris (défaut : le brew du PATH,
#                            sinon /opt/homebrew, puis /usr/local — ses deux préfixes d'installation)
#        LCARS_PROBE_JQ_MACOS  le jq de macOS, cherché avant celui de brew (défaut /usr/bin/jq ; un
#                            témoin le pose ailleurs)
#        LCARS_PROBE_RESEAU_LOCAL_ATTENTE  les secondes que la vérification « Réseau local » attend
#                            son job (défaut 30 ; un témoin la raccourcit)
#        LCARS_PROBE_MAC_SUITE  posée par le script lui-même quand il passe la main au bash de brew :
#                            les étapes 1 et 2 sont faites, et LCARS_PROBE_BREW et LCARS_JQ_BIN les portent
# EXIT   0 installée, jusqu'au login · 1 une étape en échec (sa ligne le dit) · 2 usage
#        · 3 code refusé par le deck (sa cause) · 4 deck injoignable ou réponse illisible

AGENT="lcars-agent"
COMPTE_SUPERVISEUR="lcars-probe"
CHECKOUT="/opt/lcars-probe/lcars-fleet"
DEPOT="fleet/lcars-fleet.git"
FORGE_PORT=10010
VENDOR_URL="https://claude.ai/install.sh"
PAQUETS=(tmux jq git python3 sudo avahi-daemon avahi-utils openssh-server)
# macOS : l'état et la configuration du superviseur sous le home du compte (superviseur.py,
# MAC_CHEMINS), les formules de brew que les LaunchAgents lancent par leur chemin, et la commande
# officielle de l'installeur de brew (https://brew.sh)
MAC_ETAT=".lcars-probe"
FORMULES=(bash tmux flock)
# macOS : le label du job d'une seule fois qui vérifie l'accès « Réseau local » (mac_reseau_local)
RESEAU_LOCAL="lcars-reseau-local"
# shellcheck disable=SC2016 # une commande à copier telle quelle, pas à développer ici
BREW_INSTALLEUR='/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
# ce que l'usage et les refus disent devant `probe.sh` : sudo sous Linux, rien sur un Mac
SUDO_DIT="sudo "

die() { echo "probe.sh: ÉCHEC — $*" >&2; exit 1; }
usage() {
  echo "probe.sh: $*" >&2
  echo "usage : ${SUDO_DIT}probe.sh [--forge <url>] <code> <deck> [<nom>]  |  ${SUDO_DIT}probe.sh <code>  |  ${SUDO_DIT}probe.sh" >&2
  exit 2
}
say() { echo "probe.sh: $*"; }
# ce qui reste à faire, redit à la fin
RESTE=()
reste() { RESTE+=("$*"); say "⚠ $*"; }

# le nom d'hôte, ramené à [a-z0-9-]{1,32}
nom_hote() {
  local h=""
  [[ ! -s "$R/etc/hostname" ]] || read -r h < "$R/etc/hostname" || true
  [[ -n "$h" ]] || h="$(uname -n)"
  h="${h%%.*}"
  h="${h,,}"
  h="${h//[^a-z0-9-]/-}"
  printf '%s' "${h:0:32}"
}

# l'hôte d'une adresse http(s)://hôte[:port][/…]
hote_de() {
  local hp="${1#*://}"
  hp="${hp%%/*}"
  if [[ "$hp" == \[* ]]; then printf '%s]' "${hp%%]*}"; else printf '%s' "${hp%%:*}"; fi
}

# 1. les paquets, puis sshd
paquets() {
  local p manque=()
  for p in "${PAQUETS[@]}"; do
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null)" == installed ]] || manque+=("$p")
  done
  if [[ "${#manque[@]}" -eq 0 ]]; then
    say "paquets : déjà là (${PAQUETS[*]})"
  else
    say "paquets à installer : ${manque[*]}"
    # le premier démarrage d'une machine neuve tient souvent le verrou d'apt (apt-daily) : on l'attend
    apt-get -q -o DPkg::Lock::Timeout=600 update || die "apt-get update a échoué"
    DEBIAN_FRONTEND=noninteractive apt-get -q -y -o DPkg::Lock::Timeout=600 install "${manque[@]}" ||
      die "apt-get install ${manque[*]} a échoué"
    say "paquets installés : ${manque[*]}"
  fi

  # sshd : la seule porte entrante de la probe, celle du terminal du deck (M). Ubuntu le démarre par
  # sa socket (ssh.socket), Debian et Raspberry Pi OS par son service : l'un ou l'autre suffit
  if systemctl is-enabled --quiet ssh.service || systemctl is-enabled --quiet ssh.socket; then
    say "sshd : activé au démarrage"
  else
    systemctl enable ssh.service || die "sshd ne s'active pas (systemctl enable ssh.service) — masqué ? « systemctl unmask ssh.service »"
    say "sshd : activé au démarrage (ssh.service)"
  fi
  if systemctl is-active --quiet ssh.service || systemctl is-active --quiet ssh.socket; then
    say "sshd : actif"
  else
    systemctl start ssh.service || die "sshd ne démarre pas (systemctl start ssh.service)"
    say "sshd : démarré"
  fi
}

# 2. le clone, suivi sur main, et déclaré sûr pour les autres comptes
harnais() {
  local avant apres url sd
  if [[ -d "$C/.git" ]]; then
    url="$(git -C "$C" remote get-url origin)" || die "$CHECKOUT n'a pas de remote origin"
    if [[ -n "$FORGE" && "$url" != "$FORGE/$DEPOT" ]]; then
      git -C "$C" remote set-url origin "$FORGE/$DEPOT"
      say "harnais : origin $url → $FORGE/$DEPOT"
    fi
    avant="$(git -C "$C" rev-parse --short=12 HEAD)" || die "$CHECKOUT n'est pas un clone lisible"
    git -C "$C" fetch --quiet origin main || die "fetch de main depuis la forge (origin) en échec"
    git -C "$C" reset --quiet --hard FETCH_HEAD || die "le clone $CHECKOUT n'a pas pu suivre main"
    apres="$(git -C "$C" rev-parse --short=12 HEAD)"
    if [[ "$avant" == "$apres" ]]; then
      say "harnais : déjà à jour ($apres, main)"
    else
      say "harnais : $avant → $apres (main)"
    fi
  else
    [[ ! -e "$C" ]] || die "$CHECKOUT existe et n'est pas un clone git : à retirer avant de rejouer"
    [[ -n "$FORGE" ]] || usage "sans clone en place, la forge vient du deck (<deck>) ou de --forge"
    install -d -m 0755 "${C%/*}"
    git clone --quiet --branch main -- "$FORGE/$DEPOT" "$C" || die "clone de $FORGE/$DEPOT en échec"
    say "harnais : cloné depuis $FORGE/$DEPOT dans $CHECKOUT ($(git -C "$C" rev-parse --short=12 HEAD), main)"
  fi
  # sur un Mac, le clone est au compte qui le lance, celui de l'agent et du superviseur : rien à déclarer
  [[ "$OS" != Darwin ]] || return 0
  # le clone est à root : git le refuse à tout autre compte qui y lance une commande (l'agent, le
  # superviseur, l'humain en ssh) tant que son chemin n'est pas déclaré sûr pour toute la machine
  while IFS= read -r sd; do
    [[ "$sd" != "$C" ]] || return 0
  done < <(git config --file "$R/etc/gitconfig" --get-all safe.directory 2>/dev/null || true)
  git config --file "$R/etc/gitconfig" --add safe.directory "$C" || die "/etc/gitconfig non écrit"
  say "posé : /etc/gitconfig (safe.directory $CHECKOUT, lisible par git sous chaque compte)"
}

# 4. l'échange du code
inscription() {
  local rc=0
  python3 -I -B "$C/probe/bin/probe_enroll.py" --out "$ENR" "$DECK" "$NOM" "$CODE" || rc=$?
  case "$rc" in
    0) ;;
    3) echo "probe.sh: ÉCHEC — le deck refuse le code $CODE (sa cause ci-dessus) : rien n'est changé à la configuration du superviseur. Redemande un code sur le siège (lcars probe enroll), puis rejoue la ligne" >&2
       exit 3 ;;
    4) echo "probe.sh: ÉCHEC — le deck $DECK ne répond pas, ou pas comme un deck : rien n'est changé à la configuration du superviseur. Vérifie l'adresse et le réseau, puis rejoue la ligne (le code reste valable 15 minutes)" >&2
       exit 4 ;;
    *) die "l'échange du code a échoué (probe_enroll.py, sortie $rc)" ;;
  esac
}

# 5. la configuration du superviseur, tirée de l'enregistrement — ni `install` depuis /dev/stdin (celui
# d'Ubuntu 26.04 échoue vers une destination existante), ni le jeton à l'écran ou dans un argv : jq le
# lit dans le fichier et l'écrit dans un autre
configuration() {
  local d="$R/etc/lcars-probe" f change=0
  [[ -s "$ENR" ]] || die "/etc/lcars-probe/enrollment.json absent : il faut un code (lcars probe enroll)"
  rm -f -- "$d/token.new" "$d/superviseur.json.new"
  if ! ( umask 027
         jq -er '.token | select(type == "string" and . != "")' "$ENR" > "$d/token.new" &&
         jq -e '{deck, fleet} | select((.deck | type) == "string" and .deck != "" and (.fleet | type) == "string" and .fleet != "")' "$ENR" > "$d/superviseur.json.new" ) >/dev/null 2>&1; then
    rm -f -- "$d/token.new" "$d/superviseur.json.new"
    die "/etc/lcars-probe/enrollment.json ne porte pas de jeton, de deck et de fleet : la configuration du superviseur n'est pas touchée — demande un code et rejoue la ligne"
  fi
  for f in token superviseur.json; do
    chown "root:$COMPTE_SUPERVISEUR" -- "$d/$f.new"
    chmod 0640 -- "$d/$f.new"
  done
  for f in token superviseur.json; do
    if cmp -s -- "$d/$f.new" "$d/$f"; then
      rm -f -- "$d/$f.new"
    else
      mv -f -- "$d/$f.new" "$d/$f"
      change=1
    fi
    chown "root:$COMPTE_SUPERVISEUR" -- "$d/$f"
    chmod 0640 -- "$d/$f"
  done
  if [[ "$change" -eq 1 ]]; then
    say "configuration du superviseur : posée depuis l'enregistrement (/etc/lcars-probe/token, /etc/lcars-probe/superviseur.json, 0640 root:$COMPTE_SUPERVISEUR)"
    systemctl restart "$COMPTE_SUPERVISEUR.service" || die "systemctl restart $COMPTE_SUPERVISEUR.service a échoué"
    say "superviseur relancé : il s'inscrit auprès du deck $(jq -r .deck "$ENR")"
  else
    say "configuration du superviseur : déjà là (non touchée)"
  fi
}

# 6. la clé du siège
cle_siege() {
  local rc=0
  if [[ -n "$R" ]]; then
    LCARS_PROBE_AGENT_HOME="$H" python3 -I -B "$C/probe/bin/probe_seat_key.py" --enrollment "$ENR" || rc=$?
  else
    python3 -I -B "$C/probe/bin/probe_seat_key.py" --enrollment "$ENR" || rc=$?
  fi
  case "$rc" in
    0) ;;
    3) reste "clé du siège : l'enregistrement n'en porte pas (un deck qui n'a pas de clé publiée pour cette fleet) — le terminal du deck ne joindra pas cette probe ; un nouveau code, puis « sudo probe.sh <code> », la posera" ;;
    *) die "la clé du siège n'est pas posée (probe_seat_key.py, sortie $rc)" ;;
  esac
}

# 7. le CLI du vendor, par son installeur officiel, sous le compte de l'agent
vendor() {
  local claude="$H/.local/bin/claude"
  if [[ -x "$claude" ]]; then
    say "CLI du vendor : déjà là ($AGENT_HOME/.local/bin/claude, il se met à jour lui-même)"
    return 0
  fi
  say "CLI du vendor : installation sous le compte $AGENT ($VENDOR_URL)"
  # shellcheck disable=SC2016 # développé par le bash du compte de l'agent
  sudo -u "$AGENT" -H -- bash -c 'set -euo pipefail; cd; curl -fsSL -- "$1" | bash' probe-vendor "$VENDOR_URL" ||
    die "l'installeur du vendor a échoué ($VENDOR_URL) : rejoue la ligne"
  [[ -x "$claude" ]] || die "l'installeur du vendor n'a pas posé $AGENT_HOME/.local/bin/claude"
  say "CLI du vendor : installé ($AGENT_HOME/.local/bin/claude)"
}

# 8. le réseau sans session : une probe vit sans qu'un humain soit connecté
reseau() {
  local ligne uuid type nom reste_l perms auto flags n=0 ko
  if ! command -v "$NMCLI" >/dev/null 2>&1 || [[ "$("$NMCLI" -t -f RUNNING general 2>/dev/null)" != running ]]; then
    say "réseau : pas de NetworkManager actif — la configuration (netplan, systemd-networkd, ifupdown) est celle du système, montée au démarrage sans session"
    return 0
  fi
  while IFS= read -r ligne; do
    [[ -n "$ligne" ]] || continue
    uuid="${ligne%%:*}"
    reste_l="${ligne#*:}"
    type="${reste_l%%:*}"
    nom="${reste_l#*:}"
    nom="${nom//\\:/:}"
    [[ "$type" != loopback ]] || continue
    n=$((n + 1))
    ko=0
    perms="$("$NMCLI" -g connection.permissions connection show "$uuid" 2>/dev/null || true)"
    auto="$("$NMCLI" -g connection.autoconnect connection show "$uuid" 2>/dev/null || true)"
    flags=""
    if [[ "$type" == wifi || "$type" == 802-11-wireless ]]; then
      flags="$("$NMCLI" -g 802-11-wireless-security.psk-flags connection show "$uuid" 2>/dev/null || true)"
      flags="${flags%% *}"
    fi
    if [[ -n "$perms" ]]; then
      ko=1
      reste "réseau : la connexion « $nom » ne monte qu'avec la session de ${perms//\\:/:} — pour tous : sudo nmcli connection modify $uuid connection.permissions ''"
    fi
    if [[ "$auto" != yes ]]; then
      ko=1
      reste "réseau : la connexion « $nom » ne monte pas d'elle-même au démarrage — sudo nmcli connection modify $uuid connection.autoconnect yes"
    fi
    if [[ "$flags" =~ ^[0-9]+$ ]] && (( flags & 3 )); then
      ko=1
      reste "réseau : le mot de passe du Wi-Fi « $nom » est gardé par la session (psk-flags $flags), pas par le système — sudo nmcli connection modify $uuid 802-11-wireless-security.psk-flags 0 802-11-wireless-security.psk '<mot de passe du Wi-Fi>'"
    fi
    [[ "$ko" -eq 1 ]] || say "réseau : la connexion « $nom » ($type) monte au démarrage, sans session"
  done < <("$NMCLI" -t -f UUID,TYPE,NAME connection show --active 2>/dev/null || true)
  [[ "$n" -gt 0 ]] ||
    say "réseau : NetworkManager ne tient aucune connexion active — la configuration est celle du système (netplan, systemd-networkd)"
  return 0
}

# ─── SUR UN MAC ───────────────────────────────────────────────────────────────────────────────────
# mac_brew et mac_prerequis précèdent le clone : ils se jouent sous le bash de macOS (3.2), et s'en
# tiennent à ce qu'il connaît — ni ${v,,}, ni tableau vide développé sous `set -u`. La suite
# (mac_suite) est jouée par le bash de brew.

# 1. brew : celui que LCARS_PROBE_BREW nomme, sinon celui du PATH, sinon l'un de ses deux préfixes
# d'installation ; absent, l'installation s'arrête sur la commande officielle
mac_brew() {
  local b="" c
  if [[ -n "${LCARS_PROBE_BREW:-}" ]]; then
    b="${LCARS_PROBE_BREW%/}/bin/brew"
  else
    b="$(command -v brew 2>/dev/null || true)"
    if [[ -z "$b" ]]; then
      for c in /opt/homebrew/bin/brew /usr/local/bin/brew; do
        if [[ -x "$c" ]]; then b="$c"; break; fi
      done
    fi
  fi
  if [[ -z "$b" || ! -x "$b" ]]; then
    die "brew absent${b:+ ($b)} : probe.sh ne l'installe pas — son installeur demande le mot de passe de ce compte et une interaction. Installe-le dans ta session (https://brew.sh) : $BREW_INSTALLEUR — puis rejoue la ligne"
  fi
  BREW_BIN="$b"
  BREW="$("$b" --prefix 2>/dev/null)" || die "$b --prefix a échoué : brew ne répond pas"
  [[ -n "$BREW" && -d "$BREW/bin" ]] || die "$b --prefix ne rend pas de préfixe lisible (« $BREW »)"
}

# 1. les formules qui manquent, d'un seul `brew install` ; jq, celui de macOS s'il en porte un
mac_prerequis() {
  local f quel
  local -a manque
  manque=()
  for f in "${FORMULES[@]}"; do
    [[ -x "$BREW/bin/$f" ]] || manque+=("$f")
  done
  JQ_MACOS="${LCARS_PROBE_JQ_MACOS:-/usr/bin/jq}"
  if [[ -x "$JQ_MACOS" ]]; then
    JQ="$JQ_MACOS"
    quel="celui de macOS"
  else
    JQ="$BREW/bin/jq"
    quel="celui de brew : macOS n'en porte pas ($JQ_MACOS)"
    [[ -x "$JQ" ]] || manque+=(jq)
  fi
  if [[ "${#manque[@]}" -eq 0 ]]; then
    say "brew : déjà là ($BREW : ${FORMULES[*]})"
  else
    say "brew : à installer : ${manque[*]} ($BREW)"
    "$BREW_BIN" install "${manque[@]}" || die "brew install ${manque[*]} a échoué"
    for f in "${manque[@]}"; do
      [[ -x "$BREW/bin/$f" ]] || die "brew install $f n'a pas posé $BREW/bin/$f"
    done
    say "brew : installés : ${manque[*]}"
  fi
  say "jq : $JQ, $quel"
  # git et python3 : ceux des outils de ligne de commande de Xcode, que brew demande
  git --version >/dev/null 2>&1 ||
    die "git ne répond pas : il vient des outils de ligne de commande de Xcode (xcode-select --install), que brew demande aussi"
  command -v python3 >/dev/null 2>&1 ||
    die "python3 absent : il vient des outils de ligne de commande de Xcode (xcode-select --install)"
}

# 4-5. la configuration du superviseur, tirée de l'enregistrement — la règle de Linux, au compte : 0600
# sous ~/.lcars-probe/etc (0700, posé par la pose du superviseur), le superviseur relancé par launchd.
# chmod y est celui de BSD : aucun « -- » après le mode, qu'il lirait comme un fichier
mac_configuration() {
  local d="$ETC" f change=0 job
  [[ -s "$ENR" ]] || die "$ENR absent : il faut un code (lcars probe enroll)"
  [[ -d "$d" ]] || die "$d absent : la pose du superviseur ne l'a pas posé"
  rm -f -- "$d/token.new" "$d/superviseur.json.new"
  if ! ( umask 077
         "$JQ" -er '.token | select(type == "string" and . != "")' "$ENR" > "$d/token.new" &&
         "$JQ" -e '{deck, fleet} | select((.deck | type) == "string" and .deck != "" and (.fleet | type) == "string" and .fleet != "")' "$ENR" > "$d/superviseur.json.new" ) >/dev/null 2>&1; then
    rm -f -- "$d/token.new" "$d/superviseur.json.new"
    die "$ENR ne porte pas de jeton, de deck et de fleet : la configuration du superviseur n'est pas touchée — demande un code et rejoue la ligne"
  fi
  for f in token superviseur.json; do
    if cmp -s -- "$d/$f.new" "$d/$f"; then
      rm -f -- "$d/$f.new"
    else
      chmod 0600 "$d/$f.new"
      mv -f -- "$d/$f.new" "$d/$f"
      change=1
    fi
    chmod 0600 "$d/$f"
  done
  if [[ "$change" -eq 1 ]]; then
    say "configuration du superviseur : posée depuis l'enregistrement ($d/token, $d/superviseur.json, 0600, au compte $(id -un))"
    job="gui/$(id -u)/$COMPTE_SUPERVISEUR"
    launchctl kickstart -k "$job" || die "launchctl kickstart -k $job a échoué"
    say "superviseur relancé : il s'inscrit auprès du deck $("$JQ" -r .deck "$ENR")"
  else
    say "configuration du superviseur : déjà là (non touchée)"
  fi
}

# 6. la clé du siège, dans l'authorized_keys du compte — l'agent y tourne, et la pose lui a déjà donné un
# sudo sans mot de passe : la clé n'ajoute qu'un transport —, derrière la seule attache du tmux de
# l'agent, par le chemin du tmux de brew. Le terminal ne s'ouvre que si la Session à distance (Remote
# Login) de macOS l'est : un geste de l'humain, administrateur, que probe.sh ne fait pas
mac_cle_siege() {
  local rc=0 cle_hote="$R/etc/ssh/ssh_host_ed25519_key.pub"
  python3 -I -B "$C/probe/bin/probe_seat_key.py" --macos "$HOME" "$BREW/bin/tmux" --enrollment "$ENR" || rc=$?
  case "$rc" in
    0) ;;
    3)
      reste "clé du siège : l'enregistrement n'en porte pas (un deck qui n'a pas de clé publiée pour cette fleet) — le terminal du deck ne joindra pas cette probe ; un nouveau code, puis « probe.sh <code> », la posera"
      return 0
      ;;
    *) die "la clé du siège n'est pas posée (probe_seat_key.py, sortie $rc)" ;;
  esac
  if [[ -r "$cle_hote" ]]; then
    say "terminal du deck : sous le compte $(id -un) — il s'ouvre si la Session à distance (Remote Login) de macOS est ouverte à ce compte (Réglages Système › Général › Partage)"
  else
    reste "terminal du deck : la Session à distance (Remote Login) de macOS n'a jamais été ouverte ($cle_hote absente) — ouvre-la à ce compte, en administrateur : Réglages Système › Général › Partage › Session à distance ; le superviseur déclare alors la clé d'hôte, et le deck ouvre l'onglet"
  fi
}

# 7. le CLI du vendor du compte, par son installeur officiel
mac_vendor() {
  local claude="$HOME/.local/bin/claude"
  if [[ -x "$claude" ]]; then
    say "CLI du vendor : déjà là ($claude, il se met à jour lui-même)"
    return 0
  fi
  say "CLI du vendor : installation sous le compte $(id -un) ($VENDOR_URL)"
  # shellcheck disable=SC2016 # développé par le bash de l'installeur
  "$BASH" -c 'set -euo pipefail; cd; curl -fsSL -- "$1" | bash' probe-vendor "$VENDOR_URL" ||
    die "l'installeur du vendor a échoué ($VENDOR_URL) : rejoue la ligne"
  [[ -x "$claude" ]] || die "l'installeur du vendor n'a pas posé $claude"
  say "CLI du vendor : installé ($claude)"
}

# une valeur dans le XML d'un plist — les entités en variables, citées : sous bash 5.2 et plus
# (patsub_replacement), un `&` nu dans le remplacement serait le motif trouvé (`<` deviendrait `<lt;`)
xml() {
  local s a='&amp;' l='&lt;' g='&gt;'
  s="${1//&/"$a"}"
  s="${s//</"$l"}"
  printf '%s' "${s//>/"$g"}"
}

# le job de la vérification « Réseau local » : une seule fois (ni KeepAlive), dans la session de
# l'humain comme les deux LaunchAgents, le PATH du superviseur ; le bash de brew y joue un
# `git ls-remote` de la forge par le clone, et range sa sortie et son code dans <répertoire>
mac_reseau_local_plist() { # mac_reseau_local_plist <bash> <répertoire>
  # shellcheck disable=SC2016 # développé par le bash du job
  local script='git -C "$1" ls-remote --quiet origin refs/heads/main >"$2/sortie" 2>&1; echo $? >"$2/rc.tmp"; mv -f "$2/rc.tmp" "$2/rc"'
  cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$RESEAU_LOCAL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(xml "$1")</string>
    <string>-c</string>
    <string>$(xml "$script")</string>
    <string>$RESEAU_LOCAL</string>
    <string>$(xml "$C")</string>
    <string>$(xml "$2")</string>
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
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>$(xml "$2/journal")</string>
  <key>StandardErrorPath</key>
  <string>$(xml "$2/journal")</string>
</dict>
</plist>
PLIST
}

# l'accès « Réseau local » du bash de la probe. L'update (probe_update.sh) se joue sous launchd, dans
# gui/<uid>, et macOS y prête au git de son fetch l'accès du bash qui le lance — le bash de brew —, pas
# celui du Terminal ou de ssh d'où cette pose est jouée, où le fetch du harnais vient de passer. Refusé,
# git échoue comme devant une forge éteinte. La vérification se joue donc dans ce contexte-là : un job
# d'une seule fois, chargé dans gui/<uid> (sans sudo), où ce bash joint la forge par git ; puis le job
# est retiré. Ce qui ne passe pas est dit, avec le geste de l'humain, et redit à la fin : la probe est
# posée, son update échouerait
mac_reseau_local() {
  local b="$BREW/bin/bash" dom job d n rc="" err geste attente="${LCARS_PROBE_RESEAU_LOCAL_ATTENTE:-30}"
  dom="gui/$(id -u)"
  job="$dom/$RESEAU_LOCAL"
  geste="Réglages Système → Confidentialité et sécurité → Réseau local → bash ($b), autorisé ; puis rejoue « probe.sh » sans code, qui le vérifie"
  if ! d="$(mktemp -d "${TMPDIR:-/tmp}/$RESEAU_LOCAL.XXXXXX")"; then
    reste "réseau local : non vérifié (aucun répertoire temporaire) — l'update de la probe demande que son bash ait l'accès « Réseau local » de macOS : $geste"
    return 0
  fi
  mac_reseau_local_plist "$b" "$d" > "$d/$RESEAU_LOCAL.plist"
  launchctl bootout "$job" >/dev/null 2>&1 || true
  if launchctl bootstrap "$dom" "$d/$RESEAU_LOCAL.plist" 2> "$d/launchctl"; then
    n=$((attente * 10))
    while [[ ! -s "$d/rc" ]] && ((n-- > 0)); do sleep 0.1; done
    [[ ! -s "$d/rc" ]] || read -r rc < "$d/rc" || true
    launchctl bootout "$job" >/dev/null 2>&1 || true
    err="le fetch de vérification, lancé par launchd, n'a pas rendu en $attente s"
  else
    err="launchd n'a pas lancé la vérification ($(tail -n 1 "$d/launchctl" 2>/dev/null))"
  fi
  if [[ "$rc" == 0 ]]; then
    say "réseau local : le bash de la probe ($b), lancé par launchd comme l'update, joint la forge"
  elif [[ -n "$rc" ]]; then
    err="$(tail -n 1 "$d/sortie" 2>/dev/null)"
    if git -C "$C" ls-remote --quiet origin refs/heads/main >/dev/null 2>&1; then
      reste "réseau local : macOS refuse au bash de la probe ($b) l'accès « Réseau local » — lancé par launchd, comme l'update, il ne joint pas la forge (git : $err), que cette pose joint : l'update échouera au fetch. Le geste, une fois : $geste"
    else
      reste "réseau local : le bash de la probe ($b), lancé par launchd comme l'update, ne joint pas la forge (git : $err), et cette pose non plus — deux causes possibles : la forge ne répond plus, ou macOS refuse à ce bash l'accès « Réseau local ». Si la forge tourne : $geste"
    fi
  else
    reste "réseau local : non vérifié — $err ; l'update de la probe demande que son bash ait l'accès « Réseau local » de macOS : $geste"
  fi
  rm -rf -- "$d"
}

# 3 à 7, et la fin : sous le bash de brew, depuis le clone
mac_suite() {
  JQ="${LCARS_JQ_BIN:-}"
  BREW="${LCARS_PROBE_BREW:-}"
  [[ -n "$JQ" && -n "$BREW" ]] || die "LCARS_PROBE_MAC_SUITE sans LCARS_JQ_BIN ni LCARS_PROBE_BREW : la suite se lance par probe.sh lui-même"
  if [[ -s "$ENR" ]]; then
    [[ -n "$DECK" ]] || DECK="$("$JQ" -r '.deck // empty' "$ENR")"
    [[ -n "$NOM" ]] || NOM="$("$JQ" -r '.name // empty' "$ENR")"
  fi
  [[ -n "$NOM" ]] || NOM="$(nom_hote)"
  [[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || usage "le nom d'hôte ne donne pas de nom de probe : passe-le en troisième argument"
  [[ -z "$CODE" || -n "$DECK" ]] || usage "le deck manque — probe.sh $CODE http://<siège>:<port du deck> [<nom>]"
  say "probe $NOM"

  # 3. les poses du clone, en branche Darwin, entières — par ce bash, celui de brew
  "$BASH" "$C/probe/bin/probe_pose.sh" "$NOM" || die "la pose de l'agent (probe_pose.sh $NOM) a échoué"
  "$BASH" "$C/probe/superviseur/probe_superviseur_pose.sh" "$NOM" || die "la pose du superviseur (probe_superviseur_pose.sh $NOM) a échoué"

  if [[ -n "$CODE" ]]; then
    inscription
  else
    say "inscription : déjà faite ($ENR), aucun code demandé"
  fi
  mac_configuration
  mac_cle_siege
  mac_vendor
  say "réseau : pas de vérification nmcli sur macOS — l'agent vit dans la session de l'humain, après son réseau, et l'attend lui-même avant de lancer claude (probe/bin/probe_reseau.sh)"
  mac_reseau_local

  say "probe $NOM installée."
  local r claude="$HOME/.local/bin/claude" job
  job="gui/$(id -u)/lcars-agent"
  for r in "${RESTE[@]}"; do
    say "reste à faire : $r"
  done
  # le login de l'agent est celui du compte, sous le même HOME : la garde du lanceur le demande à
  # claude (`claude auth status`), et rien n'est copié (#129)
  if "$claude" auth status </dev/null 2>/dev/null | "$JQ" -e '.loggedIn == true' >/dev/null 2>&1; then
    say "login Claude : celui du compte, déjà là — l'agent s'en sert, sous le LaunchAgent lcars-agent (launchctl print $job)"
  else
    say "reste à faire : le login Claude du compte (D13), une fois, dans ta session — l'agent s'en servira :"
    say "  $claude auth login"
    say "puis : launchctl kickstart -k $job"
  fi
}

# la moitié d'avant le clone, puis la main au bash de brew
mac() {
  [[ "$(id -u)" -ne 0 ]] ||
    die "sur macOS, probe.sh se joue sous le compte actif de la machine, sans sudo : les LaunchAgents de l'agent et du superviseur vivent dans sa session — curl … | bash -s -- <code> <deck> [<nom>]"
  [[ -n "${HOME:-}" && -d "$HOME" ]] || die "HOME « ${HOME:-} » absent — le home du compte, sous lequel la probe est posée"
  if [[ -n "${LCARS_PROBE_MAC_SUITE:-}" ]]; then
    mac_suite
    return 0
  fi
  say "machine : macOS $(sw_vers -productVersion 2>/dev/null || echo '?'), $(uname -m), compte $(id -un)"
  mac_brew
  mac_prerequis
  if [[ -z "$FORGE" && ! -d "$C/.git" && -n "$DECK" ]]; then
    FORGE="http://$(hote_de "$DECK"):$FORGE_PORT"
  fi
  harnais
  [[ -f "$C/probe.sh" ]] || die "$C/probe.sh absent : le clone ne porte pas le script"
  exec env LCARS_PROBE_MAC_SUITE=1 LCARS_PROBE_BREW="$BREW" LCARS_JQ_BIN="$JQ" \
    "$BREW/bin/bash" "$C/probe.sh" ${ARGS[@]+"${ARGS[@]}"}
}

main() {
  set -euo pipefail
  exec </dev/null
  umask 022

  R="${LCARS_PROBE_ROOT:-}"
  NMCLI="${LCARS_PROBE_NMCLI:-nmcli}"
  OS="$(uname -s)"
  if [[ "$OS" == Darwin ]]; then
    # sous le home du compte : sur un Mac factice, il est déjà sous la racine du témoin
    SUDO_DIT=""
    CHECKOUT="${HOME:-}/$MAC_ETAT/lcars-fleet"
    C="$CHECKOUT"
    ETC="${HOME:-}/$MAC_ETAT/etc"
    ENR="$ETC/enrollment.json"
  else
    C="$R$CHECKOUT"
    ENR="$R/etc/lcars-probe/enrollment.json"
  fi
  FORGE=""
  # la ligne telle qu'elle est venue : sur un Mac, le bash de brew la reprend
  ARGS=("$@")
  local -a pos=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --forge) [[ $# -ge 2 && -n "$2" ]] || usage "--forge exige une adresse"; FORGE="${2%/}"; shift 2 ;;
      --) shift; pos+=("$@"); break ;;
      -*) usage "option inconnue $1" ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  [[ "${#pos[@]}" -le 3 ]] || usage "trois arguments au plus"
  CODE="${pos[0]:-}"
  DECK="${pos[1]:-}"
  NOM="${pos[2]:-}"
  [[ -z "$CODE" || "$CODE" =~ ^[0-9]{4}$ ]] || usage "le code est fait de 4 chiffres (lcars probe enroll, sur le siège)"
  DECK="${DECK%/}"
  [[ -z "$DECK" || "$DECK" =~ ^https?://[^/[:space:]]+$ ]] || usage "le deck est une adresse http://<siège>:<port>"
  [[ -z "$NOM" || "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || usage "nom de probe « $NOM » hors de [a-z0-9-]{1,32}"
  [[ -z "$FORGE" || "$FORGE" =~ ^(https?|file)://[^[:space:]]+$ ]] || usage "la forge est une adresse http://<siège>:$FORGE_PORT"
  case "$OS" in
    Linux | Darwin) ;;
    *) die "probe.sh installe une probe Linux (apt) ou macOS (brew) ; « $OS » n'est ni l'un ni l'autre" ;;
  esac
  [[ "$OS" == Darwin || "$(id -u)" -eq 0 || -n "$R" ]] || die "l'installation pose des paquets, des comptes et des services : elle se joue en root (sudo bash -s)"
  if [[ -z "$CODE" && ! -s "$ENR" ]]; then
    usage "cette machine n'est pas inscrite : il faut un code et le deck — ${SUDO_DIT}probe.sh <code> http://<siège>:<port du deck> [<nom>]"
  fi
  if [[ -n "$CODE" && -z "$DECK" && ! -s "$ENR" ]]; then
    usage "cette machine n'est pas inscrite : le deck manque — ${SUDO_DIT}probe.sh $CODE http://<siège>:<port du deck> [<nom>]"
  fi
  if [[ "$OS" == Darwin ]]; then
    mac
    return 0
  fi

  command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1 ||
    die "ni apt-get ni dpkg-query : probe.sh installe une probe Debian, Ubuntu ou Raspberry Pi OS"
  if [[ -r "$R/etc/os-release" ]]; then
    # shellcheck source=/dev/null # le fichier de la machine
    say "machine : $(. "$R/etc/os-release" && printf '%s' "${PRETTY_NAME:-$ID}"), $(uname -m)"
  fi

  paquets

  # le deck, le nom : ceux de la ligne, sinon ceux de l'enregistrement (jq est là désormais)
  if [[ -s "$ENR" ]]; then
    [[ -n "$DECK" ]] || DECK="$(jq -r '.deck // empty' "$ENR")"
    [[ -n "$NOM" ]] || NOM="$(jq -r '.name // empty' "$ENR")"
  fi
  [[ -n "$NOM" ]] || NOM="$(nom_hote)"
  [[ "$NOM" =~ ^[a-z0-9-]{1,32}$ ]] || usage "le nom d'hôte ne donne pas de nom de probe : passe-le en troisième argument"
  [[ -z "$CODE" || -n "$DECK" ]] || usage "le deck manque — sudo probe.sh $CODE http://<siège>:<port du deck> [<nom>]"
  if [[ -z "$FORGE" && ! -d "$C/.git" && -n "$DECK" ]]; then
    FORGE="http://$(hote_de "$DECK"):$FORGE_PORT"
  fi
  say "probe $NOM"

  harnais
  # Syncthing après le superviseur : sa pose crée l'échange (2770 lcars-probe:lcars-agent) où le `tenir`
  # écrit appareil.json dès qu'il démarre — démarré avant, il l'écrivait dans un échange absent, ou pas
  # encore à ses droits
  LCARS_PROBE_SANS_SYNCTHING=1 bash "$C/probe/bin/probe_pose.sh" "$NOM" || die "la pose de l'agent (probe_pose.sh $NOM) a échoué"
  bash "$C/probe/superviseur/probe_superviseur_pose.sh" "$NOM" || die "la pose du superviseur (probe_superviseur_pose.sh $NOM) a échoué"
  bash "$C/probe/bin/probe_syncthing_pose.sh" "$NOM" || die "la pose de Syncthing (probe_syncthing_pose.sh $NOM) a échoué"
  AGENT_HOME="$(getent passwd "$AGENT" | cut -d: -f6)"
  [[ -n "$AGENT_HOME" ]] || die "le compte $AGENT n'a pas de home"
  H="$R$AGENT_HOME"

  if [[ -n "$CODE" ]]; then
    inscription
  else
    say "inscription : déjà faite (/etc/lcars-probe/enrollment.json), aucun code demandé"
  fi
  configuration
  cle_siege
  vendor
  reseau

  say "probe $NOM installée."
  local r
  for r in "${RESTE[@]}"; do
    say "reste à faire : $r"
  done
  if [[ -f "$H/.claude/.credentials.json" ]]; then
    say "login de l'agent : déjà fait — l'agent tourne sous l'unité $AGENT (systemctl status $AGENT)"
  else
    say "reste à faire : le login de l'agent (D13), une fois, dans cette session ssh :"
    say "  sudo -iu $AGENT $AGENT_HOME/.local/bin/claude auth login"
    say "puis : sudo systemctl restart $AGENT"
  fi
}

main "$@"
