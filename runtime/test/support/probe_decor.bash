# décor bats des témoins de la probe (runtime/test/probe/) — une racine factice, posée par le vrai
# probe/bin/probe_pose.sh, et un faux `claude` qui écrit son argv
#
#   load ../support/probe_decor
#   probe_decor            pose l'agent de la probe « essai » sous $R ; HOME = son home ;
#                          un login présent, un faux claude dans ~/.local/bin, un boot_id factice,
#                          et un réseau joignable (reseau_ouvre) : le cas d'une machine allumée
#   reseau_ouvre [port]    un double du réseau : une écoute TCP sur 127.0.0.1 (un port libre par
#                          défaut), où LCARS_PROBE_RESEAU_CIBLE pointe ; reseau_ferme la retire
#   transcript_vendor <uuid> perime|courant
#                          un transcript tel que Claude Code l'écrit, à reprendre ; outils_servis sert
#                          les outils de l'agent sous $R, comme le superviseur
#   reseau_port_libre      un port de 127.0.0.1 où rien n'écoute : la cible d'un réseau injoignable
#
# Les commandes privilégiées de la pose ont leurs doublures dans $DOUBLES (en tête du PATH) :
#   getent / useradd   lisent et écrivent $R/etc/passwd
#   chown / visudo / systemctl   notent leur appel dans $CALLS et rendent 0 (VISUDO_REFUSE=1 : visudo rend 1)
# Syncthing (probe_syncthing_pose.sh, que la pose joue) : une version figée factice,
# $LCARS_PROBE_SYNCTHING_FIGE, dont les archives (une par plateforme) sont servies en file:// depuis
# $ST_SOURCE et portent un faux binaire, $ST_BINAIRE — la CI ne télécharge rien
# Le faux claude répond à --version, écrit un argument par ligne dans $FAKE_ARGV, son environnement
# dans $FAKE_ENV et son pid dans $FAKE_PID ; FAKE_HOLD=1, il reste en vie (exec sleep) jusqu'à ce
# qu'on le tue.

PROBE_REPO="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
# shellcheck disable=SC2034 # lu par les témoins qui chargent ce décor
PROBE_LAUNCH="$PROBE_REPO/probe/bin/probe_launch.sh"
PROBE_POSE="$PROBE_REPO/probe/bin/probe_pose.sh"

probe_doubles() {
  export R="$BATS_TEST_TMPDIR/r"
  export CALLS="$BATS_TEST_TMPDIR/calls"
  DOUBLES="$BATS_TEST_TMPDIR/doubles"
  mkdir -p "$R/etc" "$DOUBLES"
  : > "$R/etc/passwd"
  : > "$CALLS"
  cat > "$DOUBLES/getent" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == passwd ]] || exit 2
grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/passwd" || exit 2
EOF
  cat > "$DOUBLES/useradd" <<'EOF'
