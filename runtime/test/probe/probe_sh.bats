#!/usr/bin/env bats
# témoins de probe.sh — l'installation d'une probe d'un seul geste (D14), jusqu'au login du vendor
#
# Le script se joue sous une racine factice ($LCARS_PROBE_ROOT), avec des doublures des commandes
# privilégiées : les portes refusent root, et un témoin n'installe ni paquet ni compte sur la machine
# qui le joue. Le reste est vrai : git (le harnais est cloné d'une forge factice, un dépôt nu qui
# porte probe.sh et probe/ du dépôt), les deux poses du clone, probe_enroll.py contre une doublure du
# deck en HTTP, jq, probe_seat_key.py. Ce que la vraie machine en fait (apt, systemd, sshd, le vendor,
# NetworkManager) est le § 0 et le § 15 de probe/protocole.md.
#
# Les doublures (dans $DOUBLES, en tête du PATH) notent leur argv dans $CALLS :
#   dpkg-query / apt-get   un paquet est installé quand son nom est dans $R/var/lib/dpkg/doublure
#   getent / useradd       lisent et écrivent $R/etc/passwd et $R/etc/group
#   chown / visudo         notent et rendent 0
#   systemctl              tient l'état des unités dans $R/run/systemd (enable, start, is-active…)
#   sudo                   `-u <compte> -H -- …` : joue la commande avec HOME = le home du compte sous $R
#   curl                   rend un installeur du vendor factice, qui pose ~/.local/bin/claude
#   nmcli                  lit $NM (running, active, <uuid>.<champ>) ; l'étape 8 le prend par
#                          LCARS_PROBE_NMCLI
#   jq / python3           notent leur argv, puis jouent les vrais : aucun argv ne doit porter le jeton

load ../support/refute
# la version figée factice de Syncthing (syncthing_factice) : la pose de l'agent le pose, la CI ne
# télécharge rien
load ../support/probe_decor

# la doublure du deck : POST /probe, un code de la table rend son jeton une fois, puis code_used
DECK_PY='
import json, os, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
table_f, journal_f, port_f = sys.argv[1:4]
usages = set()
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        corps = json.loads(self.rfile.read(n) or b"{}")
        with open(journal_f, "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("authorization"),
                                "corps": corps}) + "\n")
        table = json.load(open(table_f))
        code = corps.get("code")
        if code in usages:
            st, rep = 409, {"ok": False, "cause": "code_used", "why": "ce code a deja servi"}
        elif code in table:
            usages.add(code)
            st, rep = 200, dict(table[code], ok=True, name=corps.get("name"))
        else:
            st, rep = 403, {"ok": False, "cause": "unknown_code", "why": "aucun code en cours ne correspond"}
        b = json.dumps(rep).encode()
        self.send_response(st)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
    def log_message(self, *a):
        pass
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(port_f + ".tmp", "w") as f:
    f.write(str(s.server_address[1]))
os.replace(port_f + ".tmp", port_f)
s.serve_forever()
'

setup_file() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  # la forge factice : un dépôt nu dont main porte probe.sh et probe/ de ce dépôt
  local src="$BATS_FILE_TMPDIR/source"
  mkdir -p "$src"
  cp -R "$REPO/probe" "$REPO/probe.sh" "$src/"
  git -C "$src" init -q -b main
  git -C "$src" add -A
  git -C "$src" -c user.name=forge -c user.email=forge@essai commit -q -m "harnais de la forge factice"
  mkdir -p "$BATS_FILE_TMPDIR/forge/fleet"
  git clone -q --bare "$src" "$BATS_FILE_TMPDIR/forge/fleet/lcars-fleet.git"
}

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  PROBE_SH="$REPO/probe.sh"
  T="$BATS_TEST_TMPDIR"
  export R="$T/r" CALLS="$T/calls" NM="$T/nm"
  DOUBLES="$T/doubles"
  C="$R/opt/lcars-probe/lcars-fleet"
  ENR="$R/etc/lcars-probe/enrollment.json"
  AGENT_HOME="$R/home/lcars-agent"
  mkdir -p "$R/etc" "$R/var/lib/dpkg" "$DOUBLES" "$NM"
  : > "$R/etc/passwd"
  : > "$R/etc/group"
  : > "$R/var/lib/dpkg/doublure"
  : > "$CALLS"
  echo "banc-essai" > "$R/etc/hostname"
  os_release ubuntu
  cp -R "$BATS_FILE_TMPDIR/forge" "$T/forge"
  FORGE="file://$T/forge"
  VRAI_PY="$(command -v python3)"
  VRAI_JQ="$(command -v jq)"

  JETON_A="jeton-a-$RANDOM$RANDOM$RANDOM"
  JETON_B="jeton-b-$RANDOM$RANDOM$RANDOM"
  JETON_C="jeton-c-$RANDOM$RANDOM$RANDOM"
  FLEET="fleet-$RANDOM$RANDOM"
  CLE="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEssaiDuSiegePourLesTemoinsDeProbeSh lcars-seat:capitaine@siege"
  cat > "$T/deck.json" <<EOF
{"1234": {"token": "$JETON_A", "fleet": "$FLEET", "seat_key": "$CLE"},
 "5678": {"token": "$JETON_B", "fleet": "$FLEET", "seat_key": "$CLE"},
 "4321": {"token": "$JETON_C", "fleet": "$FLEET"}}
