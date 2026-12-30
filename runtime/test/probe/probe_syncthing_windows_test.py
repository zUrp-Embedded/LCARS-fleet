#!/usr/bin/env python3
# L'arret de Syncthing sous Windows (probe/bin/probe_syncthing.py : `Anciens`, `Teneur.liberer`,
# `Gardien.terminer`) : aucun nouveau Syncthing n'est lance tant qu'un ancien tourne sur la base de la
# probe (#607). Et le journal que le `tenir`, son gardien et Syncthing y partagent (`ouvrir_journal`) :
# aucune ligne n'en recouvre une autre (#608).
#
# CE QUI TOURNE : le vrai programme, par sa ligne de commande (`tenir --boucle`, son `garder`, `secours`,
# `arreter`), dans des process a lui. Ce fichier est aussi son lanceur : appele avec l'une de ces
# commandes, il charge le programme sous le nom de systeme « Windows », ses delais raccourcis (DELAIS), et
# l'API de Windows doublee sur /proc (`Double`). Le faux syncthing.exe a la forme du vrai : `serve` lance
# un enfant du meme argv, c'est l'enfant qui tient la base (un verrou), et un second `serve` sur la meme
# base sort en 1 (« Failed to acquire lock »). L'API de Syncthing repond toujours « tout va bien », comme
# l'orphelin de winbench2 : une sante qui ne regarderait qu'elle dirait `sain`.
#
# Un `taskkill` factice est dans le PATH : le programme ne l'appelle pas, mais le code d'avant #607 si, ce
# qui permet de jouer ce temoin contre lui et de le voir rougir pour ce qu'il epingle.
#
# CE QUI EST EPINGLE :
#   · l'arret refuse, ou accepte sans effet : il est rejoue, aucun `serve` n'est lance tant que l'ancien
#     vit, le `tenir` bat (son gardien ne le reprend pas au-dela du delai de garde), la sante dit `muet`
#     et le pid, le journal aussi, `secours etat` repond ; l'ancien parti, Syncthing est relance ;
#   · un orphelin (son parent mort) est arrete avant le lancement : au demarrage du `tenir`, meme d'une
#     version anterieure ; apres une sortie de Syncthing ; par `secours relancer` et avant le
#     `reset-database` de `secours reindexer` ;
#   · le `tenir` fige : son gardien le relance quand il est sorti, jamais avant, et le `tenir` relance ne
#     lance rien tant que l'ancien Syncthing vit ;
#   · le Syncthing d'un humain (un autre `--home`), orphelin ou non, du meme binaire ou non, n'est jamais
#     arrete ; un pid que Windows redonne a un autre process non plus ;
#   · l'arret du `tenir` demande pendant qu'un ancien resiste : il sort, et le dit ;
#   · le journal, tout au long de ces scenarios (relances de Syncthing, du `tenir`, par le gardien) : le
#     faux Syncthing y ecrit sans arret, et chaque ligne de chacun des trois y est, entiere, une fois. Les
#     fichiers sont doubles comme Windows les tient (`fichiers_windows`) : un ajout de Python n'y est
#     qu'un deplacement a la fin avant d'ecrire, et ne suit pas le fichier herite ;
#   · Syncthing ecrit au fichier lui-meme, pas a un tube : un `tenir` fige ne le bloque pas.

import collections
import importlib.util
import io
import json
import ntpath
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import types
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True

ICI = os.path.abspath(__file__)
SUT = os.environ.get("LCARS_TEMOIN_SUT") or os.path.join(
    os.path.dirname(ICI), "..", "..", "..", "probe", "bin", "probe_syncthing.py")
GARDE = 8
DELAIS = {"PERIODE_S": 0.5, "PAS_S": 0.1, "PAUSE_S": 0.2, "SORTIE_S": 1, "COMMANDE_S": 5, "MESURE_S": 0.3,
          "GARDE_S": GARDE}


def proc(pid):
    """(l'heure de lancement, l'argv) d'un process qui tourne, ou None (sorti, ou zombie)."""
    try:
        with open("/proc/%d/stat" % pid) as fh:
            champs = fh.read().rsplit(")", 1)[-1].split()
        with open("/proc/%d/cmdline" % pid, "rb") as fh:
            argv = [x.decode("utf-8", "replace") for x in fh.read().split(b"\0")[:-1]]
    except OSError:
        return None
    return None if champs[0] in ("Z", "X") or not argv else (champs[19], argv)


