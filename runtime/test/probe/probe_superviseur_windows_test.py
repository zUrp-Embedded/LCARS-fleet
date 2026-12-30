#!/usr/bin/env python3
# Le superviseur d'une probe sous Windows (probe/superviseur/superviseur.py, probe_fenetre.sh,
# probe_update.sh), sur un PC factice : le systeme pose a "Windows", un profil d'humain sous un
# repertoire temporaire, une doublure de l'API de Windows (`FauxWindows`, la place de ctypes et winreg),
# le vrai bash pour le bash de Git (nomme par son chemin), des doublures de cygpath, cmd.exe et uname.
#
# CE QUI EST EPINGLE :
#   · les chemins : la configuration, le jeton, la mesure et les outils sous le profil de l'humain
#     (MAC_RACINE) ; Linux inchange ;
#   · describe : les memes cles qu'a Linux, lues par l'API ; chaque mesure indisponible sous la forme
#     {"absent": <pourquoi>} — temperature, bridage, charge moyenne, swap, mDNS, terminal du deck ;
#     sans l'API, tout se dit absent, rien ne tombe ;
#   · le plan d'alimentation : le vrai Windows.plan(), sur une doublure de ctypes dont wintypes.BYTE est
#     signe (le Python de winbench2) — le GUID exact, ses octets >= 0x80 compris, et le nom du plan ;
#   · les ordres : start, stop, restart, status sur la fenetre de l'agent par le vrai probe_fenetre.sh,
#     joue par le bash de Git NOMME PAR SON CHEMIN (un `bash` de WSL en tete du PATH n'est jamais lance) ;
#     restart termine claude par sa ligne de commande (pas un PowerShell qui porterait le motif) ; le
#     refus pendant une mesure est celui de Linux, mot pour mot ; update joue le vrai probe_update.sh,
#     la pose de l'agent par ce bash, avec les valeurs de la fenetre de l'agent, puis la relance ;
#   · l'ordre rend la main : start, restart et update, dont la fenetre garde la sortie heritee, rendent
#     leur resultat au deck dans leur delai, la fenetre vivante, puis l'appel suivant (et la relance
#     differee apres update) ; une commande hors delai rend 124, et le journal la nomme ;
#   · les outils de l'agent : en TCP sur 127.0.0.1 SEUL, a un port du systeme, derriere une cle publiee
#     sous la configuration ; sans la cle, rien n'est servi ; le pont lance par la commande de
#     probe/agent/mcp-fleet.json joint ce canal, et un appel d'outil y est servi ;
#   · status : la fin de .lcars\log\agent.log, HOME et USERPROFILE de claude.exe (Windows.environnement,
#     sur ctypes double) et leur ecart au profil ;
#   · l'arriere-plan (#579) : le superviseur y entre a son demarrage (le vrai main, le vrai
#     Windows.arriere_plan sur ctypes double : PROCESS_MODE_BACKGROUND_BEGIN) ; la fenetre de l'agent
#     qu'ouvrent start, restart et update est creee hors de cet arriere-plan, puis le superviseur y
#     rentre — il n'en sort pas pour stop, ni pour un restart qui termine claude dans sa fenetre ;
#   · la syntaxe de Python 3.9 du programme (le python d'Apple, N3 : le programme est le meme) ;
#   · Syncthing : la sante que le `tenir` de l'agent mesure (probe/bin/probe_syncthing.py, sur un double
#     de l'API) s'ecrit sous le profil de l'humain, la ou le superviseur la lit ; elle est dans la
#     description a cote de l'appareil, muette quand elle n'est plus mesuree, sans la cle d'API.
#
# Ce que Windows, ctypes, la fenetre et le LAN font vraiment est le § 17 de probe/protocole.md.

import ast
import ctypes
import importlib.util
import json
import os
import re
import shutil
import signal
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
FENETRE = os.path.join(REPO, "probe", "superviseur", "probe_fenetre.sh")
UPDATE = os.path.join(REPO, "probe", "superviseur", "probe_update.sh")
MCP_CONF = os.path.join(REPO, "probe", "agent", "mcp-fleet.json")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "no_proxy", "NO_PROXY", "LCARS_PROBE_ROOT", "LCARS_PROBE_GIT_BASH"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, FENETRE, UPDATE, MCP_CONF):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

TMP = os.path.realpath(tempfile.mkdtemp(prefix="pw-", dir="/tmp" if os.path.isdir("/tmp") else None))
JETON = "5ec2e7f00d0123456789abcdef0123456789abcd"
VIVANTS = []


def ecrire(chemin, contenu, mode=None):
    os.makedirs(os.path.dirname(chemin), exist_ok=True)
    with open(chemin, "w", encoding="utf-8", newline="") as fh:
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


def attendre(cond, s=5.0):
    fin = time.monotonic() + s
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


def vivant(pid):
    try:
        os.kill(pid, 0)
        return True
    except (ProcessLookupError, PermissionError):
        return False


# ─── le PC factice ─────────────────────────────────────────────────────────────────────────────────

PROFIL = os.path.join(TMP, "Users", "sg")
ETAT = os.path.join(PROFIL, ".lcars-probe")
# le HOME de l'agent : le profil du compte (décision du capitaine, 2026-11-29) ; l'ancien, d'avant la
# reprise, reste sur le disque avec l'ancien login
AGENT = PROFIL
ANCIEN = os.path.join(PROFIL, ".lcars-agent")
APPDATA = os.path.join(PROFIL, "AppData", "Roaming")
LOCALAPPDATA = os.path.join(PROFIL, "AppData", "Local")
STARTUP = os.path.join(APPDATA, "Microsoft", "Windows", "Start Menu", "Programs", "Startup")
CMD_AGENT = os.path.join(STARTUP, "lcars-agent.cmd")
TENIR = os.path.join(AGENT, ".lcars", "run", "tenir")
for d in ("mesure", "etc", "outils", "miroirs", "environnements", "log", "run"):
    os.makedirs(os.path.join(ETAT, d))
os.makedirs(os.path.join(AGENT, "work"))
os.makedirs(os.path.dirname(TENIR))
ecrire(CMD_AGENT, '@echo off\r\nset "LCARS_JQ_BIN=/x/jq.exe"\r\nset "LCARS_CLAUDE_BIN=C:/x/100%%/claude.exe"\r\n'
       'start "probe-essai" /d "x" /normal "x" "x" essai\r\n')

STAT = ecrire(os.path.join(TMP, "stat"), "cpu  1 2 3 4\nbtime 1700000000\n")
FAUX = os.path.join(TMP, "bin")
CALLS = os.path.join(TMP, "calls")
# le bash de Git : le vrai bash, sous un nom à lui — un `bash` de WSL est en tête du PATH, et note
# son appel : rien ne doit le lancer
GIT_BASH = os.path.join(TMP, "git", "bin", "bash.exe")
os.makedirs(os.path.dirname(GIT_BASH))
os.symlink(shutil.which("bash"), GIT_BASH)
ecrire(os.path.join(FAUX, "bash"), '#!/bin/sh\necho "bash-wsl $*" >> "%s"\nexit 127\n' % CALLS, 0o755)
ecrire(os.path.join(FAUX, "cygpath"), '#!/bin/sh\nprintf "%s\\n" "$2"\n', 0o755)
_vrai_uname = shutil.which("uname")
ecrire(os.path.join(FAUX, "uname"), '#!/bin/sh\n[ "$*" = -s ] && { echo MINGW64_NT-10.0-19045; exit 0; }\n'
       'exec %s "$@"\n' % _vrai_uname, 0o755)
# cmd.exe ouvre la fenetre de l'agent : un process qui tient son verrou (pid, boot), comme le ferait
# probe_tenir.sh — sauf sous FENETRE_REFERMEE (un HALT : la fenetre se referme aussitot). Sous
# GARDE_SORTIE, ce process garde la sortie qu'il herite, comme la fenetre que `start` ouvre sous Windows :
# elle ne se ferme pas tant que la fenetre tient l'agent
REFERMEE = os.path.join(TMP, "refermee")
GARDE_SORTIE = os.path.join(TMP, "garde-sortie")
ecrire(os.path.join(FAUX, "cmd.exe"), r"""#!/usr/bin/env sh
echo "cmd.exe $*" >> "%s"
[ -e "%s" ] && exit 0
if [ -e "%s" ]; then
  echo "fenetre: la sortie heritee reste ouverte"
  sleep 300 </dev/null &
else
  sleep 300 </dev/null >/dev/null 2>&1 &
fi
echo "$! $(awk '$1 == "btime" { print $2 }' "$LCARS_PROBE_STAT_FILE")" > "%s.tmp"
mv -f "%s.tmp" "%s"
""" % (CALLS, REFERMEE, GARDE_SORTIE, TENIR, TENIR, TENIR), 0o755)
os.environ.update(PATH=FAUX + os.pathsep + os.environ.get("PATH", ""), USERPROFILE=PROFIL,
                  APPDATA=APPDATA, LOCALAPPDATA=LOCALAPPDATA, COMSPEC=os.path.join(FAUX, "cmd.exe"),
                  LCARS_PROBE_STAT_FILE=STAT, LCARS_PROBE_FENETRE_ATTENTE="3")


def appels():
    return [x for x in lire(CALLS).split("\n") if x]


def raz_appels():
    if os.path.exists(CALLS):
        os.unlink(CALLS)