#!/usr/bin/env bash
echo "useradd $*" >> "$CALLS"
home=""; nom="${*: -1}"
while [[ $# -gt 0 ]]; do [[ "$1" == --home-dir ]] && home="$2"; shift; done
printf '%s:x:1500:1500::%s:/bin/bash\n' "$nom" "$home" >> "$LCARS_PROBE_ROOT/etc/passwd"
mkdir -p "$LCARS_PROBE_ROOT$home"
EOF
  for c in chown systemctl; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\n' "$c" > "$DOUBLES/$c"
  done
  printf '#!/usr/bin/env bash\necho "visudo $*" >> "$CALLS"\n[[ "${VISUDO_REFUSE:-0}" != 1 ]]\n' > "$DOUBLES/visudo"
  chmod +x "$DOUBLES"/*
  export PATH="$DOUBLES:$PATH"
  export LCARS_PROBE_ROOT="$R"
  syncthing_factice
}

# syncthing_factice — la version figée factice, ses archives et leur somme (probe/syncthing.json en a
# la forme)
syncthing_factice() {
  export ST_SOURCE="$BATS_TEST_TMPDIR/syncthing-source" LCARS_PROBE_SYNCTHING_FIGE="$BATS_TEST_TMPDIR/syncthing.json"
  ST_BINAIRE=$'#!/bin/sh\necho syncthing-factice\n'
  mkdir -p "$ST_SOURCE"
  python3 - "$ST_SOURCE" "$LCARS_PROBE_SYNCTHING_FIGE" "$ST_BINAIRE" <<'PY'
import hashlib, io, json, os, sys, tarfile, zipfile
src, fige, binaire = sys.argv[1], sys.argv[2], sys.argv[3].encode()
plateformes = {}
for p in ("linux-amd64", "linux-arm64", "macos-arm64", "windows-amd64"):
    d = "syncthing-%s-v9.9.9" % p
    b = "syncthing.exe" if p.startswith("windows") else "syncthing"
    if p.startswith("linux"):
        nom = d + ".tar.gz"
        with tarfile.open(os.path.join(src, nom), "w:gz") as t:
            i = tarfile.TarInfo("%s/%s" % (d, b)); i.size = len(binaire); i.mode = 0o755
            t.addfile(i, io.BytesIO(binaire))
    else:
        nom = d + ".zip"
        with zipfile.ZipFile(os.path.join(src, nom), "w") as z:
            z.writestr("%s/%s" % (d, b), binaire)
    plateformes[p] = {"archive": nom, "sha256": hashlib.sha256(open(os.path.join(src, nom), "rb").read()).hexdigest()}
json.dump({"version": "v9.9.9", "source": "file://%s/" % src, "plateformes": plateformes}, open(fige, "w"))
PY
}

probe_decor() {
  probe_doubles
  bash "$PROBE_POSE" essai >/dev/null
  export HOME="$R/home/lcars-agent"
  SOCK="$HOME/.lcars/run/tmux.sock"
  mkdir -p "$HOME/.claude" "$HOME/.local/bin"
  probe_login '{"claudeAiOauth":{"accessToken":"sk-ant-factice","expiresAt":1}}'
  export FAKE_ARGV="$BATS_TEST_TMPDIR/claude.argv" FAKE_PID="$BATS_TEST_TMPDIR/claude.pid"
  export FAKE_ENV="$BATS_TEST_TMPDIR/claude.env"
  cat > "$HOME/.local/bin/claude" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "--version" ]]; then echo "2.1.300 (Claude Code)"; exit 0; fi
printf '%s\n' "$@" > "$FAKE_ARGV"
env > "$FAKE_ENV"
echo "$$" > "$FAKE_PID"
[[ "${FAKE_HOLD:-0}" == 1 ]] && exec sleep 300
exit 0
EOF
  chmod +x "$HOME/.local/bin/claude"
  unset LCARS_CLAUDE_BIN
  export LCARS_PROBE_BOOT_ID_FILE="$BATS_TEST_TMPDIR/boot_id"
  echo "boot-A" > "$LCARS_PROBE_BOOT_ID_FILE"
  WORK_SLUG="$(printf '%s' "$HOME/work" | sed 's/[^A-Za-z0-9]/-/g')"
  PROJECTS="$HOME/.claude/projects/$WORK_SLUG"
  export LCARS_PROBE_RESEAU_PAS=0.2
  reseau_ouvre
}

# l'écoute du double du réseau : elle accepte et referme chaque connexion, sans rien échanger
RESEAU_ECOUTE='
import os, socket, sys
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(64)
with open(sys.argv[2] + ".tmp", "w") as f:
    f.write(str(s.getsockname()[1]))
os.replace(sys.argv[2] + ".tmp", sys.argv[2])
while True:
    c, _ = s.accept()
    c.close()
'

reseau_ouvre() {
  local f="$BATS_TEST_TMPDIR/reseau.port"
  reseau_ferme
  rm -f -- "$f"
  python3 -c "$RESEAU_ECOUTE" "${1:-0}" "$f" 3>&- &
  RESEAU_PID=$!
  wait_for 5 test -s "$f"
  LCARS_PROBE_RESEAU_CIBLE="127.0.0.1:$(cat "$f")"
  export LCARS_PROBE_RESEAU_CIBLE
}

reseau_ferme() {
  [[ -n "${RESEAU_PID:-}" ]] || return 0
  kill "$RESEAU_PID" 2>/dev/null || true
  wait "$RESEAU_PID" 2>/dev/null || true
  RESEAU_PID=""
  return 0
}

reseau_port_libre() {
  python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

probe_login() { printf '%s\n' "$1" > "$HOME/.claude/.credentials.json"; }

probe_teardown() {
  [[ -z "${OUTILS_PID:-}" ]] || kill "$OUTILS_PID" 2>/dev/null || true
  [[ -n "${SOCK:-}" ]] && tmux -S "$SOCK" kill-server 2>/dev/null
  [[ -s "${FAKE_PID:-}" ]] && kill "$(cat "$FAKE_PID")" 2>/dev/null
  reseau_ferme
  return 0
}

# transcript <uuid> <échange : 1|0> [date de modification]
transcript() {
  mkdir -p "$PROJECTS"
  local f="$PROJECTS/$1.jsonl"
  printf '{"type":"summary","summary":"préambule"}\n' > "$f"
  [[ "$2" == 1 ]] && printf '{"type":"user","message":{"role":"user","content":"bonjour"}}\n' >> "$f"
  [[ -z "${3:-}" ]] || touch -d "$3" "$f"
  return 0
}

# transcript_vendor <uuid> perime|courant — la fixture d'une session de probe d'avant #586, avec ses
# enregistrements de prompt et d'outils. perime : son prompt n'est pas celui que la pose a écrit, et la
# description d'un outil de la probe a changé depuis. courant : le prompt posé et les outils servis
transcript_vendor() {
  mkdir -p "$PROJECTS"
  python3 -I -B - "$PROBE_REPO" "$2" "${AGENT_DIR:-$HOME}/.lcars/system-prompt.md" "$PROJECTS/$1.jsonl" <<'PY'
import importlib.util, json, sys
repo, etat, prompt, dest = sys.argv[1:]
spec = importlib.util.spec_from_file_location("sv", repo + "/probe/superviseur/superviseur.py")
sv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sv)
servis = {"mcp__probe__" + o["name"]: o for o in sv.OUTILS}
with open(repo + "/runtime/test/fixtures/probe_reprise/avant-586.jsonl", encoding="utf-8") as src, \
        open(dest, "w", encoding="utf-8") as dst:
    for ligne in src:
        o = json.loads(ligne)
        att = o.get("attachment", {})
        if etat == "courant" and "systemPrompt" in att:
            att["systemPrompt"][-1] = open(prompt, encoding="utf-8").read()
        for t in att.get("tools", []):
            if t["name"] in servis:
                d = servis[t["name"]]["description"].replace("…", "...")
                t["description"] = t["schema"]["description"] = d if etat == "courant" else "une ancienne description"
                if etat == "courant":
                    t["schema"]["input_schema"] = json.loads(
                        json.dumps(servis[t["name"]]["inputSchema"], ensure_ascii=False).replace("…", "..."))
        dst.write(json.dumps(o, ensure_ascii=False, separators=(",", ":")) + "\n")
PY
}

# outils_servis — le vrai serveur des outils du superviseur, par la porte TCP qu'il publie sous $R (un
# chemin de socket AF_UNIX tient en 108 octets, et $R est long)
outils_servis() {
  mkdir -p "$R/etc/lcars-probe"
  python3 -I -B - "$PROBE_REPO/probe/superviseur/superviseur.py" "$R" 3>&- <<'PY' &
import importlib.util, sys
spec = importlib.util.spec_from_file_location("sv", sys.argv[1])
sv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(sv)
m = sv.Machine("essai", root=sys.argv[2])
sv.ServeurOutilsLocal(sv.Outils(m), m.path(sv.OUTILS_PORTE)).servir()
PY
  OUTILS_PID=$!
  wait_for 10 test -s "$R/etc/lcars-probe/outils.json"
}

# enregistrements <uuid> — ce que chaque prompt_snapshot du transcript porte encore : la présence de
# `systemPrompt` et le nombre d'outils, un par ligne
enregistrements() {
  jq -r 'select(.attachment.type? == "prompt_snapshot") | .attachment
    | "prompt=\(has("systemPrompt")) outils=\(if has("tools") then (.tools | length) else "-" end)"' "$PROJECTS/$1.jsonl"
}

# autres_lignes <uuid> — le transcript sans ses prompt_snapshot
autres_lignes() { grep -v '"type":"prompt_snapshot"' "$PROJECTS/$1.jsonl"; }

# continuee <parquée> <vivante> — la conversation de la première continuée dans la seconde, comme
# Claude Code l'écrit : l'enregistrement continued-in au bout du transcript de la parquée, un échange
# terminé dans chacun (le processus de la parquée vit encore, avec les mêmes hooks)
continuee() {
  local fin='{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[]}}'
  transcript "$1" 1
  printf '%s\n' "$fin" >> "$PROJECTS/$1.jsonl"
  printf '{"type":"continued-in","timestamp":"2026-11-28T20:55:49.000Z","sessionId":"%s","continuedInSessionId":"%s"}\n' \
    "$1" "$2" >> "$PROJECTS/$1.jsonl"
  transcript "$2" 1
  printf '%s\n' "$fin" >> "$PROJECTS/$2.jsonl"
}

# evenement <session> [transcript_path] — l'évènement FileChanged que claude écrit sur l'entrée du
# hook (transcript_path : celui de PROJECTS, ou la forme que claude lui donne) ; imprime son fichier
evenement() {
  local tp="${2:-$PROJECTS/$1.jsonl}" f="$BATS_TEST_TMPDIR/evt-$1.json"
  printf '{"session_id":"%s","transcript_path":"%s","hook_event_name":"FileChanged","file_path":"%s","event":"change"}\n' \
    "$1" "${tp//\\/\\\\}" "$AGENT_DIR/turn.flag" > "$f"
  printf '%s\n' "$f"
}

# argv_pair <drapeau> <valeur> — vrai quand l'argv du faux claude porte <drapeau> suivi de <valeur>
argv_pair() {
  awk -v a="$1" -v b="$2" 'p == a && $0 == b { t = 1 } { p = $0 } END { exit !t }' "$FAKE_ARGV"
}

# argv_value <drapeau> — la valeur qui suit <drapeau> dans l'argv du faux claude
argv_value() {
  awk -v a="$1" 'p == a { print; exit } { p = $0 }' "$FAKE_ARGV"
}

# wait_for <secondes> <commande…> — attend que la commande réussisse (le témoin attend, pas le SUT)
wait_for() {
  local n=$(( $1 * 10 )); shift
  while (( n-- > 0 )); do
    "$@" && return 0
    sleep 0.1
  done
  return 1
}

# ─── macOS factice ─────────────────────────────────────────────────────────────────────────────────
#
#   probe_mac_decor        un Mac factice sous $R : `uname -s` rend Darwin, l'humain a son home
#                          ($HUMAIN_HOME, sous $R/Users) avec une configuration Claude témoin, brew
#                          ($BREW, dont bash et tmux sont les vrais), un faux claude dans son
#                          ~/.local/bin ; puis la pose est jouée sous son compte. $AGENT_DIR est le
#                          HOME de l'agent : celui de l'humain (décision du capitaine, 2026-11-29)
#   lance_launchd [VAR=val…]
#                          joue ce que le LaunchAgent posé déclare, comme launchd : son
#                          ProgramArguments, sous `env -i` avec ses seules EnvironmentVariables
#                          (et USER), dans son WorkingDirectory ; les doublures en tête de son PATH,
#                          et la cible du réseau du témoin (LCARS_PROBE_RESEAU_*) ajoutée. Le pid du
#                          lanceur est écrit dans $LANCEUR_PID : un témoin signale le sien, jamais un
#                          lanceur cherché par son nom parmi les process de la machine
#   mac_livre <hook> [évènement]
#                          joue le hook du réveil de ~/.lcars/settings.json de l'agent ; le fichier
#                          d'évènement sur son entrée (sans lui, une entrée vide)
#   mac_login true|false|<autre>
#                          ce que le faux `claude auth status` rend : connecté, déconnecté, ou une
#                          sortie qui n'est pas du JSON
#
# Les doublures du Mac (dans $DOUBLES, leurs chemins écrits en dur : le lanceur tourne sous env -i) :
#   uname       -s → Darwin, -m → arm64 (un Mac Apple silicon) ; id -u → 0 quand FAKE_ROOT=1 (la pose seule le lit)
#   sudo        note son appel et joue la commande ; plutil -lint lit le plist (plistlib)
#   launchctl   note son appel ; print/bootstrap/bootout tiennent l'état chargé sous $R/launchd.
#               bootstrap du job lcars-reseau-local (la vérification « Réseau local » de probe.sh)
#               le joue comme launchd : ses ProgramArguments sous ses seules EnvironmentVariables,
#               sa sortie dans StandardOutPath — sauf quand $MAC_LAUNCHD_MUET existe (launchd ne le
#               lance pas). Quand $MAC_RESEAU_LOCAL_REFUSE existe, macOS refuse au job l'accès
#               « Réseau local » : son git échoue comme sur macbenth (« Couldn't connect to server »)
#   sysctl      kern.bootsessionuuid → le contenu de $MAC_BOOT ; uuidgen → un UUID en majuscules
#   caffeinate  note son appel et son pid ($CAFE_PID), vit tant que le pid de -w vit
#   security    note son appel et échoue : aucun témoin ne doit l'y trouver
#   chown, chmod  ceux de BSD : leurs options s'arrêtent au premier opérande (le propriétaire, le
#               mode), tout ce qui suit est un fichier — un « -- » compris, refusé comme sur macOS
#               (« chown: --: No such file or directory », sortie 1). chown note son appel et ne
#               change rien ; chmod ne note rien et applique le mode aux fichiers qui existent
#   nc          `nc -z [-w s] <hôte> <port>`, celui de macOS : il essaie chaque adresse du nom tour
#               à tour, chacune bornée à -w s, et rend 0 à la première connexion TCP ouverte. Les
#               adresses sont celles de $MAC_RESOLV pour un nom que mac_resolution y a écrit, celles
#               du résolveur sinon ; une option qu'il ne connaît pas, ou sans -z, il rend 1
#   mac_resolution <nom> <adresse>[=sans-route|=perdu]…
#               le nom se résout en ces adresses, dans cet ordre : =sans-route échoue tout de suite
#               (« No route to host »), =perdu ne répond rien jusqu'à la borne, une adresse nue est
#               jointe pour de vrai. Il pose aussi la doublure `bash` du Mac : `bash -c` sur
#               /dev/tcp/<ce nom>/… reste bloqué, comme le bash de brew sur macbenth le 2026-11-28
#               (le nom résolu d'abord en IPv6 sans route) ; tout autre appel est celui du vrai bash
# Le faux claude du Mac note le HOME qu'il voit ($FAKE_HOME pour la session, $AUTH_HOME pour
# `auth status`), l'environnement de sa session ($FAKE_ENV), et reste en vie quand $FAKE_HOLD_FILE
# existe.

probe_mac_doubles() {
  local vrai_uname vrai_id vrai_chmod vrai_py c
  vrai_uname="$(command -v uname)"; vrai_id="$(command -v id)"
  vrai_py="$(PATH="${PATH#"$DOUBLES:"}"; type -P python3)"
  vrai_chmod="$(PATH="${PATH#"$DOUBLES:"}"; type -P chmod)"
  export MAC_BOOT="$BATS_TEST_TMPDIR/bootsessionuuid" CAFE_PID="$BATS_TEST_TMPDIR/caffeinate.pid"
  export MAC_RESOLV="$BATS_TEST_TMPDIR/resolv"
  {
    printf '#!%s\nRESOLV = "%s"\n' "$(command -v python3)" "$MAC_RESOLV"
    cat <<'D'
import socket, sys, time

args, w, z = sys.argv[1:], None, False
while args and args[0].startswith("-") and len(args[0]) > 1:
    o = args.pop(0)
    if o == "-z":
        z = True
    elif o == "-w" and args:
        w = float(args.pop(0))
    else:
        print("nc: option inconnue de la doublure : %s" % o, file=sys.stderr)
        sys.exit(1)
if not z or len(args) != 2:
    print("usage: nc -z [-w timeout] hostname port", file=sys.stderr)
    sys.exit(1)
hote, port = args[0], int(args[1])
adresses = []
try:
    for ligne in open(RESOLV):
        champs = ligne.split()
        if champs and champs[0] == hote:
            a, _, etat = champs[1].partition("=")
            adresses.append((a, etat))
except FileNotFoundError:
    pass
if not adresses:
    try:
        adresses = [(i[4][0], "") for i in socket.getaddrinfo(hote, port, 0, socket.SOCK_STREAM)]
    except socket.gaierror as e:
        print("nc: getaddrinfo: %s" % e, file=sys.stderr)
        sys.exit(1)
for a, etat in adresses:
    if etat == "sans-route":
        print("nc: connectx to %s port %d (tcp) failed: No route to host" % (a, port), file=sys.stderr)
        continue
    if etat == "perdu":
        time.sleep(w if w is not None else 86400)
        print("nc: connectx to %s port %d (tcp) failed: Operation timed out" % (a, port), file=sys.stderr)
        continue
    try:
        socket.create_connection((a, port), timeout=w).close()
    except OSError as e:
        print("nc: connectx to %s port %d (tcp) failed: %s" % (a, port, e.strerror or e), file=sys.stderr)
        continue
    print("Connection to %s port %d [tcp/*] succeeded!" % (hote, port), file=sys.stderr)
    sys.exit(0)
sys.exit(1)
D
  } > "$DOUBLES/nc"
  cat > "$DOUBLES/uname" <<D
#!/usr/bin/env bash
[[ "\$*" == -s ]] && { echo Darwin; exit 0; }
[[ "\$*" == -m ]] && { echo arm64; exit 0; }
exec "$vrai_uname" "\$@"
D
  cat > "$DOUBLES/id" <<D
#!/usr/bin/env bash
[[ "\$*" == -u && "\${FAKE_ROOT:-0}" == 1 ]] && { echo 0; exit 0; }
exec "$vrai_id" "\$@"
D
  cat > "$DOUBLES/sudo" <<D
#!/usr/bin/env bash
echo "sudo \$*" >> "$CALLS"
exec "\$@"
D
  cat > "$DOUBLES/plutil" <<D
#!/usr/bin/env bash
echo "plutil \$*" >> "$CALLS"
[[ "\$1" == -lint ]] || exit 1
exec python3 -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "\$2"
D
  export MAC_LAUNCHD_MUET="$BATS_TEST_TMPDIR/launchd-muet" MAC_RESEAU_LOCAL_REFUSE="$BATS_TEST_TMPDIR/reseau-local-refuse"
  # le git du job quand macOS lui refuse l'accès « Réseau local » : la ligne de macbenth (2026-11-28)
  mkdir -p "$BATS_TEST_TMPDIR/reseau-local-refuse.bin"
  cat > "$BATS_TEST_TMPDIR/reseau-local-refuse.bin/git" <<'D'
#!/bin/sh
echo "fatal: unable to access 'http://10.42.0.67:10010/fleet/lcars-fleet.git/': Failed to connect to 10.42.0.67 port 10010 after 8 ms: Couldn't connect to server" >&2
exit 128
D
  chmod +x "$BATS_TEST_TMPDIR/reseau-local-refuse.bin/git"
  # launchd qui joue un job : ses ProgramArguments, sous ses seules EnvironmentVariables
  cat > "$BATS_TEST_TMPDIR/launchd-job.py" <<'D'
import os, plistlib, subprocess, sys
p = plistlib.load(open(sys.argv[1], "rb"))
env = dict(p.get("EnvironmentVariables", {}))
if os.path.exists(sys.argv[2]):
    env["PATH"] = sys.argv[3] + ":" + env.get("PATH", "")
journal = open(p.get("StandardOutPath", os.devnull), "ab")
subprocess.run(p["ProgramArguments"], env=env, stdin=subprocess.DEVNULL, stdout=journal,
               stderr=journal, check=False)
D
  cat > "$DOUBLES/launchctl" <<D
#!/usr/bin/env bash
echo "launchctl \$*" >> "$CALLS"
case "\$1" in
  print) [[ -e "$R/launchd/\${2##*/}" ]] ;;
  bootstrap) mkdir -p "$R/launchd"; : > "$R/launchd/\$(basename "\$3" .plist)"
    if [[ "\$(basename "\$3")" == lcars-reseau-local.plist && ! -e "$MAC_LAUNCHD_MUET" ]]; then
      "$vrai_py" "$BATS_TEST_TMPDIR/launchd-job.py" "\$3" "$MAC_RESEAU_LOCAL_REFUSE" "$BATS_TEST_TMPDIR/reseau-local-refuse.bin"
    fi ;;
  bootout) rm -f "$R/launchd/\${2##*/}" ;;