def est_syncthing(argv):
    return len(argv) > 1 and os.path.basename(argv[1]) == "syncthing.exe"


class Double:
    """
    Ce que `ProcessusWindows` rend, sur /proc. Un process ouvert est (pid, son heure de lancement). Le
    mode est lu dans $TEMOIN/mode : « refus », Windows refuse l'arret d'un Syncthing ; « sourd », il
    l'accepte et le process ne sort pas ; « refus-tout », il refuse aussi celui du `tenir` ; sinon le
    process est tue. Chaque arret demande est note dans $TEMOIN/arrets.
    """

    def syncthings(self):
        return [int(p) for p in os.listdir("/proc") if p.isdigit() and est_syncthing((proc(int(p)) or (0, []))[1])]

    def ouvrir(self, pid):
        lu = proc(pid)
        return (pid, lu[0]) if lu else None

    def fermer(self, h):
        pass

    def identite(self, h):
        lu = proc(h[0])
        return (lu[1][1], lu[1][1:]) if lu and lu[0] == h[1] else None

    def terminer(self, h):
        lu = proc(h[0])
        with open(os.path.join(os.environ["TEMOIN"], "arrets"), "a") as fh:
            fh.write("%d\n" % h[0])
        if lu is None or lu[0] != h[1]:
            return "sorti"
        mode = lire(os.path.join(os.environ["TEMOIN"], "mode"))
        if mode == "refus-tout" or (mode == "refus" and est_syncthing(lu[1])):
            return "OpenProcess : Accès refusé. (5)"
        if mode != "sourd" or not est_syncthing(lu[1]):
            os.kill(h[0], signal.SIGKILL)
        return None

    def sorti(self, h, s):
        fin = time.monotonic() + s
        while True:
            lu = proc(h[0])
            if lu is None or lu[0] != h[1]:
                return True
            if time.monotonic() >= fin:
                return False
            time.sleep(0.02)


