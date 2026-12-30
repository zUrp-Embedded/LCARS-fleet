#!/usr/bin/env bats
# témoins de probe.sh sur macOS — le même geste que sous Linux, sur un Mac factice, sous le compte actif
#
# Le Mac est celui des témoins de l'agent (support/probe_decor, « macOS factice ») : `uname -s` rend
# Darwin, sudo, launchctl et plutil ont leurs doublures, et le compte a son home sous la racine factice
# — un nom de compte tiré au hasard à chaque témoin : rien n'est écrit en dur pour un utilisateur.
# Le reste est vrai : git (le harnais est cloné d'une forge factice, un dépôt nu qui porte probe.sh et
# probe/ du dépôt), les deux poses du clone, en branche Darwin, probe_enroll.py contre une doublure du
# deck en HTTP, jq. Ce que la vraie machine en fait (brew, launchd, le trousseau, le vendor) est le
# § 18 de probe/protocole.md.
#
# Les doublures de plus que celles du décor (dans $DOUBLES, ou sous le brew factice) notent leur argv
# dans $CALLS :
#   <brew>/bin/brew   --prefix rend le préfixe factice ; install <formule>… y pose chaque formule (les
#                     vrais bash, tmux, flock, jq), BREW_REFUSE=1 le fait échouer. Le bash posé note
#                     chaque appel (« brew-bash … ») : la suite de probe.sh doit passer par lui
#   jq                le jq de macOS (LCARS_PROBE_JQ_MACOS), qui joue le vrai : aucun argv ne doit
#                     porter le jeton ; python3 de même
#   curl              rend un installeur du vendor factice, qui pose ~/.local/bin/claude ; son
#                     `auth status` rend loggedIn: true quand <home du compte>/.login-temoin existe — le
#                     login du compte, sous son HOME, que l'agent partage
#   sw_vers           rend une version de macOS
#   nmcli, apt-get, dpkg-query, systemctl, useradd   notent leur appel : aucun ne doit l'être

load ../support/refute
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
  PROBE_SH="$PROBE_REPO/probe.sh"
  T="$BATS_TEST_TMPDIR"
  VRAI_PY="$(command -v python3)"
  VRAI_JQ="$(command -v jq)"
  VRAI_BASH="$(command -v bash)"
  probe_doubles
  probe_mac_doubles
  # le compte actif : un nom tiré au hasard, son home sous la racine factice
  COMPTE_HOME="$R/Users/compte$RANDOM$RANDOM"
  mkdir -p "$COMPTE_HOME"
  export HOME="$COMPTE_HOME"
  printf '## sudoers de macOS\n#includedir /private/etc/sudoers.d\n' > "$R/etc/sudoers"
  BREW="$R/brew-$RANDOM"
  mkdir -p "$BREW/bin"
  export LCARS_PROBE_BREW="$BREW" LCARS_PROBE_JQ_MACOS="$DOUBLES/jq"
  C="$COMPTE_HOME/.lcars-probe/lcars-fleet"
  E="$COMPTE_HOME/.lcars-probe"
  ENR="$E/etc/enrollment.json"
  # le HOME de l'agent : celui du compte (décision du capitaine, 2026-11-29)
  AGENT_DIR="$COMPTE_HOME"
  PLIST="$COMPTE_HOME/Library/LaunchAgents/lcars-agent.plist"
  PLIST_SV="$COMPTE_HOME/Library/LaunchAgents/lcars-probe.plist"
  JOB_SV="gui/$(id -u)/lcars-probe"
  JOB="gui/$(id -u)/lcars-agent"
  cp -R "$BATS_FILE_TMPDIR/forge" "$T/forge"
  FORGE="file://$T/forge"

  JETON_A="jeton-a-$RANDOM$RANDOM$RANDOM"
  JETON_B="jeton-b-$RANDOM$RANDOM$RANDOM"
  FLEET="fleet-$RANDOM$RANDOM"
  CLE="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEssaiDuSiegePourLesTemoinsDeProbeSh lcars-seat:capitaine@siege"
  cat > "$T/deck.json" <<EOF
{"1234": {"token": "$JETON_A", "fleet": "$FLEET", "seat_key": "$CLE"},
 "5678": {"token": "$JETON_B", "fleet": "$FLEET", "seat_key": "$CLE"}}