def fenetre(ouverte):
    """La fenetre de l'agent ouverte (un process qui tient le verrou) ou fermee."""
    if os.path.exists(TENIR):
        try:
            os.kill(int(lire(TENIR).split()[0]), signal.SIGTERM)
        except (ValueError, ProcessLookupError, IndexError):
            pass
        os.unlink(TENIR)
    if ouverte:
        # un process qui n'est pas l'enfant du temoin (sinon, tue, il resterait zombie et kill -0 le
        # dirait vivant) : comme probe_tenir.sh, ouvert par Windows
        pid = int(subprocess.run(["sh", "-c", "sleep 300 </dev/null >/dev/null 2>&1 & echo $!"],
                                 capture_output=True, text=True, check=True).stdout)
        VIVANTS.append(pid)
        ecrire(TENIR, "%d 1700000000\n" % pid)
        return pid
    return None


class FauxWindows:
    """La doublure de l'API de Windows : ce que ctypes et winreg rendraient, et ce qu'on leur demande."""

    def __init__(self):
        self.registre_ = {
            (sv.WIN_BIOS, "SystemProductName"): "To Be Filled By O.E.M.",
            (sv.WIN_BIOS, "SystemManufacturer"): "To Be Filled By O.E.M.",
            (sv.WIN_VERSION, "ProductName"): "Windows 10 Pro",
            (sv.WIN_VERSION, "DisplayVersion"): "22H2",
            (sv.WIN_VERSION, "CurrentBuild"): "19045",
            (sv.WIN_VERSION, "UBR"): 3803}
        self.procs = []
        self.termines = []
        # le mode du process du superviseur : en arriere-plan (PROCESS_MODE_BACKGROUND_BEGIN) ou non,
        # et chaque passage, "begin" ou "end" — ce que SetPriorityClass ferait du process courant
        self.fond = False
        self.modes = []

    def registre(self, cle, nom):
        return self.registre_.get((cle, nom))

    def hote(self):
        return "WINBENCH2"

    def version(self):
        return "10.0.19045"

    def cpus(self):
        return 16

    def memoire(self):
        return {"total": 32 << 30, "disponible": 20 << 30, "engagement_limite": 37 << 30,
                "engagement_disponible": 25 << 30}

    def alimentation(self):
        return 1, 128, 255

    def plan(self):
        return "9897998c-92de-4669-853f-b7cd3ecb2790", "AMD Ryzen Balanced"

    def processus(self):
        return list(self.procs)

    def terminer(self, pid):
        self.termines.append(pid)
        self.procs = [p for p in self.procs if p[0] != pid]

    def arriere_plan(self):
        self.modes.append("begin")
        self.fond = True
        return True

    def premier_plan(self):
        if not self.fond:
            return False
        self.modes.append("end")
        self.fond = False
        return True


W = FauxWindows()


def win(journal=None, **kw):
    opts = dict(root="", systeme="Windows", home=PROFIL, win=W, git_bash=GIT_BASH, fenetre=FENETRE,
                uname="AMD64", forge_url="", sudo=[os.path.join(FAUX, "sudo-interdit")],
                systemctl=os.path.join(FAUX, "systemctl-interdit"),
                log=(journal.append if journal is not None else (lambda _l: None)), plancher_s=0.25)
    opts.update(kw)
    return sv.Machine("essai", **opts)


def _parcourir(x, chemin=""):
    """Chaque objet `absent` mal forme de la description (une autre cle, ou une raison vide)."""
    out = []
    if isinstance(x, dict):
        if sv.ABSENT in x and not (set(x) == {sv.ABSENT} and isinstance(x[sv.ABSENT], str)
                                   and x[sv.ABSENT]):
            out.append(chemin)
        for k, v in x.items():
            out += _parcourir(v, chemin + "." + k)
    elif isinstance(x, list):
        for i, v in enumerate(x):
            out += _parcourir(v, "%s[%d]" % (chemin, i))
    return out


# ═══ Python 3.9 ═════════════════════════════════════════════════════════════════════════════════════

with open(SUT, encoding="utf-8") as _fh:
    _source = _fh.read()
try:
    ast.parse(_source, feature_version=(3, 9))
    _syntaxe = True
except SyntaxError as exc:
    _syntaxe = "%s" % exc
check(_syntaxe is True, "python: superviseur.py s'en tient a la syntaxe de Python 3.9 (%s)" % _syntaxe)

# ═══ les chemins : sous le profil de l'humain ═══════════════════════════════════════════════════════

m = win()
check(m.windows and not m.darwin
      and m.path(sv.CONF) == os.path.join(ETAT, "etc", "superviseur.json")
      and m.path(sv.TOKEN) == os.path.join(ETAT, "etc", "token")
      and m.path(sv.MESURE) == os.path.join(ETAT, "mesure", "en-cours")
      and m.path(sv.MIROIRS_DIR) == os.path.join(ETAT, "miroirs")
      and m.path(sv.OUTILS_PORTE) == os.path.join(ETAT, "etc", "outils.json")
      and m.path("/etc/lcars-probe") == os.path.join(ETAT, "etc")
      and m.path("/var/lib/lcars-probe") == ETAT,
      "chemins: la configuration, le jeton, la mesure, les miroirs et la porte des outils sous le profil "
      "de l'humain (%s)" % m.path(sv.TOKEN))
lin = sv.Machine("essai", root="", systeme="Linux")
check(lin.path(sv.TOKEN) == sv.TOKEN and lin.path(sv.OUTILS_PORTE) == sv.OUTILS_PORTE
      and not lin.windows and lin.win is None,
      "chemins: sous Linux, ceux de Linux, tels quels, et aucune API de Windows")
check(sv.Machine("essai", root="", systeme="Windows", home=PROFIL).win is None,
      "api: hors de Windows, Machine(systeme=Windows) ne charge pas ctypes (un temoin donne sa doublure)")
check(sv.Machine("essai", root="", systeme="Windows", home=PROFIL,
                 environ={"LCARS_PROBE_GIT_BASH": "C:\\git\\bin\\bash.exe"}).git_bash
      == "C:\\git\\bin\\bash.exe"
      and sv.Machine("essai", root="", systeme="Windows", home=PROFIL, environ={}).git_bash is None,
      "bash de Git: lu dans LCARS_PROBE_GIT_BASH, que la fenetre du superviseur pose — jamais devine")

j = []
sv.Superviseur(win(j)).cycle()
check(len(j) == 1 and "configuration incomplète" in j[0]
      and os.path.join(ETAT, "etc", "superviseur.json") in j[0] and "/etc/lcars-probe" not in j[0],
      "config: sans configuration, la ligne du journal nomme le chemin du profil (%s)" % j)
ecrire(os.path.join(ETAT, "etc", "superviseur.json"), '\ufeff{"deck": "http://127.0.0.1:1", "fleet": "f"}')
ecrire(os.path.join(ETAT, "etc", "token"), "\ufeff" + JETON + "\r\n")
conf, _ = sv.lire_config(win())
check(conf and conf["jeton"] == JETON and conf["fleet"] == "f",
      "config: une configuration et un jeton enregistres avec une marque d'ordre d'octets (le Bloc-notes) "
      "et des CRLF se lisent")
for f in ("superviseur.json", "token"):
    os.unlink(os.path.join(ETAT, "etc", f))

# ═══ describe : l'API de Windows, les absents sous leur forme ═══════════════════════════════════════

fenetre(True)
W.procs = [(4242, '"C:\\Users\\sg\\.local\\bin\\claude.exe" --remote-control probe-essai --session-id 1')]
d = sv.describe(win(), deck="http://127.0.0.1:9")
dl = sv.describe(sv.Machine("essai", root=os.path.join(TMP, "vide"), systeme="Linux", vcgencmd="",
                            uname="x86_64", forge_url="", systemctl="/bin/false"),
                 deck="http://127.0.0.1:9")
check(set(d) == set(dl), "describe: les memes cles qu'a Linux (%s)" % sorted(set(d) ^ set(dl)))
check(d["materiel"] == {"modele": "To Be Filled By O.E.M.", "fabricant": "To Be Filled By O.E.M.",
                        "source": "HKLM\\%s (SystemProductName)" % sv.WIN_BIOS},
      "describe: le materiel lu dans le registre, tel quel — rien n'est invente (%s)" % d["materiel"])
check(d["os"] == {"nom": "Windows 10 Pro 22H2 (build 19045.3803)", "noyau": "10.0.19045"}
      and d["hote"] == "WINBENCH2" and d["architecture"] == "AMD64",
      "describe: le systeme, son build et l'hote (%s)" % d["os"])
check(d["memoire"]["total_kio"] == 32 << 20 and d["memoire"]["disponible_kio"] == 20 << 20
      and d["memoire"]["engagement_limite_kio"] == 37 << 20
      and sv.est_absent(d["memoire"]["swap_total_kio"]) and sv.est_absent(d["memoire"]["swap_libre_kio"]),
      "describe: la memoire physique (GlobalMemoryStatusEx), l'engagement ; le swap de Linux absent")
check(sv.est_absent(d["charge"]["1m"]) and "load average" in d["charge"]["1m"][sv.ABSENT]
      and d["charge"]["cpus"] == 16,
      "describe: pas de charge moyenne sous Windows (absent), les coeurs lus")
check(sv.est_absent(d["temperature"]) and "élévation" in d["temperature"][sv.ABSENT]
      and sv.est_absent(d["bridage"]),
      "describe: temperature et bridage absents, leur raison dit l'elevation")
check(d["alimentation"] == {"secteur": True, "batteries": []},
      "describe: un PC de bureau — sur secteur, sans batterie (BatteryFlag 128) (%s)" % d["alimentation"])
