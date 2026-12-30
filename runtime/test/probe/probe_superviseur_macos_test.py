#!/usr/bin/env python3
# Le superviseur d'une probe sous Darwin (probe/superviseur/superviseur.py, probe_update.sh), sur un Mac
# factice : le systeme pose a "Darwin", un home d'humain sous un repertoire temporaire, des doublures de
# launchctl, ps, dns-sd, uname et id qui notent leur argv.
#
# CE QUI EST EPINGLE :
#   · les chemins : la configuration, le jeton, l'etat de mesure et les outils se lisent sous le home
#     de l'humain (MAC_RACINE) ; l'uid et le home viennent de la machine ;
#   · les ordres : start, stop, restart, status sur gui/<uid>/lcars-agent par les commandes launchctl
#     de probe/README.md, sans sudo ni systemctl ; un LaunchAgent decharge se recharge par bootstrap ;
#     le refus pendant une mesure est celui de Linux, mot pour mot ; update joue le vrai
#     probe_update.sh sans sudo, qui relance l'agent (`launchctl kickstart -k`), repose le superviseur
#     sans le relancer, et refuse root ; le resultat rendu, la boucle rend la main pour la relance —
#     `KeepAlive`, ou un LaunchAgent change recharge hors du job ; joue a la main, update relance le
#     superviseur ; pendant une mesure, il ne touche a rien ;
#   · l'annonce : un `dns-sd -R` garde ouvert, type _lcars-probe._tcp, TXT name et path=/info ;
#     relance seulement quand il meurt ;
#   · status : la fin de ~/.lcars/log/agent.log, et le HOME de claude (`ps -E`) — le cas du 04/12, claude
#     sous ~/.lcars-agent, signale ;
#   · Syncthing : la sante que le `tenir` de l'agent mesure (probe/bin/probe_syncthing.py, sur un double
#     de l'API) s'ecrit sous le home de l'humain, la ou le superviseur la lit ; elle est dans la
#     description a cote de l'appareil, muette quand elle n'est plus mesuree, sans la cle d'API ;
#   · rien n'est ecrit en dur pour un utilisateur dans probe/superviseur/.
#
# Linux est epingle par probe_superviseur_test.py ; ce que launchd, dns-sd et le LAN font vraiment est
# le § 12 de probe/protocole.md.

import importlib.util
import json
import os
import pwd
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
UPDATE = os.path.join(REPO, "probe", "superviseur", "probe_update.sh")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "no_proxy", "NO_PROXY", "LCARS_PROBE_ROOT"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, UPDATE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

TMP = os.path.realpath(tempfile.mkdtemp(prefix="probe-macos-"))
JETON = "5ec2e7f00d0123456789abcdef0123456789abcd"
UID = os.getuid()
JOB = "gui/%d/lcars-agent" % UID


def ecrire(chemin, contenu, mode=None):
    os.makedirs(os.path.dirname(chemin), exist_ok=True)
    with open(chemin, "w", encoding="utf-8") as fh:
        fh.write(contenu)
    if mode is not None:
        os.chmod(chemin, mode)
    return chemin


def lire(chemin):
    try:
        with open(chemin, encoding="utf-8") as fh:
            return fh.read()
    except FileNotFoundError:
        return ""


# ─── les doublures du Mac ──────────────────────────────────────────────────────────────────────────
# launchctl tient l'etat du job sous $FAUX_LD (loaded, running), comme launchd : print, kickstart [-k],
# kill TERM, bootstrap (RunAtLoad : charge, il demarre). ps montre claude tant que le job tourne.

FAUX = os.path.join(TMP, "bin")
LD = os.path.join(TMP, "launchd")
os.makedirs(LD)
LAUNCHCTL = ecrire(os.path.join(FAUX, "launchctl"), r"""#!/usr/bin/env bash
echo "$*" >> "$FAUX_LD/appels"
introuvable() { echo "Could not find service \"lcars-agent\" in domain for user gui: $(id -u)" >&2; exit 113; }
case "$1" in
  print)
    [[ -e "$FAUX_LD/loaded" ]] || introuvable
    etat="not running"; pid=""
    [[ -e "$FAUX_LD/running" ]] && { etat=running; pid=$'\tpid = 4321\n'; }
    printf '%s = {\n\tactive count = 1\n\ttype = LaunchAgent\n\tstate = %s\n\n\tendpoints = {\n\t\tstate = active\n\t}\n\truns = 2\n%s\tlast exit code = 0\n}\n' "$2" "$etat" "$pid" ;;
  kickstart)
    [[ -e "$FAUX_LD/loaded" ]] || introuvable
    : > "$FAUX_LD/running" ;;
  kill)
    [[ -e "$FAUX_LD/loaded" ]] || introuvable
    [[ -e "$FAUX_LD/running" ]] || { echo "kill: No such process"; exit 3; }
    rm -f "$FAUX_LD/running" ;;
  bootstrap)
    : > "$FAUX_LD/loaded"; : > "$FAUX_LD/running" ;;
  *) exit 64 ;;
esac
""", 0o755)
PS = ecrire(os.path.join(FAUX, "ps"), r"""#!/usr/bin/env bash
echo "$*" >> "$FAUX_LD/ps.appels"
echo "/sbin/launchd"
[[ -e "$FAUX_LD/running" ]] && echo "/Users/<humain>/.local/bin/claude --remote-control probe-essai --session-id 1"
exit 0
""", 0o755)
DNS_SD = ecrire(os.path.join(FAUX, "dns-sd"), r"""#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAUX_LD/dns-sd.appels"
printf '%s\0' "$@" > "$FAUX_LD/dns-sd.argv.$$"
exec sleep 300
""", 0o755)
# le systemctl et le sudo de Linux : ils ne doivent jamais etre lances sous Darwin
INTERDITS = os.path.join(LD, "interdits")
SYSTEMCTL = ecrire(os.path.join(FAUX, "systemctl"), '#!/bin/sh\necho "systemctl $*" >> "%s"\n'
                   % INTERDITS, 0o755)