EOF
  : > "$T/deck.log"
  "$VRAI_PY" -c "$DECK_PY" "$T/deck.json" "$T/deck.log" "$T/deck.port" 3>&- &
  DECK_PID=$!
  local n=50
  while [[ ! -s "$T/deck.port" ]] && (( n-- > 0 )); do sleep 0.1; done
  DECK="http://127.0.0.1:$(cat "$T/deck.port")"

  syncthing_factice
  doublures
  nm_systeme
  export PATH="$DOUBLES:$PATH" LCARS_PROBE_ROOT="$R" LCARS_PROBE_NMCLI="$DOUBLES/nmcli"
  for _k in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY; do unset "$_k"; done
}

teardown() {
  [[ -z "${DECK_PID:-}" ]] || kill "$DECK_PID" 2>/dev/null || true
  [[ -z "${DECK_PID:-}" ]] || wait "$DECK_PID" 2>/dev/null || true
  return 0
}

doublures() {
  cat > "$DOUBLES/dpkg-query" <<'EOF'
#!/usr/bin/env bash
p="${*: -1}"
while IFS= read -r l; do [[ "$l" == "$p" ]] && { printf 'installed'; exit 0; }; done < "$LCARS_PROBE_ROOT/var/lib/dpkg/doublure"
echo "dpkg-query: no packages found matching $p" >&2
exit 1
EOF
  cat > "$DOUBLES/apt-get" <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$CALLS"
[[ "${APT_REFUSE:-0}" != 1 ]] || { echo "E: Unable to locate package" >&2; exit 100; }
paquets=0
for a in "$@"; do
  if [[ "$paquets" == 1 ]]; then echo "$a" >> "$LCARS_PROBE_ROOT/var/lib/dpkg/doublure"; fi
  [[ "$a" != install ]] || paquets=1
done
EOF
  cat > "$DOUBLES/getent" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  passwd) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/passwd" ;;
  group) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/group" ;;
  *) exit 2 ;;
esac || exit 2
EOF
  cat > "$DOUBLES/useradd" <<'EOF'
#!/usr/bin/env bash
echo "useradd $*" >> "$CALLS"
home=""; cree=0; nom="${*: -1}"
while [[ $# -gt 0 ]]; do
  case "$1" in --home-dir) home="$2" ;; --create-home) cree=1 ;; esac
  shift
done
id=$(( 1500 + $(wc -l < "$LCARS_PROBE_ROOT/etc/passwd") ))
printf '%s:x:%s:%s::%s:/bin/bash\n' "$nom" "$id" "$id" "$home" >> "$LCARS_PROBE_ROOT/etc/passwd"
printf '%s:x:%s:\n' "$nom" "$id" >> "$LCARS_PROBE_ROOT/etc/group"
[[ "$cree" != 1 ]] || mkdir -p "$LCARS_PROBE_ROOT$home"
EOF
  printf '#!/usr/bin/env bash\necho "chown $*" >> "$CALLS"\n' > "$DOUBLES/chown"
  printf '#!/usr/bin/env bash\necho "visudo $*" >> "$CALLS"\n' > "$DOUBLES/visudo"
  cat > "$DOUBLES/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
st="$LCARS_PROBE_ROOT/run/systemd"
mkdir -p "$st"
verbe="$1"; shift
[[ "${1:-}" != --quiet ]] || shift
case "$verbe" in
  is-enabled) [[ -e "$st/$1.enabled" ]] ;;
  is-active) [[ -e "$st/$1.active" ]] ;;
  enable) for u in "$@"; do : > "$st/$u.enabled"; done ;;
  start|restart) for u in "$@"; do : > "$st/$u.active"; done ;;
  stop) for u in "$@"; do rm -f "$st/$u.active"; done ;;
esac
EOF
  cat > "$DOUBLES/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >> "$CALLS"
u=""
while [[ $# -gt 0 ]]; do
  case "$1" in -u) u="$2"; shift 2 ;; -H) shift ;; --) shift; break ;; *) break ;; esac
done
home="$(getent passwd "$u" | cut -d: -f6)"
[[ -n "$home" ]] || exit 1
HOME="$LCARS_PROBE_ROOT$home" exec "$@"
EOF
  cat > "$DOUBLES/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $* (HOME=$HOME)" >> "$CALLS"