check(d["energie"]["profil_plateforme"] == "AMD Ryzen Balanced" and sv.est_absent(d["energie"]["gouverneur"]),
      "describe: le plan d'alimentation actif (%s)" % d["energie"]["profil_plateforme"])
check(sv.est_absent(d["superviseur"]["mdns"]) and d["superviseur"]["port"] == sv.PORT_DEFAUT,
      "describe: l'annonce mDNS absente, le port de /info dit")
check(sv.est_absent(d["ssh"]["cle_hote"]) and "terminal du deck" in d["ssh"]["cle_hote"][sv.ABSENT],
      "describe: pas de terminal du deck — la cle d'hote absente, le siege ne se connecte pas")
check(d["agent"]["unite"]["etat"] == sv.FENETRE_TENUE and d["agent"]["claude"] is True
      and d["agent"]["unite"]["halt"] is False and d["agent"]["unite"]["fenetre"] == "lcars-agent.cmd",
      "describe: l'agent — la fenetre tenue (probe_fenetre.sh), claude par sa ligne de commande (%s)"
      % d["agent"])
check(d["disque"].get("total_kio", 0) > 0, "describe: le disque du profil (disk_usage)")
check(_parcourir(d) == [], "describe: chaque absent est {\"absent\": <pourquoi>} (%s)" % _parcourir(d))
check(json.loads(json.dumps(d)) == d, "describe: un objet JSON")
nu = sv.describe(win(win=None, git_bash=""), deck="http://127.0.0.1:9")
check(sv.est_absent(nu["materiel"]) and sv.est_absent(nu["memoire"]) and sv.est_absent(nu["os"]["noyau"])
      and sv.est_absent(nu["agent"]["unite"]) and sv.est_absent(nu["agent"]["claude"])
      and "LCARS_PROBE_GIT_BASH" in nu["agent"]["unite"][sv.ABSENT] and _parcourir(nu) == [],
      "describe: sans l'API ni le bash de Git, tout se dit absent, et rien ne tombe")
fenetre(False)
W.procs = []
d = sv.describe(win())
check(d["agent"]["unite"]["etat"] == sv.FENETRE_FERMEE and d["agent"]["claude"] is False,
      "describe: la fenetre fermee, aucun claude")
check("bash-wsl" not in " ".join(appels()), "bash: celui de WSL, en tete du PATH, n'est jamais lance")

# ═══ le plan d'alimentation : le vrai Windows.plan(), sur un BYTE signe ═════════════════════════════
#
# Le Python de winbench2 (3.10) a un wintypes.BYTE signe : un octet de GUID >= 0x80 y sort negatif, et
# bytes() le refusait — plan_guid et profil_plateforme absents. Le Python du siege a un BYTE non signe :
# la doublure de wintypes pose donc BYTE = c_byte, et celle de powrprof ecrit le GUID et le nom en
# memoire, comme Windows. Le reste de ctypes est le vrai ; le nom est ecrit en wchar_t du systeme
# (2 octets sous Windows, 4 sous Linux), que lit ct.wstring_at.

GUID_PLAN = "9897998c-92de-4669-853f-b7cd3ecb2790"
NOM_PLAN = "AMD Ryzen Balanced"


class FauxCtypes:
    """ctypes, sauf WinDLL : la doublure de powrprof."""

    def __init__(self, dll):
        self.dll = dll

    def WinDLL(self, nom):
        return self.dll[nom]

    def __getattr__(self, nom):
        return getattr(ctypes, nom)


class FauxWintypes:
    BYTE = ctypes.c_byte
    WORD = ctypes.c_uint16
    DWORD = ctypes.c_uint32


class FauxPowrprof:
    def __init__(self):
        self.tenus = []
        self.noms = []

    def PowerGetActiveScheme(self, _racine, ref):
        g = ref._obj
        guid = type(g)._type_()
        guid.a, guid.b, guid.c = 0x9897998c, 0x92de, 0x4669
        ctypes.memmove(ctypes.addressof(guid.d), bytes.fromhex("853fb7cd3ecb2790"), 8)
        self.tenus.append(guid)
        g.contents = guid
        return 0

    def PowerReadFriendlyName(self, _racine, g, _sous, _reglage, buf, ref_taille):
        self.noms.append(ctypes.addressof(g.contents) == ctypes.addressof(self.tenus[-1]))
        texte = ctypes.create_unicode_buffer(NOM_PLAN)
        if buf is None:
            ref_taille._obj.value = ctypes.sizeof(texte)
            return 0
        ctypes.memmove(buf, texte, ctypes.sizeof(texte))
        return 0


class FauxKernel32:
    def __init__(self):
        self.liberes = []

    def LocalFree(self, p):
        self.liberes.append(p.value)
        return None


class FauxWindowsPlan(FauxWindows):
    """La doublure de l'API, dont plan() est le vrai Windows.plan() sur ctypes doublé."""

    plan = sv.Windows.plan

    def __init__(self):
        super().__init__()
        self.powrprof, self.k32 = FauxPowrprof(), FauxKernel32()
        self.ct, self.wt = FauxCtypes({"powrprof": self.powrprof}), FauxWintypes


WP = FauxWindowsPlan()
signe = (WP.wt.BYTE * 1).from_buffer_copy(b"\x85")[0]
check(signe < 0, "plan: la doublure de wintypes a un BYTE signe, comme le 3.10 de winbench2 (0x85 -> %d)"
      % signe)
dp = sv.describe(win(win=WP), deck="http://127.0.0.1:9")
check(dp["energie"]["plan_guid"] == GUID_PLAN,
      "plan: un GUID aux octets >= 0x80 mis en forme exactement, 8-4-4-4-12 (%s)" % dp["energie"]["plan_guid"])
check(dp["energie"]["profil_plateforme"] == NOM_PLAN and WP.powrprof.noms == [True, True],
      "plan: le nom lu par PowerReadFriendlyName sur le GUID du plan actif (%s)"
      % dp["energie"]["profil_plateforme"])
check(WP.k32.liberes == [ctypes.addressof(WP.powrprof.tenus[0])],
      "plan: le GUID rendu par PowerGetActiveScheme est libere (LocalFree) (%s)" % WP.k32.liberes)

# ═══ les ordres : la fenetre de l'agent, par le bash de Git ════════════════════════════════════════

AUTRE = (77, '"C:\\x\\claude.exe" --remote-control probe-essai2 --session-id 2')
PS_MOTIF = (78, "powershell -Command \"Get-CimInstance Win32_Process -Filter \\\"CommandLine like "
                "'%--remote-control probe-essai%'\\\" | Invoke-CimMethod -MethodName Terminate\"")

raz_appels()
fenetre(False)
okv, sortie = sv.executer(win(), {"id": "1", "verb": "start"})
check(okv and appels() and appels()[0].startswith("cmd.exe //d //c ") and CMD_AGENT in appels()[0]
      and "maintenant tenue (pid" in sortie and sortie.startswith("probe_fenetre.sh ouvrir : fait (0)"),
      "ordre start: la fenetre fermee est ouverte (cmd //d //c lcars-agent.cmd) ; la sortie dit l'etat "
      "apres (%s)" % sortie.splitlines()[0])
pid = int(lire(TENIR).split()[0])
raz_appels()
okv, sortie = sv.executer(win(), {"id": "1", "verb": "start"})
check(okv and appels() == [] and "déjà" in sortie and ("pid %d" % pid) in sortie,
      "ordre start: une fenetre qui tient l'agent n'est pas rouverte (%s)" % appels())
W.procs = [(4242, '"C:\\Users\\sg\\.local\\bin\\claude.exe" --remote-control probe-essai --session-id 1'),
           AUTRE, PS_MOTIF]
okv, sortie = sv.executer(win(), {"id": "1", "verb": "restart"})
check(okv and W.termines == [4242] and appels() == [] and vivant(pid)
      and sortie.startswith("TerminateProcess de claude (pid 4242)"),
      "ordre restart: claude termine par sa ligne de commande — ni la probe voisine, ni un PowerShell "
      "qui porte le motif ; la fenetre reste, et le relance (%s)" % W.termines)
W.procs, W.termines = [], []
okv, sortie = sv.executer(win(), {"id": "1", "verb": "restart"})
pid2 = int(lire(TENIR).split()[0])
check(okv and not vivant(pid) and pid2 != pid and len([a for a in appels() if a.startswith("cmd.exe")]) == 1
      and sortie.startswith("probe_fenetre.sh relancer : fait (0)"),
      "ordre restart: une fenetre ouverte sans claude est relancee entiere (arretee, rouverte) (%s)"
      % sortie.splitlines()[0])
raz_appels()
okv, sortie = sv.executer(win(), {"id": "1", "verb": "stop"})
check(okv and not vivant(pid2) and "maintenant fermée" in sortie and appels() == [],
      "ordre stop: SIGTERM a la fenetre (probe_tenir.sh) ; elle est maintenant fermee (%s)"
      % sortie.splitlines()[0])
okv, sortie = sv.executer(win(), {"id": "1", "verb": "stop"})
check(okv and "déjà arrêté" in sortie, "ordre stop: une fenetre fermee n'a rien a arreter — fait")
ecrire(os.path.join(AGENT, ".lcars", "state", "halt"), "1700000000\n")
ecrire(REFERMEE, "")
okv, sortie = sv.executer(win(), {"id": "1", "verb": "start"})
check(okv and "maintenant fermée (HALT)" in sortie and "agent.log" in sortie,
      "ordre start: sous HALT, la fenetre s'ouvre et se referme — l'etat le dit, la cause est au "
      "journal (%s)" % sortie.splitlines()[0])