EOF
  : > "$T/deck.log"
  "$VRAI_PY" -c "$DECK_PY" "$T/deck.json" "$T/deck.log" "$T/deck.port" 3>&- &
  DECK_PID=$!
  local n=50
  while [[ ! -s "$T/deck.port" ]] && (( n-- > 0 )); do sleep 0.1; done
  DECK="http://127.0.0.1:$(cat "$T/deck.port")"

  doublures_mac
  for _k in http_proxy HTTP_PROXY https_proxy HTTPS_PROXY all_proxy ALL_PROXY LCARS_PROBE_MAC_SUITE LCARS_JQ_BIN; do unset "$_k"; done
}

teardown() {
  [[ -z "${DECK_PID:-}" ]] || kill "$DECK_PID" 2>/dev/null || true
  [[ -z "${DECK_PID:-}" ]] || wait "$DECK_PID" 2>/dev/null || true
  return 0
}

doublures_mac() {
  cat > "$BREW/bin/brew" <<D
#!$VRAI_BASH
echo "brew \$*" >> "$CALLS"
case "\$1" in
  --prefix) echo "$BREW" ;;
  install)
    [[ "\${BREW_REFUSE:-0}" != 1 ]] || { echo "Error: No formulae found" >&2; exit 1; }
    shift
    for f in "\$@"; do
      case "\$f" in
        bash) printf '#!%s\necho "brew-bash \$*" >> "%s"\nexec %s "\$@"\n' "$VRAI_BASH" "$CALLS" "$VRAI_BASH" > "$BREW/bin/bash"
              chmod +x "$BREW/bin/bash" ;;
        jq) ln -sf "$VRAI_JQ" "$BREW/bin/jq" ;;
        *) ln -sf "\$(command -v "\$f")" "$BREW/bin/\$f" ;;
      esac
    done ;;
  *) exit 1 ;;
esac
D
  chmod +x "$BREW/bin/brew"
  cat > "$DOUBLES/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $* (HOME=$HOME)" >> "$CALLS"
cat <<'INSTALLEUR'
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/claude" <<'CLAUDE'
#!/bin/sh
if [ "$1 $2" = "auth status" ]; then
  if [ -e "$HOME/.login-temoin" ]; then echo '{"loggedIn": true}'; exit 0; fi
  echo '{"loggedIn": false}'; exit 1