[[ "${VENDOR_REFUSE:-0}" != 1 ]] || { echo "curl: (6) Could not resolve host: claude.ai" >&2; exit 6; }
cat <<'INSTALLEUR'
mkdir -p "$HOME/.local/bin"
printf '#!/bin/sh\necho "2.1.330 (Claude Code)"\n' > "$HOME/.local/bin/claude"
chmod +x "$HOME/.local/bin/claude"
echo "Claude Code installé dans $HOME/.local/bin/claude"
INSTALLEUR
EOF
  cat > "$DOUBLES/nmcli" <<'EOF'
#!/usr/bin/env bash
echo "nmcli $*" >> "$CALLS"
case "$*" in
  "-t -f RUNNING general") [[ -e "$NM/running" ]] || { echo "Error: NetworkManager is not running." >&2; exit 8; }; echo running ;;
  "-t -f UUID,TYPE,NAME connection show --active") cat "$NM/active" ;;
  "-g "*" connection show "*) f="$NM/$5.$2"; [[ -e "$f" ]] || { echo "Error: invalid field '$2'." >&2; exit 2; }; cat "$f" ;;
  *) exit 2 ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho "jq $*" >> "$CALLS"\nexec %q "$@"\n' "$VRAI_JQ" > "$DOUBLES/jq"
  printf '#!/usr/bin/env bash\necho "python3 $*" >> "$CALLS"\nexec %q "$@"\n' "$VRAI_PY" > "$DOUBLES/python3"
  chmod +x "$DOUBLES"/*
}

os_release() {
  case "$1" in
    ubuntu) printf 'PRETTY_NAME="Ubuntu 26.04 LTS"\nID=ubuntu\nVERSION_ID="26.04"\n' > "$R/etc/os-release" ;;
    raspios) printf 'PRETTY_NAME="Debian GNU/Linux 13 (trixie)"\nID=debian\nVERSION_ID="13"\n' > "$R/etc/os-release" ;;
  esac
}

# NetworkManager tient une connexion filaire du système : elle monte sans session
nm_systeme() {
  : > "$NM/running"
  printf 'lo-uuid:loopback:lo\neth-uuid:802-3-ethernet:Wired connection 1\n' > "$NM/active"
  : > "$NM/eth-uuid.connection.permissions"
  echo yes > "$NM/eth-uuid.connection.autoconnect"
}

# l'état de la racine factice, hors du .git du clone (un fetch y réécrit FETCH_HEAD) : chaque chemin,
# son mode, et le contenu de chaque fichier
etat() {
  ( cd "$R" &&
    find . -path ./opt/lcars-probe/lcars-fleet/.git -prune -o -printf '%p %m %y\n' | LC_ALL=C sort &&
    find . -path ./opt/lcars-probe/lcars-fleet/.git -prune -o -type f -exec sha256sum {} + | LC_ALL=C sort )
}

installe() { run bash "$PROBE_SH" --forge "$FORGE" "$@"; }

secret_dehors() {
  printf '%s\n' "$output" | refute_out "$JETON_A|$JETON_B|$JETON_C|$FLEET"
  refute grep -qE "$JETON_A|$JETON_B|$JETON_C" "$CALLS"
}

# ─── le geste de D14, sur une machine neuve ─────────────────────────────────────────────────────────

@test "machine neuve (Ubuntu 26.04) : paquets, sshd, clone sur main, poses, code, configuration, clé, vendor, puis le login à jouer" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  # 1. les paquets de la distribution qui manquent, tous, d'un seul apt
  grep -qx 'apt-get -q -o DPkg::Lock::Timeout=600 update' "$CALLS"
  grep -qx 'apt-get -q -y -o DPkg::Lock::Timeout=600 install tmux jq git python3 sudo avahi-daemon avahi-utils openssh-server' "$CALLS"
  [ "$(grep -c '^apt-get .* install ' "$CALLS")" -eq 1 ]
  # sshd activé et démarré
  grep -qx 'systemctl enable ssh.service' "$CALLS"
  grep -qx 'systemctl start ssh.service' "$CALLS"
  [[ "$output" == *"sshd : démarré"* ]]
  # 2. le clone, sur main de la forge, lisible de tous
  [ "$(git -C "$C" rev-parse HEAD)" = "$(git -C "$T/forge/fleet/lcars-fleet.git" rev-parse refs/heads/main)" ]
  [ "$(git -C "$C" rev-parse --abbrev-ref HEAD)" = main ]
  [ "$(git -C "$C" remote get-url origin)" = "$FORGE/fleet/lcars-fleet.git" ]
  [ "$(stat -c %a "$C" "$C/probe/bin/probe_launch.sh" "$C/probe/agent/system-prompt.md" | tr '\n' ' ')" = "755 755 644 " ]
  # 3. les deux poses du clone : l'unité de l'agent lance le lanceur du clone
  grep -qx "ExecStart=$C/probe/bin/probe_launch.sh essai" "$R/etc/systemd/system/lcars-agent.service"
  grep -qE "^ExecStart=/usr/bin/python3 -I -B $C/probe/superviseur/superviseur.py run essai " "$R/etc/systemd/system/lcars-probe.service"
  # 4. l'échange : une requête au deck, sans Authorization, le nom et le code
  [ "$(wc -l < "$T/deck.log")" -eq 1 ]
  "$VRAI_JQ" -e '.path == "/probe" and .auth == null and .corps == {"name": "essai", "code": "1234"}' "$T/deck.log"
  [ "$(stat -c %a "$ENR")" = 600 ]
  # 5. la configuration du superviseur, tirée de l'enregistrement, 0640 root:lcars-probe
  [ "$(cat "$R/etc/lcars-probe/token")" = "$JETON_A" ]
  [ "$("$VRAI_JQ" -c . "$R/etc/lcars-probe/superviseur.json")" = "{\"deck\":\"$DECK\",\"fleet\":\"$FLEET\"}" ]
  [ "$(stat -c %a "$R/etc/lcars-probe/token" "$R/etc/lcars-probe/superviseur.json" | tr '\n' ' ')" = "640 640 " ]
  grep -qxF "chown root:lcars-probe -- $R/etc/lcars-probe/token" "$CALLS"
  grep -qxF "chown root:lcars-probe -- $R/etc/lcars-probe/superviseur.json" "$CALLS"
  [ -z "$(find "$R/etc/lcars-probe" -name '*.new')" ]
  grep -qx 'systemctl restart lcars-probe.service' "$CALLS"
  # 6. la clé du siège, derrière la commande forcée
  [ "$(grep -c ' lcars-seat-key$' "$AGENT_HOME/.ssh/authorized_keys")" -eq 1 ]
  grep -qF 'AAAAC3NzaC1lZDI1NTE5AAAAIEssaiDuSiegePourLesTemoinsDeProbeSh lcars-seat-key' "$AGENT_HOME/.ssh/authorized_keys"
  # 7. le CLI du vendor, par son installeur officiel, sous le compte de l'agent
  grep -qxF "sudo -u lcars-agent -H -- bash -c set -euo pipefail; cd; curl -fsSL -- \"\$1\" | bash probe-vendor https://claude.ai/install.sh" "$CALLS"
  grep -qxF "curl -fsSL -- https://claude.ai/install.sh (HOME=$AGENT_HOME)" "$CALLS"
  [ -x "$AGENT_HOME/.local/bin/claude" ]
  # la fin : la commande du login à jouer, puis la relance
  [[ "$output" == *"réseau : la connexion « Wired connection 1 » (802-3-ethernet) monte au démarrage, sans session"* ]]
  [ "$(printf '%s\n' "$output" | tail -n 3)" = "$(printf '%s\n' \
    "probe.sh: reste à faire : le login de l'agent (D13), une fois, dans cette session ssh :" \
    "probe.sh:   sudo -iu lcars-agent /home/lcars-agent/.local/bin/claude auth login" \
    "probe.sh: puis : sudo systemctl restart lcars-agent")" ]
  # ni le jeton ni la fleet à l'écran, ni le jeton dans un argv
  secret_dehors
}

@test "machine neuve (Raspberry Pi OS) : le même chemin, le nom par défaut tiré du nom d'hôte" {
  os_release raspios
  echo "Pi-Banc.local" > "$R/etc/hostname"
  installe 1234 "$DECK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"machine : Debian GNU/Linux 13 (trixie)"* ]]
  [[ "$output" == *"probe.sh: probe pi-banc"* ]]
  "$VRAI_JQ" -e '.corps.name == "pi-banc"' "$T/deck.log"
  grep -qx "ExecStart=$C/probe/bin/probe_launch.sh pi-banc" "$R/etc/systemd/system/lcars-agent.service"
  grep -qx 'apt-get -q -y -o DPkg::Lock::Timeout=600 install tmux jq git python3 sudo avahi-daemon avahi-utils openssh-server' "$CALLS"
  [ "$(cat "$R/etc/lcars-probe/token")" = "$JETON_A" ]
  [ -x "$AGENT_HOME/.local/bin/claude" ]
}

# un Syncthing factice qui suffit au `tenir` : generate (une configuration vide, un certificat),
# device-id (un ID), serve (qui sort aussitôt : le `tenir` sort avec lui, l'unité le relancerait)
ST_TENABLE='#!/bin/sh
c="$1"; h=""
while [ $# -gt 0 ]; do [ "$1" = --home ] && h="$2"; shift; done
case "$c" in
  generate) mkdir -p "$h" && echo "<configuration version=\"37\"></configuration>" > "$h/config.xml" && echo cert > "$h/cert.pem" ;;
  device-id) echo MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD ;;
  serve) exit 0 ;;
  *) exit 2 ;;
esac
'

@test "machine neuve : le Syncthing démarré écrit appareil.json dans l'échange, déjà à ses droits — sans geste de secours (#583)" {
  printf '%s' "$ST_TENABLE" > "$T/syncthing-tenable"
  # l'unité lcars-syncthing démarrée (start, restart), la doublure joue son `tenir` comme systemd le
  # lancerait, sous le HOME de l'agent, sur le binaire posé remplacé par celui qui suffit au `tenir` :
  # une passe, Syncthing sortant aussitôt
  mv "$DOUBLES/systemctl" "$DOUBLES/systemctl-etat"
  cat > "$DOUBLES/systemctl" <<EOF
#!/usr/bin/env bash
"$DOUBLES/systemctl-etat" "\$@"
[[ "\$1" == start || "\$1" == restart ]] && [[ " \$* " == *" lcars-syncthing.service "* ]] || exit 0
echo "tenir : l'échange \$(stat -c %a "$R/var/lib/lcars-probe/syncthing" 2>/dev/null || echo absent)" >> "$T/tenir.log"
install -m 0755 "$T/syncthing-tenable" "$R/opt/lcars-probe/syncthing/v9.9.9/syncthing"
HOME="$AGENT_HOME" "$VRAI_PY" -I -B "$C/probe/bin/probe_syncthing.py" tenir essai "$R/opt/lcars-probe/syncthing" --journal "$T/tenir.log" || true
EOF
  chmod +x "$DOUBLES/systemctl"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  cat "$T/tenir.log"
  # l'échange posé à ses droits (2770 lcars-probe:lcars-agent) AVANT que Syncthing ne démarre
  echange="$R/var/lib/lcars-probe/syncthing"
  [ "$(stat -c %a "$echange")" = 2770 ]
  n_chown="$(grep -nxF "chown lcars-probe:lcars-agent -- $echange" "$CALLS" | head -n 1 | cut -d: -f1)"
  n_start="$(grep -nE '^systemctl (start|restart) lcars-syncthing.service$' "$CALLS" | head -n 1 | cut -d: -f1)"
  [ -n "$n_chown" ]
  [ -n "$n_start" ]
  [ "$n_chown" -lt "$n_start" ]
  # le `tenir` l'a écrit, dès sa première écriture : appareil.json dit cet appareil
  "$VRAI_JQ" -e '.appareil == "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD" and .nom == "probe-essai"' "$echange/appareil.json"
  [ "$(stat -c %a "$echange/appareil.json")" = 644 ]
  refute grep -q 'appareil.json non écrit' "$T/tenir.log"
  refute grep -q 'tenir : l.échange absent' "$T/tenir.log"
}

@test "le clone de root est lisible par git sous un autre compte : safe.directory dans /etc/gitconfig" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  # git croit le dépôt à un autre propriétaire : sans la déclaration, « dubious ownership »
  run env GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git -C "$C" rev-parse HEAD
  [ "$status" -ne 0 ]
  [[ "$output" == *"dubious ownership"* ]]
  run env GIT_CONFIG_SYSTEM="$R/etc/gitconfig" GIT_CONFIG_GLOBAL=/dev/null GIT_TEST_ASSUME_DIFFERENT_OWNER=1 git -C "$C" rev-parse HEAD
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$C" rev-parse HEAD)" ]
  [ "$(git config --file "$R/etc/gitconfig" --get-all safe.directory)" = "$C" ]
}

@test "paquets : seuls ceux qui manquent sont installés ; sshd déjà actif par sa socket n'est pas touché" {
  printf '%s\n' tmux git python3 sudo openssh-server > "$R/var/lib/dpkg/doublure"
  mkdir -p "$R/run/systemd"
  : > "$R/run/systemd/ssh.socket.enabled"
  : > "$R/run/systemd/ssh.socket.active"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  grep -qx 'apt-get -q -y -o DPkg::Lock::Timeout=600 install jq avahi-daemon avahi-utils' "$CALLS"
  refute grep -q '^systemctl \(enable\|start\) ssh' "$CALLS"
  [[ "$output" == *"sshd : activé au démarrage"* && "$output" == *"sshd : actif"* ]]
}

@test "paquets : un apt en échec arrête tout avant le clone" {
  export APT_REFUSE=1
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"ÉCHEC — apt-get update a échoué"* ]]
  [ ! -e "$C" ]
  [ ! -s "$T/deck.log" ]
}

# ─── le rejeu ─────────────────────────────────────────────────────────────────────────────────────

@test "rejeu sans code sur une probe installée : même état, aucun paquet, aucun code, rien relancé" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  # l'agent logué tourne, comme après le login
  mkdir -p "$AGENT_HOME/.claude"
  echo '{"claudeAiOauth":{"accessToken":"factice"}}' > "$AGENT_HOME/.claude/.credentials.json"
  premier="$(etat)"
  tete="$(git -C "$C" rev-parse HEAD)"
  : > "$CALLS"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  [ "$(git -C "$C" rev-parse HEAD)" = "$tete" ]
  # aucun paquet, aucun compte, aucune requête au deck, aucun vendor
  refute grep -q '^apt-get ' "$CALLS"
  refute grep -q '^useradd ' "$CALLS"
  refute grep -q '^curl ' "$CALLS"
  [ "$(wc -l < "$T/deck.log")" -eq 1 ]
  # rien relancé, rien arrêté : ni l'agent, ni le superviseur
  refute grep -qE '^systemctl (restart|stop|reload) ' "$CALLS"
  printf '%s\n' "$output" | refute_out '^probe(_superviseur)?_pose: posé : '
  [[ "$output" == *"inscription : déjà faite"* ]]
  [[ "$output" == *"configuration du superviseur : déjà là (non touchée)"* ]]
  [[ "$output" == *"harnais : déjà à jour"* ]]
  [[ "$output" == *"clé du siège déjà posée"* ]]
  [[ "$output" == *"CLI du vendor : déjà là"* ]]
  [[ "$output" == *"login de l'agent : déjà fait"* ]]
  [ "$(grep -c '^lcars-agent:' "$R/etc/passwd")" -eq 1 ]
  [ "$(grep -c '^lcars-probe:' "$R/etc/passwd")" -eq 1 ]
  [ "$(git config --file "$R/etc/gitconfig" --get-all safe.directory | wc -l)" -eq 1 ]
  secret_dehors
}

@test "rejeu : le harnais suit main de la forge, et l'agent qui tourne n'est pas relancé" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  avant="$(git -C "$C" rev-parse --short=12 HEAD)"
  local w="$T/travail"
  git clone -q "$T/forge/fleet/lcars-fleet.git" "$w"
  echo "une ligne de plus" >> "$w/probe/agent/system-prompt.md"
  git -C "$w" -c user.name=forge -c user.email=forge@essai commit -q -am "le prompt avance"
  git -C "$w" push -q origin main
  apres="$(git -C "$w" rev-parse --short=12 HEAD)"
  : > "$CALLS"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [[ "$output" == *"harnais : $avant → $apres (main)"* ]]
  [[ "$output" == *"posé : /home/lcars-agent/.lcars/system-prompt.md"* ]]
  cmp "$w/probe/agent/system-prompt.md" "$AGENT_HOME/.lcars/system-prompt.md"
  refute grep -qE '^systemctl (restart|stop) lcars-agent' "$CALLS"
}

@test "rejeu avec un nouveau code : le jeton est remplacé, le superviseur relancé, l'agent jamais" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run bash "$PROBE_SH" 5678
  [ "$status" -eq 0 ]
  [ "$(cat "$R/etc/lcars-probe/token")" = "$JETON_B" ]
  [ "$(stat -c %a "$R/etc/lcars-probe/token")" = 640 ]
  # le deck et le nom de l'enregistrement en place
  "$VRAI_JQ" -se --arg d "$DECK" '.[1].corps == {"name": "essai", "code": "5678"}' "$T/deck.log"
  [ "$("$VRAI_JQ" -r .deck "$R/etc/lcars-probe/superviseur.json")" = "$DECK" ]
  grep -qx 'systemctl restart lcars-probe.service' "$CALLS"
  refute grep -qE '^systemctl (restart|stop) lcars-agent' "$CALLS"
  refute grep -q '^apt-get ' "$CALLS"
  [[ "$output" == *"configuration du superviseur : posée depuis l'enregistrement"* ]]
  secret_dehors
}

@test "rejeu de la ligne déjà collée : le code consommé est refusé (code_used), sortie 3, la probe telle qu'elle était" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  premier="$(etat)"
  : > "$CALLS"
  installe 1234 "$DECK" essai
  [ "$status" -eq 3 ]
  [[ "$output" == *"code_used"* ]]
  [[ "$output" == *"le deck refuse le code 1234"* ]]
  [ "$(etat)" = "$premier" ]
  refute grep -q '^systemctl restart' "$CALLS"
  secret_dehors
}

# ─── un code refusé, un deck injoignable ───────────────────────────────────────────────────────────

@test "code refusé sur une machine neuve : la cause du deck, sortie 3, aucune configuration tirée, pas de vendor" {
  installe 9999 "$DECK" essai
  [ "$status" -eq 3 ]
  [[ "$output" == *"refuse par le deck (HTTP 403) — unknown_code"* ]]
  [[ "$output" == *"Redemande un code sur le siège (lcars probe enroll)"* ]]
  [ ! -e "$ENR" ]
  [ ! -e "$R/etc/lcars-probe/token" ]
  # la configuration reste celle de la pose, vide : le superviseur dit « configuration incomplète »
  [ "$(cat "$R/etc/lcars-probe/superviseur.json")" = '{"deck": "", "fleet": ""}' ]
  [ -z "$(find "$R/etc/lcars-probe" -name '*.new' -o -name '.enrollment-*')" ]
  refute grep -q '^curl ' "$CALLS"
  [ ! -e "$AGENT_HOME/.ssh" ]
  refute grep -q 'systemctl restart lcars-probe' <(sed -n '/probe_enroll/,$p' "$CALLS")
}

@test "code refusé sur une probe inscrite : le jeton et la configuration en place ne sont pas touchés" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  avant="$(sha256sum "$ENR" "$R/etc/lcars-probe/token" "$R/etc/lcars-probe/superviseur.json")"
  run bash "$PROBE_SH" 9999
  [ "$status" -eq 3 ]
  [[ "$output" == *"unknown_code"* ]]
  [ "$(sha256sum "$ENR" "$R/etc/lcars-probe/token" "$R/etc/lcars-probe/superviseur.json")" = "$avant" ]
  [ -z "$(find "$R/etc/lcars-probe" -name '*.new' -o -name '.enrollment-*')" ]
}

@test "deck injoignable : sortie 4, il le dit, rien n'est tiré" {
  port="$("$VRAI_PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  installe 1234 "http://127.0.0.1:$port" essai
  [ "$status" -eq 4 ]
  [[ "$output" == *"ne repond pas"* ]]
  [[ "$output" == *"le deck http://127.0.0.1:$port ne répond pas"* ]]
  [ ! -e "$ENR" ]
  [ ! -e "$R/etc/lcars-probe/token" ]
  refute grep -q '^curl ' "$CALLS"
}

@test "un enregistrement sans clé du siège : le script le dit et le redit à la fin, et l'installation va au bout" {
  installe 4321 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠ clé du siège : l'enregistrement n'en porte pas"* ]]
  [[ "$output" == *"reste à faire : clé du siège : l'enregistrement n'en porte pas"* ]]
  [ ! -e "$AGENT_HOME/.ssh/authorized_keys" ]
  [ "$(cat "$R/etc/lcars-probe/token")" = "$JETON_C" ]
  [ -x "$AGENT_HOME/.local/bin/claude" ]
}

@test "l'installeur du vendor en échec : sortie 1, il le dit ; rejoué, il installe, sans redemander de code" {
  export VENDOR_REFUSE=1
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"l'installeur du vendor a échoué"* ]]
  unset VENDOR_REFUSE
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [ -x "$AGENT_HOME/.local/bin/claude" ]
  [ "$(wc -l < "$T/deck.log")" -eq 1 ]
}

# ─── l'usage ──────────────────────────────────────────────────────────────────────────────────────

@test "usage : sans code sur une machine jamais inscrite, ou des arguments hors règle — refusés avant tout geste" {
  for args in "" "123" "12a4 $DECK" "1234 siege:10000" "1234 $DECK Essai" "1234 $DECK a_b" "--inconnue 1234" "1234" "1 2 3 4"; do
    : > "$CALLS"
    # shellcheck disable=SC2086 # les arguments sont découpés exprès
    run bash "$PROBE_SH" $args
    [ "$status" -eq 2 ] || { echo "« $args » : sortie $status" >&2; return 1; }
    [ ! -s "$CALLS" ]
  done
  [ ! -e "$C" ]
  [ ! -s "$T/deck.log" ]
}

@test "refus : ni root ni racine factice ; ou une machine qui n'est ni Linux ni un Mac" {
  [ "$(id -u)" -ne 0 ]
  LCARS_PROBE_ROOT="" run bash "$PROBE_SH" --forge "$FORGE" 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"en root"* ]]
  # Darwin a sa branche (probe_sh_macos.bats) : le refus est celui d'un autre système
  printf '#!/usr/bin/env bash\necho FreeBSD\n' > "$DOUBLES/uname"
  chmod +x "$DOUBLES/uname"
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"probe Linux (apt) ou macOS (brew) ; « FreeBSD » n'est ni l'un ni l'autre"* ]]
  [ ! -s "$CALLS" ]
  [ ! -e "$C" ]
}

# ─── le réseau sans session ───────────────────────────────────────────────────────────────────────

@test "réseau : une connexion de la session d'un humain, sans montée automatique, au mot de passe gardé par la session — dite, avec le geste" {
  printf 'wifi-uuid:802-11-wireless:Box\\:Salon\n' > "$NM/active"
  echo 'user\:bob' > "$NM/wifi-uuid.connection.permissions"
  echo no > "$NM/wifi-uuid.connection.autoconnect"
  echo '1 (agent-owned)' > "$NM/wifi-uuid.802-11-wireless-security.psk-flags"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠ réseau : la connexion « Box:Salon » ne monte qu'avec la session de user:bob — pour tous : sudo nmcli connection modify wifi-uuid connection.permissions ''"* ]]
  [[ "$output" == *"⚠ réseau : la connexion « Box:Salon » ne monte pas d'elle-même au démarrage — sudo nmcli connection modify wifi-uuid connection.autoconnect yes"* ]]
  [[ "$output" == *"psk-flags 1"*"sudo nmcli connection modify wifi-uuid 802-11-wireless-security.psk-flags 0"* ]]
  [ "$(printf '%s\n' "$output" | grep -c '^probe.sh: reste à faire : réseau : ')" -eq 3 ]
  printf '%s\n' "$output" | refute_out 'Box:Salon.*monte au démarrage, sans session'
}

@test "réseau : un Wi-Fi du système, au mot de passe gardé par le système, monte sans session" {
  printf 'wifi-uuid:wifi:Box\n' > "$NM/active"
  : > "$NM/wifi-uuid.connection.permissions"
  echo yes > "$NM/wifi-uuid.connection.autoconnect"
  echo '0 (none)' > "$NM/wifi-uuid.802-11-wireless-security.psk-flags"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"réseau : la connexion « Box » (wifi) monte au démarrage, sans session"* ]]
  printf '%s\n' "$output" | refute_out '⚠ réseau'
}

@test "réseau : sans NetworkManager (Ubuntu Server : netplan et systemd-networkd), la configuration du système suffit" {
  rm -f "$NM/running"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"réseau : pas de NetworkManager actif"* ]]
  export LCARS_PROBE_NMCLI="$T/nmcli-absent"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [[ "$output" == *"réseau : pas de NetworkManager actif"* ]]
  printf '%s\n' "$output" | refute_out '⚠ réseau'
}

# ─── les outils de base d'Ubuntu 26.04 ────────────────────────────────────────────────────────────

# outils_2604 <script> — rend 1, la ligne nommée, si le script appelle `install` depuis /dev/stdin
# (uutils coreutils 0.10.0 échoue vers une destination existante), ou grep avec une option hors de
# celles que #312 a retenues sous ugrep 7.8.4 (-c, -e, -F, -f, -q ; ni -o ni intervalle {m,n})
outils_2604() {
  "$VRAI_PY" - "$1" <<'PY'
import re, sys
mauvais = []
for n, ligne in enumerate(open(sys.argv[1], encoding="utf-8"), 1):
    code = ligne.split(" #", 1)[0] if not ligne.lstrip().startswith("#") else ""
    if "/dev/stdin" in code:
        mauvais.append("%d: /dev/stdin : %s" % (n, ligne.strip()))
    for m in re.finditer(r"(?<![\w.-])grep((?:\s+-\S+(?:\s+(?!-)\S+)?)*)", code):
        for opt in re.findall(r"(?:^|\s)(-\S+)", m.group(1)):
            if opt.startswith("--") or set(opt[1:]) - set("ceFfq"):
                mauvais.append("%d: grep %s : %s" % (n, opt, ligne.strip()))
        if re.search(r"\{[0-9]*,[0-9]*\\?\}|\{[0-9]+\\?\}", code[m.start():]):
            mauvais.append("%d: intervalle {m,n} : %s" % (n, ligne.strip()))
for m in mauvais:
    print(m)
sys.exit(1 if mauvais else 0)
PY
}

@test "outils d'Ubuntu 26.04 : probe.sh n'appelle ni install depuis /dev/stdin, ni grep hors de -c -e -F -f -q" {
  run outils_2604 "$PROBE_SH"
  [ "$status" -eq 0 ] || { echo "$output" >&2; return 1; }
  # le vérificateur mord : chaque mutant de probe.sh est refusé, en nommant sa ligne
  for mutant in 'install -m 0640 /dev/stdin "$d/token"' 'n="$(grep -o x "$f")"' 'grep -qE "^a" "$f"' \
    'grep -c "[0-9]\{40,\}" "$f"' 'grep --count x "$f"' 'jq -r .token "$ENR" | install -m 0640 /dev/stdin "$R/etc/lcars-probe/token"'; do
    { cat "$PROBE_SH"; printf '%s\n' "$mutant"; } > "$T/mutant.sh"
    run outils_2604 "$T/mutant.sh"
    [ "$status" -eq 1 ] || { echo "mutant non vu : $mutant" >&2; return 1; }
    [[ "$output" == "$(( $(wc -l < "$PROBE_SH") + 1 )): "* ]]
  done
  # et laisse passer ce que #312 a retenu
  { cat "$PROBE_SH"; printf '%s\n' 'grep -c -e a -e b "$f"' 'sudo grep -cF -f "$t" "$f"' 'grep -q x "$f"'; } > "$T/permis.sh"
  run outils_2604 "$T/permis.sh"
  [ "$status" -eq 0 ]
}