SUDO = ecrire(os.path.join(FAUX, "sudo"), '#!/bin/sh\necho "sudo $*" >> "%s"\nexit 1\n' % INTERDITS,
              0o755)
# uname -s et id -u du Mac, pour le vrai probe_update.sh : Darwin, et root sous FAKE_ROOT=1
VRAI_UNAME, VRAI_ID = shutil.which("uname"), shutil.which("id")
ecrire(os.path.join(FAUX, "uname"), '#!/bin/sh\n[ "$*" = -s ] && { echo Darwin; exit 0; }\n'
                                    'exec %s "$@"\n' % VRAI_UNAME, 0o755)
ecrire(os.path.join(FAUX, "id"), '#!/bin/sh\n[ "$*" = -u ] && [ "${FAKE_ROOT:-0}" = 1 ] && '
                                 '{ echo 0; exit 0; }\nexec %s "$@"\n' % VRAI_ID, 0o755)
os.environ["FAUX_LD"] = LD
os.environ["PATH"] = FAUX + os.pathsep + os.environ.get("PATH", "")


def etat_job(charge, en_marche):
    for f, v in (("loaded", charge), ("running", en_marche)):
        p = os.path.join(LD, f)
        if v:
            open(p, "w").close()
        elif os.path.exists(p):
            os.unlink(p)
    for f in ("appels", "interdits"):
        if os.path.exists(os.path.join(LD, f)):
            os.unlink(os.path.join(LD, f))


def appels():
    return [x for x in lire(os.path.join(LD, "appels")).split("\n") if x]


HOME = os.path.join(TMP, "Users", "humain")
os.makedirs(os.path.join(HOME, "Library", "LaunchAgents"))
ETAT = os.path.join(HOME, ".lcars-probe")
for d in ("mesure", "etc", "outils", "miroirs"):
    os.makedirs(os.path.join(ETAT, d))


def mac(journal=None, **kw):
    opts = dict(root="", systeme="Darwin", home=HOME, launchctl=LAUNCHCTL, ps=PS, dns_sd=DNS_SD,
                sudo=[SUDO], systemctl=SYSTEMCTL, uname="arm64", forge_url="",
                log=(journal.append if journal is not None else (lambda _l: None)), plancher_s=0.25,
                port=sv.PORT_DEFAUT, commande=None)
    opts.update(kw)
    return sv.Machine("essai", **opts)


# ═══ les chemins : sous le home de l'humain, l'uid et le home de la machine ═════════════════════════

m = mac()
check(m.path(sv.CONF) == os.path.join(ETAT, "etc", "superviseur.json")
      and m.path(sv.TOKEN) == os.path.join(ETAT, "etc", "token")
      and m.path(sv.MESURE) == os.path.join(ETAT, "mesure", "en-cours")
      and m.path(sv.OUTILS_SOCK) == os.path.join(ETAT, "outils", "outils.sock")
      and m.path(sv.MIROIRS_DIR) == os.path.join(ETAT, "miroirs")
      and m.path("/etc/lcars-probe") == os.path.join(ETAT, "etc"),
      "chemins: la configuration, le jeton, la mesure et les outils sous le home de l'humain (%s)"
      % m.path(sv.TOKEN))
lin = sv.Machine("essai", root="", systeme="Linux")
check(lin.path(sv.TOKEN) == sv.TOKEN and lin.path(sv.MIROIRS_DIR) == sv.MIROIRS_DIR,
      "chemins: sous Linux, ceux de Linux, tels quels")
check(m.path("/etc/ssh/ssh_host_ed25519_key.pub") == "/etc/ssh/ssh_host_ed25519_key.pub"
      and m.path("/etc/lcars-probe-autre") == "/etc/lcars-probe-autre",
      "chemins: seuls /etc/lcars-probe et /var/lib/lcars-probe changent (la cle d'hote reste /etc/ssh)")
_def = sv.Machine("essai", root="", systeme="Darwin")
check(_def.home == pwd.getpwuid(os.getuid()).pw_dir and _def.uid == os.getuid(),
      "compte: le home et l'uid par defaut sont ceux du compte, tels que la machine les declare "
      "(passwd, id -u)")


