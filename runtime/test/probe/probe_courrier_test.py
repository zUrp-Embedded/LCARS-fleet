#!/usr/bin/env python3
# Le courrier d'une probe (probe/superviseur/superviseur.py : courrier etat|passe|regler|veille,
# Veilleur, _courrier dans describe et /info) : un fichier qui arrive dans <boite>/courrier/<nom>/
# reveille l'agent par ~/turn.flag, que le VRAI wake_hook.sh remet.
#
# CE QUI EST EPINGLE :
#   · la boite fixe : ~/boite_a_agents du compte de l'agent, surveillee d'office, sans declaration ;
#     `courrier declare` et `courrier leve` n'existent plus (refuses en usage) ; une boite pas encore
#     creee (Syncthing ne l'a pas encore posee) ne reveille rien et describe le dit ; `courrier etat`,
#     relu par un autre process, dit la boite, le dossier et ce qui y est (rien n'est en memoire) ;
#   · un courrier arrive → UN jeton dans turn.flag, son message commence par « info : courrier » et
#     nomme le fichier ; remis par le vrai wake_hook.sh ; plusieurs au meme passage → un seul reveil
#     qui les nomme tous ; au-dela de la borne, les noms restants sont comptes, pas nommes ;
#   · ne reveillent jamais : un `.syncthing.*`, un `~syncthing~*`, un nom en point, un sous-dossier, un
#     fichier dans le dossier d'un autre destinataire — un cas par verification ;
#   · ni doublon ni perte : un courrier signale ne l'est plus apres une relance du veilleur, du
#     superviseur, de l'agent (son lanceur regle le jeton puis ecrit le message de reprise), ni apres un
#     reboot (rien que le disque ne survit) ; un jeton remplace avant sa remise rend ses courriers a
#     signaler, apres le message de reprise qu'il n'ecrase jamais ; un courrier arrive pendant un arret
#     est signale au redemarrage du veilleur ; a la premiere lecture de la boite, ce qui est deja la ne
#     l'est pas ;
#   · le deck muet et la forge injoignable : le vrai superviseur tourne (`run`), relance, et le veilleur
#     reveille l'agent quand meme ; /info dit la boite surveillee ;
#   · les chemins de l'etat et de la boite sous macOS et Windows, sous le home du compte.
#
# AUCUNE ATTENTE FIXE pour constater un reveil : le passage du veilleur est injecte (`courrier passe`),
# ou le veilleur lance fait le sien a son demarrage, attendu par une condition bornee.

import http.client
import importlib.util
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
WAKE = os.path.join(REPO, "runtime", "priv", "spawner", "wake_hook.sh")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT", "LCARS_PROBE_NOM"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, WAKE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

TMP = tempfile.mkdtemp(prefix="probe-courrier-")


def attendre(cond, borne=15):
    """La condition, attendue au plus `borne` secondes : jamais une duree fixe."""
    fin = time.monotonic() + borne
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.05)
    return cond()