esac
D
  cat > "$DOUBLES/sysctl" <<D
#!/usr/bin/env bash
[[ "\$*" == "-n kern.bootsessionuuid" ]] || exit 1
exec cat "$MAC_BOOT"
D
  cat > "$DOUBLES/uuidgen" <<'D'
#!/usr/bin/env bash
exec python3 -c 'import uuid; print(str(uuid.uuid4()).upper())'
D
  cat > "$DOUBLES/caffeinate" <<D
#!/usr/bin/env bash
echo "caffeinate \$*" >> "$CALLS"
echo "\$\$" > "$CAFE_PID"
w=""
while [[ \$# -gt 0 ]]; do [[ "\$1" == -w ]] && w="\$2"; shift; done
[[ -n "\$w" ]] || exec sleep 300
while kill -0 "\$w" 2>/dev/null; do sleep 0.1; done
D
  cat > "$DOUBLES/security" <<D
#!/usr/bin/env bash
echo "security \$*" >> "$CALLS"
exit 1
D
  # le getopt de BSD : il s'arrête au premier argument qui n'est pas une option (ou après « -- ») ;
  # GNU, lui, réordonne — d'où un « -- » après le mode que Linux passe et que macOS lit comme un fichier
  for c in chown chmod; do
    {
      printf '#!/usr/bin/env bash\nCMD=%q CALLS=%q VRAI=%q\n' "$c" "$CALLS" "$vrai_chmod"
      cat <<'D'
[[ "$CMD" == chmod ]] || echo "$CMD $*" >> "$CALLS"
opts=()
while [[ $# -gt 0 && "$1" == -?* ]]; do
  if [[ "$1" == -- ]]; then shift; break; fi
  opts+=("$1"); shift
done
[[ $# -ge 2 ]] || { echo "usage: $CMD [options] <opérande> <fichier>..." >&2; exit 1; }
op="$1"; shift
rc=0; fichiers=()
for f in "$@"; do
  if [[ -e "$f" || -L "$f" ]]; then fichiers+=("$f"); else echo "$CMD: $f: No such file or directory" >&2; rc=1; fi
done
if [[ "$CMD" == chmod && ${#fichiers[@]} -gt 0 ]]; then "$VRAI" "${opts[@]}" -- "$op" "${fichiers[@]}" || rc=1; fi
exit "$rc"
D
    } > "$DOUBLES/$c"
  done
  chmod +x "$DOUBLES"/*
}

probe_mac_decor() {
  probe_doubles
  probe_mac_doubles
  HUMAIN_HOME="$R/Users/sg"
  BREW="$R/opt/homebrew"
  export LCARS_PROBE_BREW="$BREW"
  mkdir -p "$HUMAIN_HOME/.local/bin" "$HUMAIN_HOME/.claude/projects" "$BREW/bin"
  ln -s "$(command -v bash)" "$BREW/bin/bash"
  ln -s "$(command -v tmux)" "$BREW/bin/tmux"
  ln -s "$(command -v flock)" "$BREW/bin/flock"
  printf '## sudoers de macOS\n#includedir /private/etc/sudoers.d\n' > "$R/etc/sudoers"
  # la configuration Claude de l'humain : un témoin, et un jeton factice qui ne doit sortir de là
  JETON_HUMAIN="jeton-factice-de-l-humain-$RANDOM$RANDOM"
  printf '{"témoin": "la configuration Claude de l'\''humain", "oauthAccount": "%s"}\n' "$JETON_HUMAIN" > "$HUMAIN_HOME/.claude.json"
  printf '{"claudeAiOauth":{"accessToken":"%s"}}\n' "$JETON_HUMAIN" > "$HUMAIN_HOME/.claude/.credentials.json"
  printf '{"model": "celui de l humain"}\n' > "$HUMAIN_HOME/.claude/settings.json"

  export FAKE_ARGV="$BATS_TEST_TMPDIR/claude.argv" FAKE_PID="$BATS_TEST_TMPDIR/claude.pid"
  LANCEUR_PID="$BATS_TEST_TMPDIR/lanceur.pid"
  FAKE_HOME="$BATS_TEST_TMPDIR/claude.home" AUTH_HOME="$BATS_TEST_TMPDIR/auth.home"
  FAKE_ENV="$BATS_TEST_TMPDIR/claude.env"
  FAKE_HOLD_FILE="$BATS_TEST_TMPDIR/claude.hold" FAKE_LOGIN="$BATS_TEST_TMPDIR/claude.login"
  cat > "$HUMAIN_HOME/.local/bin/claude" <<D
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then echo "2.1.300 (Claude Code)"; exit 0; fi
if [[ "\${1:-} \${2:-}" == "auth status" ]]; then
  printf '%s\n' "\$HOME" >> "$AUTH_HOME"
  case "\$(cat "$FAKE_LOGIN" 2>/dev/null)" in
    true) echo '{"loggedIn": true, "authMethod": "claude.ai"}'; exit 0 ;;
    false) echo '{"loggedIn": false}'; exit 1 ;;
    *) echo "pas du json"; exit 0 ;;
  esac
fi
printf '%s\n' "\$@" > "$FAKE_ARGV"
printf '%s\n' "\$HOME" > "$FAKE_HOME"
env > "$FAKE_ENV"
echo "\$\$" > "$FAKE_PID"
[[ -e "$FAKE_HOLD_FILE" ]] && exec sleep 300
exit 0
D
  chmod +x "$HUMAIN_HOME/.local/bin/claude"
  mac_login true
  echo "BOOT-A" > "$MAC_BOOT"

  export HOME="$HUMAIN_HOME"
  bash "$PROBE_POSE" essai >/dev/null
  AGENT_DIR="$HUMAIN_HOME"
  SOCK="$AGENT_DIR/.lcars/run/tmux.sock"
  PROJECTS="$AGENT_DIR/.claude/projects/$(printf '%s' "$AGENT_DIR/work" | sed 's/[^A-Za-z0-9]/-/g')"
  unset LCARS_CLAUDE_BIN LCARS_PROBE_BOOT_ID_FILE
  export LCARS_PROBE_RESEAU_PAS=0.2
  reseau_ouvre
}

mac_login() { printf '%s\n' "$1" > "$FAKE_LOGIN"; }

mac_resolution() {
  local nom="$1" a vrai_bash
  shift
  for a in "$@"; do printf '%s %s\n' "$nom" "$a" >> "$MAC_RESOLV"; done
  [[ -e "$DOUBLES/bash" ]] && return 0
  vrai_bash="$(PATH="${PATH#"$DOUBLES:"}"; type -P bash)"
  {
    printf '#!%s\nVRAI=%q RESOLV=%q\n' "$vrai_bash" "$vrai_bash" "$MAC_RESOLV"
    cat <<'D'
if [[ "${1:-}" == -c && "${2:-}" == *'/dev/tcp/'* && -n "${4:-}" ]] &&
  awk -v n="$4" '$1 == n { t = 1 } END { exit !t }' "$RESOLV"; then
  exec sleep 300
fi
exec "$VRAI" "$@"
D
  } > "$DOUBLES/bash"
  chmod +x "$DOUBLES/bash"
}

lance_launchd() {
  local plist="$HUMAIN_HOME/Library/LaunchAgents/lcars-agent.plist" cle val cwd="/" v
  local -a envs=() argv=() temoin=()
  while IFS=$'\t' read -r cle val; do
    case "$cle" in
      env) envs+=("$val") ;;
      arg) argv+=("$val") ;;
      cwd) cwd="$val" ;;
    esac
  done < <(python3 -c '
import plistlib, sys
p = plistlib.load(open(sys.argv[1], "rb"))
env = dict(p.get("EnvironmentVariables", {}))
env["PATH"] = sys.argv[2] + ":" + env.get("PATH", "")
for k, v in env.items():
    print("env\t%s=%s" % (k, v))
for a in p["ProgramArguments"]:
    print("arg\t%s" % a)
print("cwd\t%s" % p.get("WorkingDirectory", "/"))
' "$plist" "$DOUBLES")
  for v in LCARS_PROBE_RESEAU_CIBLE LCARS_PROBE_RESEAU_PAS LCARS_PROBE_RESEAU_BORNE; do
    [[ -z "${!v:-}" ]] || temoin+=("$v=${!v}")
  done
  # l'exec garde le pid du sous-shell : c'est celui du lanceur
  ( cd "$cwd" && echo "$BASHPID" > "$LANCEUR_PID" && exec env -i USER="$(id -un)" "${envs[@]}" "${temoin[@]}" "$@" "${argv[@]}" )
}

mac_livre() {
  local evt="$1" cmd
  cmd="$(jq -r --arg e "$evt" '.hooks[$e][0].hooks[0].command' "$AGENT_DIR/.lcars/settings.json")"
  [[ -n "$cmd" && "$cmd" != null ]]
  run env LCARS_POD_DIR="$AGENT_DIR" bash -c "$cmd" <"${2:-/dev/null}"
}

# ancien_home — l'agent tel qu'une pose d'avant la reprise le laissait (macOS et Windows) : son HOME à
# part, ~/.lcars-agent, avec son propre login et sa configuration Claude, son état (un HALT, le
# compteur, le boot), son journal, son répertoire de travail et une conversation de son cwd ; ce que
# la pose de maintenant écrit dans le home de l'humain retiré. $ANCIEN est ce HOME, $ANCIEN_PROJETS le
# dossier des transcripts de son cwd, $ANCIEN_JETON le jeton de son login. Le LaunchAgent ou la
# fenêtre d'alors : au témoin de les poser
ancien_home() {
  local vu="$1"
  ANCIEN="$HUMAIN_HOME/.lcars-agent"
  ANCIEN_JETON="jeton-factice-de-l-ancien-agent-$RANDOM$RANDOM"
  rm -rf "$HUMAIN_HOME/.lcars" "$HUMAIN_HOME/work" "$HUMAIN_HOME/.cap-profile.json" "$HUMAIN_HOME/.mcp-fleet.json" \
    "$HUMAIN_HOME/wake_hook.sh" "$HUMAIN_HOME/turn.flag"
  mkdir -p "$ANCIEN/.lcars/state" "$ANCIEN/.lcars/log" "$ANCIEN/.lcars/run" "$ANCIEN/work/un-clone" "$ANCIEN/.claude"
  cp "$PROBE_REPO/probe/agent/cap-profile.json" "$ANCIEN/.cap-profile.json"
  printf '{"claudeAiOauth":{"accessToken":"%s"}}\n' "$ANCIEN_JETON" > "$ANCIEN/.claude/.credentials.json"
  printf '{"hasCompletedOnboarding": true, "projects": {}}\n' > "$ANCIEN/.claude.json"
  printf 'ancien-boot\nune cause d'\''avant\n' > "$ANCIEN/.lcars/state/halt"
  printf '1700000001\n' > "$ANCIEN/.lcars/state/demarrages"
  printf 'ancien-boot\n' > "$ANCIEN/.lcars/state/boot_id"
  printf "probe: une ligne d'avant la reprise\n" > "$ANCIEN/.lcars/log/agent.log"
  printf '# le journal de travail de l agent\n' > "$ANCIEN/work/journal.md"
  printf 'un fichier du clone\n' > "$ANCIEN/work/un-clone/f"
  ANCIEN_PROJETS="$ANCIEN/.claude/projects/$(printf '%s' "$vu" | sed 's/[^A-Za-z0-9]/-/g')"
  mkdir -p "$ANCIEN_PROJETS/99999999-0000-4000-8000-000000000009"
  printf '{"type":"user","message":{"role":"user","content":"avant la reprise"}}\n' \
    > "$ANCIEN_PROJETS/99999999-0000-4000-8000-000000000009.jsonl"
  printf 'un resultat d outil\n' > "$ANCIEN_PROJETS/99999999-0000-4000-8000-000000000009/outil.txt"
}

# ─── Windows factice ───────────────────────────────────────────────────────────────────────────────
#
#   probe_win_decor        un PC Windows factice sous $R, tel que le relevé de winbench2 le décrit :
#                          l'humain a son profil ($HUMAIN_HOME, sous $R/Users) avec une configuration
#                          Claude témoin et un faux claude.exe dans son .local/bin ; Git est sous $R/git,
#                          et son usr/bin ($GITBIN) ne porte que des outils de Git Bash — ni flock, ni
#                          setsid, ni tmux, ni jq ; un « System32 » ($SYSTEM32) vient après lui dans le
#                          PATH, avec le bash de WSL, qui note son appel et échoue ; jq est un jq.exe à
#                          part qui écrit ses fins de ligne en CRLF, comme le natif. Puis la pose est
#                          jouée sous le compte de l'humain (pose_windows). $AGENT_DIR est le HOME de
#                          l'agent : le profil de l'humain (décision du capitaine, 2026-11-29)
#   pose_windows [args…]   joue probe_pose.sh comme l'humain dans Git Bash : sous `env -i`, son seul
#                          environnement de session (USERPROFILE, APPDATA, USERNAME, COMSPEC), le PATH
#                          de Git Bash
#   lance_fenetre [--lanceur] [VAR=val…]
#                          joue la fenêtre posée comme Windows la jouerait : ses `set`, puis son
#                          `start` — le bash et le script qu'il nomme, dans son dossier — sous `env -i`,
#                          avec l'environnement de session ; HOME converti en chemin Git Bash, comme le
#                          fait le runtime de Git ; et la cible du réseau du témoin ajoutée.
#                          --lanceur : probe_launch.sh à la place de probe_tenir.sh, une vie seule.
#                          Il finit par exec : à jouer dans un sous-shell (run, &, un tube)
#   win_livre <hook> [évènement]
#                          joue le hook du réveil comme claude.exe : la commande de settings.json, par
#                          le bash de Git, sous l'environnement que le faux claude a vu ; le fichier
#                          d'évènement sur son entrée (sans lui, une entrée vide)
#   win_login true|false|<autre>  ce que le faux `claude.exe auth status` rend
#
# Les doublures de Windows (dans $WDOUBLES, en tête du PATH) :
#   uname       -s → MINGW64_NT-10.0-19045
#   cygpath     -u / -m / -w : un chemin Windows est « W: » suivi du chemin du témoin, ses / en \ ;
#               la forme mixte est le chemin du témoin précédé d'un / de plus (//…), lisible par Linux
#               comme le C:/… l'est par Git Bash, et distinct du chemin POSIX ; `-w /` rend la racine
#               de Git ($R/git)
#   cmd.exe     ($COMSPEC) note son appel et ne lance rien : la fenêtre se joue par lance_fenetre
#   py          note son appel et son pid ($VEILLE_PID), vit tant que son entrée est ouverte ; probe_syncthing.py, probe_reprise.py et
#               les gestes du courrier (`superviseur.py courrier …`), il les joue par le vrai python3
#   sudo, runas, schtasks, powershell, powershell.exe, net, reg
#               notent leur appel et échouent : la pose et le lanceur n'en appellent aucun
# Le faux claude.exe note son argv ($FAKE_ARGV), son environnement ($FAKE_ENV), le HOME et le
# USERPROFILE de `auth status` ($AUTH_HOME), et reste en vie quand $FAKE_HOLD_FILE existe ; quand
# $FAKE_STDIN_ON existe, il lit une ligne de son entrée dans $FAKE_STDIN.

GIT_OUTILS=(bash sh cat sed awk grep find sort cut head tail tr od date sleep touch mkdir rmdir rm mv
  cp ln install cmp mktemp chmod ls wc tee basename dirname readlink env id timeout stat seq)

probe_win_doubles() {
  local vrai_uname vrai_py o
  vrai_uname="$(command -v uname)"
  vrai_py="$(type -P python3)"
  export WDOUBLES="$BATS_TEST_TMPDIR/wdoubles" GITROOT="$R/git" GITBIN="$R/git/usr/bin"
  export SYSTEM32="$R/Windows/System32" VEILLE_PID="$BATS_TEST_TMPDIR/veille.pid"
  # WIN_TEMP : le TMP et le TEMP que Git Bash exporte dans la session ; CMD_ENVS : l'environnement que
  # chaque .cmd ouvert par cmd.exe a reçu (<nom du .cmd>.env, le dernier appel)
  export WIN_TEMP="$BATS_TEST_TMPDIR/Temp" CMD_ENVS="$BATS_TEST_TMPDIR/cmd.env"
  mkdir -p "$WDOUBLES" "$GITBIN" "$GITROOT/bin" "$SYSTEM32" "$WIN_TEMP" "$CMD_ENVS"
  for o in "${GIT_OUTILS[@]}"; do
    ln -s "$(type -P "$o")" "$GITBIN/$o"
  done
  ln -s "$(type -P bash)" "$GITROOT/bin/bash.exe"
  cat > "$SYSTEM32/bash" <<D
#!$(type -P bash)
echo "bash-wsl \$*" >> "$CALLS"
exit 127
D
  cat > "$WDOUBLES/uname" <<D
#!/usr/bin/env bash
[[ "\$*" == -s ]] && { echo MINGW64_NT-10.0-19045; exit 0; }
exec "$vrai_uname" "\$@"
D
  cat > "$WDOUBLES/cygpath" <<D
#!/usr/bin/env bash
mode="\$1" p="\$2"
[[ "\$mode" == -w && "\$p" == / ]] && p="$GITROOT"
if [[ "\$p" == W:* ]]; then p="\${p#W:}"; p="\${p//\\\\//}"; fi
while [[ "\$p" == //* ]]; do p="\${p#/}"; done
case "\$mode" in
  -u) printf '%s\n' "\$p" ;;
  -m) printf '/%s\n' "\$p" ;;
  -w) p="\${p//\//\\\\}"; printf 'W:%s\n' "\$p" ;;
  *) exit 1 ;;
esac
D
  cat > "$WDOUBLES/cmd.exe" <<D
#!/usr/bin/env bash
echo "cmd.exe \$*" >> "$CALLS"
n="\${!#}"
env > "$CMD_ENVS/\${n##*\\\\}.env"
D
  cat > "$WDOUBLES/py" <<D
#!/usr/bin/env bash
echo "py \$*" >> "$CALLS"
if [[ " \$* " == *"/superviseur.py courrier "* || " \$* " == *"/probe_syncthing.py "* ||
  " \$* " == *"/probe_reprise.py "* ]]; then
  [[ "\$1" != -3 ]] || shift
  exec "$vrai_py" "\$@"
fi
echo "\$\$" > "$VEILLE_PID"
cat >/dev/null
D
  for o in sudo runas schtasks powershell powershell.exe net reg; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\nexit 1\n' "$o" "$CALLS" > "$WDOUBLES/$o"
  done
  chmod +x "$WDOUBLES"/* "$SYSTEM32/bash"
}

# un chemin du témoin sous sa forme Windows (la doublure de cygpath -w)
win() { "$WDOUBLES/cygpath" -w "$1"; }

probe_win_decor() {
  probe_doubles
  probe_win_doubles
  HUMAIN_HOME="$R/Users/sg"
  AGENT_DIR="$HUMAIN_HOME"
  STARTUP="$HUMAIN_HOME/AppData/Roaming/Microsoft/Windows/Start Menu/Programs/Startup"
  CMD_FILE="$STARTUP/lcars-agent.cmd"
  JQ_EXE="$R/Program Files/jq/jq.exe"
  mkdir -p "$HUMAIN_HOME/.local/bin" "$HUMAIN_HOME/.claude/projects" "$STARTUP" "${JQ_EXE%/*}"
  cat > "$JQ_EXE" <<D
#!/usr/bin/env bash
set -o pipefail
"$(type -P jq)" "\$@" | sed 's/\$/\r/'
D
  chmod +x "$JQ_EXE"
  JETON_HUMAIN="jeton-factice-de-l-humain-$RANDOM$RANDOM"
  printf '{"témoin": "la configuration Claude de l'\''humain", "oauthAccount": "%s"}\n' "$JETON_HUMAIN" > "$HUMAIN_HOME/.claude.json"
  printf '{"claudeAiOauth":{"accessToken":"%s"}}\n' "$JETON_HUMAIN" > "$HUMAIN_HOME/.claude/.credentials.json"
  printf '{"model": "celui de l humain"}\n' > "$HUMAIN_HOME/.claude/settings.json"

  export FAKE_ARGV="$BATS_TEST_TMPDIR/claude.argv" FAKE_PID="$BATS_TEST_TMPDIR/claude.pid"
  FAKE_ENV="$BATS_TEST_TMPDIR/claude.env" AUTH_HOME="$BATS_TEST_TMPDIR/auth.home"
  FAKE_HOLD_FILE="$BATS_TEST_TMPDIR/claude.hold" FAKE_LOGIN="$BATS_TEST_TMPDIR/claude.login"
  FAKE_STDIN_ON="$BATS_TEST_TMPDIR/claude.stdin.on" FAKE_STDIN="$BATS_TEST_TMPDIR/claude.stdin"
  cat > "$HUMAIN_HOME/.local/bin/claude.exe" <<D
#!/usr/bin/env bash
if [[ "\${1:-}" == "--version" ]]; then echo "2.1.300 (Claude Code)"; exit 0; fi
if [[ "\${1:-} \${2:-}" == "auth status" ]]; then
  printf '%s %s\n' "\$HOME" "\$USERPROFILE" >> "$AUTH_HOME"
  case "\$(cat "$FAKE_LOGIN" 2>/dev/null)" in
    true) printf '{"loggedIn": true, "authMethod": "claude.ai"}\r\n'; exit 0 ;;
    false) printf '{"loggedIn": false}\r\n'; exit 1 ;;
    *) echo "pas du json"; exit 0 ;;
  esac
fi
printf '%s\n' "\$@" > "$FAKE_ARGV"
env > "$FAKE_ENV"
echo "\$\$" > "$FAKE_PID"
if [[ -e "$FAKE_STDIN_ON" ]]; then IFS= read -r l; printf '%s\n' "\$l" > "$FAKE_STDIN"; fi
[[ -e "$FAKE_HOLD_FILE" ]] && exec sleep 300
exit 0
D
  chmod +x "$HUMAIN_HOME/.local/bin/claude.exe"
  win_login true
  export LCARS_PROBE_STAT_FILE="$BATS_TEST_TMPDIR/stat"
  printf 'cpu  1 2 3 4\nbtime 1700000000\nprocesses 42\n' > "$LCARS_PROBE_STAT_FILE"
  export LCARS_PROBE_RESEAU_PAS=0.2 LCARS_PROBE_RELANCE_PAUSE=0.1
  unset LCARS_CLAUDE_BIN LCARS_PROBE_BOOT_ID_FILE LCARS_PROBE_GIT_BASH LCARS_PROBE_PYTHON

  pose_windows essai >/dev/null
  SOCK=""
  PROJECTS="$AGENT_DIR/.claude/projects/$("$WDOUBLES/cygpath" -m "$AGENT_DIR/work" | sed 's/[^A-Za-z0-9]/-/g')"
  reseau_ouvre
}

win_login() { printf '%s\n' "$1" > "$FAKE_LOGIN"; }

# l'environnement de la session de l'humain, que Windows donne à ce qu'il lance
win_session() {
  printf '%s\n' "USERPROFILE=$(win "$HUMAIN_HOME")" "APPDATA=$(win "$HUMAIN_HOME/AppData/Roaming")" \
    "USERNAME=sg" "COMSPEC=$WDOUBLES/cmd.exe" "PATH=$WDOUBLES:$GITBIN:$SYSTEM32" \
    "TMP=$WIN_TEMP" "TEMP=$WIN_TEMP" \
    "LCARS_PROBE_STAT_FILE=$LCARS_PROBE_STAT_FILE" "LCARS_PROBE_RELANCE_PAUSE=$LCARS_PROBE_RELANCE_PAUSE" \
    "LCARS_PROBE_SYNCTHING_FIGE=$LCARS_PROBE_SYNCTHING_FIGE"
  local v
  for v in LCARS_PROBE_RESEAU_CIBLE LCARS_PROBE_RESEAU_PAS LCARS_PROBE_RESEAU_BORNE; do
    [[ -z "${!v:-}" ]] || printf '%s\n' "$v=${!v}"
  done
}

pose_windows() {
  local -a envs=()
  mapfile -t envs < <(win_session)
  env -i "${envs[@]}" HOME="$HUMAIN_HOME" LCARS_JQ_BIN="$JQ_EXE" "$GITBIN/bash" "$PROBE_POSE" "$@"
}

lance_fenetre() {
  local l k v seul=0
  local -a envs=() start=()
  if [[ "${1:-}" == --lanceur ]]; then seul=1; shift; fi
  mapfile -t envs < <(win_session)
  while IFS= read -r l; do
    l="${l%$'\r'}"
    if [[ "$l" =~ ^set\ \"([A-Za-z_][A-Za-z0-9_]*)=(.*)\"$ ]]; then
      k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]//%%/%}"
      [[ "$k" != HOME ]] || v="$("$WDOUBLES/cygpath" -u "$v")"
      envs+=("$k=$v")
    elif [[ "$l" =~ ^start\ \"([^\"]*)\"\ /d\ \"([^\"]*)\"\ /normal\ \"([^\"]*)\"\ \"([^\"]*)\"\ ([a-z0-9-]+)$ ]]; then
      start=("${BASH_REMATCH[@]:1}")
    fi
  done < "$CMD_FILE"
  [[ "${#start[@]}" -eq 5 ]] || { echo "lance_fenetre : pas de ligne start lisible dans $CMD_FILE" >&2; return 1; }
  # --lanceur : le lanceur seul, joué à la main dans la fenêtre — une vie, sans relance
  [[ "$seul" == 0 ]] || start[3]="${start[3]%/probe_tenir.sh}/probe_launch.sh"
  # exec, sans sous-shell de plus : joué en arrière-plan, son pid ($!) est celui de la fenêtre
  cd "$("$WDOUBLES/cygpath" -u "${start[1]}")" || return 1
  exec env -i "${envs[@]}" "$@" "$("$WDOUBLES/cygpath" -u "${start[2]}")" "${start[3]}" "${start[4]}"
}

win_livre() {
  local evt="$1" cmd
  cmd="$(jq -r --arg e "$evt" '.hooks[$e][0].hooks[0].command' "$AGENT_DIR/.lcars/settings.json")"
  [[ -n "$cmd" && "$cmd" != null ]]
  local -a envs=()
  mapfile -t envs < <(grep -E '^(PATH|HOME|USERPROFILE|LCARS_POD_DIR)=' "$FAKE_ENV")
  run env -i "${envs[@]}" "$GITBIN/bash" -c "$cmd" <"${2:-/dev/null}"
}