okv, sortie = sv.executer(win(), {"id": "1", "verb": "status"})
check(okv and sortie.startswith("état de la fenêtre lcars-agent.cmd et de l'agent")
      and '"halt": true' in sortie and '"claude": false' in sortie and '"en_cours": false' in sortie,
      "ordre status: la fenetre, son HALT, claude et la mesure")
os.unlink(REFERMEE)
os.unlink(os.path.join(AGENT, ".lcars", "state", "halt"))

# status : le journal de l'agent (.lcars\log\agent.log sous le profil) et le HOME de claude.exe —
# HOME et USERPROFILE, ou il prend sa configuration et son login —, lus dans l'environnement du
# process (`Windows.environnement`, ici une doublure)


class FauxWindowsEnv(FauxWindows):
    """La doublure, plus l'environnement de chaque process : {pid: {nom: valeur}}, ou une OSError."""

    def __init__(self):
        super().__init__()
        self.envs = {}

    def environnement(self, pid, noms):
        env = self.envs.get(pid)
        if isinstance(env, OSError):
            raise env
        env = {k.upper(): v for k, v in (env or {}).items()}
        return {n: env.get(n.upper()) for n in noms}


def etat_status(sortie):
    """L'etat JSON de la sortie de status : entre l'en-tete et les lignes ⚠."""
    return json.loads(sortie.split("\n", 1)[1].split("\n⚠", 1)[0])


WE = FauxWindowsEnv()
WE.procs = [(1692, '"C:\\x\\claude.exe" --remote-control probe-essai'), (77, "explorer.exe")]
AGENT_LOG = os.path.join(AGENT, ".lcars", "log", "agent.log")
ecrire(AGENT_LOG, "".join("probe: ligne %02d\r\n" % i for i in range(25)) + "probe: ⚠ fin\r\n")
# le cas du 04/12, sous Windows : l'ancien lanceur posait HOME et USERPROFILE sous .lcars-agent
WE.envs[1692] = {"Home": ANCIEN, "USERPROFILE": ANCIEN}
okv, sortie = sv.executer(win(win=WE), {"id": "1", "verb": "status"})
ewin = etat_status(sortie)
check(okv and ewin["home"].get("attendu") == PROFIL
      and ewin["home"].get("processus") == [{"pid": 1692, "HOME": ANCIEN, "USERPROFILE": ANCIEN}]
      and ewin["home"].get("ecarts") == [{"pid": 1692, "variable": "HOME", "valeur": ANCIEN},
                                         {"pid": 1692, "variable": "USERPROFILE", "valeur": ANCIEN}]
      and "⚠ claude (pid 1692) tourne sous USERPROFILE = %s" % ANCIEN in sortie,
      "status (Windows): claude.exe sous <profil>\\.lcars-agent — HOME et USERPROFILE signales (%s)"
      % ewin["home"])
# le profil ecrit autrement (cygpath -m, ou la forme de Git Bash, sans casse) n'est pas un ecart
WE.envs[1692] = {"HOME": PROFIL.upper() + "/", "USERPROFILE": PROFIL.replace("/", "\\")}
okv, sortie = sv.executer(win(win=WE), {"id": "1", "verb": "status"})
ewin = etat_status(sortie)
check(okv and ewin["home"].get("ecarts") == [] and "\n⚠ claude" not in sortie
      and sv._chemin_compare("/c/Users/sg", True) == sv._chemin_compare("C:\\Users\\SG\\", True)
      and sv._chemin_compare("/c/Users/sg", False) != sv._chemin_compare("/c/Users/SG", False),
      "status (Windows): le profil, sous une autre ecriture de Windows, n'est pas un ecart (%s)"
      % ewin["home"])
check(ewin["journal"].get("source") == AGENT_LOG and len(ewin["journal"]["lignes"]) == sv.STATUS_LIGNES
      and ewin["journal"]["lignes"][-2:] == ["probe: ligne 24", "probe: ⚠ fin"],
      "status (Windows): les %d dernieres lignes de .lcars\\log\\agent.log, sans leurs CR (%s)"
      % (sv.STATUS_LIGNES, ewin["journal"].get("lignes", ewin["journal"])[-2:]))
WE.envs[1692] = PermissionError(13, "Accès refusé")
ewin = etat_status(sv.executer(win(win=WE), {"id": "1", "verb": "status"})[1])
p0 = (ewin["home"].get("processus") or [{}])[0]
check(sv.est_absent(p0.get("HOME")) and "Accès refusé" in p0["HOME"][sv.ABSENT]
      and sv.est_absent(p0.get("USERPROFILE")) and ewin["home"]["ecarts"] == [],
      "status (Windows): un environnement qui ne se lit pas : HOME et USERPROFILE illisibles, avec la "
      "raison (%s)" % p0)
os.unlink(AGENT_LOG)
ewin = etat_status(sv.executer(win(win=WE), {"id": "1", "verb": "status"})[1])
check(sv.est_absent(ewin["journal"]) and "illisible" in ewin["journal"][sv.ABSENT],
      "status (Windows): un journal absent se dit absent, avec sa raison (%s)" % ewin["journal"])
W_SANS_ENV = FauxWindows()
W_SANS_ENV.procs = list(WE.procs)
ewin = etat_status(sv.executer(win(win=W_SANS_ENV), {"id": "1", "verb": "status"})[1])
p0 = (ewin["home"].get("processus") or [{}])[0] if not sv.est_absent(ewin["home"]) else {}
check(p0.get("pid") == 1692 and sv.est_absent(p0.get("HOME")) and "environnement" in p0["HOME"][sv.ABSENT]
      and ewin["home"]["ecarts"] == [],
      "status (Windows): sans lecture de l'environnement (une API qui ne l'a pas), HOME se dit illisible, "
      "rien n'est invente (%s)" % ewin["home"])
ecrire(AGENT_LOG, "MARQUEUR-DU-JOURNAL\r\n")
check("MARQUEUR-DU-JOURNAL" not in json.dumps(sv.describe(win(win=WE)), ensure_ascii=False),
      "status (Windows): describe (/info) ne porte pas le journal de l'agent")
os.unlink(AGENT_LOG)

# Windows.environnement lui-meme, sur ctypes double : le PEB (+0x20 ProcessParameters), puis
# Environment (+0x80) et EnvironmentSize (+0x3F0) d'un process 64 bits, lus par ReadProcessMemory


def _fonction(f):
    """Une fonction d'une DLL doublee : ses argtypes et restype s'y posent, comme sous ctypes."""
    return lambda *a: f(*a)


class FauxProcessus:
    PEB, PARAMS, ENV = 0x7FF000, 0x9A0000, 0xB40000

    def __init__(self, bloc):
        bloc = bloc.encode("utf-16-le")
        self.memoire = {self.PEB + 0x20: self.PARAMS.to_bytes(8, "little"),
                        self.PARAMS + 0x80: self.ENV.to_bytes(8, "little"),
                        self.PARAMS + 0x3F0: len(bloc).to_bytes(8, "little"),
                        self.ENV: bloc}
        self.ouverts, self.fermes, self.refuse = [], [], False
        self.OpenProcess = _fonction(self._ouvrir)
        self.CloseHandle = _fonction(lambda h: self.fermes.append(h) or 1)
        self.ReadProcessMemory = _fonction(self._lire)
        self.NtQueryInformationProcess = _fonction(self._base)

    def _ouvrir(self, acces, _herite, pid):
        self.ouverts.append((acces, pid))
        return 0 if self.refuse else 4100

    def _base(self, h, classe, ref, taille, _ref_n):
        if h != 4100 or classe != 0 or taille != ctypes.sizeof(ref._obj):
            return -0x3FFFFFF3
        ref._obj.PebBaseAddress = self.PEB
        return 0

    def _lire(self, h, adresse, buf, taille, ref_lu):
        data = self.memoire.get(adresse.value)
        if h != 4100 or data is None:
            return 0
        n = min(taille, len(data))
        ctypes.memmove(buf, data, n)
        ref_lu._obj.value = n
        return 1


class FauxCtypesEnv(FauxCtypes):
    def __init__(self, dll):
        super().__init__(dll)
        self.WinError = lambda code: OSError(code, "Accès refusé")
        self.get_last_error = lambda: 5


class FauxWintypesEnv:
    HANDLE, ULONG, LONG, BOOL = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int32, ctypes.c_int


class FauxWindowsPEB(FauxWindows):
    environnement = sv.Windows.environnement
    _erreur = sv.Windows._erreur
    PROCESS_QUERY_INFORMATION = sv.Windows.PROCESS_QUERY_INFORMATION
    PROCESS_VM_READ = sv.Windows.PROCESS_VM_READ

    def __init__(self, bloc):
        super().__init__()
        self.k32 = FauxProcessus(bloc)
        self.ct, self.wt = FauxCtypesEnv({"ntdll": self.k32}), FauxWintypesEnv


WPEB = FauxWindowsPEB("=C:=C:\\x\0ALLUSERSPROFILE=C:\\ProgramData\0Home=C:/Users/sg/.lcars-agent\0"
                      "PATH=C:\\x;HOME=faux\0USERPROFILE=C:\\Users\\sg\0\0")
WPEB.procs = [(1692, "claude.exe --remote-control probe-essai")]
lu = WPEB.environnement(1692, ("HOME", "USERPROFILE", "ABSENTE"))
check(lu == {"HOME": "C:/Users/sg/.lcars-agent", "USERPROFILE": "C:\\Users\\sg", "ABSENTE": None}
      and WPEB.k32.ouverts == [(0x0400 | 0x0010, 1692)] and WPEB.k32.fermes == [4100],
      "environnement: le bloc lu par le PEB du process (offsets 64 bits), sans casse, la variable seule "
      "(et non `HOME=` au milieu d'une autre) ; le process ouvert en lecture seule, puis ferme (%s)" % lu)