def lire(p):
    try:
        # une ligne coupee au milieu d'un caractere se lit, et rougit pour ce qu'elle est
        with open(p, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def charger(delais):
    """Le programme, sous Windows, ses delais remplaces dans sa source (ils sont aussi des valeurs par
    defaut de ses fonctions)."""
    source = lire(SUT)
    for nom, v in delais.items():
        source, n = re.subn(r"(?m)^%s = [0-9]+$" % nom, "%s = %s" % (nom, v), source)
        assert n == 1, nom
    st = types.ModuleType("probe_syncthing")
    st.__spec__ = importlib.util.spec_from_loader("probe_syncthing", None)
    # ce que le programme relance de lui-meme (son gardien) repasse par ce lanceur
    st.__file__ = ICI
    exec(compile(source, SUT, "exec"), st.__dict__)
    st.platform = types.SimpleNamespace(system=lambda: "Windows", machine=lambda: "AMD64")
    st.ProcessusWindows = Double
    return st


# les droits d'ecrire ailleurs qu'a la fin : FILE_WRITE_DATA, GENERIC_ALL, GENERIC_WRITE
ECRIRE_PARTOUT = 0x2 | 0x10000000 | 0x40000000
# ce qu'un autre process a le temps d'ecrire entre le deplacement a la fin et l'ecriture
ENTRE_DEUX = 0.03


class AjoutPython(io.FileIO):
    """Un fichier que Python ouvre en ajout sous Windows : ouvert sans O_APPEND, il se deplace a la fin
    avant chaque ecriture. Qui herite du descripteur ecrit a la position ou il le recoit."""

    def __init__(self, chemin):
        super().__init__(chemin, "wb", opener=lambda c, _f: OS_OPEN(c, os.O_WRONLY | os.O_CREAT, 0o666))
        self.seek(0, os.SEEK_END)

    def write(self, octets):
        self.seek(0, os.SEEK_END)
        time.sleep(ENTRE_DEUX)
        return super().write(octets)


OS_OPEN = os.open


def creer_fichier(chemin, acces, partage, creation):
    """CreateFileW : Windows ne tient l'ajout que sans aucun droit d'ecrire ailleurs."""
    assert creation == 4 and partage & 0x3 == 0x3 and acces & (0x4 | ECRIRE_PARTOUT), (acces, partage, creation)
    fd = OS_OPEN(chemin, os.O_WRONLY | os.O_CREAT | (0 if acces & ECRIRE_PARTOUT else os.O_APPEND), 0o666)
    os.lseek(fd, 0, os.SEEK_END)
    return fd


def fichiers_windows(st):
    """Les fichiers que le programme ouvre en ajout, comme Windows les tient."""
    def ouvrir(chemin, mode="r", *args, **kw):
        if "a" not in mode:
            return open(chemin, mode, *args, **kw)
        brut = AjoutPython(chemin)
        return brut if "b" in mode else io.TextIOWrapper(io.BufferedWriter(brut), encoding=kw.get("encoding"))

    def os_open(chemin, drapeaux, *args, **kw):
        fd = OS_OPEN(chemin, drapeaux & ~os.O_APPEND, *args, **kw)
        if drapeaux & os.O_APPEND:
            os.lseek(fd, 0, os.SEEK_END)
        return fd
    os.open = os_open
    st.open = ouvrir
    st.creer_fichier_windows = creer_fichier
    st.msvcrt = types.SimpleNamespace(open_osfhandle=lambda h, _drapeaux: h)
    return st


if len(sys.argv) > 1:
    sys.exit(fichiers_windows(charger(DELAIS)).main(sys.argv[1:]))

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


def attendre(cond, borne=60):
    fin = time.monotonic() + borne
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


def vivant(pid):
    return proc(pid) is not None


def tuer(pid, sig=signal.SIGKILL):
    try:
        os.kill(pid, sig)
    except OSError:
        pass


TMP = os.path.realpath(tempfile.mkdtemp(prefix="probe-syncthing-windows-"))
MOI = "DYSOMAJ-DWUW2BY-DZML4BY-AUDPBVS-XR7Q3TY-CUC6JHZ-WXCWL6V-7S2JSA3"
PAIR = "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2"
AUTRE = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"

FAUX = """#!%(py)s
import fcntl, json, os, stat, subprocess, sys, time
args = sys.argv[1:]
home = args[args.index("--home") + 1]
def note(**d):
    with open(os.path.join(home, "trace"), "a") as fh:
        fh.write(json.dumps(dict(d, pid=os.getpid())) + "\\n")
def prendre():
    global base
    base = open(os.path.join(home, "base"), "a")
    try:
        fcntl.flock(base, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except OSError:
        return False
if args[0] == "generate":
    with open(os.path.join(home, "config.xml"), "w") as fh:
        fh.write(%(conf)r)
    open(os.path.join(home, "cert.pem"), "w").write("cert factice")
elif args[0] == "device-id":
    print(%(moi)r)
elif args[:2] == ["debug", "reset-database"]:
    libre = prendre()
    note(cmd="reset", libre=libre)
    sys.exit(0 if libre else 1)
elif not os.environ.get("STMONITORED"):
    libre = prendre()
    base.close()
    if not os.environ.get("FAUX_ATTEND"):
        note(cmd="serve", libre=libre)
    sys.exit(subprocess.run([sys.argv[0]] + args, env=dict(os.environ, STMONITORED="1")).returncode)
else:
    # FAUX_ATTEND : un orphelin qui attend la base au lieu de sortir, et la prend des qu'elle est libre
    while not prendre():
        if not os.environ.get("FAUX_ATTEND"):
            print("Failed to acquire lock", flush=True)
            sys.exit(1)
        time.sleep(0.02)
    note(cmd="base")
    # une ligne par ecriture, comme Syncthing ; `ecrites` : celles qui sont parties au journal
    journal = stat.S_ISREG(os.fstat(1).st_mode)
    n = 0
    while True:
        if journal:
            n += 1
            ligne = "syncthing %%d ligne %%d" %% (os.getpid(), n)
            os.write(1, (ligne + "\\n").encode())
            with open(os.path.join(home, "ecrites"), "a") as fh:
                fh.write(ligne + "\\n")
        time.sleep(0.01)
"""

TASKKILL = """#!%(py)s
import os, signal, subprocess, sys, time
try:
    mode = open(os.path.join(os.environ["TEMOIN"], "mode")).read()
except OSError:
    mode = ""
open(os.path.join(os.environ["TEMOIN"], "taskkill"), "a").write(" ".join(sys.argv[1:]) + "\\n")
if mode in ("refus", "refus-tout") and ("/T" in sys.argv or mode == "refus-tout"):
    sys.exit(1)
if mode == "sourd" and "/T" in sys.argv:
    time.sleep(60)
pids = [int(sys.argv[-1])]
if "/T" in sys.argv:
    liens = [[int(y) for y in x.split()] for x in subprocess.run(["ps", "-axo", "pid=,ppid="], capture_output=True,
                                                                 text=True).stdout.splitlines()]
    for p in pids:
        pids += [a for a, b in liens if b == p]
for p in pids:
    os.kill(p, signal.SIGKILL)
"""


class Api(BaseHTTPRequestHandler):
    """L'API de Syncthing, toujours saine."""

    def do_GET(self):
        b = json.dumps({"/rest/system/connections": {"connections": {PAIR: {"connected": True}, AUTRE: {"connected": True}}},
                        "/rest/db/status": {"state": "idle", "error": "", "pullErrors": 0, "needTotalItems": 0,
                                            "needBytes": 0, "sequence": 3}}[self.path.split("?", 1)[0]]).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *_a):
        pass


