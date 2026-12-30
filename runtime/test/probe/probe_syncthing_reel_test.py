#!/usr/bin/env python3
# Le temoin de Syncthing sur le VRAI binaire fige (probe/syncthing.json, linux-amd64) : deux probes
# simulees sur la meme machine, chacune son home, sa racine factice et son `tenir` du harnais
# (probe/bin/probe_syncthing.py, `Teneur`), les pairs donnes comme le deck les donne (le superviseur
# les range, `syncthing_recu`), la sante lue comme le superviseur la met dans sa description.
#
# CE QUI EST EPINGLE, DANS L'ORDRE :
#   · le binaire : l'archive du cache de la CI (prepare.sh la range sous ARCHIVES, une fois, verifiee),
#     posee par l'installeur du harnais, qui verifie de nouveau sa somme figee ;
#   · avant que le deck ne donne le dossier, chaque Syncthing tourne et rend « sans_dossier » ;
#   · les deux appareils se connectent ; un vrai Syncthing lit la configuration produite par le
#     harnais avec la decouverte globale et les relais actifs, la boite partagee avec le pair ;
#   · un courrier ecrit dans la boite de l'une, sous un nom en point puis renomme, parait dans la
#     boite de l'autre ;
#   · les deux rendent « sain », dans /info et la description ;
#   · la cle d'API (connue du temoin) n'est dans aucun argv, aucun fichier hors de config.xml, aucun
#     journal, ni dans /info ni dans la description ;
#   · l'une est arretee : elle rend « muet », et l'autre reste saine pendant la fenetre, puis rend
#     « aucun_pair », depuis le moment ou le pair est parti ;
#   · relancee, l'arretee garde son ID d'appareil, et les deux redeviennent saines ;
#   · « erreur » : un dossier supprime chez l'une, qui porte chez l'autre un fichier ignore — l'erreur
#     de tirage de fin novembre (« delete dir ») —, avec le nombre et le message de Syncthing ;
#   · « disque » : le minDiskFree du dossier au-dessus de l'espace libre, Syncthing arrete le dossier
#     faute de place ; la sante dit l'espace libre et le seuil de Syncthing ;
#   · « muet » : Syncthing suspendu (SIGSTOP), son API ne repond plus.
#
# Jusque-la, une mesure est posee sur chaque probe : la reprise (#577) differe ses relances, et les
# etats se montrent tels que Syncthing les produit. Puis, la mesure levee sur b, LA REPRISE (#577) :
#   · un incident qui persiste apres la relance : le marqueur du dossier (.stfolder) retire, b rend
#     « erreur » ; relance automatique apres la fenetre, l'erreur persiste, et le veilleur de l'agent
#     ecrit exactement un reveil ; le marqueur remis, b redevient saine et le veilleur ecrit le
#     « retabli » — deux reveils en tout, remis par le vrai wake_hook.sh ;
#   · un `serve` fige (SIGSTOP, lui et son enfant) : relance automatiquement, b revient « sain », avec
#     le meme ID d'appareil ;
#   · le geste de secours de l'agent, `secours reindexer` : l'index local reconstruit par
#     `syncthing debug reset-database`, b revient « sain », avec le meme ID et la meme boite ;
#   · un fichier bloque (#611), la mesure levee : l'erreur « delete dir » dure plusieurs fenetres, et
#     Syncthing retente (sa liste d'erreurs se vide, le fichier reste a tirer) — aucune relance, les
#     memes process, un seul reveil ; le fichier ignore retire, un seul « retabli ».
#
# « pas de progres » ne se produit pas de facon reproductible sur le vrai binaire : il est prouve sur un
# double, dans probe_syncthing_test.py.
#
# Le temoin ne depend pas d'internet : chaque instance ecoute sur la bouclage, a un port a elle, et
# connait l'adresse de l'autre par le gabarit d'appareil de sa configuration (<defaults><device>), que
# le harnais recopie pour chaque pair. Cela reste dans le temoin : la configuration que le harnais
# produit garde la decouverte et les relais. Il attend chaque condition avec une borne, jamais un
# delai fixe. Hors de la CI (CI absent), sans l'archive, il se saute en le disant ; dans la CI, sans
# l'archive, il echoue.