class Deck:
    """`POST /probe` : rend la reponse suivante du script (une liste d'ordres vide quand il est epuise),
    garde ce qu'il recoit."""

    def __init__(self):
        self.recus = []
        self.script = []
        deck = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                brut = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                deck.recus.append((self.headers.get("Authorization"), json.loads(brut)))
                out = json.dumps(deck.script.pop(0) if deck.script
                                 else {"ok": True, "orders": []}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.srv.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()


j = []
s = sv.Superviseur(mac(j))
s.cycle()
check(len(j) == 1 and "configuration incomplète" in j[0]
      and os.path.join(ETAT, "etc", "superviseur.json") in j[0] and "/etc/lcars-probe" not in j[0],
      "config: sans configuration, la ligne du journal nomme le chemin du Mac (%s)" % j)
DECK = Deck()
ecrire(os.path.join(ETAT, "etc", "superviseur.json"), json.dumps({"deck": DECK.url, "fleet": "f"}))
ecrire(os.path.join(ETAT, "etc", "token"), JETON + "\n", 0o600)
etat_job(True, True)
sv.Superviseur(mac()).cycle()
check(DECK.recus and DECK.recus[0][0] == "token " + JETON
      and DECK.recus[0][1]["description"]["agent"]["unite"]["etat"] == "running"
      and DECK.recus[0][1]["description"]["agent"]["claude"] is True,
      "config: le jeton et le deck lus sous le home ; la description dit l'agent par launchd")

# ═══ les ordres : launchctl sur gui/<uid>/lcars-agent, sans sudo ═══════════════════════════════════

for verbe, avant, attendu, apres in (
        ("start", (True, False), ["print " + JOB, "kickstart " + JOB, "print " + JOB], "running"),
        ("stop", (True, True), ["print " + JOB, "kill TERM " + JOB, "print " + JOB], "not running"),
        ("restart", (True, True), ["print " + JOB, "kickstart -k " + JOB, "print " + JOB], "running"),
        ("restart", (True, False), ["print " + JOB, "kickstart -k " + JOB, "print " + JOB], "running")):
    etat_job(*avant)
    okv, sortie = sv.executer(mac(), {"id": "1", "verb": verbe})
    check(okv and appels() == attendu and ("maintenant %s" % apres) in sortie
          and not os.path.exists(INTERDITS),
          "ordre %s (%s): launchctl %s, ni sudo ni systemctl ; la sortie dit l'etat apres (%s)"
          % (verbe, "en marche" if avant[1] else "arrete", appels()[1:2], sortie.splitlines()[0]))
etat_job(True, True)
okv, sortie = sv.executer(mac(), {"id": "1", "verb": "status"})
check(okv and appels() == ["print " + JOB] and '"etat": "running"' in sortie
      and '"claude": true' in sortie and '"en_cours": false' in sortie and JOB in sortie,
      "ordre status: launchctl print seul, l'etat du job, le process et la mesure")
etat_job(False, False)
okv, sortie = sv.executer(mac(), {"id": "1", "verb": "start"})
check(okv and appels() == ["print " + JOB, "bootstrap gui/%d %s" % (UID, os.path.join(
    HOME, "Library", "LaunchAgents", "lcars-agent.plist")), "print " + JOB]
      and "maintenant running" in sortie,
      "ordre start: un LaunchAgent decharge (bootout) se recharge par bootstrap gui/<uid> <plist> (%s)"
      % appels())
etat_job(False, False)
okv, sortie = sv.executer(mac(), {"id": "1", "verb": "stop"})
check(okv and appels() == ["print " + JOB] and "déjà arrêté" in sortie,
      "ordre stop: un LaunchAgent decharge n'a rien a arreter — fait, sans commande")
etat_job(True, False)
okv, sortie = sv.executer(mac(), {"id": "1", "verb": "stop"})
check(okv and "kill TERM " + JOB in appels() and "maintenant not running" in sortie,
      "ordre stop: un agent deja arrete reste arrete — fait, comme systemctl stop d'une unite inactive")
okv, sortie = sv.executer(mac(launchctl=os.path.join(TMP, "absent")), {"id": "1", "verb": "start"})
check(not okv and "ÉCHEC" in sortie, "ordre start: un launchctl qui ne se lance pas rend ok false")
etat_job(True, True)
ecrire(os.path.join(HOME, sv.AGENT_HALT), "BOOT-A\n")
okv, sortie = sv.executer(mac(), {"id": "1", "verb": "status"})
check(okv and '"halt": true' in sortie, "ordre status: le HALT du lanceur se lit")
os.unlink(os.path.join(HOME, sv.AGENT_HALT))

# status : le journal de l'agent (~/.lcars/log/agent.log) et le HOME de claude (`ps -E`). Le ps de
# ce bloc montre l'environnement, comme `ps -E` de macOS pour un process du compte : HOME y vaut
# $FAUX_PS_HOME
PS_E = ecrire(os.path.join(FAUX, "ps-e"), r"""#!/usr/bin/env bash
echo "$*" >> "$FAUX_LD/ps.appels"
echo "    1 /sbin/launchd PATH=/usr/bin HOME=/var/root"
[[ -e "$FAUX_LD/running" ]] && echo " 1692 /Users/<humain>/.local/bin/claude --remote-control probe-essai --session-id 1 TERM=xterm-256color HOME=$FAUX_PS_HOME USER=humain"
exit 0
""", 0o755)
AGENT_LOG = os.path.join(HOME, ".lcars", "log", "agent.log")


def etat_status(sortie):
    """L'etat JSON de la sortie de status : entre l'en-tete et les lignes ⚠."""
    return json.loads(sortie.split("\n", 1)[1].split("\n⚠", 1)[0])


def ps_appels():
    return [x for x in lire(os.path.join(LD, "ps.appels")).split("\n") if x]


etat_job(True, True)
ecrire(AGENT_LOG, "".join("lanceur: ligne %02d\n" % i for i in range(30)) + "\x1b[31mrouge\x1b[0m\n")
if os.path.exists(os.path.join(LD, "ps.appels")):
    os.unlink(os.path.join(LD, "ps.appels"))
# le cas du 04/12 : l'agent de macbenth tournait sous l'ancien HOME detourne, ~/.lcars-agent
os.environ["FAUX_PS_HOME"] = os.path.join(HOME, ".lcars-agent")
okv, sortie = sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})
emac = etat_status(sortie)
check(okv and emac["home"].get("attendu") == HOME
      and emac["home"].get("processus") == [{"pid": 1692, "HOME": os.path.join(HOME, ".lcars-agent")}]
      and emac["home"].get("ecarts") == [{"pid": 1692, "variable": "HOME",
                                          "valeur": os.path.join(HOME, ".lcars-agent")}]
      and ("\n⚠ claude (pid 1692) tourne sous HOME = %s, et non sous %s"
           % (os.path.join(HOME, ".lcars-agent"), HOME)) in sortie
      and "-E -axww -o pid=,command=" in ps_appels() and appels() == ["print " + JOB]
      and emac["claude"] is True,
      "status (macOS): le cas du 04/12 — claude sous <home>/.lcars-agent, pas le HOME que la pose ecrit : "
      "signale (%s)" % emac["home"])
os.environ["FAUX_PS_HOME"] = HOME
okv, sortie = sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})
emac = etat_status(sortie)
check(okv and emac["home"].get("processus") == [{"pid": 1692, "HOME": HOME}]
      and emac["home"].get("ecarts") == [] and "⚠" not in sortie,
      "status (macOS): claude sous le HOME du compte, celui que la pose ecrit : aucun ecart (%s)"
      % emac["home"])