fi
echo "2.1.330 (Claude Code)"
CLAUDE
chmod +x "$HOME/.local/bin/claude"
echo "Claude Code installé dans $HOME/.local/bin/claude"
INSTALLEUR
EOF
  printf '#!/usr/bin/env bash\necho 26.1\n' > "$DOUBLES/sw_vers"
  for c in nmcli apt-get dpkg-query systemctl useradd; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\nexit 1\n' "$c" > "$DOUBLES/$c"
  done
  printf '#!/usr/bin/env bash\necho "jq $*" >> "$CALLS"\nexec %q "$@"\n' "$VRAI_JQ" > "$DOUBLES/jq"
  printf '#!/usr/bin/env bash\necho "python3 $*" >> "$CALLS"\nexec %q "$@"\n' "$VRAI_PY" > "$DOUBLES/python3"
  chmod +x "$DOUBLES"/*
}

# une valeur d'un plist posé, lue par plistlib
plist() {
  "$VRAI_PY" -c 'import json, plistlib, sys; p = plistlib.load(open(sys.argv[1], "rb")); print(json.dumps(eval(sys.argv[2])))' "$1" "$2"
}

# l'état du Mac factice, hors du .git du clone (un fetch y réécrit FETCH_HEAD) et de l'état de la
# doublure de launchd : chaque chemin, son mode, et le contenu de chaque fichier
etat() {
  local g="./${C#"$R/"}/.git"
  ( cd "$R" &&
    find . -path "$g" -prune -o -path ./launchd -prune -o -printf '%p %m %y\n' | LC_ALL=C sort &&
    find . -path "$g" -prune -o -path ./launchd -prune -o -type f -exec sha256sum {} + | LC_ALL=C sort )
}

installe() { run bash "$PROBE_SH" --forge "$FORGE" "$@"; }

# la ligne que la pose doit écrire pour la clé du siège $CLE : l'attache du tmux de l'agent seulement
entree_siege() {
  printf '%s\n' "restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty,command=\"exec $BREW/bin/tmux -u -S $AGENT_DIR/.lcars/run/tmux.sock attach-session -t '=lcars-agent'\" $(cut -d' ' -f1-2 <<<"$CLE") lcars-seat-key"
}

secret_dehors() {
  printf '%s\n' "$output" | refute_out "$JETON_A|$JETON_B|$FLEET"
  refute grep -qE "$JETON_A|$JETON_B" "$CALLS"
}

# ─── le geste, sur un Mac neuf ────────────────────────────────────────────────────────────────────

@test "Mac neuf : brew, clone hors TCC, les deux poses, code, configuration, vendor, puis le login à jouer — sans sudo, sans rien de Linux" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"machine : macOS 26.1"*"compte $(id -un)"* ]]
  # 1. les formules qui manquent, d'un seul brew install ; jq, celui de macOS
  [ "$(grep '^brew install' "$CALLS")" = "brew install bash tmux flock" ]
  [[ "$output" == *"jq : $DOUBLES/jq, celui de macOS"* ]]
  # 2. le clone sur main de la forge, sous le home, au compte : pas de safe.directory
  [ "$(git -C "$C" rev-parse HEAD)" = "$(git -C "$T/forge/fleet/lcars-fleet.git" rev-parse refs/heads/main)" ]
  [ "$(git -C "$C" rev-parse --abbrev-ref HEAD)" = main ]
  [ "$(git -C "$C" remote get-url origin)" = "$FORGE/fleet/lcars-fleet.git" ]
  [ ! -e "$R/etc/gitconfig" ]
  # la suite jouée par le bash de brew, depuis le clone, la ligne reprise telle quelle
  grep -qxF "brew-bash $C/probe.sh --forge $FORGE 1234 $DECK essai" "$CALLS"
  # 3. la pose de l'agent : son sudoers, ses fichiers, son LaunchAgent, chargé — celui du clone, qui
  # nomme le bash et le jq retenus
  [ "$(cat "$R/etc/sudoers.d/lcars-agent")" = "$(id -un) ALL=(ALL) NOPASSWD: ALL" ]
  cmp "$C/probe/agent/system-prompt-macos.md" "$AGENT_DIR/.lcars/system-prompt.md"
  cmp "$C/probe/agent/mcp-fleet.json" "$AGENT_DIR/.mcp-fleet.json"
  [ "$(plist "$PLIST" 'p["ProgramArguments"]')" = "[\"$BREW/bin/bash\", \"$C/probe/bin/probe_launch.sh\", \"essai\"]" ]
  [ "$(plist "$PLIST" 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$DOUBLES/jq\"" ]
  grep -qxF "launchctl bootstrap $(dirname "$JOB") $PLIST" "$CALLS"
  # la pose du superviseur : son état et les outils de l'agent sous ~/.lcars-probe, son LaunchAgent
  for d in mesure courrier outils miroirs environnements log; do [ -d "$E/$d" ]; done
  [ -s "$C/probe/superviseur/probe_update.sh" ]
  [ "$(plist "$PLIST_SV" 'p["ProgramArguments"][3]')" = "\"$C/probe/superviseur/superviseur.py\"" ]
  [ "$(plist "$PLIST_SV" 'p["EnvironmentVariables"]["PATH"].split(":")[0]')" = "\"$BREW/bin\"" ]
  grep -qxF "launchctl bootstrap $(dirname "$JOB_SV") $PLIST_SV" "$CALLS"
  # 4. l'échange : une requête au deck, sans Authorization, le nom et le code
  [ "$(wc -l < "$T/deck.log")" -eq 1 ]
  "$VRAI_JQ" -e '.path == "/probe" and .auth == null and .corps == {"name": "essai", "code": "1234"}' "$T/deck.log"
  [ "$(stat -c %a "$ENR")" = 600 ]
  # 5. la configuration du superviseur, tirée de l'enregistrement, au compte, 0600 sous etc/ 0700 ;
  # le superviseur relancé par launchd
  [ "$(cat "$E/etc/token")" = "$JETON_A" ]
  [ "$("$VRAI_JQ" -c . "$E/etc/superviseur.json")" = "{\"deck\":\"$DECK\",\"fleet\":\"$FLEET\"}" ]
  [ "$(stat -c %a "$E/etc" "$E/etc/token" "$E/etc/superviseur.json" | tr '\n' ' ')" = "700 600 600 " ]
  [ -z "$(find "$E/etc" -name '*.new')" ]
  grep -qxF "launchctl kickstart -k $JOB_SV" "$CALLS"
  # 6. la clé du siège, sans sudo, dans l'authorized_keys du compte, derrière la seule attache du tmux
  # de l'agent, par le tmux de brew ; la Session à distance jamais ouverte (aucune clé d'hôte) : dit
  grep -qxF "python3 -I -B $C/probe/bin/probe_seat_key.py --macos $COMPTE_HOME $BREW/bin/tmux --enrollment $ENR" "$CALLS"
  [ "$(find "$R" -name authorized_keys)" = "$COMPTE_HOME/.ssh/authorized_keys" ]
  [ "$(cat "$COMPTE_HOME/.ssh/authorized_keys")" = "$(entree_siege)" ]
  [ "$(stat -c %a "$COMPTE_HOME/.ssh" "$COMPTE_HOME/.ssh/authorized_keys" | tr '\n' ' ')" = "700 600 " ]
  [[ "$output" == *"reste à faire : terminal du deck : la Session à distance (Remote Login) de macOS n'a jamais été ouverte ($R/etc/ssh/ssh_host_ed25519_key.pub absente)"* ]]
  # 7. le CLI du vendor du compte, par l'installeur officiel, sans sudo
  grep -qxF "curl -fsSL -- https://claude.ai/install.sh (HOME=$COMPTE_HOME)" "$CALLS"
  [ -x "$COMPTE_HOME/.local/bin/claude" ]
  # 8. sauté, et dit ; à sa place, l'accès « Réseau local » du bash de brew : un ls-remote de la forge
  # joué par ce bash dans un job d'une seule fois, chargé dans gui/<uid> comme l'update, puis retiré
  [[ "$output" == *"réseau : pas de vérification nmcli sur macOS"* ]]
  grep -qxE "launchctl bootstrap $(dirname "$JOB") .+/lcars-reseau-local\.plist" "$CALLS"
  grep -qxF "launchctl bootout $(dirname "$JOB")/lcars-reseau-local" "$CALLS"
  grep -qE "^brew-bash -c git -C \"\\\$1\" ls-remote .* lcars-reseau-local $C " "$CALLS"
  [ ! -e "$R/launchd/lcars-reseau-local" ]
  [[ "$output" == *"probe.sh: réseau local : le bash de la probe ($BREW/bin/bash), lancé par launchd comme l'update, joint la forge"* ]]
  printf '%s\n' "$output" | refute_out 'Réseau local →'
  # rien de Linux, et sudo pour le seul sudoers de l'agent
  refute grep -qE '^(nmcli|apt-get|dpkg-query|systemctl|useradd) ' "$CALLS"
  grep -q '^sudo visudo -cf ' "$CALLS"
  [ -z "$(grep -E '^sudo ' "$CALLS" | grep -vE '^sudo (visudo -cf|grep -qE|cmp -s|install|chown root:wheel) ')" ]
  # la fin : le login du compte, que l'agent partage — sans HOME détourné —, puis la relance
  [ "$(printf '%s\n' "$output" | tail -n 3)" = "$(printf '%s\n' \
    "probe.sh: reste à faire : le login Claude du compte (D13), une fois, dans ta session — l'agent s'en servira :" \
    "probe.sh:   $COMPTE_HOME/.local/bin/claude auth login" \
    "probe.sh: puis : launchctl kickstart -k $JOB")" ]
  printf '%s\n' "$output" | refute_out 'HOME=|\.lcars-agent'
  [ "$(plist "$PLIST" 'p["EnvironmentVariables"]["HOME"]')" = "\"$COMPTE_HOME\"" ]
  secret_dehors
}

@test "les poses jouées entières : le LaunchAgent de chacune est celui que sa pose seule rend, avec le même brew et le même jq" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  cmp <(LCARS_JQ_BIN="$DOUBLES/jq" bash "$C/probe/bin/probe_pose.sh" --unit essai) "$PLIST"
  cmp <(bash "$C/probe/superviseur/probe_superviseur_pose.sh" --unit essai) "$PLIST_SV"
  # rejouées à la main, comme update les rejoue, elles ne trouvent rien à changer
  : > "$CALLS"
  run bash "$C/probe/bin/probe_pose.sh" essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'posé :'
  run bash "$C/probe/superviseur/probe_superviseur_pose.sh" essai
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | refute_out 'posé :'
  refute grep -qE '^launchctl (bootstrap|bootout|kickstart)' "$CALLS"
}

@test "jq : macOS n'en porte pas — pris de brew, et le LaunchAgent le nomme au lanceur" {
  export LCARS_PROBE_JQ_MACOS="$T/pas-de-jq-de-macos"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [ "$(grep '^brew install' "$CALLS")" = "brew install bash tmux flock jq" ]
  [[ "$output" == *"jq : $BREW/bin/jq, celui de brew : macOS n'en porte pas ($T/pas-de-jq-de-macos)"* ]]
  [ "$(plist "$PLIST" 'p["EnvironmentVariables"]["LCARS_JQ_BIN"]')" = "\"$BREW/bin/jq\"" ]
  printf '%s\n' "$output" | refute_out '⚠ .*jq'
  [ "$(cat "$E/etc/token")" = "$JETON_A" ]
  # rejouée par update, sans LCARS_JQ_BIN, la pose retient le même
  cmp <(bash "$C/probe/bin/probe_pose.sh" --unit essai) "$PLIST"
}

@test "sans brew : l'installation s'arrête sur la commande officielle, avant tout geste" {
  rm "$BREW/bin/brew"
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *'ÉCHEC — brew absent'*'/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)" — puis rejoue la ligne'* ]]
  [ ! -e "$C" ]
  [ ! -e "$E" ]
  [ ! -s "$T/deck.log" ]
  refute grep -qE '^(sudo|launchctl|curl) ' "$CALLS"
  # ni dans le PATH, ni sous l'un de ses préfixes d'installation
  if ! command -v brew >/dev/null && [[ ! -e /opt/homebrew/bin/brew && ! -e /usr/local/bin/brew ]]; then
    env -u LCARS_PROBE_BREW bash "$PROBE_SH" --forge "$FORGE" 1234 "$DECK" essai 2> "$T/err" && return 1
    grep -qF 'brew absent : probe.sh ne l'\''installe pas' "$T/err"
  fi
}

@test "brew install en échec : sortie 1, il le dit, rien n'est cloné" {
  export BREW_REFUSE=1
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"ÉCHEC — brew install bash tmux flock a échoué"* ]]
  [ ! -e "$C" ]
  [ ! -s "$T/deck.log" ]
}

@test "refus : en root, sur un Mac — sous le compte actif, rien n'est touché" {
  export FAKE_ROOT=1
  installe 1234 "$DECK" essai
  [ "$status" -eq 1 ]
  [[ "$output" == *"sur macOS, probe.sh se joue sous le compte actif de la machine, sans sudo"* ]]
  [ ! -s "$CALLS" ]
  [ ! -e "$E" ]
}

@test "usage : sans code sur un Mac jamais inscrit — refusé avant tout geste, sans sudo dans la ligne" {
  run bash "$PROBE_SH"
  [ "$status" -eq 2 ]
  [[ "$output" == *"il faut un code et le deck — probe.sh <code> http://"* ]]
  printf '%s\n' "$output" | refute_out 'sudo'
  [ ! -s "$CALLS" ]
}

# ─── le terminal du deck ──────────────────────────────────────────────────────────────────────────

@test "terminal du deck : les lignes de l'humain à l'octet, la ligne marquée remplacée à sa place, rejouée sans rien écrire ; la Session à distance ouverte, rien ne reste" {
  mkdir -p "$COMPTE_HOME/.ssh" "$R/etc/ssh"
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDuMac root@mac" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
  printf '%s\n' "# les clés de l'humain" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAutreAutre humain@portable" > "$T/tete"
  printf '%s\n' 'from="10.0.0.0/8" ssh-rsa AAAAB3Nza  humain@vieux  ' > "$T/queue"
  cat "$T/tete" > "$COMPTE_HOME/.ssh/authorized_keys"
  echo "ssh-ed25519 AAAAancienneCleDuSiege lcars-seat-key" >> "$COMPTE_HOME/.ssh/authorized_keys"
  cat "$T/queue" >> "$COMPTE_HOME/.ssh/authorized_keys"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [ "$(cat "$COMPTE_HOME/.ssh/authorized_keys")" = "$(cat "$T/tete"; entree_siege; cat "$T/queue")" ]
  [[ "$output" == *"probe_seat_key: clé du siège posée dans $COMPTE_HOME/.ssh/authorized_keys"* ]]
  [[ "$output" == *"terminal du deck : sous le compte $(id -un) — il s'ouvre si la Session à distance (Remote Login) de macOS est ouverte à ce compte"* ]]
  printf '%s\n' "$output" | refute_out 'reste à faire : (terminal du deck|clé du siège)'
  # rejouée, même avec un nouveau code : le fichier tel quel, même inode
  avant="$(stat -c '%i %Y %s' "$COMPTE_HOME/.ssh/authorized_keys")"
  sha="$(sha256sum < "$COMPTE_HOME/.ssh/authorized_keys")"
  run bash "$PROBE_SH" 5678
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe_seat_key: clé du siège déjà posée dans $COMPTE_HOME/.ssh/authorized_keys"* ]]
  [ "$(stat -c '%i %Y %s' "$COMPTE_HOME/.ssh/authorized_keys")" = "$avant" ]
  [ "$(sha256sum < "$COMPTE_HOME/.ssh/authorized_keys")" = "$sha" ]
}

@test "terminal du deck : un enregistrement sans clé du siège — dit, rien n'est posé, l'installation continue" {
  cat > "$T/deck.json" <<EOF
{"1234": {"token": "$JETON_A", "fleet": "$FLEET"}}
EOF
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [ -z "$(find "$R" -name authorized_keys)" ]
  [[ "$output" == *"reste à faire : clé du siège : l'enregistrement n'en porte pas"* ]]
  printf '%s\n' "$output" | refute_out 'reste à faire : terminal du deck'
  [ -x "$COMPTE_HOME/.local/bin/claude" ]
}

# ─── le rejeu ─────────────────────────────────────────────────────────────────────────────────────

@test "rejeu sans code : même état, aucune formule, aucun code, rien rechargé ni relancé" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  # le login du compte fait, comme après la commande de la fin
  : > "$COMPTE_HOME/.login-temoin"
  premier="$(etat)"
  tete="$(git -C "$C" rev-parse HEAD)"
  : > "$CALLS"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [ "$(etat)" = "$premier" ]
  [ "$(git -C "$C" rev-parse HEAD)" = "$tete" ]
  refute grep -q '^brew install' "$CALLS"
  refute grep -q '^curl ' "$CALLS"
  # rejouée, la vérification « Réseau local » charge son job, puis le retire — rien d'autre
  [ -z "$(grep -E '^launchctl (bootstrap|bootout|kickstart|kill)' "$CALLS" | grep -v '/lcars-reseau-local')" ]
  grep -qxF "launchctl bootout $(dirname "$JOB")/lcars-reseau-local" "$CALLS"
  refute grep -qE '^sudo install' "$CALLS"
  [ "$(wc -l < "$T/deck.log")" -eq 1 ]
  printf '%s\n' "$output" | refute_out '^probe(_superviseur)?_pose: posé : '
  [[ "$output" == *"brew : déjà là"* ]]
  [[ "$output" == *"harnais : déjà à jour"* ]]
  [[ "$output" == *"inscription : déjà faite ($ENR)"* ]]
  [[ "$output" == *"configuration du superviseur : déjà là (non touchée)"* ]]
  [[ "$output" == *"CLI du vendor : déjà là"* ]]
  [[ "$output" == *"login Claude : celui du compte, déjà là — l'agent s'en sert"* ]]
  # le login du compte présent, ni probe.sh ni la pose ne disent de commande de login
  printf '%s\n' "$output" | refute_out 'auth login'
  secret_dehors
}

@test "rejeu : le harnais suit main de la forge, le prompt changé est reposé" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  avant="$(git -C "$C" rev-parse --short=12 HEAD)"
  local w="$T/travail"
  git clone -q "$T/forge/fleet/lcars-fleet.git" "$w"
  echo "une ligne de plus" >> "$w/probe/agent/system-prompt-macos.md"
  git -C "$w" -c user.name=forge -c user.email=forge@essai commit -q -am "le prompt avance"
  git -C "$w" push -q origin main
  apres="$(git -C "$w" rev-parse --short=12 HEAD)"
  : > "$CALLS"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [[ "$output" == *"harnais : $avant → $apres (main)"* ]]
  cmp "$w/probe/agent/system-prompt-macos.md" "$AGENT_DIR/.lcars/system-prompt.md"
  refute grep -qE "^launchctl (bootout|kickstart -k) $JOB\$" "$CALLS"
}

@test "rejeu avec un nouveau code : le jeton remplacé, le superviseur relancé, l'agent jamais" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run bash "$PROBE_SH" 5678
  [ "$status" -eq 0 ]
  [ "$(cat "$E/etc/token")" = "$JETON_B" ]
  [ "$(stat -c %a "$E/etc/token")" = 600 ]
  "$VRAI_JQ" -se '.[1].corps == {"name": "essai", "code": "5678"}' "$T/deck.log"
  [ "$("$VRAI_JQ" -r .deck "$E/etc/superviseur.json")" = "$DECK" ]
  [ "$(grep -E '^launchctl (bootstrap|bootout|kickstart|kill)' "$CALLS" | grep -v '/lcars-reseau-local')" = "launchctl kickstart -k $JOB_SV" ]
  [[ "$output" == *"configuration du superviseur : posée depuis l'enregistrement"* ]]
  secret_dehors
}

@test "rejeu de la ligne déjà collée : code_used, sortie 3, le Mac tel qu'il était" {
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  premier="$(etat)"
  : > "$CALLS"
  installe 1234 "$DECK" essai
  [ "$status" -eq 3 ]
  [[ "$output" == *"code_used"* ]]
  [[ "$output" == *"le deck refuse le code 1234"* ]]
  [ "$(etat)" = "$premier" ]
  refute grep -q '^launchctl kickstart' "$CALLS"
  secret_dehors
}

# ─── l'accès « Réseau local » du bash de la probe ─────────────────────────────────────────────────

GESTE_RESEAU_LOCAL="Réglages Système → Confidentialité et sécurité → Réseau local → bash"

@test "Réseau local refusé au bash de brew : la pose le dit, avec le geste de l'humain, et le redit à la fin — sans rien prétendre" {
  : > "$MAC_RESEAU_LOCAL_REFUSE"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  # le job a joué, et sa sortie est rendue ; il est retiré
  grep -qE "^brew-bash -c git -C .* ls-remote " "$CALLS"
  grep -qxF "launchctl bootout $(dirname "$JOB")/lcars-reseau-local" "$CALLS"
  [ ! -e "$R/launchd/lcars-reseau-local" ]
  [[ "$output" == *"probe.sh: ⚠ réseau local : macOS refuse au bash de la probe ($BREW/bin/bash) l'accès « Réseau local » — lancé par launchd, comme l'update, il ne joint pas la forge (git : fatal: unable to access"*"Couldn't connect to server), que cette pose joint : l'update échouera au fetch. Le geste, une fois : $GESTE_RESEAU_LOCAL ($BREW/bin/bash), autorisé ; puis rejoue « probe.sh » sans code, qui le vérifie"* ]]
  [[ "$output" == *"probe.sh: reste à faire : réseau local : macOS refuse au bash de la probe"*"$GESTE_RESEAU_LOCAL"* ]]
  printf '%s\n' "$output" | refute_out 'joint la forge$'
  # sans sudo : celui du seul sudoers de l'agent
  [ -z "$(grep -E '^sudo ' "$CALLS" | grep -vE '^sudo (visudo -cf|grep -qE|cmp -s|install|chown root:wheel) ')" ]
  # l'accès accordé, le rejeu sans code le vérifie
  rm "$MAC_RESEAU_LOCAL_REFUSE"
  run bash "$PROBE_SH"
  [ "$status" -eq 0 ]
  [[ "$output" == *"réseau local : le bash de la probe ($BREW/bin/bash), lancé par launchd comme l'update, joint la forge"* ]]
  printf '%s\n' "$output" | refute_out 'Réseau local →'
}

@test "Réseau local : le job échoue et cette pose ne joint plus la forge non plus — les deux causes, avec le geste" {
  : > "$MAC_RESEAU_LOCAL_REFUSE"
  # la forge tombe après le fetch du harnais : le ls-remote de la pose échoue aussi
  printf '#!/usr/bin/env bash\n[[ " $* " != *" ls-remote "* ]] || { echo "fatal: la forge ne répond plus" >&2; exit 128; }\nexec %q "$@"\n' "$(command -v git)" > "$DOUBLES/git"
  chmod +x "$DOUBLES/git"
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  [[ "$output" == *"probe.sh: ⚠ réseau local : le bash de la probe ($BREW/bin/bash), lancé par launchd comme l'update, ne joint pas la forge (git : "*"), et cette pose non plus — deux causes possibles : la forge ne répond plus, ou macOS refuse à ce bash l'accès « Réseau local ». Si la forge tourne : $GESTE_RESEAU_LOCAL ($BREW/bin/bash)"* ]]
  [[ "$output" == *"reste à faire : réseau local : "*"deux causes possibles"* ]]
}

@test "Réseau local : launchd ne joue pas la vérification — non vérifié, dit avec le geste, jamais « joint la forge »" {
  : > "$MAC_LAUNCHD_MUET"
  export LCARS_PROBE_RESEAU_LOCAL_ATTENTE=1
  installe 1234 "$DECK" essai
  [ "$status" -eq 0 ]
  refute grep -q '^brew-bash -c ' "$CALLS"
  grep -qxF "launchctl bootout $(dirname "$JOB")/lcars-reseau-local" "$CALLS"
  [[ "$output" == *"probe.sh: ⚠ réseau local : non vérifié — le fetch de vérification, lancé par launchd, n'a pas rendu en 1 s ; l'update de la probe demande que son bash ait l'accès « Réseau local » de macOS : $GESTE_RESEAU_LOCAL ($BREW/bin/bash)"* ]]
  printf '%s\n' "$output" | refute_out 'joint la forge$'
}

# ─── un code refusé, un deck injoignable ───────────────────────────────────────────────────────────

@test "code refusé sur un Mac neuf : la cause du deck, sortie 3, aucune configuration tirée, pas de vendor" {
  installe 9999 "$DECK" essai
  [ "$status" -eq 3 ]
  [[ "$output" == *"unknown_code"* ]]
  [[ "$output" == *"Redemande un code sur le siège (lcars probe enroll)"* ]]
  [ ! -e "$ENR" ]
  [ ! -e "$E/etc/token" ]
  [ "$(cat "$E/etc/superviseur.json")" = '{"deck": "", "fleet": ""}' ]
  refute grep -q '^curl ' "$CALLS"
  refute grep -q '^launchctl kickstart' "$CALLS"
}

@test "deck injoignable : sortie 4, il le dit, rien n'est tiré" {
  port="$("$VRAI_PY" -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
  installe 1234 "http://127.0.0.1:$port" essai
  [ "$status" -eq 4 ]
  [[ "$output" == *"le deck http://127.0.0.1:$port ne répond pas"* ]]
  [ ! -e "$ENR" ]
  [ ! -e "$E/etc/token" ]
  refute grep -q '^curl ' "$CALLS"
}

# ─── rien en dur, et le bash de macOS ─────────────────────────────────────────────────────────────

@test "rien en dur : ni compte, ni home, ni uid, ni machine, ni version de macOS dans probe.sh" {
  code="$(grep -vE '^[[:space:]]*#' "$PROBE_SH")"
  printf '%s\n' "$code" | refute_out '/Users/|/home/[a-z]|gui/[0-9]|macbenth|Sonoma|Sequoia|Tahoe|productVersion.*(==|-ge|-gt|-le|-lt)'
}

# la moitié d'avant le clone se joue sous le bash de macOS (3.2), que la CI n'a pas : ses fonctions ne
# portent rien de bash 4 — ni casse (${v,,}), ni tableau associatif, ni mapfile, ni [[ -v ]], ni
# opérateur de case ;;& ou ;&, ni |&, ni &>>, ni ${v@…} ; un tableau qui peut être vide ne se
# développe que gardé (${a[@]+"${a[@]}"})
@test "le bash de macOS : la moitié d'avant le clone ne demande rien de bash 4" {
  corps="$(sed '$d' "$PROBE_SH" | bash -c 'source /dev/stdin; declare -f main mac mac_brew mac_prerequis harnais hote_de usage die say')"
  [ -n "$corps" ]
  printf '%s\n' "$corps" | refute_out ',,\}|\^\^\}|declare -A|local -A|mapfile|readarray|\[\[ -v |;;&|;&$|\|&|&>>|\$\{[A-Za-z_]+@'
  printf '%s\n' "$corps" | refute_out '(^|[^+])"\$\{ARGS\[@\]\}"'
  printf '%s\n' "$corps" | grep -qF '${ARGS[@]+"${ARGS[@]}"}'
  # le vérificateur mord
  printf '%s\n' 'h="${h,,}"' 'mapfile -t l < f' 'x "${ARGS[@]}"' 'x ${ARGS[@]+"${ARGS[@]}"}' |
    grep -cE ',,\}|mapfile|(^|[^+])"\$\{ARGS\[@\]\}"' | grep -qx 3
}