import hashlib
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
import importlib.util

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "bin", "probe_syncthing.py")
SV = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
# l'archive figee, rangee par .gitea/ci/prepare.sh (la sorte `syncthing` de .gitea/ci/entrees.sh)
ARCHIVES = os.environ.get("LCARS_CI_SYNCTHING") or "/usr/local/share/lcars-ci/syncthing"
# la fenetre du temoin (FENETRE_S, 5 min, sur une probe) et sa periode de mesure (MESURE_S, 30 s) ; la
# fenetre est aussi celle de la reprise : un Syncthing relance a ce temps pour se relancer et dire son
# etat, avant que la persistance ne se lise
FENETRE = 10
MESURE = 0.5
WAKE = os.path.join(REPO, "runtime", "priv", "spawner", "wake_hook.sh")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT", "LCARS_PROBE_SYNCTHING_FIGE"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label, flush=True)
    ok = ok and bool(cond)


def charger(nom, chemin):
    spec = importlib.util.spec_from_file_location(nom, chemin)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


st = charger("probe_syncthing", SUT)
sv = charger("probe_superviseur", SV)

FIGE, _ = st.lire_fige()
PL = "linux-amd64"
ARCHIVE = os.path.join(ARCHIVES, FIGE["plateformes"][PL]["archive"])
if st.plateforme_courante() != PL or not os.path.isfile(ARCHIVE):
    pourquoi = ("cette machine n'est pas %s" % PL if st.plateforme_courante() != PL
                else "%s absente (prepare.sh la range au cache de la CI)" % ARCHIVE)
    if os.environ.get("CI"):
        print("FAIL: le temoin de Syncthing sur le vrai binaire ne tourne pas dans la CI : %s" % pourquoi)
        sys.exit(1)
    print("SKIP: le temoin de Syncthing sur le vrai binaire n'a PAS tourne : %s" % pourquoi)
    sys.exit(0)

TMP = os.path.realpath(tempfile.mkdtemp(prefix="probe-syncthing-reel-"))
OUVREUR = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def attendre(cond, borne):
    """Vrai des que `cond()` l'est, faux a la borne : jamais un delai fixe."""
    fin = time.monotonic() + borne
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.2)
    return bool(cond())