check(emac["journal"].get("source") == AGENT_LOG
      and len(emac["journal"]["lignes"]) == sv.STATUS_LIGNES
      and emac["journal"]["lignes"][0] == "lanceur: ligne 11"
      and emac["journal"]["lignes"][-2:] == ["lanceur: ligne 29", "rouge"],
      "status (macOS): les %d dernieres lignes de ~/.lcars/log/agent.log, sans les sequences du terminal "
      "(%s)" % (sv.STATUS_LIGNES, emac["journal"].get("lignes", emac["journal"])[-2:]))
# un gros journal : seule sa fin est lue, et la premiere ligne coupee n'est pas rendue
ecrire(AGENT_LOG, "".join("lanceur: ligne %06d\n" % i for i in range(20000)))
emac = etat_status(sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})[1])
check(emac["journal"]["lignes"][-1] == "lanceur: ligne 019999"
      and all(re.fullmatch(r"lanceur: ligne [0-9]{6}", x) for x in emac["journal"]["lignes"])
      and len(emac["journal"]["lignes"]) == sv.STATUS_LIGNES,
      "status (macOS): d'un journal de %d octets, la fin seule, en lignes entieres"
      % os.path.getsize(AGENT_LOG))
# des lignes longues : la fin lue en porte moins de STATUS_LIGNES, et la premiere, coupee, n'est pas rendue
ecrire(AGENT_LOG, "".join("%06d " % i + "x" * 9992 + "\n" for i in range(20)))
emac = etat_status(sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})[1])
check(len(emac["journal"]["lignes"]) == sv.JOURNAL_FIN_OCTETS // 10000
      and all(re.match(r"[0-9]{6} x", x) for x in emac["journal"]["lignes"])
      and emac["journal"]["lignes"][-1].startswith("000019 "),
      "status (macOS): de longues lignes — la ligne coupee au debut de la fin lue n'est pas rendue (%s)"
      % [x[:8] for x in emac["journal"]["lignes"]])
os.unlink(AGENT_LOG)
emac = etat_status(sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})[1])
check(sv.est_absent(emac["journal"]) and AGENT_LOG in emac["journal"][sv.ABSENT]
      and "illisible" in emac["journal"][sv.ABSENT],
      "status (macOS): un journal absent se dit absent, avec sa raison (%s)" % emac["journal"])
# ps sans l'environnement du process (le ps des autres temoins) : HOME illisible, avec la raison
emac = etat_status(sv.executer(mac(), {"id": "1", "verb": "status"})[1])
check(sv.est_absent(emac["home"]["processus"][0]["HOME"])
      and "ps -E" in emac["home"]["processus"][0]["HOME"][sv.ABSENT] and emac["home"]["ecarts"] == [],
      "status (macOS): un HOME que ps ne montre pas se dit illisible, avec la raison (%s)" % emac["home"])
etat_job(True, False)
emac = etat_status(sv.executer(mac(ps=PS_E), {"id": "1", "verb": "status"})[1])
check(sv.est_absent(emac["home"]) and "probe-essai" in emac["home"][sv.ABSENT],
      "status (macOS): sans claude, pas de HOME a lire — absent, avec la raison (%s)" % emac["home"])
etat_job(True, True)
ecrire(AGENT_LOG, "MARQUEUR-DU-JOURNAL\n")
check("MARQUEUR-DU-JOURNAL" not in json.dumps(sv.describe(mac(ps=PS_E)), ensure_ascii=False),
      "status (macOS): describe (/info) ne porte pas le journal de l'agent")
os.unlink(AGENT_LOG)
del os.environ["FAUX_PS_HOME"]

# le refus pendant une mesure : celui de Linux, mot pour mot, et rien n'agit
sv.mesure(mac(), "pose", "bench")
check(os.path.isfile(os.path.join(ETAT, "mesure", "en-cours")),
      "mesure: le geste local la pose sous le repertoire du superviseur dans le home (mesure/)")
RLIN = os.path.join(TMP, "linux")
os.makedirs(os.path.join(RLIN, "var/lib/lcars-probe/mesure"))
shutil.copy(os.path.join(ETAT, "mesure", "en-cours"), os.path.join(RLIN, "var/lib/lcars-probe/mesure"))
m_lin = sv.Machine("essai", root=RLIN, systeme="Linux", sudo=[SUDO], systemctl=SYSTEMCTL)
for verbe in ("stop", "restart", "update"):
    etat_job(True, True)
    okv, sortie = sv.executer(mac(), {"id": "1", "verb": verbe})
    check(not okv and sortie.startswith("refusé : mesure_en_cours") and appels() == []
          and sortie == sv.executer(m_lin, {"id": "1", "verb": verbe})[1],
          "mesure posee: %s refuse, la sortie de Linux mot pour mot, aucun launchctl" % verbe)
etat_job(True, False)
okv, _ = sv.executer(mac(), {"id": "1", "verb": "start"})
check(okv and "kickstart " + JOB in appels(), "mesure posee: start reste permis")
sv.mesure(mac(), "leve")


# update : une forge factice (un depot nu), un checkout qui en est le clone, le vrai probe_update.sh et
# la vraie pose du superviseur, une fausse pose de l'agent
def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=temoin", "-c", "user.email=temoin@lcars.local",
                           "-c", "init.defaultBranch=main", "-c", "protocol.file.allow=always"]
                          + list(args), cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


FORGE = os.path.join(TMP, "forge.git")
SEME = os.path.join(TMP, "seme")
CHECKOUT = os.path.join(TMP, "checkout")
POSE_APPELS = os.path.join(TMP, "pose.appels")
os.environ["FAUX_POSE"] = POSE_APPELS
git("init", "-q", "--bare", FORGE)
git("init", "-q", SEME)
for _f in ("probe_update.sh", "probe_superviseur_pose.sh", "mesure_garde.sh", "superviseur.py"):
    shutil.copy(os.path.join(os.path.dirname(UPDATE), _f),
                ecrire(os.path.join(SEME, "probe", "superviseur", _f), ""))
ecrire(os.path.join(SEME, "probe", "bin", "probe_pose.sh"),
       '#!/usr/bin/env bash\necho "$(id -u) $*" >> "$FAUX_POSE"\necho "probe_pose: agent posé"\n')