WPEB.k32.refuse = True
_env, _pourquoi = sv._api(win(win=WPEB), "environnement", 1692, ("HOME",))
check(_env is None and "Accès refusé" in _pourquoi,
      "environnement: un process que le compte n'ouvre pas -> la raison, rien d'invente (%s)" % _pourquoi)
okv, sortie = sv.executer(win(git_bash=""), {"id": "1", "verb": "start"})
check(not okv and "ÉCHEC" in sortie and "LCARS_PROBE_GIT_BASH" in sortie,
      "ordre start: sans le bash de Git, ok false, et la sortie dit pourquoi")

# le refus pendant une mesure : celui de Linux, mot pour mot, et rien n'agit
pid = fenetre(True)
W.procs = [(4242, "claude --remote-control probe-essai")]
sv.mesure(win(), "pose", "bench")
check(os.path.isfile(os.path.join(ETAT, "mesure", "en-cours")),
      "mesure: le geste local la pose sous le profil de l'humain (mesure/)")
RLIN = os.path.join(TMP, "linux")
os.makedirs(os.path.join(RLIN, "var/lib/lcars-probe/mesure"))
shutil.copy(os.path.join(ETAT, "mesure", "en-cours"), os.path.join(RLIN, "var/lib/lcars-probe/mesure"))
m_lin = sv.Machine("essai", root=RLIN, systeme="Linux", sudo=["/bin/false"], systemctl="/bin/false")
raz_appels()
for verbe in ("stop", "restart", "update"):
    okv, sortie = sv.executer(win(), {"id": "1", "verb": verbe})
    check(not okv and sortie.startswith("refusé : mesure_en_cours") and appels() == [] and vivant(pid)
          and W.termines == [] and sortie == sv.executer(m_lin, {"id": "1", "verb": verbe})[1],
          "mesure posee: %s refuse, la sortie de Linux mot pour mot ; rien n'est lance ni termine" % verbe)
okv, sortie = sv.executer(win(), {"id": "1", "verb": "start"})
check(okv and vivant(pid), "mesure posee: start reste permis")
sv.mesure(win(), "leve")
fenetre(False)
W.procs = []


# update : une forge factice, un checkout qui en est le clone, le vrai probe_update.sh et le vrai
# probe_fenetre.sh ; la pose de l'agent est une doublure qui note le bash qui la joue et ses valeurs
def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=temoin", "-c", "user.email=temoin@lcars.local",
                           "-c", "init.defaultBranch=main", "-c", "protocol.file.allow=always"]
                          + list(args), cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


FORGE_UP = os.path.join(TMP, "forge-up.git")
SEME_UP = os.path.join(TMP, "seme-up")
CO = os.path.join(TMP, "checkout")
POSE_APPELS = os.path.join(TMP, "pose.appels")
os.environ["FAUX_POSE"] = POSE_APPELS
git("init", "-q", "--bare", FORGE_UP)
git("init", "-q", SEME_UP)
GARDE = os.path.join(REPO, "probe", "superviseur", "mesure_garde.sh")
for f in (UPDATE, FENETRE, GARDE):
    shutil.copy(f, ecrire(os.path.join(SEME_UP, "probe", "superviseur", os.path.basename(f)), ""))
ecrire(os.path.join(SEME_UP, "probe", "bin", "probe_pose.sh"),
       '#!/usr/bin/env bash\nprintf "%s|%s|%s|%s\\n" "$BASH" "$LCARS_JQ_BIN" "$LCARS_CLAUDE_BIN" "$*"'
       ' >> "$FAUX_POSE"\necho "probe_pose: agent posé"\n')
# la pose du superviseur : une doublure qui note le bash qui la joue et la relance demandee
ecrire(os.path.join(SEME_UP, "probe", "superviseur", "probe_superviseur_pose.sh"),
       '#!/usr/bin/env bash\nprintf "sv|%s|%s|%s\\n" "$BASH" "$LCARS_PROBE_RELANCE" "$*" >> "$FAUX_POSE"\n'
       'echo "probe_superviseur_pose: superviseur posé"\n')
git("add", "-A", cwd=SEME_UP)
git("commit", "-q", "-m", "v1", cwd=SEME_UP)
git("push", "-q", FORGE_UP, "HEAD:main", cwd=SEME_UP)
git("clone", "-q", FORGE_UP, CO)
ecrire(os.path.join(SEME_UP, "probe", "NOUVEAU"), "v2\n")
git("add", "-A", cwd=SEME_UP)
git("commit", "-q", "-m", "v2", cwd=SEME_UP)
git("push", "-q", FORGE_UP, "HEAD:main", cwd=SEME_UP)
V2 = git("rev-parse", "HEAD", cwd=SEME_UP)
UPDATE_CO = os.path.join(CO, "probe", "superviseur", "probe_update.sh")
lances = []


def enregistre(argv, timeout, env):
    lances.append(list(argv))
    p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, timeout=timeout, check=False, env=env)
    return p.returncode, p.stdout.decode("utf-8", "replace")


pid = fenetre(True)
raz_appels()
okv, sortie = sv.executer(win(update=UPDATE_CO, commande=enregistre), {"id": "1", "verb": "update"})
check(okv and git("rev-parse", "HEAD", cwd=CO) == V2,
      "ordre update: le checkout suit main de la forge (%s)" % sortie.replace("\n", " | "))
check(lances[:1] == [[GIT_BASH, UPDATE_CO, "essai"]],
      "ordre update: probe_update.sh <nom> joue par le bash de Git, nomme par son chemin, sans sudo (%s)"
      % lances[:1])
check(lire(POSE_APPELS).splitlines()[:1] == ["%s|/x/jq.exe|C:/x/100%%/claude.exe|essai" % GIT_BASH],
      "ordre update: la pose de l'agent rejouee par ce bash, avec les valeurs de la fenetre de l'agent "
      "(jq, claude ; %%%% y est %%) (%s)" % lire(POSE_APPELS).strip())
check(lire(POSE_APPELS).splitlines()[1:] == ["sv|%s|differee|essai" % GIT_BASH]
      and "superviseur reposé ; il se relance lui-même" in sortie,
      "ordre update: puis la pose du superviseur, par ce bash, en relance differee — joue par le "
      "superviseur (LCARS_PROBE_PAR_SUPERVISEUR), il ne rouvre pas la fenetre qui porte l'update (%s)"
      % lire(POSE_APPELS).strip())
pid2 = int(lire(TENIR).split()[0])
check(not vivant(pid) and pid2 != pid and [a for a in appels() if a.startswith("cmd.exe")]
      and "agent relancé (fenêtre lcars-agent)" in sortie and "bash-wsl" not in " ".join(appels()),
      "ordre update: puis la fenetre relancee (arretee, rouverte) ; le bash de WSL jamais lance (%s)"
      % appels())
fenetre(False)

# la garde de mesure de probe_update.sh lit l'etat sous le profil : joue a la main, il ne touche a rien
os.unlink(POSE_APPELS)
avant_co = git("rev-parse", "HEAD", cwd=CO)
sv.mesure(win(), "pose", "campagne")
r = subprocess.run([GIT_BASH, UPDATE_CO, "essai"], capture_output=True, text=True)
check(r.returncode == 1 and "mesure en cours" in r.stderr and not os.path.exists(POSE_APPELS)
      and git("rev-parse", "HEAD", cwd=CO) == avant_co,
      "update: sous Windows, une mesure declaree sous le profil — refus, ni fetch, ni pose (%s)"
      % r.stderr.strip()[:120])
sv.mesure(win(), "leve")
jr = []
check(sv.relancer(win(jr)) == "sortie" and "sa fenêtre (probe_superviseur_tenir.sh" in " ".join(jr),
      "relance: apres update, le superviseur sort et sa fenetre le relance (%s)" % jr)


# ═══ l'ordre rend la main : la fenetre ouverte garde la sortie qu'elle herite (#438) ═══════════════
#
# Sous Windows, la fenetre que `probe_fenetre.sh ouvrir` lance (cmd, `start`, probe_tenir.sh, claude)
# herite la sortie de la commande que le superviseur joue, et la garde tant qu'elle tient l'agent. Le
# superviseur attend sa commande, pas la fenetre : l'ordre rend son resultat au deck, et l'appel
# suivant a lieu. Ces temoins passent par le vrai Machine.run (aucune `commande` injectee). Sous Linux,
# l'ancien tube ne figeait pas (wait, pas communicate) : il attendait la fin de la fenetre jusqu'au
# delai du geste, et rendait 124 — c'est ce rouge qu'ils voient sur l'ancien code ; sous Windows, il
# ne rendait jamais la main. Les delais sont abaisses le temps du temoin, et chaque cycle joue dans un
# fil borne : un superviseur fige ne fige pas le temoin.

class DeckOrdres:
    """`POST /probe` : chaque appel recoit la reponse suivante du script ; ce qu'il recoit est note."""

    def __init__(self):
        self.script = []
        self.recus = []
        deck = self

        class Ho(BaseHTTPRequestHandler):
            def do_POST(self):
                brut_ = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                deck.recus.append({"corps": json.loads(brut_.decode("utf-8")), "t": time.monotonic()})
                corps_ = deck.script.pop(0) if deck.script else {"ok": True, "orders": []}
                out_ = json.dumps(corps_).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out_)))
                self.end_headers()
                self.wfile.write(out_)

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), Ho)
        self.srv.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()