def lire(p):
    try:
        with open(p, encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return None


def port_libre():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


# ─── le binaire : du cache de la CI, pose par l'installeur du harnais ─────────────────────────────

fige = os.path.join(TMP, "fige.json")
with open(fige, "w", encoding="utf-8") as fh:
    json.dump({"version": FIGE["version"], "source": "file://%s/" % ARCHIVES,
               "plateformes": {PL: FIGE["plateformes"][PL]}}, fh)
RAC = os.path.join(TMP, "opt")
lignes = []
code = st.installer(PL, RAC, fige, log=lignes.append)
check(code == 0 and "vérifié" in "\n".join(lignes),
      "binaire: l'archive du cache posee par l'installeur du harnais, sha256 de probe/syncthing.json verifie (%s ; %s)"
      % (code, lignes))
BINAIRE = st.chemin_binaire(RAC, FIGE["version"], PL)
v = subprocess.run([BINAIRE, "--version"], capture_output=True, text=True, check=False)
check(v.stdout.startswith("syncthing %s " % FIGE["version"]),
      "binaire: c'est Syncthing %s (%s)" % (FIGE["version"], v.stdout.strip()))
if code != 0:
    sys.exit(1)

# ─── deux probes simulees ──────────────────────────────────────────────────────────────────────────


class Probe:
    def __init__(self, nom):
        self.nom = nom
        self.base = os.path.join(TMP, nom)
        self.root = os.path.join(self.base, "racine")
        self.home = os.path.join(self.base, "home")
        self.echange = self.root + st.ECHANGE_LINUX
        self.journal = os.path.join(self.base, "syncthing.log")
        self.cle = "CLE-API-TEMOIN-%s-0123456789abcdef" % nom
        self.gui = port_libre()
        self.ecoute = port_libre()
        self.boite = os.path.join(self.home, st.BOITE)
        self.st_home = os.path.join(self.home, st.HOME_SYNCTHING)
        os.makedirs(self.echange)
        os.makedirs(self.home)
        os.makedirs(self.root + sv.MESURE_DIR)
        os.makedirs(self.root + sv.COURRIER_DIR)
        self.flag = os.path.join(self.home, "turn.flag")
        for f, texte in ((sv.CONF, '{"deck": "http://deck.invalid:8080", "fleet": "f"}'), (sv.TOKEN, "jeton\n")):
            os.makedirs(os.path.dirname(self.root + f), exist_ok=True)
            with open(self.root + f, "w") as fh:
                fh.write(texte)
        self.m = sv.Machine("temoin-" + nom, root=self.root, log=lambda _l: None, forge_url="",
                            adresse=lambda *_a: None, port=port_libre())
        self.t = self.th = None

    def teneur(self):
        return st.Teneur("temoin-" + self.nom, RAC, self.home, self.echange, journal=self.journal, fige=fige,
                         periode=0.5, pas=0.1, pause=0.2, plateforme=PL, mesure=MESURE, fenetre=FENETRE,
                         fichier_mesure=self.root + sv.MESURE)

    def generer(self, autre):
        """Les cles et la configuration de Syncthing generees par le `tenir` (`preparer`), puis, pour le
        temoin seul, une adresse a chacun sur la bouclage : son API, son ecoute, et l'adresse de
        l'autre dans le gabarit des appareils."""
        ident, pourquoi = self.teneur().preparer(BINAIRE)
        conf = os.path.join(self.st_home, "config.xml")
        r = ET.parse(conf).getroot()
        r.find("gui/address").text = "127.0.0.1:%d" % self.gui
        r.find("gui/apikey").text = self.cle
        r.find("options/listenAddress").text = "tcp://127.0.0.1:%d" % self.ecoute
        r.find("defaults/device/address").text = "tcp://127.0.0.1:%d" % autre.ecoute
        with open(conf, "w", encoding="utf-8") as fh:
            fh.write(ET.tostring(r, encoding="unicode"))
        self.ident = ident
        return ident, pourquoi

    def lancer(self):
        self.t = self.teneur()
        self.th = threading.Thread(target=self.t.tenir, daemon=True)
        self.th.start()

    def arreter(self):
        self.t.arret.set()
        self.th.join(60)
        return not self.th.is_alive()

    def reprise(self):
        return (self.sante() or {}).get("reprise") or {}

    def boite_empreinte(self):
        """Ce que porte la boite : chaque fichier, sa somme — hors de .stfolder, le marqueur que
        Syncthing tient lui-meme."""
        out = {}
        for d, ds, fs in os.walk(self.boite):
            ds[:] = [x for x in ds if x != ".stfolder"]
            for nom in fs:
                with open(os.path.join(d, nom), "rb") as fh:
                    out[os.path.relpath(os.path.join(d, nom), self.boite)] = hashlib.sha256(fh.read()).hexdigest()
        return out

    def appareil_binaire(self):
        """L'ID que le binaire lit dans les cles de l'appareil (`syncthing device-id`)."""
        p = subprocess.run([BINAIRE, "device-id", "--home", self.st_home], capture_output=True, text=True, check=False)
        return p.stdout.strip().splitlines()[-1] if p.stdout.strip() else None

    def sante(self):
        """La sante telle que le superviseur la met dans sa description."""
        s = sv._syncthing(self.m)
        return s.get("sante") if isinstance(s, dict) else None

    def etat(self):
        return (self.sante() or {}).get("etat")

    def brute(self):
        """sante.json, tel que le `tenir` l'ecrit (les moments en secondes)."""
        return json.loads(lire(os.path.join(self.echange, st.SANTE)) or "null")

    def api(self, chemin, methode="GET", corps=None):
        req = urllib.request.Request("http://127.0.0.1:%d%s" % (self.gui, chemin), method=methode,
                                     data=json.dumps(corps).encode() if corps is not None else None,
                                     headers={"X-API-Key": self.cle})
        with OUVREUR.open(req, timeout=10) as rep:
            texte = rep.read()
        return json.loads(texte) if texte.strip() else None

    def connecte(self, autre):
        """Vrai quand son Syncthing dit l'autre connecte ; faux tant que son API ne repond pas (le
        `tenir` le relance quand les pairs changent)."""
        try:
            c = self.api("/rest/system/connections")["connections"].get(autre.ident) or {}
        except (OSError, ValueError):
            return False
        return c.get("connected") is True

    def scanner(self):
        """Un scan de la boite demande a Syncthing ; vrai s'il l'accepte (sans son marqueur, il le
        refuse en 500, et met le dossier en erreur)."""
        try:
            self.api("/rest/db/scan?folder=boite-temoin", "POST")
        except urllib.error.HTTPError:
            return False
        return True

    def process(self):
        """Les process de son Syncthing (`serve` et son enfant) : leur pid et leur argv."""
        out = {}
        for pid in os.listdir("/proc"):
            if pid.isdigit():
                try:
                    with open("/proc/%s/cmdline" % pid, "rb") as fh:
                        argv = fh.read().decode("utf-8", "replace").split("\0")
                except OSError:
                    continue
                if self.st_home in argv:
                    out[int(pid)] = argv
        return out


A, B = Probe("a"), Probe("b")
try:
    for p, autre in ((A, B), (B, A)):
        ident, pourquoi = p.generer(autre)
        check(ident and st.APPAREIL_RX.fullmatch(ident), "generate: l'appareil %s a son ID (%s)" % (p.nom, ident or pourquoi))
        sv.mesure(p.m, "pose", "le temoin : les etats tels que Syncthing les produit")
    A.lancer()
    B.lancer()
    for p in (A, B):
        check(attendre(lambda p=p: p.etat() == "sans_dossier", 60),
              "sans dossier: le Syncthing de %s tourne, le deck n'a pas donne le dossier — « sans_dossier » (%s)"
              % (p.nom, p.sante()))
    for p, autre in ((A, B), (B, A)):
        decrit = sv._syncthing(autre.m)
        check(decrit.get("appareil") == autre.ident,
              "deck: la description de %s porte l'appareil genere, inchange par le harnais" % autre.nom)
        sv.syncthing_recu(p.m, {"dossier": "boite-temoin",
                                "pairs": [{"nom": "probe-temoin-" + autre.nom, "appareil": decrit.get("appareil")}]})

    # 1. les deux appareils se connectent
    for p, autre in ((A, B), (B, A)):
        check(attendre(lambda p=p, autre=autre: p.connecte(autre), 90),
              "connexion: %s est connecte a %s" % (p.nom, autre.nom))
    o = A.api("/rest/config/options")
    check(o.get("globalAnnounceEnabled") is True and o.get("relaysEnabled") is True
          and o.get("localAnnounceEnabled") is True and o.get("natEnabled") is True
          and o.get("autoUpgradeIntervalH") == 0,
          "configuration: le vrai Syncthing lit la configuration produite — decouverte globale, locale, NAT "
          "et relais actifs, mise a jour coupee (%s)" % {k: o.get(k) for k in ("globalAnnounceEnabled",
                                                                                 "relaysEnabled", "autoUpgradeIntervalH")})
    f = A.api("/rest/config/folders/boite-temoin")
    check(f.get("path") == A.boite and sorted(d["deviceID"] for d in f.get("devices", [])) == sorted([A.ident, B.ident]),
          "configuration: la boite, a son chemin fixe, partagee avec le pair (%s)" % f.get("path"))

    # 2. un courrier ecrit chez a parait chez b
    da = os.path.join(A.boite, "courrier", "temoin-b")
    os.makedirs(da)
    n = "20261209T120000Z-temoin-a.md"
    with open(os.path.join(da, "." + n), "w", encoding="utf-8") as fh:
        fh.write("un courrier du temoin\n")
    os.rename(os.path.join(da, "." + n), os.path.join(da, n))
    recu = os.path.join(B.boite, "courrier", "temoin-b", n)
    check(attendre(lambda: lire(recu) == "un courrier du temoin\n", 120),
          "courrier: ecrit sous un nom en point puis renomme dans la boite de a, il parait dans celle de b")

    # 3. les deux rendent « sain »
    for p in (A, B):
        check(attendre(lambda p=p: p.etat() == "sain", 60), "sain: %s rend « sain » (%s)" % (p.nom, p.sante()))
        s = p.sante() or {}
        check(s.get("pairs") == {"connectes": 1, "configures": 1} and "raison" not in s and s.get("depuis")
              and isinstance((s.get("disque") or {}).get("libre"), int),
              "sain: %s dit 1 pair connecte sur 1, depuis quand, l'espace libre de la boite, et aucune raison (%s)"
              % (p.nom, s))
    info = sv.serveur_info(A.m, hote="127.0.0.1")
    threading.Thread(target=info.serve_forever, daemon=True).start()
    with OUVREUR.open("http://127.0.0.1:%d/info" % A.m.port, timeout=30) as rep:
        page_info = rep.read().decode("utf-8")
    info.shutdown()
    info.server_close()
    check(json.loads(page_info).get("syncthing", {}).get("sante", {}).get("etat") == "sain",
          "sain: /info de a porte syncthing.sante, « sain »")
    description = json.dumps(sv.describe(B.m, deck="http://deck.invalid:8080"), ensure_ascii=False)
    check(json.loads(description)["syncthing"]["sante"]["etat"] == "sain"
          and json.loads(description)["syncthing"]["appareil"] == B.ident,
          "sain: la description de b porte syncthing.sante, a cote de syncthing.appareil")

    # la cle d'API ne sort pas
    argv = {pid: a for p in (A, B) for pid, a in p.process().items()}
    check(argv and not any(p.cle in " ".join(a) for p in (A, B) for a in argv.values()),
          "cle: aucun argv des %d process de Syncthing ne porte la cle d'API" % len(argv))
    fuite = []
    for p in (A, B):
        for d, _, fs in os.walk(p.base):
            for nom in fs:
                chemin = os.path.join(d, nom)
                if chemin == os.path.join(p.st_home, "config.xml"):
                    continue
                try:
                    with open(chemin, "rb") as fh:
                        if p.cle.encode() in fh.read():
                            fuite.append(chemin)
                except OSError:
                    pass
    check(fuite == [], "cle: aucun fichier hors de config.xml ne porte la cle — journaux, appareil.json, "
                       "sante.json, la base de Syncthing (%s)" % fuite)
    check(os.path.getsize(A.journal) > 0 and all(p.cle not in lire(p.journal) for p in (A, B)),
          "cle: le journal du `tenir` et de Syncthing ne la porte pas")
    check(A.cle not in page_info and B.cle not in description, "cle: ni /info ni la description ne la portent")

    # 4. l'une est arretee : l'autre rend « aucun_pair » une fois la fenetre passee
    depart = time.time()
    check(A.arreter() and attendre(lambda: not A.process(), 30),
          "arret: le `tenir` de a s'arrete, et Syncthing avec lui — `serve` et son enfant (%s)" % A.process())
    check(A.etat() == "muet" and "arrêt demandé" in (A.sante() or {}).get("raison", ""),
          "arret: a rend « muet », la raison le dit (%s)" % A.sante())
    vus = []
    check(attendre(lambda: vus.append((time.time(), B.etat())) or vus[-1][1] == "aucun_pair", FENETRE + 60),
          "aucun pair: une fois la fenetre passee, b rend « aucun_pair » (%s)" % B.sante())
    premier = min([t for t, e in vus if e == "aucun_pair"] or [0])
    check(B.reprise().get("differee") is True and B.reprise().get("relance") is None,
          "mesure: « aucun_pair » se relance a sa declaration, mais une mesure est posee — la sante dit la "
          "relance differee (%s)" % B.reprise())
    check(all(e == "sain" for t, e in vus if t < premier) and premier - depart >= FENETRE,
          "aucun pair: pendant la fenetre (%d s), b est reste sain — un pair qui redemarre laisse la sante saine "
          "(%.1f s apres l'arret)" % (FENETRE, premier - depart))
    s, brute = B.sante() or {}, B.brute() or {}
    check(s.get("pairs") == {"connectes": 0, "configures": 1} and "aucun des 1 pair" in s.get("raison", "")
          and brute.get("mesure", 0) - brute.get("depuis", 0) >= FENETRE - 1,
          "aucun pair: 0 connecte sur 1, la raison, et depuis le depart du pair, pas depuis la declaration (%s)" % s)

    # relancee, a garde son appareil ; les deux redeviennent saines
    A.lancer()
    check(attendre(lambda: A.etat() == "sain" and B.etat() == "sain", 120),
          "relance: a et b redeviennent saines (%s ; %s)" % (A.sante(), B.sante()))
    check(sv._syncthing(A.m).get("appareil") == A.ident, "relance: l'ID d'appareil de a n'a pas change")

    # 5. « erreur » : un dossier supprime chez a, qui porte chez b un fichier que b ignore
    with open(os.path.join(B.boite, ".stignore"), "w") as fh:
        fh.write("garde\n")
    os.makedirs(os.path.join(A.boite, "d"))
    with open(os.path.join(A.boite, "d", "f"), "w") as fh:
        fh.write("f\n")
    A.scanner()
    check(attendre(lambda: os.path.isfile(os.path.join(B.boite, "d", "f")), 90), "erreur: d/f parvenu chez b")
    with open(os.path.join(B.boite, "d", "garde"), "w") as fh:
        fh.write("ignore par b\n")
    B.scanner()
    shutil.rmtree(os.path.join(A.boite, "d"))
    A.scanner()
    check(attendre(lambda: B.etat() == "erreur", 90), "erreur: b rend « erreur » (%s)" % B.sante())
    e = (B.sante() or {}).get("erreurs") or {}
    check(e.get("nombre", 0) >= 1 and any("contains ignored files" in x for x in e.get("messages", []))
          and all(len(x) <= sv.SYNCTHING_MESSAGE_MAX for x in e.get("messages", []))
          and "contains ignored files" in (B.sante() or {}).get("raison", ""),
          "erreur: le nombre d'erreurs et le message de Syncthing, bornes, dans la sante et sa raison (%s)" % e)

    # 6. « disque » : le seuil de Syncthing au-dessus de l'espace libre
    A.api("/rest/config/folders/boite-temoin", "PATCH", {"minDiskFree": {"value": 99.999, "unit": "%"}})
    with open(os.path.join(B.boite, "courrier", "temoin-b", "plein.md"), "w") as fh:
        fh.write("pour un disque plein\n")
    B.scanner()
    check(attendre(lambda: A.etat() == "disque", 90), "disque: a rend « disque » (%s)" % A.sante())
    k = (A.sante() or {}).get("disque") or {}
    check(k.get("arret") is True and isinstance(k.get("libre"), int) and k["libre"] > 0 and k.get("seuil") == "99.999 %"
          and "insufficient space" in (A.sante() or {}).get("raison", ""),
          "disque: l'arret faute de place, l'espace libre de la boite et le seuil de Syncthing (%s)" % k)

    # 7. « muet » : Syncthing suspendu, son API ne repond plus
    suspendus = list(B.process())
    for pid in suspendus:
        os.kill(pid, signal.SIGSTOP)
    try:
        check(attendre(lambda: B.etat() == "muet", 60), "muet: Syncthing suspendu, b rend « muet » (%s)" % B.sante())
        check("ne répond pas" in (B.sante() or {}).get("raison", ""), "muet: la raison dit que l'API ne repond pas")
    finally:
        for pid in suspendus:
            os.kill(pid, signal.SIGCONT)
    taille = max(len(json.dumps(p.sante(), ensure_ascii=False).encode("utf-8")) for p in (A, B))
    check(taille <= 4096, "taille: la sante tient en %d octets (4 Kio au plus)" % taille)
    check(all(p.reprise().get("relance") is None and p.reprise().get("relances_heure") == 0 for p in (A, B))
          and "reprise : relance différée : mesure en cours (aucun_pair" in (lire(B.journal) or ""),
          "mesure: tant qu'une mesure est posee, aucune relance automatique — celle de « aucun_pair » a ete "
          "differee (%s ; %s)" % (A.reprise(), B.reprise()))

    # ═══ LA REPRISE (#577) ═══
    # retour au calme : le seuil de a remis, l'erreur de b reglee (le fichier ignore retire)
    A.api("/rest/config/folders/boite-temoin", "PATCH", {"minDiskFree": {"value": 1, "unit": "%"}})
    os.unlink(os.path.join(B.boite, "d", "garde"))
    os.unlink(os.path.join(B.boite, ".stignore"))
    for p in (A, B):
        p.scanner()
    check(attendre(lambda: A.etat() == "sain" and B.etat() == "sain"
                   and not (A.sante() or {}).get("a_tirer", {}).get("elements")
                   and not (B.sante() or {}).get("a_tirer", {}).get("elements")
                   and not B.brute()["reprise"].get("blocage"), 120),
          "calme: a et b de nouveau saines, rien a tirer (%s ; %s)" % (A.sante(), B.sante()))
    ID_B = B.ident
    sv.mesure(B.m, "leve")
    V = sv.Veilleur(B.m, "temoin-b", B.flag)
    jetons = []

    def passe():
        V.passe()
        j = (lire(B.flag) or "").split(" ", 1)[0]
        if j and j not in jetons:
            jetons.append(j)
        return V.syncthing

    def livre():
        return subprocess.run(["bash", WAKE, "file-changed", B.flag], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, check=False)

    check(passe() == "rien" and not jetons, "veilleur: b saine, aucun reveil")

    # 8. un incident qui persiste apres la relance : exactement un reveil, puis « retabli »
    shutil.rmtree(os.path.join(B.boite, ".stfolder"))
    B.scanner()
    check(attendre(lambda: B.etat() == "erreur", 60), "persiste: le marqueur retire, b rend « erreur » (%s)" % B.sante())
    check(attendre(lambda: (B.reprise().get("relance") or {}).get("cause", "").startswith("erreur depuis"), FENETRE + 60),
          "persiste: la fenetre passee, une relance automatique de Syncthing (%s)" % B.reprise())
    vus_r = []
    check(attendre(lambda: vus_r.append(passe()) or B.reprise().get("reveil_demande") is not None, FENETRE + 60)
          and B.etat() == "erreur" and "persiste" in B.reprise()["reveil_demande"]["motif"],
          "persiste: l'erreur dure la fenetre apres la relance — le reveil de l'agent est demande (%s)" % B.reprise())
    check(attendre(lambda: passe() == "attend", 30) and len(jetons) == 1 and set(vus_r) <= {"rien", "incident", "attend"},
          "persiste: le veilleur ecrit un reveil dans turn.flag (%s)" % (lire(B.flag) or "").strip())
    msg = (lire(B.flag) or "").split(" ", 1)[-1]
    check(msg.startswith("syncthing — ERREUR depuis ") and "folder marker missing" in msg
          and "Tenté : une relance automatique à " in msg and "secours etat" in msg,
          "persiste: le reveil dit l'etat, la raison de Syncthing, la relance tentee, le geste de secours (%s)" % msg)
    check(livre().returncode == 2 and passe() == "rien" and passe() == "rien" and len(jetons) == 1,
          "persiste: remis par le vrai wake_hook.sh ; l'incident dure, aucun autre reveil")
    check(B.reprise().get("relances_heure") == 1, "persiste: une seule relance pour cet incident (%s)" % B.reprise())
    os.makedirs(os.path.join(B.boite, ".stfolder"))
    B.scanner()
    check(attendre(lambda: B.etat() == "sain" and not ((json.loads(lire(os.path.join(B.echange, st.SANTE)) or "{}")
                                                         .get("reprise") or {}).get("incident")), 120),
          "retabli: le marqueur remis, b redevient saine, l'incident est clos (%s)" % B.sante())
    check(attendre(lambda: passe() == "retabli", 30) and "rétabli" in (lire(B.flag) or ""),
          "retabli: le veilleur ecrit « retabli » (%s)" % (lire(B.flag) or "").strip())
    livre()
    check(passe() == "rien" and len(jetons) == 2,
          "scenario complet sur le vrai binaire : exactement deux reveils, l'incident et « retabli » (%s)" % jetons)
    check(sv._syncthing(B.m).get("appareil") == ID_B and B.appareil_binaire() == ID_B,
          "persiste: la relance n'a pas change l'ID d'appareil de b")

    # 9. un `serve` fige : relance automatiquement, b revient saine, le meme ID
    figes = list(B.process())
    for pid in figes:
        os.kill(pid, signal.SIGSTOP)
    check(attendre(lambda: B.etat() == "muet", 60), "fige: `serve` suspendu, b rend « muet » (%s)" % B.sante())
    check(attendre(lambda: (B.reprise().get("relance") or {}).get("cause", "").startswith("muet depuis"), FENETRE + 90),
          "fige: muet la fenetre, Syncthing vivant — une relance automatique (%s)" % B.reprise())
    check(attendre(lambda: not set(figes) & set(B.process()), 60) and attendre(lambda: B.etat() == "sain", 120),
          "fige: le `serve` fige et son enfant sont arretes, Syncthing relance, b revient « sain » (%s)" % B.sante())
    check(sv._syncthing(B.m).get("appareil") == ID_B and B.appareil_binaire() == ID_B,
          "fige: le meme ID d'appareil apres la relance")
    check(B.reprise().get("relances_heure") == 2 and B.reprise().get("borne") is False,
          "fige: deux relances sur l'heure, sous la borne (%s)" % B.reprise())

    # 10. le geste de secours : l'index local reconstruit, b revient saine, le meme ID, la meme boite —
    # un lot de plus dans la boite, parvenu chez a, pour qu'elle porte plus qu'un courrier
    lot = os.path.join(B.boite, "20261209T120000Z-temoin-b-lot")
    os.makedirs(lot)
    for nom, texte in (("a.txt", "a\n"), ("b.txt", "b\n"), ("SHA256SUMS", "x  a.txt\n")):
        with open(os.path.join(lot, nom), "w", encoding="utf-8") as fh:
            fh.write(texte)
    B.scanner()
    check(attendre(lambda: os.path.isfile(os.path.join(A.boite, os.path.basename(lot), "SHA256SUMS")), 90)
          and attendre(lambda: not (B.sante() or {}).get("a_tirer", {}).get("elements") and B.etat() == "sain", 60),
          "secours: un lot de plus parvenu chez a ; b saine, rien a tirer, avant le geste")
    avant = B.boite_empreinte()
    serves = set(B.process())
    code, out = st.secours("reindexer", B.home, B.echange, journal=B.journal, attente=120)
    check(code == 0 and out["tenir"]["repond"] is True and "index local" in out["tenir"].get("issue", ""),
          "secours: `secours reindexer` joue par le `tenir` (%s)" % out["tenir"])
    check(not serves & set(B.process())
          and attendre(lambda: B.etat() == "sain" and not (B.sante() or {}).get("a_tirer", {}).get("elements"), 180),
          "secours: Syncthing relance sur un index neuf, b revient « sain » (%s)" % B.sante())
    check(sv._syncthing(B.m).get("appareil") == ID_B and B.appareil_binaire() == ID_B,
          "secours: le meme ID d'appareil apres la reconstruction de l'index")
    apres = B.boite_empreinte()
    check(apres == avant and len(avant) >= 5,
          "secours: la meme boite, fichier par fichier (%d fichiers ; %s)"
          % (len(avant), sorted(set(avant.items()) ^ set(apres.items()))))
    check("secours : reindexer, demandé par l'agent" in (lire(B.journal) or ""),
          "secours: une ligne au journal du `tenir`")

    # 11. un fichier que Syncthing ne tire pas, aucune mesure posee : jamais relance, un seul reveil
    with open(os.path.join(B.boite, ".stignore"), "w") as fh:
        fh.write("garde\n")
    os.makedirs(os.path.join(A.boite, "d2"))
    with open(os.path.join(A.boite, "d2", "f"), "w") as fh:
        fh.write("f\n")
    A.scanner()
    check(attendre(lambda: os.path.isfile(os.path.join(B.boite, "d2", "f")), 90), "bloque: d2/f parvenu chez b")
    with open(os.path.join(B.boite, "d2", "garde"), "w") as fh:
        fh.write("ignore par b\n")
    B.scanner()
    # la relance de l'etape 9 est a plus d'une fenetre, l'incident est clos : une relance serait accordee
    check(attendre(lambda: B.etat() == "sain" and B.brute()["reprise"]["incident"] is None, 60)
          and passe() == "rien" and B.reprise()["relances_heure"] < B.reprise()["relances_max"],
          "bloque: avant, b saine, aucun incident, la borne pas atteinte (%s)" % B.reprise())
    avant = len(jetons)
    figes, relances = set(B.process()), B.reprise()["relances_heure"]
    shutil.rmtree(os.path.join(A.boite, "d2"))
    A.scanner()
    check(attendre(lambda: B.etat() == "erreur", 90), "bloque: b rend « erreur » (%s)" % B.sante())
    messages, releves, fin, essai = [], [], time.monotonic() + 5 * FENETRE, 0
    while time.monotonic() < fin:
        if passe() == "attend":
            messages.append(lire(B.flag) or "")
            livre()
        try:
            s = B.api("/rest/db/status?folder=boite-temoin")
        except (OSError, ValueError):
            # Syncthing relance : dit par les process, ci-dessous
            time.sleep(0.2)
            continue
        releves.append((s["state"], s["pullErrors"], s["needTotalItems"]))
        if len(releves) % 25 == 0:
            # un courrier de a : Syncthing retente tout ce qui reste a tirer chez b
            essai += 1
            with open(os.path.join(da, "essai-%d.md" % essai), "w") as fh:
                fh.write("un essai de plus\n")
            A.scanner()
        time.sleep(0.05)
    check(set(B.process()) == figes and B.reprise()["relances_heure"] == relances,
          "bloque: cinq fenetres d'erreur de tirage — aucune relance, les memes process (%s)" % B.reprise())
    check(len(jetons) == avant + 1 and len(messages) == 1 and "contains ignored files" in messages[0] and "d2" in messages[0],
          "bloque: un seul reveil, avec le message de Syncthing qui nomme le dossier (%s)" % messages)
    check(essai and os.path.isfile(os.path.join(B.boite, "courrier", "temoin-b", "essai-1.md"))
          and all(besoin >= 1 for _, _, besoin in releves),
          "bloque: Syncthing a retente, et le fichier est reste a tirer dans chaque releve (%s)" % sorted(set(releves)))
    check(B.etat() == "erreur" and "contains ignored files" in B.sante()["raison"] and B.sante()["erreurs"]["nombre"] >= 1,
          "bloque: la sante montre toujours « erreur », le nombre et le message (%s)" % B.sante())
    os.unlink(os.path.join(B.boite, "d2", "garde"))
    os.unlink(os.path.join(B.boite, ".stignore"))
    B.scanner()
    check(attendre(lambda: passe() == "retabli", 180) and "rétabli : plus aucune erreur de tirage" in (lire(B.flag) or "")
          and B.etat() == "sain" and not os.path.exists(os.path.join(B.boite, "d2")),
          "bloque: le fichier ignore retire, Syncthing tire, « retabli » (%s ; %s)" % (B.sante(), (lire(B.flag) or "").strip()))
    livre()
    check(passe() == "rien" and len(jetons) == avant + 2 and B.reprise()["relances_heure"] == relances,
          "bloque: en tout, un reveil et un « retabli », et aucune relance (%s)" % jetons)

    o = A.api("/rest/config/options")
    check(o.get("globalAnnounceEnabled") is True and o.get("relaysEnabled") is True,
          "reprise: la decouverte globale et les relais restent actifs")
finally:
    for p in (A, B):
        if p.th is not None and p.th.is_alive():
            p.arreter()
    shutil.rmtree(TMP, ignore_errors=True)

print("OK" if ok else "ECHEC")
sys.exit(0 if ok else 1)