api = ThreadingHTTPServer(("127.0.0.1", 0), Api)
threading.Thread(target=api.serve_forever, daemon=True).start()
CONF = ('<configuration version="52"><device id="%s" name="x"><address>dynamic</address></device>'
        '<gui enabled="true" tls="false"><address>127.0.0.1:%d</address><apikey>factice</apikey></gui>'
        '<options></options><defaults></defaults></configuration>' % (MOI, api.server_address[1]))


def ecrire(p, texte, mode=0o644):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(texte)
    os.chmod(p, mode)


def binaire(p):
    ecrire(p, FAUX % {"py": sys.executable, "conf": CONF, "moi": MOI}, 0o755)
    return p


class Poste:
    """Un poste Windows factice : le profil de l'humain, la racine du binaire de la probe (la version
    figee v9.9.9, et v0.0.1 d'avant), et ce qui y tourne."""

    def __init__(self, nom):
        self.base = os.path.join(TMP, nom)
        self.home = os.path.join(self.base, "profil")
        self.racine = os.path.join(self.home, ".lcars", "binaires", "syncthing")
        self.st_home = os.path.join(self.home, ".lcars", "syncthing")
        self.echange = os.path.join(self.home, ".lcars-probe", "syncthing")
        self.fichier_journal = os.path.join(self.home, ".lcars", "log", "syncthing.log")
        self.exe = binaire(os.path.join(self.racine, "v9.9.9", "syncthing.exe"))
        self.ancien_exe = binaire(os.path.join(self.racine, "v0.0.1", "syncthing.exe"))
        os.makedirs(self.echange)
        os.makedirs(self.st_home)
        ecrire(os.path.join(self.base, "bin", "taskkill"), TASKKILL % {"py": sys.executable}, 0o755)
        fige = os.path.join(self.base, "fige.json")
        ecrire(fige, json.dumps({"version": "v9.9.9", "source": "file:///absent/", "plateformes": {
            "windows-amd64": {"archive": "x.zip", "sha256": "0" * 64}}}))
        self.env = dict(os.environ, HOME=self.home, TEMOIN=self.base, LCARS_PROBE_SYNCTHING_FIGE=fige,
                        LCARS_TEMOIN_SUT=SUT, PATH=os.path.join(self.base, "bin") + ":" + os.environ["PATH"])
        self.env.pop("STMONITORED", None)
        self.lances = []
        self.pairs({"laptop": PAIR})

    def pairs(self, pairs):
        ecrire(os.path.join(self.echange, "pairs.json"), json.dumps({"dossier": "dossier", "pairs": pairs}))

    def mode(self, m):
        p = os.path.join(self.base, "mode")
        ecrire(p + ".tmp", m)
        os.replace(p + ".tmp", p)

    def jouer(self, *args):
        p = subprocess.Popen([sys.executable, "-B", ICI] + list(args), env=self.env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return p

    def tenir(self):
        with open(os.path.join(self.base, "sortie"), "ab") as fh:
            p = subprocess.Popen([sys.executable, "-B", ICI, "tenir", "essai", self.racine, "--boucle", "--journal",
                                  self.fichier_journal], env=self.env, stdin=subprocess.DEVNULL, stdout=fh, stderr=fh)
        self.lances.append(p)
        return p

    def serve(self, exe, home, attend=False, orphelin=True):
        """Un Syncthing lance hors du `tenir` ; `orphelin` : son parent tue → le pid de l'enfant."""
        os.makedirs(home, exist_ok=True)
        env = dict(self.env, FAUX_ATTEND="1") if attend else self.env
        p = subprocess.Popen([exe, "serve", "--home", home, "--no-browser"], env=env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.lances.append(p)

        def enfant():
            return [int(x) for x in os.listdir("/proc") if x.isdigit() and int(x) != p.pid
                    and (proc(int(x)) or (0, []))[1][1:] == [exe, "serve", "--home", home, "--no-browser"]]
        attendre(lambda: enfant() and (attend or lire(os.path.join(home, "trace")).count('"base"')))
        pid = enfant()[0]
        if orphelin:
            p.kill()
            p.wait()
        return pid

    def trace(self, cmd):
        return [x for x in (json.loads(y) for y in lire(os.path.join(self.st_home, "trace")).splitlines())
                if x["cmd"] == cmd]

    def sante(self):
        return json.loads(lire(os.path.join(self.echange, "sante.json")) or "{}")

    def journal(self):
        return lire(self.fichier_journal)

    def arrets(self, pid):
        return lire(os.path.join(self.base, "arrets")).split().count(str(pid))

    def tourne(self, n):
        """Le n-ieme `serve` tient la base, et la sante est saine."""
        return attendre(lambda: len(self.trace("serve")) == n and self.trace("base")
                        and vivant(self.trace("base")[-1]["pid"]) and self.sante().get("etat") == "sain")

    def seul(self):
        """Aucun `serve` n'a trouve la base prise : l'ancien etait parti a chaque lancement."""
        return all(x["libre"] for x in self.trace("serve") + self.trace("reset")) \
            and "Failed to acquire lock" not in self.journal()

    def journal_entier(self):
        """Le journal, tout arrete, contre ce que chacun dit y avoir ecrit : le `tenir` et son gardien
        disent chaque ligne sur leur sortie aussi, le faux Syncthing note les siennes. → (les lignes
        dites, celles de Syncthing, celles qui manquent ou sont doublees, celles que personne n'a ecrites
        ainsi)."""
        lues = collections.Counter(re.sub(r"^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} (?=probe_syncthing: )", "", x)
                                   for x in self.journal().split("\n")[:-1])
        dites = [x for x in lire(os.path.join(self.base, "sortie")).splitlines() if x.startswith("probe_syncthing: ")]
        ecrites = lire(os.path.join(self.st_home, "ecrites")).splitlines()
        attendues = collections.Counter(dites + ecrites)
        # un process tue entre son ecriture au journal et sa note : sa derniere ligne, entiere, en plus
        en_plus = [x for x in lues - attendues if not re.fullmatch(r"syncthing [0-9]+ ligne [0-9]+", x)]
        return len(dites), len(ecrites), list(attendues - lues), en_plus

    def fermer(self):
        self.mode("")
        p = self.jouer("arreter")
        p.communicate(timeout=60)
        # le verrou rendu, le `tenir` finit de sortir : son code est le sien, pas celui du menage
        attendre(lambda: not any({"tenir", self.racine} <= set((proc(int(x)) or (0, []))[1])
                                 for x in os.listdir("/proc") if x.isdigit()), 30)
        for x in os.listdir("/proc"):
            argv = (proc(int(x)) or (0, []))[1] if x.isdigit() else []
            if any(self.base in a for a in argv) and int(x) != os.getpid():
                tuer(int(x))
        return p.returncode


def verifier_journal(p, nom):
    """Le journal d'un poste ferme : rien n'y manque, rien n'y est coupe."""
    dites, ecrites, manquent, en_plus = p.journal_entier()
    check(dites and ecrites and not manquent and not en_plus,
          "journal (%s): les %d lignes du `tenir` et de son gardien et les %d de Syncthing y sont toutes, entieres — "
          "%d manquent %s, %d en plus %s" % (nom, dites, ecrites, len(manquent), manquent[:3], len(en_plus), en_plus[:3]))


def attend_refus(p, pid):
    return attendre(lambda: "ne se laisse pas arrêter : pid %d" % pid in p.journal()
                    and p.sante().get("etat") == "muet" and "pid %d" % pid in p.sante().get("raison", ""))


# ─── l'arret refuse, au-dela du delai de garde ────────────────────────────────────────────────────

P = Poste("refus")
P.tenir()
check(P.tourne(1), "refus: Syncthing tourne, sain")
ancien = P.trace("base")[-1]["pid"]
P.mode("refus")
P.pairs({"laptop": PAIR, "probe-b": AUTRE})
check(attend_refus(P, ancien), "refus: l'ancien ne se laisse pas arreter — la sante (muet) et le journal le disent, "
      "avec son pid (%s)" % P.sante().get("raison"))
etats, fin = set(), time.monotonic() + GARDE + 3
n0 = P.arrets(ancien)
while time.monotonic() < fin:
    etats.add(P.sante().get("etat"))
    time.sleep(0.1)
check(vivant(ancien) and len(P.trace("serve")) == 1,
      "refus: l'ancien vit encore, aucun nouveau Syncthing n'est lance (%d lances)" % len(P.trace("serve")))
check(P.arrets(ancien) >= n0 + 3, "refus: l'arret est rejoue (%d puis %d fois)" % (n0, P.arrets(ancien)))
check(etats == {"muet"} and "Syncthing est sorti en" not in P.journal(),
      "refus: ni `sain` (l'API de l'ancien repond pourtant), ni « Syncthing est sorti en 1 » en boucle (%s)" % etats)
check("ne bat plus" not in P.journal(), "refus: le `tenir` bat pendant qu'il insiste — son gardien (%d s) ne le reprend pas"
      % GARDE)
sec = P.jouer("secours", "etat")
rep = json.loads(sec.communicate(timeout=60)[0])["tenir"]
check(sec.returncode == 0 and rep["repond"] and "pid %d" % ancien in rep["issue"],
      "refus: `secours etat` repond pendant ce temps, et dit le pid (%s)" % rep)
P.mode("")
check(P.tourne(2) and not vivant(ancien) and P.seul(),
      "refus: l'ancien parti, Syncthing est relance, seul sur la base, et la sante redevient saine")
check("arrêté (pid %d)" % ancien in P.journal(), "refus: le journal dit l'ancien arrete")
check(not os.path.exists(os.path.join(P.base, "taskkill")), "aucune commande externe : `taskkill` n'est pas appele")

# ─── l'arret accepte, et l'ancien ne sort pas (la machine saturee) ; par `secours relancer` ───────

ancien = P.trace("base")[-1]["pid"]
P.mode("sourd")
sec = P.jouer("secours", "relancer")
check(attend_refus(P, ancien), "sourd: l'arret accepte par Windows et l'ancien toujours la, dit avec son pid (%s)"
      % P.sante().get("raison"))
time.sleep(1.5)
check(vivant(ancien) and len(P.trace("serve")) == 2 and P.sante().get("etat") == "muet",
      "sourd: aucun nouveau Syncthing tant qu'il vit")
P.mode("")
out = json.loads(sec.communicate(timeout=120)[0])["tenir"]
check(sec.returncode == 0 and out["repond"] and P.tourne(3) and P.seul(),
      "sourd: l'ancien parti, le geste s'acheve et Syncthing est relance (%s)" % out)

# ─── un orphelin, pendant que le `tenir` tourne ───────────────────────────────────────────────────

ancien = P.trace("base")[-1]["pid"]
parent = P.trace("serve")[-1]["pid"]
tuer(parent)
check(P.tourne(4) and not vivant(ancien) and P.seul() and "arrêté (pid %d)" % ancien in P.journal(),
      "sortie: le `serve` parent mort, son enfant qui tenait la base est arrete avant le lancement suivant")
for i, geste in enumerate(("relancer", "reindexer")):
    orphelin = P.serve(P.exe, P.st_home, attend=True)
    sec = P.jouer("secours", geste)
    out = json.loads(sec.communicate(timeout=120)[0])["tenir"]
    check(sec.returncode == 0 and P.tourne(5 + i) and not vivant(orphelin) and P.seul()
          and len(P.trace("reset")) == i,
          "secours %s: un orphelin de la probe est arrete avant%s le lancement (%s)"
          % (geste, " `reset-database` et" if i else "", out))
check(P.fermer() == 0 and P.lances[0].wait(30) == 0, "arreter: le `tenir` s'arrete a la demande, en 0")
check(attendre(lambda: P.sante().get("raison") == "arrêt demandé : Syncthing arrêté", 5), "arreter: la sante le dit")
verifier_journal(P, "Syncthing relance six fois")

# ─── au demarrage du `tenir` : l'orphelin d'une version anterieure, et les Syncthing de l'humain ──

O = Poste("demarrage")
humain = os.path.join(O.home, "AppData", "Local", "Syncthing")
siens = [O.serve(binaire(os.path.join(O.home, "Programs", "syncthing.exe")), humain),
         O.serve(O.exe, humain + "2"),
         O.serve(O.exe, humain + "3", orphelin=False)]
orphelin = O.serve(O.ancien_exe, O.st_home)
O.tenir()
check(O.tourne(2) and not vivant(orphelin) and all(x["libre"] for x in O.trace("serve"))
      and "arrêté (pid %d)" % orphelin in O.journal(),
      "demarrage: un orphelin de la probe, d'une version anterieure, est arrete avant le lancement, et dit")
parent = O.trace("serve")[-1]["pid"]
tuer(parent)
check(O.tourne(3) and all(vivant(x) for x in siens) and all(O.arrets(x) == 0 for x in siens),
      "identite: les Syncthing d'un autre `--home` (un autre binaire, celui de la probe, orphelins ou non) ne sont "
      "jamais arretes (%s)" % siens)

# ─── l'arret du `tenir` demande pendant qu'un ancien resiste ──────────────────────────────────────

ancien = O.trace("base")[-1]["pid"]
O.mode("refus")
arr = O.jouer("arreter")
arr.communicate(timeout=60)
check(O.lances[-1].wait(30) == 0 and vivant(ancien) and O.sante().get("etat") == "muet"
      and "pid %d" % ancien in O.sante().get("raison", "") and "Syncthing arrêté, et pas relancé" not in O.journal(),
      "arret demande: l'ancien resiste, le `tenir` sort et dit qu'il tourne encore (%s)" % O.sante().get("raison"))
O.mode("")
O.tenir()
check(O.tourne(4) and not vivant(ancien) and all(x["libre"] for x in O.trace("serve")),
      "arret demande: le `tenir` suivant l'arrete avant de lancer le sien")
check(all(vivant(x) for x in siens), "identite: les Syncthing de l'humain tournent toujours")
O.fermer()
verifier_journal(O, "le `tenir` relance")

# ─── le `tenir` fige : son gardien ────────────────────────────────────────────────────────────────

G = Poste("fige")
g1 = G.tenir()
check(G.tourne(1), "fige: Syncthing tourne")
ancien = G.trace("base")[-1]["pid"]
G.mode("refus-tout")
os.kill(g1.pid, signal.SIGSTOP)
check(attendre(lambda: "gardien : le `tenir` (pid %d) n'est pas encore sorti" % g1.pid in G.journal(), GARDE + 60),
      "fige: le `tenir` ne se laisse pas arreter — le gardien le dit, et insiste")
n0 = len(lire(os.path.join(G.st_home, "ecrites")).splitlines())
time.sleep(1)
n1 = len(lire(os.path.join(G.st_home, "ecrites")).splitlines())
check(n1 > n0 > 0, "fige: Syncthing ecrit au journal lui-meme, sans tube a relire — le `tenir` fige ne le bloque pas "
      "(%d puis %d lignes)" % (n0, n1))
check(g1.poll() is None and len(G.trace("serve")) == 1 and "le gardien le relance" in G.journal(),
      "fige: aucun `tenir` n'est relance tant que le premier n'est pas sorti")
G.mode("refus")
check(attendre(lambda: g1.poll() is not None) and g1.returncode == -signal.SIGKILL
      and attendre(lambda: G.sante().get("mesure", 0) >= int(time.time()) - 1 and G.sante().get("etat") == "muet"
                   and "pid %d" % ancien in G.sante().get("raison", "")),
      "fige: le `tenir` tue et relance par son gardien ; Syncthing resiste, la sante le dit avec son pid (%s)"
      % G.sante().get("raison"))
time.sleep(1.5)
check(vivant(ancien) and len(G.trace("serve")) == 1,
      "fige: le `tenir` relance n'en lance aucun tant que l'ancien vit")
G.mode("")
check(G.tourne(2) and not vivant(ancien) and G.seul(), "fige: l'ancien parti, Syncthing est relance, seul sur la base")
rel = [x["cause"] for x in G.sante()["reprise"]["relances"]]
check(len(rel) == 1 and "ne bat plus" in rel[0], "fige: la reprise du gardien compte pour une relance (%s)" % rel)
check(G.fermer() == 0, "fige: le `tenir` relance s'arrete a la demande, comme celui de la fenetre")
check("gardien : " in G.journal(), "fige: le gardien ecrit au meme journal")
verifier_journal(G, "le `tenir` relance par son gardien")

# ─── l'identite, et la recherche ──────────────────────────────────────────────────────────────────

st = charger(DELAIS)
fin_journal = st.journal_fin(P.home)
check(fin_journal.get("source") == P.fichier_journal
      and any(re.fullmatch(r"syncthing [0-9]+ ligne [0-9]+", x) for x in fin_journal["lignes"])
      and any("probe_syncthing: " in x for x in fin_journal["lignes"]),
      "secours: la fin du journal montre les lignes du `tenir` et celles de Syncthing (%s)" % fin_journal["lignes"][-3:])
RAC, STH = "C:/Users/Zoe/.lcars/binaires/syncthing", "C:/Users/Zoe\\.lcars\\syncthing"
EXE = "C:\\Users\\zoe\\.lcars\\binaires\\syncthing\\v2.1.7\\syncthing.exe"


def sienne(exe=EXE, home="C:/Users/Zoe\\.lcars\\syncthing", argv=None):
    return st.est_de_la_probe(exe, argv or [exe, "serve", "--home", home, "--no-browser"], RAC, STH, ntpath)


check(sienne() and sienne(home="c:\\users\\ZOE\\.lcars\\syncthing\\") and sienne(EXE.replace("v2.1.7", "v1.0.0"))
      and sienne(argv=[EXE, "serve", "--home=" + STH]),
      "identite: la casse, `/` ou `\\`, et une autre version posee par le harnais n'y changent rien")
check(not sienne(home="C:\\Users\\Zoe\\AppData\\Local\\Syncthing") and not sienne(argv=[EXE, "serve"])
      and not sienne(argv=[EXE, "serve", "--home"]) and not sienne("C:\\Program Files\\Syncthing\\syncthing.exe")
      and not sienne(EXE.replace("v2.1.7\\", "")) and not sienne(EXE.replace("syncthing.exe", "autre.exe")),
      "identite: ni un autre `--home`, ni aucun, ni un autre executable")


class Table:
    """Des process en memoire : {pid: (exe, argv)}."""

    def __init__(self, table):
        self.table, self.tues, self.panne = table, [], None

    def syncthings(self):
        if self.panne:
            raise OSError(self.panne)
        return list(self.table)

    def ouvrir(self, pid):
        return [pid, self.table[pid]]

    def fermer(self, h):
        pass

    def identite(self, h):
        return h[1]

    def terminer(self, h):
        self.tues.append(self.table.pop(h[0]))

    def sorti(self, h, _s):
        return self.table.get(h[0]) is not h[1]


EXE_L, HOME_L = "/r/v1.2.3/syncthing.exe", "/h/syncthing"
probe, autrui = (EXE_L, [EXE_L, "serve", "--home", HOME_L]), (EXE_L, [EXE_L, "serve", "--home", "/h/autre"])
w = Table({7: probe})
an = st.Anciens(w, "/r", HOME_L)
r1 = an.arreter(0.1)
w.table[7] = autrui
r2 = an.arreter(0.1)
check(r1 is None and r2 is None and w.tues == [probe] and w.table == {7: autrui},
      "identite: le pid d'un Syncthing arrete, redonne au Syncthing d'un humain, n'est pas arrete")
w.panne = "CreateToolhelp32Snapshot : plus de memoire"
r3 = an.arreter(0.1)
check(r3 is not None and r3[0] == [] and w.panne in r3[1],
      "recherche: la liste des process illisible n'est pas « aucun ancien » (%s)" % (r3,))

w = Table({8: (EXE_L, "NtQueryInformationProcess : 0xc0000022"), 9: ("/ailleurs/syncthing.exe", "illisible")})
r4 = st.Anciens(w, "/r", HOME_L).arreter(0.1)
check(r4 is not None and r4[0] == [8] and "pid 8 (sa ligne de commande ne se lit pas" in r4[1] and w.tues == [],
      "identite: un binaire de la probe dont la ligne de commande ne se lit pas n'est pas arrete, mais retient le "
      "lancement et se dit ; un autre binaire, non (%s)" % (r4,))

# ─── le reveil de l'agent dit la vraie cause ──────────────────────────────────────────────────────

r = st.Reprise(300)
phrase = "l'ancien Syncthing ne se laisse pas arrêter : pid 19820 (Accès refusé)"
c = [r.suivre("muet", phrase, False, False, t, 1000 + t, phrase) for t in (0, 299, 300)]
check(c == [None] * 3 and "pid 19820" in r.incident["reveil"]["motif"] and "ne tourne pas" not in r.incident["reveil"]["motif"],
      "reveil: apres 5 min, il dit l'ancien et son pid, pas « Syncthing ne tourne pas » (%s)" % r.incident["reveil"])

api.shutdown()
shutil.rmtree(TMP, ignore_errors=True)
print("OK" if ok else "ECHEC")
sys.exit(0 if ok else 1)