def borne(f, s):
    """f() dans un fil, attendu `s` secondes au plus : (fini, duree)."""
    t0 = time.monotonic()
    fil = threading.Thread(target=f, daemon=True)
    fil.start()
    fil.join(s)
    return not fil.is_alive(), time.monotonic() - t0


def resultats(deck):
    return [r for x in deck.recus for r in x["corps"].get("results", [])]


DECK_O = DeckOrdres()
CONF_W = ecrire(os.path.join(ETAT, "etc", "superviseur.json"),
                json.dumps({"deck": DECK_O.url, "fleet": "f"}) + "\n")
TOKEN_O = ecrire(os.path.join(ETAT, "etc", "token"), JETON + "\n")
GESTE_S, UPDATE_S = sv.FENETRE_GESTE_S, sv.UPDATE_S
sv.FENETRE_GESTE_S, sv.UPDATE_S = 8, 20
ecrire(GARDE_SORTIE, "")

# critere 1 : start, puis restart d'une fenetre ouverte sans claude (relancee entiere)
for verbe in ("start", "restart"):
    if verbe == "start":
        fenetre(False)
    W.procs = []
    DECK_O.script = [{"ok": True, "orders": [{"id": "o-" + verbe, "verb": verbe}]}]
    DECK_O.recus = []
    jo = []
    so = sv.Superviseur(win(jo))
    fini, duree = borne(so.cycle, sv.FENETRE_GESTE_S + 10)
    pid_o = int((lire(TENIR).split() or ["0"])[0])
    check(fini and duree < sv.FENETRE_GESTE_S,
          "fenetre qui garde la sortie: l'ordre %s rend la main avant le delai du geste (%.1f s, delai %d s)"
          % (verbe, duree, sv.FENETRE_GESTE_S))
    fini2, _ = borne(so.cycle, 10)
    rs = resultats(DECK_O)
    r0 = rs[0] if rs else {}
    check(fini and fini2 and len(DECK_O.recus) == 2 and len(rs) == 1 and r0.get("id") == "o-" + verbe
          and r0.get("ok") is True and "fait (0)" in r0.get("sortie", "").splitlines()[0]
          and "maintenant tenue (pid %d)" % pid_o in r0.get("sortie", ""),
          "fenetre qui garde la sortie: le resultat de %s part au deck a l'appel suivant — fait (0), la "
          "fenetre tenue (%s)" % (verbe, (r0.get("sortie") or "aucun resultat").splitlines()[0]))
    check("fenêtre ouverte : elle tient l'agent" in r0.get("sortie", "") and vivant(pid_o),
          "fenetre qui garde la sortie: la sortie du script reste dans le resultat de %s ; la fenetre "
          "n'est pas tuee (pid %d)" % (verbe, pid_o))
    check(not any("sans réponse" in x for x in jo),
          "fenetre qui garde la sortie: %s — aucune commande ne se dit sans reponse (%s)" % (verbe, jo))

# critere 2 : update, par le vrai Machine.run — la fenetre relancee garde la sortie de l'update ; le
# resultat part, puis la relance differee
W.procs = []
DECK_O.script = [{"ok": True, "orders": [{"id": "o-update", "verb": "update"}]}]
DECK_O.recus = []
pid_avant = int(lire(TENIR).split()[0])
ju = []
su = sv.Superviseur(win(ju, update=UPDATE_CO))
fini, duree = borne(lambda: su.boucle(cycles=3), sv.UPDATE_S + 15)
rs = resultats(DECK_O)
r0 = rs[0] if rs else {}
pid_apres = int((lire(TENIR).split() or ["0"])[0])
check(fini and duree < sv.UPDATE_S and r0.get("id") == "o-update" and r0.get("ok") is True
      and "agent relancé (fenêtre lcars-agent)" in r0.get("sortie", "")
      and pid_apres != pid_avant and vivant(pid_apres),
      "fenetre qui garde la sortie: l'update relance la fenetre et rend son resultat au deck (%.1f s, "
      "delai %d s : %s)" % (duree, sv.UPDATE_S, (r0.get("sortie") or "aucun resultat").replace("\n", " | ")))
check(su.fini and len(DECK_O.recus) == 2 and any("relance après update" in x for x in ju),
      "fenetre qui garde la sortie: puis la relance differee — le superviseur sort une fois le resultat "
      "pris par le deck (%d appels, %s)" % (len(DECK_O.recus), ju[-1:] if ju else ju))
os.unlink(GARDE_SORTIE)
fenetre(False)

# critere 4 : une commande qui ne rend pas la main dans son delai — quelle qu'elle soit, ici un script
# du bash de Git — rend 124 et sa mention, et le journal la nomme
LENT = ecrire(os.path.join(TMP, "lent.sh"), "echo debut-du-lent\nsleep 30\n")
jl = []
t0 = time.monotonic()
code_l, sortie_l = win(jl).bash(LENT, "un-argument", timeout=1)
check(code_l == 124 and time.monotonic() - t0 < 10 and "debut-du-lent" in sortie_l
      and "(interrompu après 1 s)" in sortie_l,
      "delai: une commande qui ne rend pas la main rend 124, sa sortie et la mention (%d, %r)"
      % (code_l, sortie_l))
check(len(jl) == 1 and "sans réponse après 1 s" in jl[0] and GIT_BASH in jl[0]
      and "lent.sh un-argument" in jl[0],
      "delai: le journal le dit, avec la commande (%s)" % jl)
sv.FENETRE_GESTE_S, sv.UPDATE_S = GESTE_S, UPDATE_S
os.unlink(CONF_W)
os.unlink(TOKEN_O)
DECK_O.srv.shutdown()

# ═══ l'agent ouvert par un ordre : hors de l'arriere-plan du superviseur (#579) ════════════════════
#
# Sous Windows, le superviseur met ses E/S et sa memoire en arriere-plan (PROCESS_MODE_BACKGROUND_BEGIN,
# a son demarrage). Un process qu'il cree en prend les priorites d'E/S et de memoire, et les transmet a
# ce qu'il lance : la fenetre de l'agent ouverte par un ordre (cmd, `start … /normal`, probe_tenir.sh,
# claude) tournait en memoire 1 et E/S tres basses (winbench2, 09/12) — `/normal` ne rend que la classe
# du processeur. Le decor ne fait pas les priorites de Windows : la doublure de l'API tient le mode du
# superviseur (W.fond), et chaque process que le superviseur cree note ce mode a l'instant de sa
# creation — celui dont Windows le fait heriter, lui et tout ce qu'il lance. Sur l'ancien code, la
# fenetre etait creee en arriere-plan : ces temoins y sont rouges.


class SubprocessNote:
    """subprocess, dont Popen note chaque creation du superviseur et le mode ou il est a cet instant."""

    def __init__(self, w):
        self.w = w
        self.crees = []

    def Popen(self, argv, *a, **kw):
        self.crees.append((" ".join(os.path.basename(str(x)) for x in argv[1:]), self.w.fond))
        return subprocess.Popen(argv, *a, **kw)

    def __getattr__(self, nom):
        return getattr(subprocess, nom)


def ordre_note(w, verbe, **kw):
    """L'ordre `verbe` joue par le vrai Machine.run, le superviseur en arriere-plan comme a son
    demarrage : (ok, sortie, creations [(commande, en arriere-plan ?)], journal)."""
    note, jn = SubprocessNote(w), []
    w.fond, w.modes = False, []
    w.arriere_plan()
    vrai, sv.subprocess = sv.subprocess, note
    try:
        okn, sortien = sv.executer(win(jn, win=w, **kw), {"id": "1", "verb": verbe})
    finally:
        sv.subprocess = vrai
    return okn, sortien, note.crees, jn


WF = FauxWindows()
for verbe, ouverte, geste in (("start", False, "probe_fenetre.sh ouvrir"),
                              ("restart", True, "probe_fenetre.sh relancer")):
    fenetre(ouverte)
    raz_appels()
    okv, sortie, crees, jf = ordre_note(WF, verbe)
    hors = [c for c, fond in crees if not fond]
    check(okv and "maintenant tenue (pid" in sortie and [a for a in appels() if a.startswith("cmd.exe")]
          and hors == [geste],
          "arriere-plan: %s (fenetre %s) — %s, qui ouvre la fenetre de l'agent, est cree hors de "
          "l'arriere-plan du superviseur : la fenetre et claude ont les priorites normales ; rien d'autre "
          "n'en sort (%s)" % (verbe, "sans claude" if ouverte else "fermee", geste, crees))
    check(WF.fond and WF.modes == ["begin", "end", "begin"] and jf == [],
          "arriere-plan: apres %s, le superviseur est rentre en arriere-plan — il n'en est sorti que le "
          "temps de la creation (%s)" % (verbe, WF.modes))

# un restart d'une fenetre qui tient claude : claude termine, la fenetre deja ouverte le relance — rien
# n'est cree, le superviseur ne sort pas de l'arriere-plan
WF.procs = [(4242, '"C:\\x\\claude.exe" --remote-control probe-essai --session-id 1')]
okv, sortie, crees, jf = ordre_note(WF, "restart")
check(okv and WF.termines == [4242] and WF.fond and WF.modes == ["begin"]
      and all(fond for _c, fond in crees),
      "arriere-plan: restart qui termine claude dans sa fenetre — aucune creation hors de l'arriere-plan "
      "(%s, %s)" % (WF.modes, crees))