def lire(p):
    try:
        with open(p, encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return None


def poser(p, texte="# un courrier\n"):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(texte)


class Banc:
    """Une probe factice : sa racine (l'etat du superviseur, que sa pose cree, et le home de l'agent,
    ou est sa boite), le HOME de son agent (turn.flag)."""

    def __init__(self, nom, nom_probe="essai", boite=True):
        self.base = os.path.join(TMP, nom)
        self.r = os.path.join(self.base, "r")
        os.makedirs(self.r + sv.COURRIER_DIR)
        self.nom = nom_probe
        self.journal = []
        self.boite = sv.boite(self.machine())
        if boite:
            os.makedirs(self.boite)
        self.home = os.path.join(self.base, "home")
        os.makedirs(self.home)
        self.flag = os.path.join(self.home, "turn.flag")
        self.dossier = os.path.join(self.boite, "courrier", nom_probe)
        self.env = dict(os.environ, LCARS_PROBE_ROOT=self.r, LANG="C.UTF-8")

    def machine(self):
        return sv.Machine(self.nom, root=self.r, log=self.journal.append)

    def cli(self, *args, env=None, stdin=subprocess.DEVNULL):
        return subprocess.run([sys.executable, "-I", "-B", SUT, "courrier"] + list(args), env=env or self.env,
                              stdin=stdin, capture_output=True, text=True, check=False)

    def passe(self):
        """Un passage du veilleur, injecte : un process neuf, comme un veilleur relance."""
        p = self.cli("passe", self.nom, self.flag)
        try:
            return json.loads(p.stdout)["passe"]
        except (ValueError, KeyError):
            return "ERREUR %d : %s" % (p.returncode, p.stderr)

    def flag_txt(self):
        return (lire(self.flag) or "").rstrip("\n")

    def livre(self):
        """La remise par le vrai wake_hook.sh, comme le hook FileChanged de l'agent la joue."""
        p = subprocess.run(["bash", WAKE, "file-changed", self.flag], stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, check=False)
        return p.returncode, p.stderr

    def courrier(self, nom, texte="# un courrier\n"):
        poser(os.path.join(self.dossier, nom), texte)

    def etat(self):
        return json.loads(lire(self.r + sv.COURRIER_ETAT) or "{}")


# ─── la boite fixe, surveillee d'office ─────────────────────────────────────────────────────────

b = Banc("fixe", boite=False)
m = b.machine()
check(b.boite == b.r + "/home/lcars-agent/boite_a_agents",
      "boite: au chemin fixe, ~/boite_a_agents du compte de l'agent (%s)" % b.boite[len(b.r):])
d = sv.describe(m)["courrier"]
check(d["surveille"] is True and d["boite"] == "/home/lcars-agent/boite_a_agents"
      and d["dossier"] == "/home/lcars-agent/boite_a_agents/courrier/essai" and "boite_absente" in d,
      "boite pas encore creee: describe dit la boite surveillee d'office, et qu'elle n'est pas encore la (%s)" % d)
check(b.passe() == "illisible" and not os.path.exists(b.flag),
      "boite pas encore creee: un passage ne reveille rien")
os.makedirs(b.boite)
check(b.passe() == "base", "boite creee (par Syncthing): le passage suivant la surveille, sans declaration")
b.courrier("20261209T100000Z-als-app.md")
check(b.passe() == "reveil" and "20261209T100000Z-als-app.md" in b.flag_txt(),
      "boite fixe: un courrier arrive dans courrier/<nom>/ reveille l'agent, sans rien declarer")
for geste in (["declare", b.boite], ["leve"]):
    p = b.cli(*geste, env=dict(b.env, LCARS_PROBE_NOM=b.nom))
    check(p.returncode == 2 and "usage" in p.stderr and "declare" not in p.stderr,
          "courrier %s: n'existe plus (usage, sortie %d)" % (geste[0], p.returncode))
check(not hasattr(sv, "courrier_declare") and not hasattr(sv, "courrier_leve"),
      "courrier declare et courrier leve: retires du code")
p = b.cli("etat", "--nom", b.nom)
e = json.loads(p.stdout)
check(e["surveille"] is True and e["boite"] == b.boite[len(b.r):] and e["dossier"] == b.dossier[len(b.r):]
      and e["presents"] == 1 and e["en_attente"] == 1,
      "etat: relu par un autre process, il dit la boite, le dossier, ce qui y est et ce qui attend (%s)" % e)
check(sv.COURRIER_DIR.startswith("/var/lib/lcars-probe/") and os.path.isfile(b.r + sv.COURRIER_ETAT),
      "etat: sur disque, sous l'etat du superviseur (/var/lib, ce qui survit a un reboot)")
check(os.geteuid() != 0, "joue sous un compte sans privilege, celui de ce temoin (euid %d)" % os.geteuid())

# ─── la premiere lecture de la boite : ce qui est deja la n'est pas signale ───────────────────────

b = Banc("base")
b.courrier("20261201T080000Z-als-app.md")
b.courrier("20261202T080000Z-linbench.md")
check(b.passe() == "base" and b.passe() == "rien" and not os.path.exists(b.flag),
      "premiere lecture: les courriers deja la ne reveillent pas l'agent")
b.courrier("20261209T101500Z-als-app.md")
check(b.passe() == "reveil" and "20261209T101500Z-als-app.md" in b.flag_txt()
      and "20261201T080000Z-als-app.md" not in b.flag_txt(),
      "premiere lecture: le courrier arrive ensuite reveille l'agent, seul")

# ─── un reveil par courrier ───────────────────────────────────────────────────────────────────────

b = Banc("reveil")
b.passe()
b.courrier("20261209T101500Z-als-app.md")
check(b.passe() == "reveil", "reveil: un courrier arrive, le passage ecrit un jeton")
t = b.flag_txt()
jeton, _, msg = t.partition(" ")
check(jeton and msg.startswith("info : courrier") and "20261209T101500Z-als-app.md" in msg and "\n" not in t,
      "reveil: une ligne « <jeton> info : courrier … » qui nomme le fichier (%r)" % t)
check(b.passe() == "attend" and b.flag_txt() == t,
      "reveil: un seul — le passage suivant laisse le jeton attendre sa remise")
rc, sortie = b.livre()
check(rc == 2 and sortie.startswith("RÉVEIL LCARS (") and ": info : courrier" in sortie
      and "20261209T101500Z-als-app.md" in sortie,
      "reveil: remis par le vrai wake_hook.sh, le message tel quel (%r)" % sortie)
check(b.passe() == "rien" and b.flag_txt() == t and "20261209T101500Z-als-app.md" in b.etat()["signales"],
      "reveil: remis, le courrier est signale, et rien n'est reecrit")
rc, sortie = b.livre()
check(rc == 0 and sortie == "", "reveil: le hook ne remet pas deux fois le meme jeton")
for n in ("20261209T110000Z-asterion.md", "20261209T110001Z-cyclops.md", "20261209T110002Z-pibench.md"):
    b.courrier(n)
check(b.passe() == "reveil", "plusieurs: trois courriers au meme passage, un seul jeton")
msg = b.flag_txt().partition(" ")[2]
check(all(n in msg for n in ("20261209T110000Z-asterion.md", "20261209T110001Z-cyclops.md",
                             "20261209T110002Z-pibench.md")) and msg.startswith("info : courrier — 3 arrivés"),
      "plusieurs: le reveil les nomme tous (%r)" % msg)
b.livre()
b.passe()
for i in range(200):
    b.courrier("20261209T12%04dZ-un-expediteur-au-nom-long.md" % i)
check(b.passe() == "reveil", "borne: deux cents courriers au meme passage, un seul jeton")
msg = b.flag_txt().partition(" ")[2]
nommes = msg.count("-un-expediteur-au-nom-long.md")
check(len(msg) <= sv.COURRIER_MESSAGE_MAX and 0 < nommes < 200
      and ("et %d autres, non nommés ici" % (200 - nommes)) in msg and msg.startswith("info : courrier — 200 arrivés"),
      "borne: le message reste sous %d caracteres, nomme %d courriers et compte les %d autres (%d car.)"
      % (sv.COURRIER_MESSAGE_MAX, nommes, 200 - nommes, len(msg)))
check(len(b.etat()["en_attente"]["fichiers"]) == 200,
      "borne: les courriers comptes sans etre nommes sont dans le reveil, signales a sa remise")
b.livre()
check(b.passe() == "rien", "borne: remis, aucun des deux cents ne reveille de nouveau")

# ─── ce qui ne reveille pas : un cas par verification ─────────────────────────────────────────────

for i_cas, (cas, chemin) in enumerate((("un temporaire .syncthing.*", ".syncthing.20261209T130000Z-als-app.md.tmp"),
                    ("un temporaire ~syncthing~*", "~syncthing~20261209T130000Z-als-app.md.tmp"),
                    ("un nom en point (un courrier en cours d'ecriture)", ".20261209T130000Z-als-app.md"),
                    ("un sous-dossier", "un-dossier/"),
                    ("le dossier d'un autre destinataire", "../linbench/20261209T130000Z-als-app.md"))):
    b = Banc("ignore-%d" % i_cas)
    b.passe()
    cible = os.path.normpath(os.path.join(b.dossier, chemin))
    if chemin.endswith("/"):
        os.makedirs(cible)
        poser(os.path.join(cible, "20261209T130000Z-als-app.md"))
    else:
        poser(cible)
    check(b.passe() == "rien" and not os.path.exists(b.flag),
          "ne reveille pas: %s (%s)" % (cas, os.path.relpath(cible, b.boite)))

# ─── ni doublon ni perte ──────────────────────────────────────────────────────────────────────────

# la relance du veilleur : chaque passage injecte est un process neuf ; l'etat est sur disque
b = Banc("relances")
b.passe()
b.courrier("20261209T140000Z-als-app.md")
b.passe()
t1 = b.flag_txt()
check(b.passe() == "attend" and b.flag_txt() == t1,
      "relance du veilleur: un jeton en attente n'est pas reecrit par un veilleur neuf")
b.livre()
check(b.passe() == "rien" and b.passe() == "rien" and b.flag_txt() == t1,
      "relance du veilleur: un courrier signale ne l'est plus")


def relance_agent(banc, message="reprise après une relance de l'agent : …"):
    """Ce que le lanceur de l'agent fait a chaque lancement (probe_launch.sh) : il regle le jeton du
    courrier en attente, puis ecrit le message de reprise par-dessus turn.flag."""
    p = banc.cli("regler", banc.nom, banc.flag)
    with open(banc.flag + ".tmp", "w", encoding="utf-8") as fh:
        fh.write("reprise-%d %s\n" % (time.monotonic_ns(), message))
    os.replace(banc.flag + ".tmp", banc.flag)
    return json.loads(p.stdout)["regle"]


# un jeton REMIS, puis l'agent relance avant que le veilleur l'ait vu : pas de doublon
b.courrier("20261209T141000Z-asterion.md")
b.passe()
b.livre()
check(relance_agent(b) == "remis",
      "relance de l'agent: le lanceur regle le jeton remis avant d'ecrire le sien")
reprise = b.flag_txt()
check(b.passe() == "rien" and b.flag_txt() == reprise,
      "relance de l'agent: le courrier deja remis n'est pas signale une seconde fois")
rc, sortie = b.livre()
check(rc == 2 and "reprise après une relance" in sortie and b.passe() == "rien",
      "relance de l'agent: le message de reprise remis, toujours aucun reveil du courrier deja signale")

# sans le reglage du lanceur, le meme jeton remis se lirait perdu : c'est ce que le reglage evite
b2 = Banc("sans-regler")
b2.passe()
b2.courrier("20261209T141000Z-asterion.md")
b2.passe()
b2.livre()
with open(b2.flag, "w", encoding="utf-8") as fh:
    fh.write("reprise-1 reprise après une relance de l'agent : …\n")
b2.livre()
check(b2.passe() == "reveil",
      "relance de l'agent: sans le reglage (le seen deja ecrase), le courrier serait signale deux fois — "
      "le reglage du lanceur est ce qui l'evite")

# un jeton PAS ENCORE REMIS, puis l'agent relance : le message de reprise passe d'abord, rien n'est perdu
b.courrier("20261209T142000Z-cyclops.md")
b.passe()
check(relance_agent(b, "reprise après un reboot de la machine : …") == "attend",
      "reboot: le jeton pas encore remis est reconnu en attente au lancement")
reprise = b.flag_txt()
check(b.passe() == "occupe" and b.flag_txt() == reprise,
      "reboot: le message de reprise n'est jamais ecrase par le veilleur tant qu'il n'est pas remis")
rc, sortie = b.livre()
check(rc == 2 and "reprise après un reboot" in sortie, "reboot: le message de reprise est remis")
check(b.passe() == "reveil" and "20261209T142000Z-cyclops.md" in b.flag_txt(),
      "reboot: le courrier dont le jeton a ete remplace est signale apres — aucune perte")
b.livre()
check(b.passe() == "rien", "reboot: puis plus jamais")

check(0 < sv.COURRIER_PERIODE_S <= 60 and sv.Veilleur.veiller.__defaults__ == (sv.COURRIER_PERIODE_S,),
      "dans la minute: le veilleur fait un passage toutes les %d s (COURRIER_PERIODE_S, au plus 60)"
      % sv.COURRIER_PERIODE_S)

# un courrier arrive pendant que le veilleur est arrete : signale a son redemarrage (le vrai `veille`)
b = Banc("arret")
b.passe()
b.courrier("20261209T150000Z-als-app.md")
veille = subprocess.Popen([sys.executable, "-I", "-B", SUT, "courrier", "veille", b.nom, b.flag],
                          env=b.env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
check(attendre(lambda: "20261209T150000Z-als-app.md" in b.flag_txt()),
      "arret: un courrier arrive pendant l'arret du veilleur est signale a son demarrage")
veille.stdin.close()
try:
    rc = veille.wait(timeout=10)
except subprocess.TimeoutExpired:
    veille.kill()
    rc = None
journal = veille.stderr.read().decode("utf-8", "replace")
check(rc == 0, "veille: son entree fermee (le lanceur mort), le veilleur s'arrete (%s)" % rc)
check("probe essai: courrier : réveil courrier-" in journal and journal.count("\n") <= 3,
      "veille: le journal a une ligne par changement d'etat (%r)" % journal)

# ─── le deck muet, la forge injoignable : le vrai superviseur tourne, et se relance ──────────────

b = Banc("sans-siege")


def port_libre():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


MUET = socket.socket()
MUET.bind(("127.0.0.1", 0))
MUET.listen(16)
TENUES = []


def muet():
    # un deck qui accepte et ne repond jamais
    while True:
        try:
            c, _ = MUET.accept()
        except OSError:
            return
        TENUES.append(c)


threading.Thread(target=muet, daemon=True).start()
# un checkout dont la forge ne repond pas : son remote origin est un port ou rien n'ecoute
CHECKOUT = os.path.join(b.base, "checkout")
os.makedirs(os.path.join(CHECKOUT, "probe", "superviseur"))
shutil.copy(SUT, os.path.join(CHECKOUT, "probe", "superviseur", "superviseur.py"))
FORGE = "http://127.0.0.1:%d/fleet/lcars-fleet.git" % port_libre()
subprocess.run(["git", "init", "-q", CHECKOUT], check=True)
subprocess.run(["git", "-C", CHECKOUT, "remote", "add", "origin", FORGE], check=True)
poser(b.r + sv.CONF, json.dumps({"deck": "http://127.0.0.1:%d" % MUET.getsockname()[1], "fleet": "f"}))
poser(b.r + sv.TOKEN, "5ec2e7f00d0123456789abcdef0123456789abcd\n")
PORT = port_libre()


def superviseur():
    return subprocess.Popen([sys.executable, "-I", "-B", os.path.join(CHECKOUT, "probe", "superviseur", "superviseur.py"),
                             "run", b.nom, "--port", str(PORT)], env=b.env, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def info():
    try:
        c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=5)
        c.request("GET", "/info")
        r = c.getresponse()
        return json.loads(r.read()) if r.status == 200 else None
    except (OSError, ValueError):
        return None


b.passe()
s1 = superviseur()
i1 = None
if attendre(lambda: info() is not None, 20):
    i1 = info()
check(i1 is not None and i1["courrier"]["surveille"] is True and i1["courrier"]["dossier"] == b.dossier[len(b.r):]
      and i1["forge"].get("joignable") is False,
      "sans siege: le superviseur tourne, le deck muet et la forge injoignable ; /info dit la boite "
      "surveillee (%s)" % ((i1 or {}).get("courrier"), ))
b.courrier("20261209T160000Z-als-app.md")
veille = subprocess.Popen([sys.executable, "-I", "-B", SUT, "courrier", "veille", b.nom, b.flag],
                          env=b.env, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
check(attendre(lambda: "20261209T160000Z-als-app.md" in b.flag_txt()) and b.livre()[0] == 2,
      "sans siege: le veilleur reveille l'agent pour le courrier arrive, le deck et la forge muets")
check(b.passe() == "rien", "sans siege: remis, le courrier est signale")
# la relance du superviseur : arrete, relance — le courrier deja signale ne l'est plus
s1.terminate()
s1.wait(timeout=10)
s2 = superviseur()
check(attendre(lambda: info() is not None, 20), "relance du superviseur: il repond de nouveau")
t = b.flag_txt()
check(b.passe() == "rien" and b.flag_txt() == t,
      "relance du superviseur: le courrier deja signale ne l'est plus")
i2 = info() or {}
check(i2.get("courrier", {}).get("signales", 0) >= 1 and i2.get("courrier", {}).get("en_attente") == 0,
      "relance du superviseur: /info relit l'etat sur disque (%s)" % i2.get("courrier"))
veille.stdin.close()
veille.wait(timeout=10)
s2.terminate()
s2.wait(timeout=10)
MUET.close()

# ─── les chemins de l'etat sous macOS et Windows : sous le home du compte ─────────────────────────

H = os.path.join(TMP, "Users", "sg")
mac = sv.Machine("essai", root="", systeme="Darwin", home=H)
check(mac.path(sv.COURRIER_ETAT) == os.path.join(H, ".lcars-probe", "courrier", "etat.json"),
      "macOS: l'etat sous .lcars-probe/courrier du home du compte (%s)" % mac.path(sv.COURRIER_ETAT))
check(sv.boite(mac) == os.path.join(H, "boite_a_agents"),
      "macOS: la boite sous le home du compte, celui de l'agent (%s)" % sv.boite(mac))
win = sv.Machine("essai", root="", systeme="Windows", home=H, win=object())
check(win.path(sv.COURRIER_ETAT) == os.path.normpath(os.path.join(H, ".lcars-probe", "courrier", "etat.json")),
      "Windows: l'etat sous le profil, .lcars-probe\\courrier (%s)" % win.path(sv.COURRIER_ETAT))
check(sv.boite(win) == os.path.join(H, "boite_a_agents"), "Windows: la boite sous le profil (%s)" % sv.boite(win))

shutil.rmtree(TMP, ignore_errors=True)
print("OK" if ok else "ECHEC")
sys.exit(0 if ok else 1)