git("add", "-A", cwd=SEME)
git("commit", "-q", "-m", "v1", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
git("clone", "-q", FORGE, CHECKOUT)
ecrire(os.path.join(SEME, "probe", "NOUVEAU"), "v2\n")
git("add", "-A", cwd=SEME)
git("commit", "-q", "-m", "v2", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
V2 = git("rev-parse", "HEAD", cwd=SEME)
UPDATE_CO = os.path.join(CHECKOUT, "probe", "superviseur", "probe_update.sh")
SV_JOB = "gui/%d/lcars-probe" % UID
SV_PLIST = os.path.join(HOME, "Library", "LaunchAgents", "lcars-probe.plist")
# la pose du superviseur demande l'agent pose (son LaunchAgent), et valide le sien par plutil
ecrire(os.path.join(HOME, "Library", "LaunchAgents", "lcars-agent.plist"), "<plist/>\n")
ecrire(os.path.join(FAUX, "plutil"), '#!/usr/bin/env bash\n[[ "$1" == -lint ]] || exit 1\n'
       'exec python3 -c \'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))\' "$2"\n', 0o755)
lances = []


def enregistre(argv, timeout, env):
    lances.append((list(argv), dict(env or {})))
    try:
        p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=timeout, check=False, env=env)
    except OSError as exc:
        return 127, str(exc)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def relances_sv():
    return [a for a in appels() if a.startswith(("kickstart", "bootout", "bootstrap", "kill"))
            and "lcars-probe" in a]


# CRITERE 5 — l'ordre du deck : la probe mise a jour, le resultat rendu, puis le superviseur se relance
etat_job(True, True)
ju = []
mu = mac(ju, update=UPDATE_CO, commande=enregistre)
su = sv.Superviseur(mu)
DECK.recus, DECK.script = [], [{"ok": True, "orders": [{"id": "u1", "verb": "update", "args": {}}]},
                               {"ok": True, "orders": []}, {"ok": True, "orders": []}]
su.boucle(cycles=3)
res_u = [r for _a, c in DECK.recus for r in c["results"]]
sortie = res_u[0]["sortie"] if res_u else ""
check(git("rev-parse", "HEAD", cwd=CHECKOUT) == V2,
      "ordre update: le checkout suit main de la forge (%s)" % sortie.replace("\n", " | "))
up = [(a, e) for a, e in lances if a[0] == UPDATE_CO]
check([a for a, _e in up] == [[UPDATE_CO, "essai"]]
      and up[0][1].get("LCARS_PROBE_PAR_SUPERVISEUR") == "1" and up[0][1].get("HOME") == HOME,
      "ordre update: probe_update.sh <nom> lance sans sudo, en disant qu'il est joue par le "
      "superviseur, sous le home du compte (%s)" % [a for a, _e in up])
check(lire(POSE_APPELS).split() == [str(UID), "essai"]
      and "kickstart -k " + JOB in appels() and not os.path.exists(INTERDITS),
      "ordre update: la pose de l'agent rejouee sous le compte de l'humain, puis launchctl kickstart "
      "-k gui/<uid>/lcars-agent ; ni sudo ni systemctl (%s)" % appels())
check(os.path.isfile(SV_PLIST) and all(os.path.isdir(os.path.join(ETAT, d))
                                       for d in ("outils", "miroirs", "environnements", "log")),
      "ordre update: la pose du superviseur rejouee — son LaunchAgent et les repertoires des outils")
check(relances_sv() == [],
      "ordre update: le superviseur n'est ni relance ni recharge par update, qui mourrait avec lui (%s)"
      % appels())
check("agent relancé (%s)" % JOB in sortie and "superviseur reposé" in sortie,
      "ordre update: la sortie dit la relance du job et la pose du superviseur")
check(len(res_u) == 1 and res_u[0]["id"] == "u1" and res_u[0]["ok"] is True
      and getattr(su, "fini", False) and len(DECK.recus) == 2,
      "ordre update: le resultat arrive au deck, puis la boucle rend la main pour la relance (%d appels)"
      % len(DECK.recus))
jr = []
etat_job(True, True)
check(sv.relancer(mac(jr), lire(SV_PLIST).encode("utf-8")) == "sortie" and relances_sv() == []
      and "launchd (KeepAlive)" in jr[-1],
      "relance macOS: LaunchAgent inchange depuis le demarrage — le superviseur sort, KeepAlive le "
      "relance (%s)" % jr)
detaches = []
check(sv.relancer(mac(jr, commande=lambda a, t, e: detaches.append(a)), b"<plist/> d'avant") == "recharge"
      and len(detaches) == 1 and detaches[0][:2] == ["/bin/sh", "-c"],
      "relance macOS: un LaunchAgent change depuis le demarrage est recharge par une commande detachee "
      "(%s)" % detaches)
etat_job(True, True)
subprocess.run(detaches[0], check=False, timeout=30)
check(appels() == ["bootout " + SV_JOB, "bootstrap gui/%d %s" % (UID, SV_PLIST)],
      "relance macOS: la commande detachee fait bootout gui/<uid>/lcars-probe puis bootstrap de son "
      "plist (%s)" % appels())

# joue a la main : update relance aussi le superviseur, par la pose (kickstart -k, son LaunchAgent
# inchange)
etat_job(True, True)
r = subprocess.run(["bash", UPDATE_CO, "essai"], env=dict(os.environ, HOME=HOME), capture_output=True,
                   text=True)
check(r.returncode == 0 and relances_sv() == ["kickstart -k " + SV_JOB]
      and appels().index("kickstart -k " + JOB) < appels().index("kickstart -k " + SV_JOB),
      "update a la main: l'agent relance, puis le superviseur, kickstart -k gui/<uid>/lcars-probe (%s, %s)"
      % (appels(), r.stderr.strip()))

# CRITERE 5 (et 3) — une mesure declaree : le meme refus, rien n'est touche
ecrire(os.path.join(ETAT, "mesure", "en-cours"),
       json.dumps({"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"}) + "\n")
ecrire(os.path.join(SEME, "probe", "NOUVEAU"), "v3\n")
git("commit", "-q", "-am", "v3", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
V3 = git("rev-parse", "HEAD", cwd=SEME)
for par_sv in ("0", "1"):
    etat_job(True, True)
    if os.path.exists(POSE_APPELS):
        os.unlink(POSE_APPELS)
    plist_avant = lire(SV_PLIST)
    r = subprocess.run(["bash", UPDATE_CO, "essai"], capture_output=True, text=True,
                       env=dict(os.environ, HOME=HOME, LCARS_PROBE_PAR_SUPERVISEUR=par_sv))
    connu = subprocess.run(["git", "-C", CHECKOUT, "cat-file", "-e", V3 + "^{commit}"],
                           capture_output=True).returncode == 0
    check(r.returncode == 1
          and "mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)" in r.stderr
          and git("rev-parse", "HEAD", cwd=CHECKOUT) == V2 and not connu and appels() == []
          and not os.path.exists(POSE_APPELS) and lire(SV_PLIST) == plist_avant,
          "mesure declaree: update sous macOS (%s) sort en echec sur la ligne qui la nomme ; ni fetch, "
          "ni reset, ni pose, ni relance (%s)" % ("par le superviseur" if par_sv == "1" else "a la main",
                                                  r.stderr.strip()))
os.unlink(os.path.join(ETAT, "mesure", "en-cours"))

# un fetch refuse sous macOS : le resultat de l'ordre dit sa cause, l'acces « Reseau local » refuse au
# bash qui joue update, et le geste de l'humain — seule quand le curl de macOS joint la forge (HTTP
# 200, ce que macbenth a mesure), avec celle d'une forge qui ne repond pas quand curl ne la joint pas
# non plus. Le fetch echoue pour de vrai : origin pointe un port ou rien n'ecoute
_s = socket.socket()
_s.bind(("127.0.0.1", 0))
URL_MORTE = "http://127.0.0.1:%d/fleet/lcars-fleet.git" % _s.getsockname()[1]
_s.close()
git("-C", CHECKOUT, "remote", "set-url", "origin", URL_MORTE)
CURL_MACOS = os.path.join(FAUX, "curl-macos")
CURL_APPELS = os.path.join(TMP, "curl.appels")
os.environ["LCARS_PROBE_CURL_MACOS"] = CURL_MACOS
GESTE = ("Réglages Système → Confidentialité et sécurité → Réseau local → bash (%s), autorisé, "
         "puis rejouer update" % shutil.which("bash"))
for code_curl, cause in (
        ("200", "la forge répond (curl, HTTP 200) mais git n'y passe pas : macOS refuse au bash de la "
                "probe (%s) l'accès « Réseau local ». Le geste, une fois, sur le Mac : " % shutil.which("bash")),
        ("000", "deux causes possibles : la forge ne répond pas, ou macOS refuse au bash de la probe "
                "(%s) l'accès « Réseau local ». Si la forge tourne, le geste, une fois, sur le Mac : "
                % shutil.which("bash"))):
    ecrire(CURL_MACOS, '#!/bin/sh\necho "$*" >> "%s"\nprintf %s\n[ %s = 200 ]\n'
           % (CURL_APPELS, code_curl, code_curl), 0o755)
    for _f in (CURL_APPELS, POSE_APPELS):
        if os.path.exists(_f):
            os.unlink(_f)
    etat_job(True, True)
    okv, sortie = sv.executer(mac(update=UPDATE_CO, commande=enregistre), {"id": "u2", "verb": "update"})
    check(not okv and sortie.startswith(sv.UPDATE_DIT + " : ÉCHEC (1)\n")
          and ("probe_update: ÉCHEC — fetch de main depuis la forge (remote origin) en échec — "
               + cause + GESTE) in sortie,
          "update refuse sous macOS (curl %s): le resultat de l'ordre nomme la cause et le geste (%s)"
          % (code_curl, sortie.replace("\n", " | ")))
    check(lire(CURL_APPELS).split() == ["-s", "-o", "/dev/null", "-m", "5", "-w", "%{http_code}",
                                        URL_MORTE + "/info/refs?service=git-upload-pack"],
          "update refuse sous macOS (curl %s): curl interroge la forge du remote origin (%s)"
          % (code_curl, lire(CURL_APPELS).strip()))
    check(git("rev-parse", "HEAD", cwd=CHECKOUT) == V2 and not os.path.exists(POSE_APPELS)
          and appels() == [] and not os.path.exists(INTERDITS),
          "update refuse sous macOS (curl %s): le geste s'arrete au fetch — ni reset, ni pose, ni "
          "relance (%s)" % (code_curl, appels()))
del os.environ["LCARS_PROBE_CURL_MACOS"]
git("-C", CHECKOUT, "remote", "set-url", "origin", FORGE)

etat_job(True, True)
r = subprocess.run(["bash", UPDATE_CO, "essai"], env=dict(os.environ, FAKE_ROOT="1"),
                   capture_output=True, text=True)
check(r.returncode == 1 and "compte de l'humain" in r.stderr and appels() == [],
      "update: refuse en root sous macOS, rien n'est joue (%s)" % r.stderr.strip())
DECK.srv.shutdown()

# ═══ l'annonce : un dns-sd -R garde ouvert ═════════════════════════════════════════════════════════


def argv_dns_sd():
    out = []
    for f in sorted(os.listdir(LD)):
        if f.startswith("dns-sd.argv."):
            out.append(lire(os.path.join(LD, f)).split("\0")[:-1])
    return out


def attendre(cond, s=5.0):
    fin = time.monotonic() + s
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.02)
    return cond()


NOM_SVC = "lcars-probe essai sur %s" % socket.gethostname().split(".")[0]
BASE = ["-R", NOM_SVC, "_lcars-probe._tcp", "local", "10090"]


def vivant(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False

ja = []
ma = mac(ja)
a = sv.Annonce(ma)
s = sv.Superviseur(ma, annonce=a)
os.unlink(os.path.join(ETAT, "etc", "superviseur.json"))
s.cycle()
check(attendre(lambda: argv_dns_sd() == [BASE + ["name=essai", "path=/info"]])
      and a.proc is not None and a.proc.poll() is None and a.argv[0] == DNS_SD,
      "annonce: au premier appel, dns-sd -R <nom> _lcars-probe._tcp local 10090 name=essai "
      "path=/info, garde ouvert — meme sans configuration (%s)" % argv_dns_sd())
pid1 = a.proc.pid
s.cycle()
s.cycle()
check(a.proc.pid == pid1 and len(lire(os.path.join(LD, "dns-sd.appels")).splitlines()) == 1,
      "annonce: inchangee, dns-sd n'est pas relance d'un appel a l'autre")
a.proc.kill()
a.proc.wait()
pid3 = a.proc.pid
s.cycle()
check(a.proc.poll() is None and a.proc.pid != pid3 and not vivant(pid1),
      "annonce: un dns-sd mort est relance a l'appel suivant")
lignes = [x for x in ja if "annonce" in x]
check(len(lignes) == 2 and "s'était arrêté" in lignes[1],
      "annonce: une ligne de journal par changement, aucune quand rien ne change (%s)" % lignes)
a.arreter()
a2 = sv.Annonce(mac(ja, dns_sd=os.path.join(TMP, "absent")))
a2.assurer()
a2.assurer()
check(a2.proc is None and len([x for x in ja if "impossible" in x]) == 1,
      "annonce: un dns-sd absent se dit une fois, sans boucle")
n_avant = len(lire(os.path.join(LD, "dns-sd.appels")).splitlines())
sv.Superviseur(sv.Machine("essai", root=os.path.join(TMP, "linux"), systeme="Linux",
                          dns_sd=DNS_SD, log=lambda _l: None)).cycle()
check(len(lire(os.path.join(LD, "dns-sd.appels")).splitlines()) == n_avant,
      "annonce: sous Linux, le superviseur ne lance aucun dns-sd (avahi-daemon lit la declaration)")

# ═══ les outils de l'agent (H1) : le pont, sous le HOME de l'agent, joint le home du compte ═══════

# le HOME de l'agent est celui du compte (décision du capitaine, 2026-11-29)
AGENT_HOME = HOME
ma = mac()
srv_o = sv.serveur_outils(ma)
check(srv_o is not None and srv_o.chemin == os.path.join(ETAT, "outils", "outils.sock"),
      "outils: la socket du serveur sous le home du compte (%s)" % (srv_o and srv_o.chemin))
threading.Thread(target=srv_o.servir, daemon=True).start()
pont = sv.Pont(root="", home=AGENT_HOME, systeme="Darwin", home_compte=HOME, attente_s=2)
check(pont.sock == srv_o.chemin and pont.work == os.path.join(AGENT_HOME, "work"),
      "outils: le pont lit la socket sous le home du compte, et travaille sous le HOME de l'agent")
rep_o = pont.traiter({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                      "params": {"name": "mesure", "arguments": {"action": "pose", "raison": "bench"}}})
check(not rep_o["result"]["isError"] and sv.lire_mesure(mac())["en_cours"] is True
      and os.path.isfile(os.path.join(ETAT, "mesure", "en-cours")),
      "outils: mesure posee par le pont, sous le home du compte")
sv.mesure(mac(), "leve")
srv_o.fermer()

# ═══ le terminal du deck : sous le compte de l'humain, ou l'agent tourne ═══════════════════════════

R_SSH = os.path.join(TMP, "racine-ssh")
ecrire(R_SSH + sv.SSH_HOST_KEY, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDuMac root@mac\n")
_route = lambda h, p: "192.168.1.42"  # noqa: E731
_lin = sv._ssh(sv.Machine("essai", root=R_SSH, systeme="Linux", adresse=_route, compte="humain"),
               "http://siege:10000")
check(_lin == {"adresse": "192.168.1.42", "port": sv.SSH_PORT,
               "cle_hote": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDuMac"},
      "ssh: temoin — sous Linux, la cle d'hote est publiee, et ni systeme ni compte, meme quand la "
      "machine connait le nom du compte (%r)" % _lin)
_mac = sv._ssh(mac(root=R_SSH, adresse=_route, compte="humain.du-mac"), "http://siege:10000")
check(_mac == {"adresse": "192.168.1.42", "port": sv.SSH_PORT,
               "cle_hote": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDuMac",
               "systeme": "Darwin", "compte": "humain.du-mac"},
      "ssh: sous Darwin, la cle d'hote lue sur la machine, sans commentaire, le marqueur systeme et le "
      "compte ou l'agent tourne (%r)" % _mac)
_sans = sv._ssh(mac(root=os.path.join(TMP, "racine-sans-ssh"), adresse=_route, compte="humain"),
                "http://siege:10000")
check(sv.est_absent(_sans["cle_hote"]) and sv.SSH_HOST_KEY in _sans["cle_hote"][sv.ABSENT]
      and "Session à distance (Remote Login)" in _sans["cle_hote"][sv.ABSENT]
      and _sans["systeme"] == "Darwin" and _sans["compte"] == "humain",
      "ssh: sous Darwin, une cle d'hote illisible se dit absente avec sa cause (la Session a distance) ; "
      "le marqueur et le compte restent dits (%r)" % _sans)
_inconnu = sv._ssh(mac(root=R_SSH, adresse=_route, uid=2 ** 31 - 7), "http://siege:10000")
check(sv.est_absent(_inconnu["compte"]) and str(2 ** 31 - 7) in _inconnu["compte"][sv.ABSENT]
      and _inconnu["systeme"] == "Darwin",
      "ssh: sous Darwin, un uid sans nom dans la base des comptes -> compte absent, avec sa cause ; le "
      "marqueur reste pose (%r)" % _inconnu)
check(mac().compte == pwd.getpwuid(os.getuid()).pw_name,
      "ssh: le compte par defaut est celui de l'uid, tel que la machine le declare (passwd)")
check(_mac["adresse"] == "192.168.1.42" and _mac["port"] == sv.SSH_PORT,
      "ssh: sous Darwin, l'adresse sur la route du deck et le port restent dits (%r)" % _mac)
check(sv.est_absent(sv._ssh(mac(root=R_SSH, adresse=lambda h, p: None), "http://siege:10000")["adresse"]),
      "ssh: sous Darwin, aucune route -> l'adresse se dit absente, rien n'est invente")

# ═══ syncthing : la sante que le `tenir` de l'agent mesure, lue par le superviseur sous Darwin ═══════════
# Le `tenir` (probe/bin/probe_syncthing.py) tourne sous sous Darwin, sous le compte de l'humain : il ecrit
# la sante dans l'echange de ce compte, que le superviseur lit. L'API de Syncthing est un double.

import importlib.util as _ilu  # noqa: E402
import types as _types  # noqa: E402
from http.server import BaseHTTPRequestHandler as _BH, ThreadingHTTPServer as _THS  # noqa: E402

_spec_st = _ilu.spec_from_file_location("probe_syncthing", os.path.join(REPO, "probe", "bin", "probe_syncthing.py"))
st = _ilu.module_from_spec(_spec_st)
_spec_st.loader.exec_module(st)
_vrai_platform = st.platform
st.platform = _types.SimpleNamespace(system=lambda: "Darwin", machine=lambda: "arm64")
ST_ECHANGE = st.echange_de(HOME)
ST_PLATEFORME = st.plateforme_courante()
st.platform = _vrai_platform
ms = mac()
check(ST_PLATEFORME == "macos-arm64" and ST_ECHANGE == os.path.dirname(ms.path(sv.SYNCTHING_SANTE))
      and ST_ECHANGE == os.path.dirname(ms.path(sv.SYNCTHING_APPAREIL)),
      "syncthing: sous Darwin, le `tenir` ecrit la sante la ou le superviseur la lit (%s)" % ST_ECHANGE)
ST_CLE = "CLE-API-macos-arm64-0123456789"
ST_MOI = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
ST_PAIR = "NFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
st_connecte = [True]


class _Api(_BH):
    def do_GET(self):
        chemin = self.path.split("?", 1)[0]
        corps = {"/rest/system/connections": {"connections": {ST_PAIR: {"connected": st_connecte[0]}}},
                 "/rest/db/status": {"state": "idle", "error": "", "pullErrors": 0, "needTotalItems": 0,
                                     "needBytes": 0, "sequence": 3}}.get(chemin)
        code = 403 if self.headers.get("X-API-Key") != ST_CLE else 200 if corps is not None else 404
        b = json.dumps(corps).encode() if code == 200 else b"non"
        self.send_response(code)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *_a):
        pass


_api = _THS(("127.0.0.1", 0), _Api)
threading.Thread(target=_api.serve_forever, daemon=True).start()
_st_home = os.path.join(HOME, ".lcars", "syncthing")
os.makedirs(_st_home, exist_ok=True)
os.makedirs(ST_ECHANGE, exist_ok=True)
with open(os.path.join(_st_home, "config.xml"), "w", encoding="utf-8") as fh:
    fh.write('<configuration version="52"><device id="%s" name="x"><address>dynamic</address></device>'
             '<gui enabled="true" tls="false"><address>127.0.0.1:%d</address><apikey>%s</apikey></gui>'
             '<options></options><defaults></defaults></configuration>' % (ST_MOI, _api.server_address[1], ST_CLE))
st.ecrire_json(os.path.join(ST_ECHANGE, st.PAIRS), {"dossier": "dossier-de-la-fleet", "pairs": {"probe-b": ST_PAIR}})
_t = st.Teneur("essai", os.path.join(TMP, "binaires"), HOME, ST_ECHANGE, plateforme=ST_PLATEFORME, fenetre=0)
_t.appliquer(ST_MOI, "v9.9.9")
_t.mesurer()
_s = sv._syncthing(ms)
check(_s.get("appareil") == ST_MOI and (_s.get("sante") or {}).get("etat") == "sain"
      and _s["sante"].get("pairs") == {"connectes": 1, "configures": 1}
      and isinstance(_s["sante"].get("disque", {}).get("libre"), int),
      "syncthing: sous Darwin, la sante mesuree par le `tenir` — saine, 1 pair connecte sur 1, l'espace libre "
      "de la boite — est dans la description, a cote de l'appareil (%s)" % _s.get("sante"))
st_connecte[0] = False
_t.mesurer()
check((sv._syncthing(ms).get("sante") or {}).get("etat") == "aucun_pair",
      "syncthing: sous Darwin, aucun pair connecte, la fenetre passee — « aucun_pair »")
_brute = json.loads(lire(os.path.join(ST_ECHANGE, st.SANTE)))
_vieux = mac(now=lambda: _brute["mesure"] + sv.SYNCTHING_MUETTE_S + 1)
check((sv._syncthing(_vieux).get("sante") or {}).get("etat") == "muet",
      "syncthing: sous Darwin, une sante qui n'est plus mesuree se dit muette")
check(ST_CLE not in json.dumps(sv._syncthing(ms)) and ST_CLE not in lire(os.path.join(ST_ECHANGE, st.SANTE)),
      "syncthing: sous Darwin, la cle d'API n'est ni dans la sante ecrite ni dans la description")
_api.shutdown()
_api.server_close()

# ═══ rien n'est ecrit en dur pour un utilisateur ═══════════════════════════════════════════════════

en_dur = []
for f in sorted(os.listdir(os.path.dirname(SUT))):
    texte = lire(os.path.join(os.path.dirname(SUT), f))
    en_dur += ["%s: %s" % (f, x.group(0)) for x in re.finditer(r"/Users/[A-Za-z0-9_.-]+|gui/[0-9]+",
                                                                texte)]
check(not en_dur, "compte: aucun home ni uid ecrit en dur dans probe/superviseur/ (%s)" % en_dur)

shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