WF.procs, WF.termines = [], []
okv, sortie, crees, jf = ordre_note(WF, "stop")
check(okv and "maintenant fermée" in sortie and WF.fond and WF.modes == ["begin"]
      and crees and all(fond for _c, fond in crees),
      "arriere-plan: stop n'ouvre rien — probe_fenetre.sh arreter reste en arriere-plan (%s)" % crees)

# update, par le vrai Machine.run : probe_update.sh y rejoue la pose de l'agent (qui peut ouvrir sa
# fenetre) puis la relance — il est cree hors de l'arriere-plan, et tout ce qu'il lance avec lui
fenetre(True)
pid_avant = int(lire(TENIR).split()[0])
raz_appels()
okv, sortie, crees, jf = ordre_note(WF, "update", update=UPDATE_CO)
pid_apres = int((lire(TENIR).split() or ["0"])[0])
hors = [c for c, fond in crees if not fond]
check(okv and "agent relancé (fenêtre lcars-agent)" in sortie and pid_apres != pid_avant
      and [a for a in appels() if a.startswith("cmd.exe")] and hors == ["probe_update.sh essai"],
      "arriere-plan: update — probe_update.sh, qui repose l'agent et relance sa fenetre, est cree hors de "
      "l'arriere-plan du superviseur (%s)" % crees)
check(WF.fond and WF.modes == ["begin", "end", "begin"] and jf == [],
      "arriere-plan: apres update, le superviseur est rentre en arriere-plan (%s)" % WF.modes)
fenetre(False)

# un superviseur qui n'est pas en arriere-plan (SetPriorityClass refuse au demarrage) : rien n'y entre
WF.fond, WF.modes = False, []
note = SubprocessNote(WF)
sv.subprocess, _vrai_sp = note, sv.subprocess
try:
    okv, sortie = sv.executer(win(win=WF), {"id": "1", "verb": "start"})
finally:
    sv.subprocess = _vrai_sp
check(okv and not WF.fond and WF.modes == [],
      "arriere-plan: un superviseur qui n'y etait pas n'y est pas mis par un ordre (%s)" % WF.modes)
fenetre(False)


class FauxWindowsSortieRefusee(FauxWindows):
    def premier_plan(self):
        raise OSError(5, "Accès refusé")


class FauxWindowsRentreeRefusee(FauxWindows):
    def arriere_plan(self):
        if self.modes:
            return False
        return super().arriere_plan()


for faux, attendu in ((FauxWindowsSortieRefusee(), "n'est pas sorti de l'arrière-plan (premier_plan : Accès refusé)"),
                      (FauxWindowsRentreeRefusee(), "n'est pas rentré en arrière-plan (SetPriorityClass refusé)")):
    okv, sortie, crees, jf = ordre_note(faux, "start")
    check(okv and "maintenant tenue (pid" in sortie and len(jf) == 1 and attendu in jf[0],
          "arriere-plan: %s — l'ordre est fait, et le journal le dit (%s)" % (attendu.split(" (")[0], jf))
    fenetre(False)

# le demarrage : le vrai main, sous Windows, met le superviseur en arriere-plan avant sa boucle
WD, jd = FauxWindows(), []
_remplaces = {nom: getattr(sv, nom) for nom in ("Machine", "serveur_info", "serveur_outils",
                                                 "Superviseur", "relancer")}


class _InfoMuette:
    def serve_forever(self, **_kw):
        return None


class _SuperviseurNote:
    def __init__(self, _m, annonce=None):
        self.annonce = annonce

    def boucle(self):
        jd.append("boucle : en arriere-plan" if WD.fond else "boucle : en priorite normale")


sv.Machine = lambda nom, port=None: _remplaces["Machine"](nom, root="", systeme="Windows", home=PROFIL,
                                                          win=WD, git_bash=GIT_BASH, log=jd.append)
sv.serveur_info = lambda _m: _InfoMuette()
sv.serveur_outils = lambda _m: None
sv.Superviseur = _SuperviseurNote
sv.relancer = lambda _m, _p=None: "sortie"
try:
    code_d = sv.main(["run", "essai"])
finally:
    for nom, valeur in _remplaces.items():
        setattr(sv, nom, valeur)
check(code_d == 0 and WD.modes == ["begin"] and "boucle : en arriere-plan" in jd
      and any("superviseur démarré" in x and "E/S en arrière-plan" in x for x in jd),
      "arriere-plan: au demarrage sous Windows, le superviseur y entre avant sa boucle, et le journal le "
      "dit (%s)" % jd)

# Windows.arriere_plan et Windows.premier_plan eux-memes, sur ctypes double : SetPriorityClass du
# process courant, PROCESS_MODE_BACKGROUND_BEGIN (0x00100000) et _END (0x00200000) ; une sortie
# refusee parce que le process n'etait pas en arriere-plan (ERROR_PROCESS_MODE_NOT_BACKGROUND, 403)
# n'est pas une faute


class FauxKernelMode:
    COURANT = 0xFFFFFFFF

    def __init__(self):
        self.appels = []
        self.refus = None
        self.GetCurrentProcess = _fonction(lambda: self.COURANT)
        self.SetPriorityClass = _fonction(self._classe)

    def _classe(self, h, valeur):
        self.appels.append((h, valeur))
        return 0 if self.refus else 1


class FauxWindowsMode(FauxWindows):
    arriere_plan = sv.Windows.arriere_plan
    premier_plan = getattr(sv.Windows, "premier_plan", None)
    PROCESS_MODE_BACKGROUND_BEGIN = sv.Windows.PROCESS_MODE_BACKGROUND_BEGIN
    PROCESS_MODE_BACKGROUND_END = getattr(sv.Windows, "PROCESS_MODE_BACKGROUND_END", None)
    ERROR_PROCESS_MODE_NOT_BACKGROUND = getattr(sv.Windows, "ERROR_PROCESS_MODE_NOT_BACKGROUND", None)

    def __init__(self):
        super().__init__()
        self.k32 = FauxKernelMode()
        self.ct = FauxCtypesEnv({})
        self.ct.get_last_error = lambda: self.k32.refus


WM = FauxWindowsMode()
check(WM.arriere_plan() is True and WM.k32.appels == [(FauxKernelMode.COURANT, 0x00100000)],
      "arriere-plan: Windows.arriere_plan — SetPriorityClass(GetCurrentProcess(), "
      "PROCESS_MODE_BACKGROUND_BEGIN = 0x00100000) (%s)" % WM.k32.appels)
check(callable(WM.premier_plan), "arriere-plan: Windows.premier_plan existe")
if callable(WM.premier_plan):
    WM.k32.appels = []
    _sorti = WM.premier_plan()
    WM.k32.refus = 403
    _pas_dedans = WM.premier_plan()
    WM.k32.refus = 5
    try:
        WM.premier_plan()
        _faute = None
    except OSError as exc:
        _faute = exc
    check(_sorti is True and _pas_dedans is False and isinstance(_faute, OSError)
          and WM.k32.appels == [(FauxKernelMode.COURANT, 0x00200000)] * 3,
          "arriere-plan: Windows.premier_plan — SetPriorityClass(GetCurrentProcess(), "
          "PROCESS_MODE_BACKGROUND_END = 0x00200000) ; vrai fait, faux hors de l'arriere-plan (403), "
          "OSError sinon (%s, %s, %r)" % (_sorti, _pas_dedans, _faute))


# ═══ les outils de l'agent : TCP sur 127.0.0.1, derriere une cle ════════════════════════════════════

mo = win()
srv_o = sv.serveur_outils(mo)
porte = json.loads(lire(os.path.join(ETAT, "etc", "outils.json")))
check(isinstance(srv_o, sv.ServeurOutilsLocal) and srv_o.chemin == os.path.join(ETAT, "etc", "outils.json")
      and srv_o.sock.family == socket.AF_INET and srv_o.sock.getsockname()[0] == "127.0.0.1"
      and porte["hote"] == "127.0.0.1" and porte["port"] == srv_o.sock.getsockname()[1]
      and re.fullmatch(r"[0-9a-f]{64}", porte["cle"]) and porte["cle"] == srv_o.cle,
      "outils: en TCP sur 127.0.0.1 seul, a un port du systeme ; la porte (port, cle) publiee sous la "
      "configuration (%s)" % (srv_o.sock.getsockname()[:2],))
check(not os.path.exists(os.path.join(ETAT, "outils", "outils.sock")),
      "outils: aucune socket AF_UNIX sous Windows")
threading.Thread(target=srv_o.servir, daemon=True).start()


def adresses_hors_bouclage():
    out = set()
    for cible in ("192.0.2.1", "198.51.100.1"):
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
                s.connect((cible, 9))
                out.add(s.getsockname()[0])
        except OSError:
            pass
    try:
        out.update(socket.gethostbyname_ex(socket.gethostname())[2])
    except OSError:
        pass
    return sorted(a for a in out if not a.startswith("127."))


joints = []
hors = adresses_hors_bouclage()
for a in hors:
    try:
        socket.create_connection((a, porte["port"]), timeout=2).close()
        joints.append(a)
    except OSError:
        pass
check(joints == [],
      "outils: le port n'est pas joignable par une adresse de la machine hors de la boucle (%s)"
      % (hors or "aucune adresse hors bouclage ici : la preuve est l'ecoute sur 127.0.0.1"))


def brut(msg):
    s = socket.create_connection(("127.0.0.1", porte["port"]), timeout=5)
    s.sendall((json.dumps(msg) + "\n").encode())
    ligne = s.makefile("rb").readline()
    s.close()
    return json.loads(ligne)


r1 = brut({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
r2 = brut({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "_cle": "0" * 64})
r3 = brut({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "_cle": porte["cle"]})
check(r1.get("error", {}).get("code") == -32001 and r2.get("error", {}).get("code") == -32001
      and "result" not in r1 and "result" not in r2,
      "outils: sans la cle, ou avec une autre, rien n'est servi (-32001)")
check([t["name"] for t in r3["result"]["tools"]] == [o["name"] for o in sv.OUTILS],
      "outils: avec la cle publiee, le catalogue")
pont = sv.Pont(root="", home=AGENT, systeme="Windows", home_compte=PROFIL, attente_s=2)
check(pont.porte == os.path.join(ETAT, "etc", "outils.json") and pont.work == os.path.join(AGENT, "work"),
      "outils: le pont lit la porte sous le profil du compte, et travaille sous le repertoire de l'agent")
rep_o = pont.traiter({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                      "params": {"name": "mesure", "arguments": {"action": "pose", "raison": "bench"}}})
check(not rep_o["result"]["isError"] and os.path.isfile(os.path.join(ETAT, "mesure", "en-cours")),
      "outils: la mesure posee par le pont, sous le profil du compte")
sv.mesure(win(), "leve")
srv_o.fermer()
check(not os.path.exists(os.path.join(ETAT, "etc", "outils.json")),
      "outils: a l'arret, le serveur retire sa porte")


# ─── de bout en bout : le pont lance par la commande de mcp-fleet.json, sur ce canal ───────────────

# le canal de Windows, sous une racine que le pont (Linux ici) lit : la porte seule, aucune socket
R2 = os.path.join(TMP, "r2")
for dd in (sv.MESURE_DIR, sv.OUTILS_DIR, sv.MIROIRS_DIR, os.path.dirname(sv.OUTILS_PORTE)):
    os.makedirs(R2 + dd)
J2 = []
M2 = sv.Machine("essai", root=R2, systeme="Linux", forge_url="", log=J2.append)
SRV2 = sv.ServeurOutilsLocal(sv.Outils(M2), R2 + sv.OUTILS_PORTE)
threading.Thread(target=SRV2.servir, daemon=True).start()
HOME2 = os.path.join(TMP, "home", "lcars-agent")
os.makedirs(os.path.join(HOME2, ".lcars"))
os.symlink(SUT, os.path.join(HOME2, ".lcars", "superviseur.py"))
os.makedirs(os.path.join(HOME2, "work"))
with open(MCP_CONF, encoding="utf-8") as fh:
    ENTREE = json.load(fh)["mcpServers"][sv.OUTILS_SERVEUR]
# le PATH de l'agent : le vrai bash d'abord (celui de Git, sous Windows), sans le bash de WSL du temoin
PATH_AGENT = os.pathsep.join(p for p in os.environ["PATH"].split(os.pathsep) if p != FAUX)
p = subprocess.Popen([ENTREE["command"]] + ENTREE["args"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE, text=True, cwd=os.path.join(HOME2, "work"), bufsize=1,
                     env={"HOME": HOME2, "PATH": PATH_AGENT, "LCARS_PROBE_ROOT": R2, "LANG": "C.UTF-8"})
n_rpc = [0]


def rpc(methode, params=None):
    n_rpc[0] += 1
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n_rpc[0], "method": methode,
                              "params": params or {}}) + "\n")
    p.stdin.flush()
    return json.loads(p.stdout.readline())


init = rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}})
liste = rpc("tools/list")
check(init.get("result", {}).get("protocolVersion") == "2024-11-05"
      and [t["name"] for t in liste.get("result", {}).get("tools", [])] == [o["name"] for o in sv.OUTILS],
      "bout en bout: le pont lance par la commande de mcp-fleet.json rend le catalogue du serveur TCP")
check(not os.path.exists(R2 + sv.OUTILS_SOCK), "bout en bout: aucune socket AF_UNIX — le pont a pris la porte")
rep = rpc("tools/call", {"name": "mesure", "arguments": {"action": "pose", "raison": "bench"}})
res = rep.get("result", {})
dep = json.loads(res["content"][0]["text"]) if res.get("content") else {}
check(not res.get("isError", True) and dep.get("en_cours") is True and dep.get("raison") == "bench"
      and os.path.isfile(R2 + sv.MESURE),
      "bout en bout: un appel d'outil par ce canal — la mesure posee (%s)" % dep)
check(any("outil mesure : fait" in x for x in J2), "bout en bout: l'appel est servi par le serveur TCP")
p.stdin.close()
p.wait(timeout=10)
check(p.returncode == 0, "bout en bout: le pont sort en 0 a la fin de son entree")
SRV2.fermer()

# ═══ Linux inchange : le serveur HTTP garde SO_REUSEADDR ; rien en dur ══════════════════════════════

check(sv.Serveur.allow_reuse_address is (not hasattr(socket, "SO_EXCLUSIVEADDRUSE")),
      "serveur: SO_REUSEADDR hors de Windows ; SO_EXCLUSIVEADDRUSE la ou il existe")
# ═══ syncthing : la sante que le `tenir` de l'agent mesure, lue par le superviseur sous Windows ═══════════
# Le `tenir` (probe/bin/probe_syncthing.py) tourne sous sous Windows, sous le compte de l'humain : il ecrit
# la sante dans l'echange de ce compte, que le superviseur lit. L'API de Syncthing est un double.

import importlib.util as _ilu  # noqa: E402
import types as _types  # noqa: E402
from http.server import BaseHTTPRequestHandler as _BH, ThreadingHTTPServer as _THS  # noqa: E402

_spec_st = _ilu.spec_from_file_location("probe_syncthing", os.path.join(REPO, "probe", "bin", "probe_syncthing.py"))
st = _ilu.module_from_spec(_spec_st)
_spec_st.loader.exec_module(st)
_vrai_platform = st.platform
st.platform = _types.SimpleNamespace(system=lambda: "Windows", machine=lambda: "AMD64")
ST_ECHANGE = st.echange_de(PROFIL)
ST_PLATEFORME = st.plateforme_courante()
st.platform = _vrai_platform
ms = win()
check(ST_PLATEFORME == "windows-amd64" and ST_ECHANGE == os.path.dirname(ms.path(sv.SYNCTHING_SANTE))
      and ST_ECHANGE == os.path.dirname(ms.path(sv.SYNCTHING_APPAREIL)),
      "syncthing: sous Windows, le `tenir` ecrit la sante la ou le superviseur la lit (%s)" % ST_ECHANGE)
ST_CLE = "CLE-API-windows-amd64-0123456789"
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
_st_home = os.path.join(PROFIL, ".lcars", "syncthing")
os.makedirs(_st_home, exist_ok=True)
os.makedirs(ST_ECHANGE, exist_ok=True)
with open(os.path.join(_st_home, "config.xml"), "w", encoding="utf-8") as fh:
    fh.write('<configuration version="52"><device id="%s" name="x"><address>dynamic</address></device>'
             '<gui enabled="true" tls="false"><address>127.0.0.1:%d</address><apikey>%s</apikey></gui>'
             '<options></options><defaults></defaults></configuration>' % (ST_MOI, _api.server_address[1], ST_CLE))
st.ecrire_json(os.path.join(ST_ECHANGE, st.PAIRS), {"dossier": "dossier-de-la-fleet", "pairs": {"probe-b": ST_PAIR}})
_t = st.Teneur("essai", os.path.join(TMP, "binaires"), PROFIL, ST_ECHANGE, plateforme=ST_PLATEFORME, fenetre=0)
_t.appliquer(ST_MOI, "v9.9.9")
_t.mesurer()
_s = sv._syncthing(ms)
check(_s.get("appareil") == ST_MOI and (_s.get("sante") or {}).get("etat") == "sain"
      and _s["sante"].get("pairs") == {"connectes": 1, "configures": 1}
      and isinstance(_s["sante"].get("disque", {}).get("libre"), int),
      "syncthing: sous Windows, la sante mesuree par le `tenir` — saine, 1 pair connecte sur 1, l'espace libre "
      "de la boite — est dans la description, a cote de l'appareil (%s)" % _s.get("sante"))
st_connecte[0] = False
_t.mesurer()
check((sv._syncthing(ms).get("sante") or {}).get("etat") == "aucun_pair",
      "syncthing: sous Windows, aucun pair connecte, la fenetre passee — « aucun_pair »")
_brute = json.loads(lire(os.path.join(ST_ECHANGE, st.SANTE)))
_vieux = win(now=lambda: _brute["mesure"] + sv.SYNCTHING_MUETTE_S + 1)
check((sv._syncthing(_vieux).get("sante") or {}).get("etat") == "muet",
      "syncthing: sous Windows, une sante qui n'est plus mesuree se dit muette")
check(ST_CLE not in json.dumps(sv._syncthing(ms)) and ST_CLE not in lire(os.path.join(ST_ECHANGE, st.SANTE)),
      "syncthing: sous Windows, la cle d'API n'est ni dans la sante ecrite ni dans la description")
_api.shutdown()
_api.server_close()

en_dur = []
for f in sorted(os.listdir(os.path.dirname(SUT))):
    texte = lire(os.path.join(os.path.dirname(SUT), f))
    en_dur += ["%s: %s" % (f, x.group(0)) for x in re.finditer(
        r"[A-Za-z]:[\\/]+Users[\\/]+[A-Za-z0-9_.-]+|/c/Users/[A-Za-z0-9_.-]+", texte)]
check(not en_dur, "compte: aucun profil ni machine ecrit en dur dans probe/superviseur/ (%s)" % en_dur)

for v in VIVANTS:
    try:
        os.kill(v, signal.SIGKILL)
    except ProcessLookupError:
        pass
fenetre(False)
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
