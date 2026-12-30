#!/usr/bin/env python3
# Syncthing d'une probe (probe/bin/probe_syncthing.py, probe/syncthing.json) : la version figée et sa
# pose vérifiée, la configuration que le harnais produit, et le process qui le tient.
#
# CE QUI EST EPINGLE :
#   · la version figee : probe/syncthing.json porte une version et, pour linux-amd64, linux-arm64,
#     macos-arm64 et windows-amd64, l'archive de la publication officielle et son sha256 ;
#   · la pose : une archive a la bonne somme pose le binaire (tar.gz, zip pour Windows), rejouee elle
#     ne telecharge rien ; une SOMME FAUSSE sort en 3, dit la somme lue et l'attendue, et ne pose rien
#     (ni binaire, ni temporaire) ; une source injoignable sort en 4, une plateforme sans archive en 6 ;
#   · la configuration produite, sur celle que `syncthing generate` v2.1.7 ecrit : la decouverte
#     globale, la locale, le NAT et les relais ACTIFS, meme quand la configuration d'entree les coupait ;
#     la mise a jour automatique COUPEE ; le rapport d'usage refuse ; la GUI sur l'adresse de bouclage ;
#     la boite au chemin fixe, sous l'ID de dossier donne, partagee avec cet appareil et chacun de ses
#     pairs ; sans ID de dossier, aucun dossier ; l'ID n'est grave nulle part dans probe/ ;
#   · le process qui tient Syncthing (`Teneur`), sur un faux binaire : les cles generees une fois,
#     appareil.json ecrit pour le superviseur, `serve` lance avec --no-upgrade et --no-restart, sans la
#     cle d'API ni en argv ni dans le journal ; des pairs changes relancent Syncthing sur la
#     configuration recrite ; Syncthing sorti de lui-meme, `tenir` sort avec son code (l'unite le
#     relance), sous --boucle il le relance lui-meme ; la demande d'arret l'arrete en 0 ; un second
#     `tenir` du meme compte ne lance rien ;
#   · le maillage, de bout en bout cote probe : trois probes, chacune recoit du deck les deux autres et
#     l'appareil de l'humain, son superviseur les range, son `tenir` les applique — chaque
#     configuration partage la boite avec les trois autres appareils ; une probe deja en place apprend
#     la nouvelle a son prochain contact, sans geste ;
#   · la sante (`Sante`, `classer`) : « aucun_pair » et « sans_progres » declares apres la fenetre de
#     suite, depuis le debut de la condition, jamais sur un saut de l'horloge murale ; un progres du
#     dossier relance la fenetre ; le plus grave des etats l'emporte ;
#   · la sante mesuree par le `tenir` sur un DOUBLE de l'API REST de Syncthing, dans chaque etat — sain,
#     aucun_pair, sans_progres (et pas sans pair connecte qui a tout), erreur (le nombre, les 3 premiers
#     messages bornes), disque (l'arret, l'espace libre, le seuil de Syncthing), sans_dossier, muet
#     (l'API muette ; Syncthing qui ne tourne pas) — lue dans la description du superviseur
#     (`describe`), `syncthing.appareil` a sa place dans chacune ; muette quand elle n'est plus
#     mesuree, absente sans mesure, relue bornee quand elle est demesuree ;
#   · la cle d'API, connue du temoin : la mesure la lit et l'envoie en en-tete, et elle n'est dans
#     aucun argv, aucun fichier hors de config.xml, aucun journal, ni /info, ni la description ;
#   · LA REPRISE (#577, `Reprise`, horloges injectees) : la politique etat par etat — muet (Syncthing
#     vivant) et erreur relances apres 5 min de suite, aucun_pair et sans_progres a leur declaration,
#     disque jamais relance et l'agent reveille, sans_dossier sans rien, muet (Syncthing absent) sans
#     relance et l'agent reveille apres 5 min, un incident qui persiste 5 min apres sa relance reveille
#     l'agent ; une relance par incident ; trois par heure glissante, en alternance (sain, incident…),
#     puis un reveil ; une mesure posee differe la relance, levee la joue ; un `tenir` relance reprend
#     l'incident ; sur le `tenir` et un faux binaire, la mesure posee puis levee, la relance, la
#     persistance, ce que /info et la description en disent, le journal ;
#   · LE REVEIL (le veilleur, `Veilleur._syncthing`) : le scenario complet (incident, relance,
#     persistance, reveil, retablissement) fait exactement deux reveils, remis par le vrai
#     wake_hook.sh ; le message dit l'etat, depuis quand, la raison, ce qui est tente, pourquoi, et le
#     geste de secours ; la sante plus mesuree reveille une fois ; jamais par-dessus un jeton non remis,
#     et un jeton remplace par le lanceur est recrit ; en alternance, un seul reveil d'incident ;
#   · UN FICHIER BLOQUE (#611 : Syncthing ne le tire pas), le `tenir` et le veilleur sur le double de
#     l'API, l'horloge simulee : la sequence de winbench2 (erreur 5 min, sain 30 s) sur six heures —
#     aucune relance, un seul reveil qui nomme le fichier, d'autres fichiers en echec compris ; un essai
#     qui dure n'est ni un « retabli » ni un « sans_progres » ; un `tenir` relance reprend ; un seul
#     « retabli » au retour au calme ; et chaque autre panne (muet, aucun_pair, disque, l'erreur du
#     dossier, Syncthing absent, l'ancien qui resiste, la sante plus mesuree, le `tenir` fige) recoit la
#     meme relance et le meme reveil, deux fois de suite, que sur une probe sans fichier bloque ;
#   · LE GESTE DE SECOURS (`secours` etat, relancer, reindexer) : joue par le `tenir`, une ligne a son
#     journal, la sante detaillee et la fin du journal rendues, l'ID de l'appareil, sa cle et
#     l'empreinte de la boite les memes avant et apres ; le `tenir` arrete ne joue rien ;
#   · LE `tenir` FIGE (SIGSTOP), sur Linux (le vrai `garder`) et macOS : son gardien arrete Syncthing et
#     le `tenir`, que l'unite ou le LaunchAgent relancent (joues par le temoin) ; une mesure posee
#     differe la reprise. Sous Windows, ou le gardien relance le `tenir` lui-meme, et l'arret de Syncthing
#     sous Windows : probe_syncthing_windows_test.py ;
#   · le geste de secours que le `tenir` a pris sans l'achever a temps : dit tel, pas « rien n'est joue ».
#
# Le vrai binaire fige est joue par probe_syncthing_reel_test.py (l'archive du cache de la CI) ; ce que
# v2.1.7 fait sur une vraie machine est verifie au § 21 de probe/protocole.md.

import hashlib
import importlib.util
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
import zipfile

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "bin", "probe_syncthing.py")
SV = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
FIGE = os.path.join(REPO, "probe", "syncthing.json")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT", "LCARS_PROBE_SYNCTHING_FIGE"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


def charger(nom, chemin):
    spec = importlib.util.spec_from_file_location(nom, chemin)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


for _sujet in (SUT, SV, FIGE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

st = charger("probe_syncthing", SUT)
sv = charger("probe_superviseur", SV)
TMP = tempfile.mkdtemp(prefix="probe-syncthing-")


def attendre(cond, borne=15):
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


# ─── la version figee ─────────────────────────────────────────────────────────────────────────────

d, pourquoi = st.lire_fige(FIGE)
check(d is not None, "version figee: probe/syncthing.json se lit (%s)" % pourquoi)
d = d or {"version": "", "source": "", "plateformes": {}}
check(set(d["plateformes"]) == {"linux-amd64", "linux-arm64", "macos-arm64", "windows-amd64"},
      "version figee: une archive pour linux-amd64, linux-arm64, macos-arm64, windows-amd64 (%s)"
      % sorted(d["plateformes"]))
check(d["source"] == "https://github.com/syncthing/syncthing/releases/download/%s/" % d["version"],
      "version figee: la source est la publication officielle de cette version (%s)" % d["source"])
check(all(p["archive"].startswith("syncthing-%s-%s." % (k, d["version"])) and re.fullmatch(r"[0-9a-f]{64}", p["sha256"])
          for k, p in d["plateformes"].items()),
      "version figee: chaque archive est celle de sa plateforme et de la version, avec son sha256")

# ─── la pose du binaire ───────────────────────────────────────────────────────────────────────────

SRC = os.path.join(TMP, "source")
os.makedirs(SRC)
BINAIRE = b"#!/bin/sh\necho binaire-factice\n"


def archive_tgz(nom, dossier, binaire="syncthing"):
    p = os.path.join(SRC, nom)
    with tarfile.open(p, "w:gz") as t:
        for n, data in (("%s/README.txt" % dossier, b"lisez-moi"), ("%s/%s" % (dossier, binaire), BINAIRE),
                        ("%s/etc/%s" % (dossier, binaire), b"un leurre, pas au premier niveau")):
            info = tarfile.TarInfo(n)
            info.size = len(data)
            t.addfile(info, io.BytesIO(data))
    return p


def archive_zip(nom, dossier, binaire):
    p = os.path.join(SRC, nom)
    with zipfile.ZipFile(p, "w") as z:
        z.writestr("%s/LICENSE.txt" % dossier, "licence")
        z.writestr("%s/%s" % (dossier, binaire), BINAIRE)
    return p


def sha(p):
    with open(p, "rb") as fh:
        return hashlib.sha256(fh.read()).hexdigest()


tgz = archive_tgz("syncthing-linux-amd64-v9.9.9.tar.gz", "syncthing-linux-amd64-v9.9.9")
zp = archive_zip("syncthing-windows-amd64-v9.9.9.zip", "syncthing-windows-amd64-v9.9.9", "syncthing.exe")


def fige_factice(nom, sommes=None, source=None):
    p = os.path.join(TMP, nom)
    with open(p, "w", encoding="utf-8") as fh:
        json.dump({"version": "v9.9.9", "source": source or "file://%s/" % SRC, "plateformes": {
            "linux-amd64": {"archive": os.path.basename(tgz), "sha256": (sommes or {}).get("linux-amd64", sha(tgz))},
            "windows-amd64": {"archive": os.path.basename(zp), "sha256": sha(zp)}}}, fh)
    return p


FAUX = fige_factice("fige.json")


def poser(plateforme, racine, fige):
    lignes = []
    code = st.installer(plateforme, racine, fige, log=lignes.append)
    return code, "\n".join(lignes)


RAC = os.path.join(TMP, "opt", "syncthing")
code, sortie = poser("linux-amd64", RAC, FAUX)
b = os.path.join(RAC, "v9.9.9", "syncthing")
check(code == 0 and os.path.isfile(b) and open(b, "rb").read() == BINAIRE and os.access(b, os.X_OK),
      "pose: la bonne somme pose le binaire de l'archive, executable (%s ; %s)" % (code, sortie))
check("vérifié" in sortie, "pose: la ligne dit la somme verifiee (%s)" % sortie)
code, sortie = poser("linux-amd64", RAC, fige_factice("fige-sans-source.json", source="file://%s/absent/" % TMP))
check(code == 0 and "déjà en place" in sortie, "pose: rejouee, rien n'est telecharge (%s ; %s)" % (code, sortie))

RAC_W = os.path.join(TMP, "profil", ".lcars-probe", "syncthing")
code, sortie = poser("windows-amd64", RAC_W, FAUX)
check(code == 0 and open(os.path.join(RAC_W, "v9.9.9", "syncthing.exe"), "rb").read() == BINAIRE,
      "pose: Windows, syncthing.exe tire du zip (%s ; %s)" % (code, sortie))

RAC_F = os.path.join(TMP, "faux", "syncthing")
mauvaise = "0" * 64
code, sortie = poser("linux-amd64", RAC_F, fige_factice("fige-fausse.json", {"linux-amd64": mauvaise}))
check(code == 3, "somme fausse: l'installation echoue, sortie 3 (%s)" % code)
check(sha(tgz) in sortie and mauvaise in sortie and "somme sha256 fausse" in sortie,
      "somme fausse: la ligne dit pourquoi — la somme lue et l'attendue (%s)" % sortie)
check(not os.path.exists(os.path.join(RAC_F, "v9.9.9", "syncthing"))
      and os.listdir(os.path.join(RAC_F, "v9.9.9")) == [],
      "somme fausse: rien n'est pose, aucun temporaire ne reste (%s)" % os.listdir(os.path.join(RAC_F, "v9.9.9")))
code, sortie = poser("linux-amd64", os.path.join(TMP, "injoignable"),
                     fige_factice("fige-injoignable.json", source="http://127.0.0.1:9/"))
check(code == 4 and "non téléchargée" in sortie, "source injoignable: sortie 4, dite (%s ; %s)" % (code, sortie))
code, sortie = poser("linux-riscv64", os.path.join(TMP, "riscv"), FAUX)
check(code == 6 and "linux-riscv64" in sortie, "plateforme sans archive figee: sortie 6, dite (%s)" % sortie)
p = subprocess.run([sys.executable, "-I", "-B", SUT, "installer", "linux-amd64", os.path.join(TMP, "cli")],
                   env=dict(os.environ, LCARS_PROBE_SYNCTHING_FIGE=fige_factice("fige-cli.json", {"linux-amd64": mauvaise})),
                   capture_output=True, text=True, check=False)
check(p.returncode == 3 and "somme sha256 fausse" in p.stdout,
      "somme fausse en ligne de commande: sortie 3, la cause sur la sortie (%s)" % p.stdout.strip())

# ─── la configuration produite ────────────────────────────────────────────────────────────────────

# la configuration que `syncthing generate --no-port-probing` v2.1.7 ecrit (STNODEFAULTFOLDER=1),
# reduite ; la cle d'API est factice. Les options coupees ici sont ce que le harnais doit rouvrir.
MOI = "DYSOMAJ-DWUW2BY-DZML4BY-AUDPBVS-XR7Q3TY-CUC6JHZ-WXCWL6V-7S2JSA3"
CLE = "CLE-API-FACTICE-0123456789abcdef"
GENEREE = """<configuration version="52">
    <device id="%(moi)s" name="machine" compression="metadata" introducer="false" skipIntroductionRemovals="false" introducedBy="">
        <address>dynamic</address>
        <paused>false</paused>
        <autoAcceptFolders>false</autoAcceptFolders>
    </device>
    <gui enabled="true" tls="false" sendBasicAuthPrompt="false">
        <address>%(gui)s</address>
        <apikey>%(cle)s</apikey>
        <theme>default</theme>
    </gui>
    <ldap></ldap>
    <options>
        <listenAddress>default</listenAddress>
        <globalAnnounceServer>default</globalAnnounceServer>
        <globalAnnounceEnabled>%(ouvert)s</globalAnnounceEnabled>
        <localAnnounceEnabled>%(ouvert)s</localAnnounceEnabled>
        <localAnnouncePort>21027</localAnnouncePort>
        <relaysEnabled>%(ouvert)s</relaysEnabled>
        <startBrowser>true</startBrowser>
        <natEnabled>%(ouvert)s</natEnabled>
        <urAccepted>0</urAccepted>
        <autoUpgradeIntervalH>12</autoUpgradeIntervalH>
        <upgradeToPreReleases>false</upgradeToPreReleases>
    </options>
    <defaults>
        <folder id="" label="" path="" type="sendreceive" rescanIntervalS="3600" fsWatcherEnabled="true" fsWatcherDelayS="10" fsWatcherTimeoutS="0" ignorePerms="false" autoNormalize="true">
            <filesystemType>basic</filesystemType>
            <device id="%(moi)s" introducedBy="">
                <encryptionPassword></encryptionPassword>
            </device>
            <minDiskFree unit="%%">1</minDiskFree>
            <markerName>.stfolder</markerName>
        </folder>
        <device id="" compression="metadata" introducer="false" skipIntroductionRemovals="false" introducedBy="">
            <address>dynamic</address>
            <paused>false</paused>
            <autoAcceptFolders>false</autoAcceptFolders>
        </device>
        <ignores></ignores>
    </defaults>
</configuration>
"""


def generee(moi=MOI, ouvert="true", gui="127.0.0.1:8384"):
    return GENEREE % {"moi": moi, "ouvert": ouvert, "gui": gui, "cle": CLE}


A = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
H = "P56IOI7-MZJNU2Y-IQGDREY-DM2MGTI-MGL3BXN-PQ6W5BM-TBBZ4TJ-XZWICQ2"
BOITE = os.path.join(TMP, "home", "boite_a_agents")


def lu(xml):
    p = os.path.join(TMP, "lu.xml")
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(xml)
    return st.lire_config(p)


x = st.configurer(generee(ouvert="false", gui="0.0.0.0:8384"), "essai", MOI, "dossier-de-la-fleet", BOITE,
                  {"probe-a": A, "laptop": H})
c = lu(x)
o = c["options"]
check(o["globalAnnounceEnabled"] == "true" and o["relaysEnabled"] == "true"
      and o["localAnnounceEnabled"] == "true" and o["natEnabled"] == "true",
      "configuration: la decouverte globale, la locale, le NAT et les relais sont actifs — meme coupes a l'entree (%s)" % o)
check(o["listenAddress"] == "default" and o["globalAnnounceServer"] == "default",
      "configuration: les adresses d'ecoute et les serveurs de decouverte sont ceux de Syncthing (default)")
check(o["autoUpgradeIntervalH"] == "0", "configuration: la mise a jour automatique est coupee (autoUpgradeIntervalH %s)"
      % o["autoUpgradeIntervalH"])
check(o["urAccepted"] == "-1" and o["startBrowser"] == "false",
      "configuration: le rapport d'usage refuse, aucun navigateur ouvert")
check(c["gui"] == "127.0.0.1:8384", "configuration: la GUI et l'API sur l'adresse de bouclage (%s)" % c["gui"])
check(c["appareils"] == {MOI: "probe-essai", A: "probe-a", H: "laptop"},
      "configuration: cet appareil nomme probe-essai, et ses pairs sous leur nom (%s)" % c["appareils"])
check(c["dossiers"] == [{"id": "dossier-de-la-fleet", "path": BOITE, "appareils": sorted([MOI, A, H])}],
      "configuration: un seul dossier, la boite au chemin fixe, sous l'ID donne, partage avec chacun (%s)" % c["dossiers"])
check(CLE in x, "configuration: la cle d'API generee reste dans la configuration, inchangee")
check(st.configurer(x, "essai", MOI, "dossier-de-la-fleet", BOITE, {"probe-a": A, "laptop": H}) == x,
      "configuration: rejouee sur elle-meme, elle ne change plus (aucune relance pour rien)")
c = lu(st.configurer(x, "essai", MOI, None, BOITE, {"probe-a": A}))
check(c["dossiers"] == [] and set(c["appareils"]) == {MOI, A},
      "configuration: sans ID de dossier, aucun dossier ; un pair retire de la liste quitte la configuration")
c = lu(st.configurer(x, "essai", MOI, "autre-id", BOITE, {"probe-a": A, "laptop": H}))
check([f["id"] for f in c["dossiers"]] == ["autre-id"], "configuration: un autre ID de dossier remplace l'ancien")
grave = subprocess.run(["git", "-C", REPO, "grep", "-n", "2wybz", "--", "probe", "probe.sh", "runtime/lib",
                        "runtime/services", "runtime/etc", "runtime/config"], capture_output=True, text=True)
check(grave.stdout == "", "aucun ID de dossier grave dans le harnais ni le runtime (%s)" % grave.stdout.strip())

# ─── le process qui tient Syncthing, sur un faux binaire ──────────────────────────────────────────

FAUX_ST = """#!%(py)s
import json, os, signal, sys, time
args = sys.argv[1:]
home = args[args.index("--home") + 1]
trace = os.environ.get("FAKE_ST_TRACE")
def note(d):
    if trace:
        with open(trace, "a") as fh:
            fh.write(json.dumps(d) + "\\n")
if args[0] != "serve":
    note({"cmd": "argv", "argv": args})
if args[0] == "generate":
    os.makedirs(home, exist_ok=True)
    open(os.path.join(home, "config.xml"), "w").write(open(os.environ["FAKE_ST_GENEREE"]).read())
    open(os.path.join(home, "cert.pem"), "w").write("cert factice")
    note({"cmd": "generate"})
    sys.exit(0)
if args[0] == "device-id":
    print(os.environ["FAKE_ST_ID"])
    sys.exit(0)
if args[:2] == ["debug", "reset-database"]:
    note({"cmd": "reset-database"})
    sys.exit(0)
if args[0] == "serve":
    note({"cmd": "serve", "argv": args, "pid": os.getpid(), "stnoupgrade": os.environ.get("STNOUPGRADE"),
          "config": open(os.path.join(home, "config.xml")).read()})
    print("serve: en route", flush=True)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sortie = os.environ.get("FAKE_ST_SORTIE")
    while True:
        if sortie and os.path.exists(sortie):
            os.unlink(sortie)
            sys.exit(7)
        time.sleep(0.05)
sys.exit(2)
"""


class Probe:
    """Une probe factice : le HOME de son agent, l'echange avec son superviseur, la racine du binaire."""

    def __init__(self, nom, ident):
        self.nom = nom
        self.ident = ident
        self.base = os.path.join(TMP, "probe-" + nom)
        self.home = os.path.join(self.base, "home")
        self.echange = os.path.join(self.base, "echange")
        self.racine = os.path.join(self.base, "opt")
        self.trace = os.path.join(self.base, "trace.jsonl")
        self.sortie = os.path.join(self.base, "sortie")
        self.journal = os.path.join(self.base, "syncthing.log")
        os.makedirs(self.home)
        os.makedirs(self.echange)
        os.makedirs(os.path.join(self.racine, "v9.9.9"))
        b = os.path.join(self.racine, "v9.9.9", "syncthing")
        with open(b, "w") as fh:
            fh.write(FAUX_ST % {"py": sys.executable})
        os.chmod(b, 0o755)
        g = os.path.join(self.base, "generee.xml")
        with open(g, "w") as fh:
            fh.write(generee(moi=ident))
        os.environ.update(FAKE_ST_GENEREE=g)
        self.env = {"FAKE_ST_GENEREE": g, "FAKE_ST_ID": ident, "FAKE_ST_TRACE": self.trace,
                    "FAKE_ST_SORTIE": self.sortie}

    def teneur(self, boucle=False):
        return st.Teneur(self.nom, self.racine, self.home, self.echange, boucle=boucle, journal=self.journal,
                         fige=FAUX, periode=0.3, pas=0.05, pause=0.1, plateforme="linux-amd64")

    def lancer(self, boucle=False):
        os.environ.update(self.env)
        t = self.teneur(boucle)
        res = {}
        th = threading.Thread(target=lambda: res.setdefault("code", t.tenir()), daemon=True)
        th.start()
        return t, th, res

    def serves(self):
        out = []
        for ligne in (lire(self.trace) or "").splitlines():
            e = json.loads(ligne)
            if e["cmd"] == "serve":
                out.append(e)
        return out

    def config(self):
        return lu(lire(os.path.join(self.home, ".lcars", "syncthing", "config.xml")))

    def pairs(self, dossier, pairs):
        st.ecrire_json(os.path.join(self.echange, "pairs.json"), {"dossier": dossier, "pairs": pairs})

    def appareil(self):
        return json.loads(lire(os.path.join(self.echange, "appareil.json")) or "null")


P = Probe("essai", MOI)
P.pairs("dossier-de-la-fleet", {"laptop": H})
t, th, res = P.lancer()
check(attendre(lambda: len(P.serves()) == 1), "tenir: Syncthing lance")
s = P.serves()[0] if P.serves() else {"argv": [], "stnoupgrade": None, "config": ""}
check("--no-upgrade" in s["argv"] and "--no-restart" in s["argv"] and s["stnoupgrade"] == "1",
      "tenir: `serve` sans mise a jour automatique (--no-upgrade, STNOUPGRADE) ni relance interne (%s)" % s["argv"])
check(CLE not in " ".join(s["argv"]) and CLE not in (lire(P.journal) or ""),
      "tenir: la cle d'API n'est ni dans l'argv de Syncthing ni dans le journal")
check(oct(os.stat(os.path.join(P.home, ".lcars", "syncthing")).st_mode & 0o777) == "0o700",
      "tenir: la configuration et les cles de Syncthing sous ~/.lcars/syncthing, 0700")
check(os.path.isdir(os.path.join(P.home, "boite_a_agents")) and os.access(os.path.join(P.home, "boite_a_agents"), os.W_OK),
      "tenir: la boite ~/boite_a_agents existe, au compte de l'agent, qui l'ecrit")
a = P.appareil() or {}
check(a.get("appareil") == MOI and a.get("dossier") == "dossier-de-la-fleet" and a.get("pairs") == ["laptop"]
      and a.get("boite") == os.path.join(P.home, "boite_a_agents"),
      "tenir: appareil.json dit l'appareil, la boite, le dossier et les pairs appliques (%s)" % a)
check(CLE not in (lire(os.path.join(P.echange, "appareil.json")) or ""), "tenir: appareil.json ne porte pas la cle d'API")
check(oct(os.stat(os.path.join(P.echange, "appareil.json")).st_mode & 0o777) == "0o644",
      "tenir: appareil.json 0644, le superviseur le lit sous son compte")
c = P.config()
check(c["dossiers"] and c["dossiers"][0]["appareils"] == sorted([MOI, H]),
      "tenir: la configuration de Syncthing partage la boite avec le pair donne")
P.pairs("dossier-de-la-fleet", {"laptop": H, "probe-a": A})
check(attendre(lambda: len(P.serves()) == 2), "tenir: un pair de plus, Syncthing est relance")
check(set(P.config()["appareils"]) == {MOI, A, H} and "probe-a" in (P.appareil() or {}).get("pairs", []),
      "tenir: relance sur la configuration recrite, appareil.json a jour")
check(sum(1 for ligne in (lire(P.trace) or "").splitlines() if json.loads(ligne)["cmd"] == "generate") == 1,
      "tenir: les cles ne sont generees qu'une fois")
t2 = P.teneur()
check(t2.tenir() == 0 and len(P.serves()) == 2, "tenir: un second `tenir` du meme compte ne lance rien, sortie 0")
check(subprocess.run([sys.executable, "-I", "-B", SUT, "tenu"], env=dict(os.environ, HOME=P.home)).returncode == 0,
      "tenu: dit qu'un `tenir` tient Syncthing pour ce compte")
open(P.sortie, "w").close()
th.join(10)
check(res.get("code") == 7, "tenir: Syncthing sorti de lui-meme en 7, `tenir` sort en 7 — l'unite le relance (%s)" % res)
check(subprocess.run([sys.executable, "-I", "-B", SUT, "tenu"], env=dict(os.environ, HOME=P.home)).returncode == 1,
      "tenu: plus rien ne le tient")

t, th, res = P.lancer(boucle=True)
check(attendre(lambda: len(P.serves()) == 3), "--boucle: Syncthing lance")
open(P.sortie, "w").close()
check(attendre(lambda: len(P.serves()) == 4), "--boucle: Syncthing sorti, il est relance par `tenir` lui-meme (Windows)")
p = subprocess.run([sys.executable, "-I", "-B", SUT, "arreter"], env=dict(os.environ, HOME=P.home),
                   capture_output=True, text=True, timeout=60)
th.join(10)
check(p.returncode == 0 and res.get("code") == 0 and not th.is_alive(),
      "arreter: la demande d'arret arrete `tenir` et Syncthing, en 0 (%s ; %s)" % (p.stdout.strip(), res))
s = P.serves()[-1]
check(attendre(lambda: not os.path.exists("/proc/%d" % s["pid"]) or "zombie" in (lire("/proc/%d/status" % s["pid"]) or "").lower()
               or "(Z)" in (lire("/proc/%d/stat" % s["pid"]) or "")),
      "arreter: le Syncthing tenu est arrete avec lui")

# ─── appareil.json non ecrit, puis ecrit : le nouvel essai du `tenir` (#583) ──────────────────────
# l'echange pas encore a ses droits quand le `tenir` ecrit (la pose de linbench2, le 20/12) : les
# pairs ne changent pas, et le fichier est ecrit a la periode qui suit, sans relancer Syncthing ;
# inchange, il n'est pas recrit ; perdu (l'echange recree), il l'est de nouveau. Chaque passage de
# `publier` est note : les periodes se comptent, aucun delai fixe

Q = Probe("reessai", MOI)
Q.pairs("dossier-de-la-fleet", {"laptop": H})
QA = os.path.join(Q.echange, "appareil.json")
os.chmod(Q.echange, 0o555)
os.environ.update(Q.env)
tq = Q.teneur()
passages = []
_publier = tq.publier


def publier_note():
    _publier()
    passages.append(os.path.exists(QA))


tq.publier = publier_note
resq = {}
thq = threading.Thread(target=lambda: resq.setdefault("code", tq.tenir()), daemon=True)
thq.start()
check(attendre(lambda: len(Q.serves()) == 1), "reessai: Syncthing lance, l'echange en lecture seule")
check(not os.path.exists(QA) and "appareil.json non écrit (Permission denied)" in (lire(Q.journal) or ""),
      "reessai: appareil.json non ecrit, l'echec au journal (%s)" % (lire(Q.journal) or "").strip()[-300:])
_n = len(passages)
os.chmod(Q.echange, 0o755)
check(attendre(lambda: len(passages) >= _n + 2) and any(passages[_n:_n + 2]),
      "reessai: l'echange ecrivable, appareil.json est ecrit au plus tard a la periode suivante (%s)" % passages[_n:])
check((Q.appareil() or {}).get("appareil") == MOI and (Q.appareil() or {}).get("pairs") == ["laptop"],
      "reessai: appareil.json dit l'appareil et les pairs appliques (%s)" % Q.appareil())
check(len(Q.serves()) == 1, "reessai: Syncthing n'est pas relance pour ecrire appareil.json (%d serve)" % len(Q.serves()))
check("le superviseur connaît de nouveau cet appareil" in (lire(Q.journal) or ""),
      "reessai: le journal dit que l'appareil est de nouveau connu")
_st = os.stat(QA)
_n = len(passages)
check(attendre(lambda: len(passages) >= _n + 3), "reessai: le `tenir` passe trois periodes de plus")
_st2 = os.stat(QA)
check((_st2.st_ino, _st2.st_mtime_ns) == (_st.st_ino, _st.st_mtime_ns) and len(Q.serves()) == 1,
      "reessai: inchange, appareil.json n'est pas recrit (meme inode, meme mtime) et Syncthing pas relance")
os.unlink(QA)
_n = len(passages)
check(attendre(lambda: len(passages) >= _n + 2) and os.path.exists(QA) and len(Q.serves()) == 1,
      "reessai: appareil.json perdu (l'echange recree), il est recrit, sans relance de Syncthing")
open(Q.sortie, "w").close()
thq.join(10)
check(resq.get("code") == 7, "reessai: le `tenir` sort avec Syncthing (%s)" % resq)

# ─── le maillage : trois probes, le deck, les superviseurs, les `tenir` ────────────────────────────

IDS = {"a": A, "b": "NFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD",
       "c": "OFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"}
HUMAIN = {"nom": "laptop", "appareil": H}


def deck(inscrites, nom):
    """Ce que la porte du runtime rend a `nom` (Fleet.Probe.Syncthing, joue par door_test.exs) : les
    autres probes inscrites dont l'appareil est connu, et l'appareil de l'humain."""
    return {"dossier": "dossier-de-la-fleet",
            "pairs": [{"nom": "probe-" + n, "appareil": i} for n, i in sorted(inscrites.items()) if n != nom]
            + [HUMAIN]}


banc = {n: Probe("maille-" + n, i) for n, i in IDS.items()}
machines = {}
for n, pr in banc.items():
    r = os.path.join(pr.base, "r")
    os.makedirs(r + os.path.dirname(sv.SYNCTHING_PAIRS))
    os.rmdir(pr.echange)
    os.symlink(r + os.path.dirname(sv.SYNCTHING_PAIRS), pr.echange)
    for f, texte in ((sv.CONF, '{"deck": "http://deck.invalid:8080", "fleet": "f"}'), (sv.TOKEN, "jeton-factice\n")):
        os.makedirs(os.path.dirname(r + f), exist_ok=True)
        with open(r + f, "w") as fh:
            fh.write(texte)
    machines[n] = sv.Machine("maille-" + n, root=r, log=lambda _l: None, forge_url="",
                             adresse=lambda *_a: None)
inscrites = {}


class Superviseur(sv.Superviseur):
    """Le vrai cycle du superviseur, sa requete au deck remplacee par le deck du temoin : l'appareil
    lu dans la description qui part, la reponse avec les pairs de cette probe."""

    def poster(self, conf, corps):
        n = self.m.nom.split("-", 1)[1]
        desc = corps["description"].get("syncthing")
        if isinstance(desc, dict) and desc.get("appareil"):
            inscrites[n] = desc["appareil"]
        self.corps = corps
        return 200, {"ok": True, "orders": [], "syncthing": deck(inscrites, n)}


def contact(n):
    """Un contact de la probe `n` avec le deck : le cycle de son superviseur (son appareil part dans
    sa description, la reponse du deck est rangee), puis son `tenir` applique."""
    s = Superviseur(machines[n])
    s.cycle()
    check(s.corps["description"]["syncthing"].get("appareil") == IDS[n] and CLE not in json.dumps(s.corps),
          "maillage: la description de %s porte son appareil, jamais la cle d'API" % n)
    os.environ.update(banc[n].env)
    t = banc[n].teneur()
    binaire, version, _ = t.binaire()
    ident, _ = t.preparer(binaire)
    t.appliquer(ident, version)


for n in ("a", "b"):
    os.environ.update(banc[n].env)
    t = banc[n].teneur()
    binaire, version, _ = t.binaire()
    t.appliquer(t.preparer(binaire)[0], version)
    contact(n)
contact("a")
check(set(banc["a"].config()["appareils"]) == {IDS["a"], IDS["b"], H},
      "maillage: a et b inscrites, chacune partage avec l'autre et l'humain")
# c s'enregistre : son premier contact
os.environ.update(banc["c"].env)
t = banc["c"].teneur()
binaire, version, _ = t.binaire()
t.appliquer(t.preparer(binaire)[0], version)
contact("c")
check(set(banc["a"].config()["appareils"]) == {IDS["a"], IDS["b"], H},
      "maillage: avant son prochain contact, a ne connait pas encore c")
for n in ("a", "b"):
    contact(n)
for n in ("a", "b", "c"):
    c = banc[n].config()
    autres = {IDS[m] for m in IDS if m != n}
    check(set(c["appareils"]) == {IDS[n], H} | autres
          and c["dossiers"] and c["dossiers"][0]["appareils"] == sorted({IDS[n], H} | autres),
          "maillage: la probe %s partage la boite avec les deux autres et avec l'humain (%s)"
          % (n, sorted(c["appareils"].values())))
# une probe muette sort de la liste du deck : ses pairs ne l'oublient pas
del inscrites["b"]
sv.syncthing_recu(machines["a"], deck(inscrites, "a"))
check(IDS["b"] in json.loads(lire(machines["a"].path(sv.SYNCTHING_PAIRS)))["pairs"].values(),
      "maillage: une probe que le deck ne liste plus (muette) reste un pair")

# ─── la sante : l'etat declare, d'un releve a l'autre (`Sante`) ──────────────────────────────────

s = st.Sante(fenetre=300)
check(s.suivre("sain", 0, 1000) == ("sain", 1000), "sante: le premier releve sain est declare sain, depuis lui")
check(s.suivre("aucun_pair", 10, 1010) == ("sain", 1000) and s.suivre("aucun_pair", 309, 1309) == ("sain", 1000),
      "sante: aucun pair connecte, moins de 5 min de suite — la sante reste saine, depuis le meme moment")
check(s.suivre("aucun_pair", 310, 1310) == ("aucun_pair", 1010),
      "sante: aucun pair connecte 5 min de suite — « aucun_pair », depuis le debut de la condition")
check(s.suivre("sain", 320, 1320) == ("sain", 1320), "sante: un pair revenu — saine, depuis son retour")
for t in (330, 400, 529):
    s.suivre("aucun_pair", t, 1000 + t)
check(s.suivre("sain", 530, 1530) == ("sain", 1320),
      "sante: un pair qui redemarre (200 s sans pair) laisse la sante saine")
s.suivre("aucun_pair", 600, 1600)
check(s.suivre("aucun_pair", 610, 1600 + 3600) == ("sain", 1320),
      "sante: l'horloge murale qui saute d'une heure (un Raspberry Pi sans RTC, au demarrage) ne declare rien : "
      "la fenetre se compte sur l'horloge monotone")
s = st.Sante(fenetre=300)
s.suivre("sain", 0, 0)
s.suivre("sans_progres", 100, 100, (5, 3, 300))
check(s.suivre("sans_progres", 390, 390, (5, 3, 300)) == ("sain", 0),
      "sante: il reste a tirer, rien ne bouge, moins de 5 min — saine")
check(s.suivre("sans_progres", 395, 395, (6, 2, 200)) == ("sain", 0)
      and s.suivre("sans_progres", 690, 690, (6, 2, 200)) == ("sain", 0),
      "sante: le dossier avance (sequence, reste a tirer) : la fenetre repart de la")
check(s.suivre("sans_progres", 695, 695, (6, 2, 200)) == ("sans_progres", 395),
      "sante: rien n'avance 5 min de suite — « sans_progres », depuis le dernier progres")
check(s.suivre("sans_progres", 700, 700, (7, 1, 100)) == ("sain", 700),
      "sante: le dossier reprend — saine, depuis la reprise")
check(s.suivre("erreur", 701, 701) == ("erreur", 701) and s.suivre("erreur", 702, 702) == ("erreur", 701)
      and s.suivre("muet", 703, 703) == ("muet", 703),
      "sante: une erreur, un Syncthing muet sont declares au premier releve, depuis lui")

# l'etat d'un releve : le plus grave de ETATS
base = {"pairs": {"connectes": 1, "configures": 2}, "dossier": "idle",
        "a_tirer": {"elements": 0, "octets": 0}, "erreurs": {"nombre": 0, "messages": []},
        "arret_disque": False, "fournisseur": False}
cas = [({"muet": "l'API de Syncthing ne répond pas (x)"}, "d", "muet"),
       (dict(base, arret_disque=True, erreurs={"nombre": 1, "messages": ["insufficient space"]}), None, "sans_dossier"),
       (dict(base, arret_disque=True, erreurs={"nombre": 1, "messages": ["insufficient space"]}), "d", "disque"),
       (dict(base, erreurs={"nombre": 1, "messages": ["x"]}, pairs={"connectes": 0, "configures": 2}), "d", "erreur"),
       (dict(base, pairs={"connectes": 0, "configures": 2}, a_tirer={"elements": 3, "octets": 1}, fournisseur=True), "d",
        "aucun_pair"),
       (dict(base, a_tirer={"elements": 3, "octets": 1}, fournisseur=True), "d", "sans_progres"),
       (dict(base, a_tirer={"elements": 3, "octets": 1}, fournisseur=False), "d", "sain"),
       (base, "d", "sain")]
check([st.classer(r, d)[0] for r, d, _ in cas] == [e for _, _, e in cas],
      "classer: muet, sans_dossier, disque, erreur, aucun_pair, sans_progres, sain — le plus grave l'emporte ; "
      "a tirer sans pair connecte qui l'a n'est pas « sans_progres » (%s)" % [st.classer(r, d)[0] for r, d, _ in cas])
_etats = []
for r, d, _ in cas:
    if st.classer(r, d)[0] not in _etats:
        _etats.append(st.classer(r, d)[0])
check(tuple(_etats) == sv.SYNCTHING_ETATS,
      "les etats du `tenir`, du plus grave au moins grave, sont ceux que le superviseur relit (%s)" % _etats)

# ─── la sante mesuree, sur un double de l'API de Syncthing ───────────────────────────────────────

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer  # noqa: E402
import urllib.parse  # noqa: E402


class Double:
    """L'API REST de Syncthing, doublee : ce que les attributs disent, a la cle CLE seulement (une
    autre : 403, comme Syncthing). Chaque requete est notee, avec la cle recue."""

    def __init__(self):
        self.connexions = {}
        self.statut = {"state": "idle", "error": "", "pullErrors": 0, "needTotalItems": 0, "needBytes": 0,
                       "sequence": 1}
        self.erreurs = []
        self.manque = {}
        self.muette = False
        self.requetes = []
        double = self

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                u = urllib.parse.urlsplit(self.path)
                q = dict(urllib.parse.parse_qsl(u.query))
                double.requetes.append((u.path, self.headers.get("X-API-Key")))
                if self.headers.get("X-API-Key") != CLE:
                    return self.rendre(403, b"Forbidden")
                if double.muette:
                    return self.rendre(503, b"muette")
                corps = {"/rest/system/connections": lambda: {"connections": {
                            i: {"connected": c} for i, c in double.connexions.items()}},
                         "/rest/db/status": lambda: dict(double.statut),
                         "/rest/folder/errors": lambda: {"errors": double.erreurs[:int(q.get("perpage", 65536))]},
                         "/rest/db/completion": lambda: {"remoteState": "valid",
                                                         "needItems": double.manque.get(q.get("device"), 0)}}.get(u.path)
                if corps is None:
                    return self.rendre(404, b"not found")
                self.rendre(200, json.dumps(corps()).encode())

            def rendre(self, code, corps):
                self.send_response(code)
                self.send_header("Content-Length", str(len(corps)))
                self.end_headers()
                self.wfile.write(corps)

            def log_message(self, *_a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def fermer(self):
        self.srv.shutdown()
        self.srv.server_close()


D = Double()
# une probe dont l'echange est celui que le superviseur lit sous sa racine (SYNCTHING_DIR)
S = Probe("sante", MOI)
SR = os.path.join(S.base, "r")
S.echange = SR + sv.SYNCTHING_DIR
os.makedirs(S.echange)
os.makedirs(os.path.join(S.home, ".lcars", "syncthing"))
with open(os.path.join(S.home, ".lcars", "syncthing", "config.xml"), "w") as fh:
    fh.write(generee(gui="127.0.0.1:%d" % D.port))
horloge = [None]
MS = sv.Machine("sante", root=SR, log=lambda _l: None, forge_url="", adresse=lambda *_a: None,
                now=lambda: horloge[0] if horloge[0] is not None else time.time())
S.pairs("dossier-de-la-fleet", {"probe-a": A, "laptop": H})
TS = st.Teneur("sante", S.racine, S.home, S.echange, fige=FAUX, plateforme="linux-amd64", journal=S.journal,
               fenetre=0.3)
TS.appliquer(MOI, "v9.9.9")


def sante(mesurer=True):
    """Une mesure du `tenir`, puis la sante telle que la description du superviseur la porte (`describe`,
    ce que /info sert et ce qui part au deck) ; son appareil y reste, a sa place."""
    if mesurer:
        TS.mesurer()
    d = sv.describe(MS)["syncthing"]
    vus.append(d.get("appareil"))
    return d.get("sante") or {}


vus = []


def jusqua(etat, borne=10):
    return attendre(lambda: sante().get("etat") == etat, borne)


D.connexions = {A: True, H: False}
s = sante()
check(s.get("etat") == "sain" and s.get("pairs") == {"connectes": 1, "configures": 2} and "raison" not in s
      and s.get("a_tirer") == {"elements": 0, "octets": 0} and s.get("disque", {}).get("seuil") == "1 %"
      and isinstance(s.get("disque", {}).get("libre"), int) and s.get("disque", {}).get("arret") is False,
      "sain: 1 pair connecte sur 2, rien a tirer, l'espace libre de la boite et le seuil de Syncthing (son "
      "minDiskFree), aucune raison (%s)" % s)
check(re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d[+-]\d{4}", s.get("depuis", "")) and s.get("mesure"),
      "sain: depuis quand, et la mesure, en heure locale ISO (%s)" % s.get("depuis"))
check(D.requetes and all(k == CLE for _, k in D.requetes),
      "cle: chaque requete a l'API porte la cle d'API, dans l'en-tete X-API-Key")
check(sv._syncthing(MS).get("appareil") == MOI,
      "description: `syncthing.appareil` reste a sa place, a cote de `syncthing.sante`")

D.connexions = {A: False, H: False}
check(sante().get("etat") == "sain", "aucun pair: au premier releve sans pair, la sante reste saine (la fenetre)")
check(jusqua("aucun_pair"), "aucun pair: la fenetre passee, « aucun_pair »")
s = sante(False)
check(s.get("pairs") == {"connectes": 0, "configures": 2} and "aucun des 2 pair(s)" in s.get("raison", ""),
      "aucun pair: 0 connecte sur 2, et la raison (%s)" % s)
D.connexions = {A: True}

D.statut.update(needTotalItems=4, needBytes=4096, sequence=7)
D.manque = {A: 2}
TS.mesurer()
check(attendre(lambda: sante().get("etat") == "sain", 1) and sante().get("a_tirer") == {"elements": 4, "octets": 4096},
      "pas de progres: il reste a tirer, mais aucun pair connecte n'a tout — saine, ce qui reste a tirer dit")
D.manque = {A: 0}
check(sante().get("etat") == "sain", "pas de progres: un pair qui a tout est connecte, rien n'avance — saine d'abord")
check(jusqua("sans_progres"), "pas de progres: la fenetre passee sans que rien n'avance, « sans_progres »")
check("4 élément(s) à tirer" in sante(False).get("raison", ""), "pas de progres: la raison dit ce qui reste a tirer")
D.statut.update(needTotalItems=3, sequence=8)
check(sante().get("etat") == "sain", "pas de progres: le dossier avance, saine de nouveau")
D.statut.update(needTotalItems=0, needBytes=0)

D.statut.update(pullErrors=12)
D.erreurs = [{"path": "courrier/x/%d" % i, "error": "syncing: delete dir: directory not empty " + "x" * 300}
             for i in range(12)]
s = sante()
check(s.get("etat") == "erreur" and s["erreurs"]["nombre"] == 12 and len(s["erreurs"]["messages"]) == 3
      and all(len(m) <= 200 for m in s["erreurs"]["messages"]) and "delete dir" in s["erreurs"]["messages"][0],
      "erreur: 12 erreurs de tirage — l'etat, leur nombre et les 3 premiers messages, chacun borne (%s)"
      % s.get("erreurs"))
brute = json.loads(lire(os.path.join(S.echange, "sante.json")))
check(len(brute["erreurs"]["messages"]) == 3 and all(len(m) <= 200 for m in brute["erreurs"]["messages"])
      and len(brute.get("raison", "")) <= 400 and "12 erreur(s)" in brute.get("raison", ""),
      "erreur: le `tenir` ecrit les messages et la raison deja bornes (sante.json)")
check(len(s.get("raison", "")) <= 400 and "12 erreur(s)" in s.get("raison", ""), "erreur: la raison, bornee")
D.statut.update(pullErrors=0, state="error", error="folder marker missing (this indicates potential data loss)")
D.erreurs = []
s = sante()
check(s.get("etat") == "erreur" and s.get("dossier") == "error" and "folder marker missing" in s["erreurs"]["messages"][0],
      "erreur: le dossier en etat d'erreur, son message (%s)" % s.get("erreurs"))

D.statut.update(state="idle", error="", pullErrors=1)
D.erreurs = [{"path": "courrier/x/a.md", "error": 'syncing: insufficient space in folder "boite_a_agents" '
                                                   '(dossier-de-la-fleet): current 0.50 % < required 1 %'}]
s = sante()
check(s.get("etat") == "disque" and s["disque"]["arret"] is True and s["disque"]["seuil"] == "1 %"
      and isinstance(s["disque"]["libre"], int) and "faute de place" in s.get("raison", ""),
      "disque: Syncthing arrete le dossier faute de place — l'arret, l'espace libre, le seuil de Syncthing (%s)"
      % s.get("disque"))
D.statut.update(pullErrors=0)
D.erreurs = []
check(sante().get("etat") == "sain", "disque: la place revenue, saine")

S.pairs(None, {"probe-a": A})
TS.appliquer(MOI, "v9.9.9")
check(sante().get("etat") == "sans_dossier", "sans dossier: le deck n'a pas donne l'ID du dossier — « sans_dossier »")
S.pairs("dossier-de-la-fleet", {"probe-a": A})
TS.appliquer(MOI, "v9.9.9")

with open(os.path.join(S.home, ".lcars", "syncthing", "config.xml"), encoding="utf-8") as fh:
    _conf = fh.read()
with open(os.path.join(S.home, ".lcars", "syncthing", "config.xml"), "w", encoding="utf-8") as fh:
    fh.write(_conf.replace('tls="false"', 'tls="true"'))
s = sante()
check(s.get("etat") == "muet" and "en TLS" in s.get("raison", ""),
      "muet: une GUI en TLS n'est plus la configuration du harnais — la mesure le dit (%s)" % s.get("raison"))
with open(os.path.join(S.home, ".lcars", "syncthing", "config.xml"), "w", encoding="utf-8") as fh:
    fh.write(_conf)
check(sante().get("etat") == "sain", "muet: la configuration du harnais revenue, saine")

D.fermer()
s = sante()
check(s.get("etat") == "muet" and "ne répond pas" in s.get("raison", "") and s.get("pairs") == {"configures": 1},
      "muet: l'API ne repond pas — « muet », la raison ; les pairs connectes ne sont pas dits (%s)" % s)
TS.muet("Syncthing est sorti en 7")
check(sante(False).get("etat") == "muet" and "sorti en 7" in sante(False).get("raison", ""),
      "muet: Syncthing qui ne tourne pas, le `tenir` le dit sans l'API")

brute = json.loads(lire(os.path.join(S.echange, "sante.json")))
horloge[0] = brute["mesure"] + sv.SYNCTHING_MUETTE_S + 1
s = sante(False)
check(s.get("etat") == "muet" and "aucune mesure depuis" in s.get("raison", "") and s.get("depuis") == s.get("mesure"),
      "muet: une sante plus vieille que %d s — le `tenir` ne mesure plus, depuis sa derniere mesure (%s)"
      % (sv.SYNCTHING_MUETTE_S, s))
horloge[0] = None
os.unlink(os.path.join(S.echange, "sante.json"))
check(sv.est_absent(sv._syncthing(MS).get("sante")),
      "sans sante: aucune mesure ecrite, `syncthing.sante` le dit absent — jamais une sante")
hostile = {"etat": "sain", "depuis": 1, "mesure": int(time.time()), "raison": "r" * 100000,
           "pairs": {"connectes": -3, "configures": "x"}, "erreurs": {"nombre": 5, "messages": ["m" * 5000] * 50},
           "disque": {"libre": "beaucoup", "seuil": "s" * 900, "arret": "oui"}, "a_tirer": {"elements": 1},
           "autre": "x" * 100000}
st.ecrire_json(os.path.join(S.echange, "sante.json"), dict(hostile, etat="erreur"))
s = sante(False)
taille = len(json.dumps(s, ensure_ascii=False).encode("utf-8"))
check(s.get("etat") == "erreur" and taille <= 2048 and "autre" not in s and s["pairs"] == {}
      and s["disque"] == {"libre": None, "seuil": s["disque"]["seuil"], "arret": False} and len(s["disque"]["seuil"]) <= 32
      and len(s["erreurs"]["messages"]) == 3 and "a_tirer" not in s,
      "taille: une sante demesuree ou de travers, ecrite sous le compte de l'agent, est relue bornee (%d octets)" % taille)
# la reprise, tous ses champs remplis et demesures (le `tenir` et le veilleur ecrivent sous le compte de
# l'agent) : relue bornee, et la description reste sous sa borne, `syncthing.appareil` a sa place
_long = "é" * 5000
st.ecrire_json(os.path.join(S.echange, "sante.json"), dict(hostile, etat="erreur", reprise={
    "relances": [{"moment": int(time.time()) - i, "cause": _long} for i in range(500)],
    "incident": {"debut": 1, "etat": "erreur", "depuis": 1, "relance": 2, "differee": True, "borne": True,
                 "reveil": {"moment": 3, "motif": _long}, "autre": _long},
    "secours": {"moment": 4, "geste": "reindexer", "issue": _long}, "autre": _long}))
os.makedirs(SR + sv.COURRIER_DIR, exist_ok=True)
sv._ecrire_json_courrier(SR + sv.COURRIER_ETAT, {"syncthing": {
    "dernier": {"genre": "incident", "moment": "2026-12-09T03:00:00+0100", "motif": _long, "remis": True},
    "reveille": {"genre": "incident", "moment": "x", "motif": _long}}})
s = sante(False)
rp = s.get("reprise") or {}
taille = len(json.dumps(s, ensure_ascii=False).encode("utf-8"))
desc = sv.describe(MS)
check(taille <= 4096 and rp.get("relances_heure") == sv.SYNCTHING_RELANCES_GARDEES and rp.get("relances_max") == 3
      and rp.get("differee") is True and rp.get("borne") is True
      and all(len(x) <= sv.SYNCTHING_CAUSE_MAX for x in (rp["relance"]["cause"], rp["reveil_demande"]["motif"],
                                                          rp["reveil"]["motif"], rp["secours"]["issue"]))
      and rp["reveil"]["remis"] is True and "autre" not in json.dumps(rp),
      "taille: la reprise demesuree (500 relances, des causes et des motifs de 5000 caracteres) est relue "
      "bornee — la sante tient en %d octets (4 Kio au plus)" % taille)
check(len(json.dumps(desc, ensure_ascii=False, separators=(",", ":")).encode("utf-8")) <= sv.DESCRIPTION_MAX
      and desc["syncthing"]["appareil"] == MOI and list(desc["syncthing"])[0] == "appareil",
      "taille: la description, la reprise demesuree comprise, reste sous sa borne ; `syncthing.appareil` a sa place")
os.unlink(SR + sv.COURRIER_ETAT)
st.ecrire_json(os.path.join(S.echange, "sante.json"), dict(hostile, etat="tout-va-bien"))
check(sv.est_absent(sv._syncthing(MS).get("sante")), "sante: un etat inconnu n'est pas une sante")

check(vus and set(vus) == {MOI},
      "description: dans chaque etat, `syncthing.appareil` porte l'ID de l'appareil, a sa place (%d descriptions)"
      % len(vus))

# ─── la cle d'API ne sort pas : une cle connue, la mesure qui tourne, la cle cherchee partout ──────

D2 = Double()
K = Probe("cle", MOI)
KR = os.path.join(K.base, "r")
K.echange = KR + sv.SYNCTHING_DIR
os.makedirs(K.echange)
with open(K.env["FAKE_ST_GENEREE"], "w") as fh:
    fh.write(generee(gui="127.0.0.1:%d" % D2.port))
K.pairs("dossier-de-la-fleet", {"laptop": H})
MK = sv.Machine("cle", root=KR, log=lambda _l: None, forge_url="", adresse=lambda *_a: None, port=0)
os.environ.update(K.env)
TK = st.Teneur("cle", K.racine, K.home, K.echange, journal=K.journal, fige=FAUX, periode=0.3, pas=0.05, pause=0.1,
               plateforme="linux-amd64", mesure=0.1)
thk = threading.Thread(target=TK.tenir, daemon=True)
thk.start()
check(attendre(lambda: (sv._syncthing(MK).get("sante") or {}).get("etat") == "sain"),
      "cle: la mesure tourne sous le `tenir`, et lit la cle pour interroger l'API (sans elle : 403, muet)")
argvs = [e["argv"] for e in map(json.loads, (lire(K.trace) or "").splitlines()) if "argv" in e]
serve = K.serves()[-1]["pid"] if K.serves() else None
vivant = (lire("/proc/%d/cmdline" % serve) or "").replace("\0", " ") if serve else ""
check(len(argvs) >= 3 and vivant and CLE not in json.dumps(argvs) and CLE not in vivant,
      "cle: dans aucun argv — generate, device-id, serve (%d argv, et celui du process vivant)" % len(argvs))
# ce que la probe ecrit : le home de l'agent, sa racine (l'echange), le binaire, le journal — pas les
# fichiers du double (sa trace et la configuration qu'il genere portent la cle, comme Syncthing)
fichiers, lus = [], 0
for d, _, fs in [w for r in (K.home, KR, K.racine) for w in os.walk(r)] + [(K.base, None, ["syncthing.log"])]:
    for f in fs:
        if os.path.join(d, f) != os.path.join(K.home, ".lcars", "syncthing", "config.xml"):
            lus += 1
            with open(os.path.join(d, f), "rb") as fh:
                if CLE.encode() in fh.read():
                    fichiers.append(os.path.join(d, f))
check(fichiers == [] and lus >= 6,
      "cle: dans aucun fichier autre que la configuration de Syncthing — sante.json, appareil.json, pairs.json, "
      "le journal, ce que Syncthing garde sous son home (%d fichiers lus ; %s)" % (lus, fichiers))
check(os.path.getsize(K.journal) > 0 and CLE not in lire(K.journal), "cle: dans aucun journal")
info = sv.serveur_info(MK, hote="127.0.0.1")
threading.Thread(target=info.serve_forever, daemon=True).start()
with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(
        "http://127.0.0.1:%d/info" % info.server_address[1], timeout=30) as rep:
    page = rep.read().decode("utf-8")
info.shutdown()
info.server_close()
check(json.loads(page)["syncthing"]["sante"]["etat"] == "sain" and CLE not in page, "cle: pas dans /info")
desc = json.dumps(sv.describe(MK, deck="http://deck.invalid:8080"), ensure_ascii=False)
check(json.loads(desc)["syncthing"]["appareil"] == MOI and CLE not in desc, "cle: pas dans la description")
TK.arret.set()
thk.join(10)
D2.fermer()

# ═══ LA REPRISE (#577) ═══════════════════════════════════════════════════════════════════════════════

import signal  # noqa: E402
import socket  # noqa: E402

WAKE = os.path.join(REPO, "runtime", "priv", "spawner", "wake_hook.sh")
F = 300
MUR0 = 1765000000


def suivre(r, etat, t, vivant=True, mesure=False, raison="la raison"):
    """Un etat declare au temps `t` (secondes) : les deux horloges de la reprise, injectees."""
    return r.suivre(etat, raison, vivant, mesure, float(t), MUR0 + t)


def motif(r):
    return ((r.incident or {}).get("reveil") or {}).get("motif") or ""


# ─── la politique, etat par etat ──────────────────────────────────────────────────────────────────

r = st.Reprise(F)
c = [suivre(r, "muet", t) for t in (0, 150, 299)] + [suivre(r, "muet", 300)]
check(c[:3] == [None] * 3 and (c[3] or "").startswith("muet depuis 5 min — la raison")
      and r.incident["relance"] == MUR0 + 300 and r.relances_heure(MUR0 + 300) == 1,
      "politique: muet, Syncthing vivant (l'API ne repond pas) — une relance apres 5 min de suite, pas avant (%s)" % c)
r = st.Reprise(F)
c = [suivre(r, "erreur", 0), suivre(r, "erreur", 299.9), suivre(r, "erreur", 300)]
check(c[:2] == [None, None] and (c[2] or "").startswith("erreur depuis 5 min"),
      "politique: erreur — une relance apres 5 min de suite, pas avant (%s)" % c)
for e in ("aucun_pair", "sans_progres"):
    r = st.Reprise(F)
    c = suivre(r, e, 0)
    check((c or "").startswith(e + " depuis 0 s") and len(r.relances) == 1,
          "politique: %s — une relance des sa declaration (deja fenetre a 5 min par la sante) (%s)" % (e, c))
r = st.Reprise(F)
c = [suivre(r, "disque", t) for t in (0, 300, 3000)]
check(c == [None] * 3 and r.relances == [] and r.incident["reveil"]["moment"] == MUR0 and motif(r).startswith("disque"),
      "politique: disque — aucune relance, le reveil de l'agent des la declaration (%s)" % r.incident)
r = st.Reprise(F)
c = [suivre(r, "sans_dossier", t) for t in (0, 300, 3000)]
check(c == [None] * 3 and r.incident is None and r.relances == [],
      "politique: sans_dossier — aucune action, aucun incident, aucun reveil")
r = st.Reprise(F)
c = [suivre(r, "muet", t, vivant=False) for t in (0, 299)]
check(c == [None, None] and r.incident["reveil"] is None, "politique: muet, Syncthing absent — rien pendant 5 min")
c = [suivre(r, "muet", t, vivant=False) for t in (300, 900, 3000)]
check(c == [None] * 3 and r.relances == [] and r.incident["reveil"]["moment"] == MUR0 + 300
      and "ne tourne pas depuis 5 min" in motif(r),
      "politique: muet, Syncthing absent — aucune relance de plus que celle de l'unite ; 5 min de suite, le "
      "reveil de l'agent (%s)" % motif(r))
r = st.Reprise(F)
suivre(r, "erreur", 0)
suivre(r, "erreur", 300)
c = [suivre(r, "erreur", 599), r.incident["reveil"], suivre(r, "erreur", 600)]
check(c[0] is None and c[1] is None and c[2] is None and motif(r).startswith("l'incident persiste 5 min après")
      and len(r.relances) == 1,
      "politique: un incident qui persiste 5 min apres la relance — le reveil de l'agent, pas une seconde "
      "relance (%s)" % motif(r))
check(suivre(r, "muet", 4000) is None and suivre(r, "aucun_pair", 5000) is None and len(r.relances) == 1,
      "politique: au plus une relance par incident, meme quand son etat change (muet, aucun_pair)")
r = st.Reprise(F)
suivre(r, "aucun_pair", 0)
check(suivre(r, "sain", 10) is None and r.incident is not None and suivre(r, "sain", 299) is None and r.incident is not None,
      "politique: une sante saine dans les 5 min qui suivent la relance ne clot pas l'incident (Syncthing reconnecte)")
check(suivre(r, "sain", 300) is None and r.incident is None and r.relances and r.incident is None,
      "politique: saine 5 min apres la relance — l'incident est clos, sans reveil")
r = st.Reprise(F)
suivre(r, "erreur", 0)
check(suivre(r, "sain", 120) is None and r.incident is None,
      "politique: sans relance, le premier etat sain clot l'incident")

# ─── les bornes : des incidents en alternance (sain, incident, sain, incident…) ───────────────────

r = st.Reprise(F)
relances, reveils, t = [], [], 0
for _ in range(4):
    relances.append(suivre(r, "aucun_pair", t) is not None)
    reveils.append(r.incident["reveil"] is not None)
    suivre(r, "sain", t + F)
    t += F + 60
check(relances == [True, True, True, False] and reveils == [False, False, False, True]
      and r.relances_heure(MUR0 + t) == 3,
      "bornes: quatre incidents en alternance dans l'heure — trois relances, puis plus aucune, et un seul "
      "reveil : celui de la borne (%s ; %s)" % (relances, reveils))
check(suivre(r, "aucun_pair", 3600 + 1) is not None and r.relances_heure(MUR0 + 3601) == 3,
      "bornes: une heure glissante — la premiere relance sortie de l'heure, une relance est de nouveau accordee")

# ─── la mesure d'abord ────────────────────────────────────────────────────────────────────────────

r = st.Reprise(F)
suivre(r, "erreur", 0, mesure=True)
c = [suivre(r, "erreur", t, mesure=True) for t in (300, 900)]
check(c == [None, None] and r.incident["differee"] is True and r.relances == [] and r.incident["reveil"] is None,
      "mesure: posee, aucune relance ; elle est differee (`differee`), et l'agent n'est pas reveille pour elle")
c = suivre(r, "erreur", 901)
check(c and r.incident["differee"] is False and len(r.relances) == 1,
      "mesure: levee, l'incident dure encore — la relance est jouee (%s)" % c)
r = st.Reprise(F)
suivre(r, "erreur", 0, mesure=True)
suivre(r, "erreur", 300, mesure=True)
suivre(r, "sain", 400, mesure=True)
check(r.incident is None and suivre(r, "sain", 500) is None and r.relances == [],
      "mesure: l'incident resorbe pendant la mesure — rien n'est joue a sa levee")
r = st.Reprise(F)
suivre(r, "disque", 0, mesure=True)
check(r.incident["reveil"] is not None, "mesure: le reveil de l'agent n'est pas differe (disque pendant une mesure)")

# ─── un `tenir` relance reprend l'incident ; le gardien ───────────────────────────────────────────

r = st.Reprise(F)
suivre(r, "erreur", 0)
suivre(r, "erreur", 300)
d = json.loads(json.dumps(r.etat(MUR0 + 400)))
r2 = st.Reprise(F)
r2.charger(d, 50.0, MUR0 + 400)
check(r2.incident["relance"] == MUR0 + 300 and r2.relances_heure(MUR0 + 400) == 1
      and r2.suivre("erreur", "x", True, False, 50.0 + 199, MUR0 + 599) is None and r2.incident["reveil"] is None
      and r2.suivre("erreur", "x", True, False, 50.0 + 200, MUR0 + 600) is None and r2.incident["reveil"] is not None,
      "relance du `tenir`: l'incident, sa relance et les relances de l'heure survivent — la persistance se compte "
      "depuis la relance d'avant")
r = st.Reprise(F)
c = r.fige(200, False, 10.0, MUR0 + 10)
check((c or "").startswith("le `tenir` ne bat plus depuis 3.3 min") and r.incident["etat"] == "muet"
      and r.incident["relance"] == MUR0 + 10 and r.fige(400, False, 20.0, MUR0 + 20) is None,
      "gardien: le `tenir` fige — une reprise, notee comme une relance de l'incident, et une seule (%s)" % c)
r = st.Reprise(F)
check(r.fige(200, True, 0.0, MUR0) is None and r.incident["differee"] is True and r.fige(200, False, 1.0, MUR0 + 1),
      "gardien: une mesure posee differe la reprise du `tenir` fige ; levee, elle est jouee")
r = st.Reprise(F)
for t in (0, 400, 800):
    suivre(r, "aucun_pair", t)
    suivre(r, "sain", t + F)
check(r.fige(200, False, 1300.0, MUR0 + 1300) is None and r.incident["borne"] is True and r.incident["reveil"] is not None,
      "gardien: la borne vaut pour la reprise du `tenir` fige — refusee, l'agent est reveille")

# ─── le `tenir`, sur un faux binaire : une mesure posee, levee, la relance, la persistance ───────

def port_ferme():
    with socket.socket() as so:
        so.bind(("127.0.0.1", 0))
        return so.getsockname()[1]


RP = Probe("reprise", MOI)
RR = os.path.join(RP.base, "r")
RP.echange = RR + sv.SYNCTHING_DIR
os.makedirs(RP.echange)
os.makedirs(RR + sv.COURRIER_DIR)
os.makedirs(RR + sv.MESURE_DIR)
with open(RP.env["FAKE_ST_GENEREE"], "w") as fh:
    fh.write(generee(gui="127.0.0.1:%d" % port_ferme()))
RP.pairs("dossier-de-la-fleet", {"laptop": H})
horloge_r = [None]
MR = sv.Machine("reprise", root=RR, log=lambda _l: None, forge_url="", adresse=lambda *_a: None, port=0,
                now=lambda: horloge_r[0] if horloge_r[0] is not None else time.time())
MESURE_R = MR.path(sv.MESURE)
sv.mesure(MR, "pose", "le temoin de la reprise")
os.environ.update(RP.env)
TR = st.Teneur("reprise", RP.racine, RP.home, RP.echange, journal=RP.journal, fige=FAUX, periode=0.3, pas=0.05,
               pause=0.1, plateforme="linux-amd64", mesure=0.1, fenetre=0.8, fichier_mesure=MESURE_R)
thr = threading.Thread(target=TR.tenir, daemon=True)
thr.start()


def sante_r():
    return (sv._syncthing(MR) or {}).get("sante") or {}


check(attendre(lambda: sante_r().get("reprise", {}).get("differee") is True, 20),
      "tenir: muet (l'API ne repond pas), une mesure posee — la relance est differee, la sante le dit (%s)"
      % sante_r().get("reprise"))
check(len(RP.serves()) == 1 and sante_r()["reprise"]["relance"] is None,
      "tenir: la mesure posee, Syncthing n'est pas relance")
sv.mesure(MR, "leve")
check(attendre(lambda: len(RP.serves()) == 2, 20) and attendre(lambda: (sante_r().get("reprise", {}).get("relance") or {}).get("cause", "").startswith("muet depuis"), 10),
      "tenir: la mesure levee, Syncthing est relance, et la sante dit la relance, son moment et sa cause (%s)"
      % sante_r().get("reprise"))
check(attendre(lambda: sante_r().get("reprise", {}).get("reveil_demande") is not None, 20)
      and "persiste" in sante_r()["reprise"]["reveil_demande"]["motif"] and len(RP.serves()) == 2,
      "tenir: muet 5 min apres la relance — le reveil de l'agent est demande, aucune seconde relance (%s)"
      % sante_r().get("reprise"))
s = sante_r()["reprise"]
check(s["relances_heure"] == 1 and s["relances_max"] == 3 and s["differee"] is False and s["borne"] is False,
      "tenir: /info et la description disent 1 relance sur 3 pour l'heure, ni differee ni bornee (%s)" % s)
jr = lire(RP.journal) or ""
check("reprise : relance différée : mesure en cours" in jr and "reprise : mesure levée" in jr
      and "reprise : relance automatique : muet depuis" in jr and "reprise : réveil de l'agent demandé" in jr,
      "tenir: le journal dit la relance differee, la levee, la relance et le reveil demande")

# ─── le reveil de l'agent, par le veilleur et le jeton du courrier ────────────────────────────────
# Le scenario complet sur le `tenir` ci-dessus : incident (muet), relance, persistance, reveil, puis
# retablissement — exactement deux reveils. La remise est celle du vrai wake_hook.sh.

FLAG = os.path.join(RP.home, "turn.flag")
V = sv.Veilleur(MR, "reprise", FLAG)
jetons = []


def passe_r():
    V.passe()
    j = (lire(FLAG) or "").split(" ", 1)[0]
    if j and j not in jetons:
        jetons.append(j)
    return V.syncthing


def livre():
    return subprocess.run(["bash", WAKE, "file-changed", FLAG], stdin=subprocess.DEVNULL, capture_output=True,
                          text=True, check=False)


check(passe_r() == "incident" and len(jetons) == 1,
      "reveil: l'incident persiste apres la relance — le veilleur ecrit un jeton dans turn.flag")
msg = (lire(FLAG) or "").split(" ", 1)[-1]
check(msg.startswith("syncthing — MUET depuis ") and "ne répond pas" in msg
      and "Tenté : une relance automatique à " in msg and "muet depuis" in msg
      and "Réveil : l'incident persiste" in msg and "python3 ~/.lcars/probe_syncthing.py secours etat" in msg
      and "secours relancer" in msg and "secours reindexer" in msg and "ni l'ID de l'appareil ni la boîte" in msg
      and len(msg) <= sv.SYNCTHING_REVEIL_MAX,
      "reveil: le message dit l'etat, depuis quand, la raison, la relance tentee, pourquoi, et le geste de "
      "secours (%s)" % msg)
check(passe_r() == "attend" and len(jetons) == 1, "reveil: tant qu'il n'est pas remis, rien d'autre n'est ecrit")
rc_l = livre()
check(rc_l.returncode == 2 and "syncthing — MUET" in rc_l.stderr, "reveil: remis par le vrai wake_hook.sh")
check(passe_r() == "rien" and passe_r() == "rien" and len(jetons) == 1,
      "reveil: remis, l'incident dure — aucun autre reveil (pas de rappel periodique)")
check(sante_r()["reprise"]["reveil"] == dict(sante_r()["reprise"]["reveil"] or {}, genre="incident", remis=True),
      "reveil: /info et la description disent l'agent reveille, le reveil remis (%s)" % sante_r()["reprise"]["reveil"])
D3 = Double()
D3.connexions = {H: True}
_conf_r = os.path.join(RP.home, ".lcars", "syncthing", "config.xml")
with open(_conf_r, encoding="utf-8") as fh:
    _x = fh.read()
with open(_conf_r, "w", encoding="utf-8") as fh:
    fh.write(re.sub(r"<address>127\.0\.0\.1:\d+</address>", "<address>127.0.0.1:%d</address>" % D3.port, _x))
check(attendre(lambda: sante_r().get("etat") == "sain" and "incident clos" in (lire(RP.journal) or ""), 20),
      "retabli: Syncthing repond et dit sain — l'incident est clos")
check(passe_r() == "retabli" and (lire(FLAG) or "").split(" ", 1)[-1].startswith("info : syncthing — rétabli : sain depuis"),
      "retabli: un second reveil, « retabli », une info (%s)" % (lire(FLAG) or "").strip())
livre()
check(passe_r() == "rien" and passe_r() == "rien" and len(jetons) == 2,
      "scenario complet (incident, relance, persistance, reveil, retablissement) : exactement deux reveils (%s)" % jetons)
check((sante_r()["reprise"]["reveil"] or {}).get("genre") == "retabli" and sante_r()["reprise"]["reveil"]["remis"] is True,
      "retabli: la description dit le dernier reveil, « retabli », remis")
TR.arret.set()
thr.join(30)
D3.fermer()

# la sante plus mesuree : le `tenir` arrete ou fige, que rien ne reprend — un reveil, une fois
brute = json.loads(lire(os.path.join(RP.echange, "sante.json")))
horloge_r[0] = brute["mesure"] + sv.SYNCTHING_MUETTE_S + sv.SYNCTHING_FENETRE_S - 1
check(passe_r() == "rien", "plus mesuree: avant %d s sans mesure, aucun reveil"
      % (sv.SYNCTHING_MUETTE_S + sv.SYNCTHING_FENETRE_S))
horloge_r[0] += 1
check(passe_r() == "incident" and "MUET depuis" in (lire(FLAG) or "") and "n'est plus mesurée" in (lire(FLAG) or ""),
      "plus mesuree: %d s sans mesure (muette, puis 5 min) — le reveil de l'agent" % (sv.SYNCTHING_MUETTE_S + sv.SYNCTHING_FENETRE_S))
livre()
horloge_r[0] += 600
check(passe_r() == "rien", "plus mesuree: un seul reveil, l'etat dure")

# jamais par-dessus un jeton non remis, rien de perdu : un autre jeton dans turn.flag, puis le lanceur
st.ecrire_json(os.path.join(RP.echange, "sante.json"), dict(brute, etat="sain", depuis=int(horloge_r[0]),
                                                               mesure=int(horloge_r[0])))
with open(FLAG, "w", encoding="utf-8") as fh:
    fh.write("autre-1 un message de reprise\n")
check(passe_r() == "occupe" and lire(FLAG) == "autre-1 un message de reprise\n",
      "jeton: un autre jeton n'est pas remis — le « retabli » attend, rien n'est ecrit par-dessus")
livre()
check(passe_r() == "retabli", "jeton: l'autre remis, le « retabli » est ecrit")
_rt = jetons[-1]
check(sv.courrier_regler(MR, FLAG) == (None, "attend"), "lanceur: il regle le jeton de Syncthing en attente (attend)")
with open(FLAG, "w", encoding="utf-8") as fh:
    fh.write("reprise-2 le message de reprise du lanceur\n")
check(passe_r() == "occupe" and V.dit_st == ("occupe", "reprise-2"),
      "lanceur: son message remplace le jeton non remis — le veilleur le voit perdu, et ne l'ecrase pas")
livre()
check(passe_r() == "retabli" and jetons[-1] != _rt, "lanceur: le message de reprise remis, le « retabli » est recrit — rien n'est perdu")
livre()
check(passe_r() == "rien", "lanceur: puis plus rien")
horloge_r[0] = None

# les bornes, vues par l'agent : quatre incidents en alternance dans l'heure, un seul reveil d'incident
os.unlink(MR.path(sv.COURRIER_ETAT))
os.unlink(FLAG)
jetons.clear()
genres = []
r = st.Reprise(F)


def poser_sante(etat, t):
    horloge_r[0] = MUR0 + t
    d = {"etat": etat, "depuis": MUR0 + t, "mesure": MUR0 + t, "pairs": {"connectes": 0, "configures": 1},
         "reprise": r.etat(MUR0 + t)}
    if etat != "sain":
        d["raison"] = "aucun des 1 pair(s) configuré(s) n'est connecté"
    st.ecrire_json(os.path.join(RP.echange, "sante.json"), d)


t = 0
messages = []
for _ in range(4):
    suivre(r, "aucun_pair", t)
    poser_sante("aucun_pair", t)
    genres.append(passe_r())
    messages.append(lire(FLAG) or "")
    livre()
    suivre(r, "sain", t + F)
    poser_sante("sain", t + F)
    genres.append(passe_r())
    livre()
    t += F + 60
check(genres == ["rien"] * 6 + ["incident", "retabli"] and len(jetons) == 2
      and "Tenté : aucune relance : la borne de 3 par heure est atteinte" in messages[3]
      and "Réveil : borne atteinte" in messages[3],
      "bornes: en alternance, trois incidents relances ne reveillent pas l'agent ; le quatrieme, borne, le "
      "reveille une fois, puis « retabli » (%s)" % genres)
horloge_r[0] = None

# ─── un fichier bloque (#611) : jamais relance, un reveil, et les autres pannes gardent leur reprise ─
# Le `tenir` (`mesurer`), sur le double de l'API, et le veilleur, a chaque pas de 30 s d'une horloge
# simulee ; chaque reveil est remis par le vrai wake_hook.sh.


class Horloge:
    """L'horloge du `tenir`, avancee par le temoin."""

    def __init__(self):
        self.t = 0.0

    def time(self):
        return MUR0 + self.t

    def monotonic(self):
        return 5000.0 + self.t

    def __getattr__(self, nom):
        return getattr(time, nom)


NUL = {"path": "lot/nul.py", "error": "syncing: name is reserved by Windows"}
DISQUE = {"path": "lot/z.bin", "error": 'syncing: insufficient space in folder "boite_a_agents"'}


class Banc:
    def __init__(self, nom):
        self.p = Probe(nom, MOI)
        self.r = os.path.join(self.p.base, "r")
        self.p.echange = self.r + sv.SYNCTHING_DIR
        for x in (self.p.echange, self.r + sv.COURRIER_DIR, self.r + sv.MESURE_DIR,
                  os.path.join(self.p.home, ".lcars", "syncthing")):
            os.makedirs(x)
        self.d = Double()
        self.d.connexions = {H: True}
        with open(os.path.join(self.p.home, ".lcars", "syncthing", "config.xml"), "w") as fh:
            fh.write(generee(gui="127.0.0.1:%d" % self.d.port))
        self.p.pairs("dossier-de-la-fleet", {"laptop": H})
        self.h = st.time = Horloge()
        self.m = sv.Machine(nom, root=self.r, log=lambda _l: None, forge_url="", adresse=lambda *_a: None, port=0,
                            now=self.h.time)
        self.flag = os.path.join(self.p.home, "turn.flag")
        self.v = sv.Veilleur(self.m, nom, self.flag)
        self.relances, self.reveils, self.etats = [], [], []
        self.lancer()

    def lancer(self):
        """Un `tenir` neuf, qui reprend ce que le precedent a ecrit."""
        self.t = st.Teneur("bloque", self.p.racine, self.p.home, self.p.echange, fige=FAUX, plateforme="linux-amd64",
                           journal=self.p.journal, fichier_mesure=self.m.path(sv.MESURE))
        self.t.appliquer(MOI, "v9.9.9")
        self.t.reprendre()

    def brute(self):
        return json.loads(lire(os.path.join(self.p.echange, "sante.json")))

    def sante(self):
        return sv._syncthing(self.m)["sante"]

    def passe(self):
        self.v.passe()
        ligne = lire(self.flag) or ""
        if ligne and ligne != lire(self.flag + ".seen"):
            subprocess.run(["bash", WAKE, "file-changed", self.flag], stdin=subprocess.DEVNULL, capture_output=True,
                           check=False)
            self.reveils.append((self.h.t, ligne.split(" ", 1)[1].strip()))

    def dure(self, s, mesurer=None):
        """`s` secondes, une mesure et un passage du veilleur toutes les 30 s."""
        for _ in range(int(s // 30)):
            self.h.t += 30
            cause = (mesurer or self.t.mesurer)()
            if cause:
                self.relances.append((self.h.t, cause))
            self.etats.append(self.brute()["etat"])
            self.passe()

    def bloquer(self, *plus):
        """Syncthing dit ses erreurs de tirage, le fichier bloque reste a tirer."""
        self.d.erreurs = [NUL] + list(plus)
        n = len(self.d.erreurs)
        self.d.statut.update(state="idle", pullErrors=n, needTotalItems=n, needBytes=10 * n)

    def essayer(self):
        """Syncthing retente : sa liste d'erreurs est vide, le fichier est toujours a tirer."""
        self.d.erreurs = []
        self.d.statut.update(state="syncing", pullErrors=0)

    def calmer(self):
        self.d.erreurs = []
        self.d.statut.update(state="idle", error="", pullErrors=0, needTotalItems=0, needBytes=0)

    def alterner(self, s, *plus, erreur=330):
        """La sequence de winbench2 : erreur 5 min (onze mesures : 300 s de la premiere a la derniere),
        saine 30 s, erreur…"""
        for _ in range(int(s // (erreur + 30))):
            self.bloquer(*plus)
            self.dure(erreur)
            self.essayer()
            self.dure(30)


B1 = Banc("bloque")
B1.alterner(6 * 3600)
check(B1.relances == [] and {"sain", "erreur"} == set(B1.etats),
      "bloque: six heures en alternance (erreur 5 min, sain 30 s) — aucune relance (%d : %s)"
      % (len(B1.relances), B1.relances[:2]))
check(len(B1.reveils) == 1 and B1.reveils[0][0] == 330 and "lot/nul.py : syncing: name is reserved" in B1.reveils[0][1]
      and "aucune relance" in B1.reveils[0][1] and "secours etat" in B1.reveils[0][1]
      and len(B1.reveils[0][1]) <= sv.SYNCTHING_REVEIL_MAX,
      "bloque: un seul reveil, l'erreur ayant dure 5 min, avec le message de Syncthing qui nomme le fichier (%d : %s)"
      % (len(B1.reveils), B1.reveils[:2]))
B1.alterner(3600, *[{"path": "lot/f%d" % i, "error": "syncing: " + "x" * 300} for i in range(99)])
check(len(B1.reveils) == 1 and B1.relances == [], "bloque: 99 autres fichiers echouent — ni reveil de plus, ni relance (%s)"
      % [x[0] for x in B1.reveils])
B1.bloquer()
B1.dure(60)
s = B1.sante()
check(s["etat"] == "erreur" and s["erreurs"]["nombre"] == 1 and "lot/nul.py" in s["erreurs"]["messages"][0]
      and "lot/nul.py" in s["raison"] and s["reprise"]["reveil_demande"] and s["reprise"]["relance"] is None
      and "lot/nul.py" in st.secours("etat", B1.p.home, B1.p.echange, journal=B1.p.journal, attente=0)[1]["sante"]["raison"],
      "bloque: l'erreur, le nombre et le message restent dans /info, la description et `secours etat` (%s)" % s)
B1.t.muet("arrêt demandé : Syncthing arrêté")
B1.lancer()
B1.essayer()
B1.dure(60)
B1.alterner(2 * 3600)
check(B1.relances == [] and len(B1.reveils) == 1 and B1.brute()["reprise"].get("blocage", {}).get("reveil"),
      "bloque: le `tenir` relance reprend le blocage de sante.json — ni relance, ni second reveil (%s)" % B1.reveils)
B1.calmer()
B1.dure(240)
B1.alterner(3600)
check(B1.relances == [] and len(B1.reveils) == 1,
      "bloque: l'index refait, rien a tirer pendant 4 min, puis l'erreur revient — ni « retabli », ni second reveil (%s)"
      % B1.reveils[1:])
B1.essayer()
B1.dure(900)
check(B1.relances == [] and len(B1.reveils) == 1,
      "bloque: un essai qui dure 15 min, seul le fichier bloque a tirer — ni relance au titre de "
      "sans_progres, ni « retabli » (%s ; %s)" % (B1.relances, B1.reveils[1:]))
B1.d.statut.update(needTotalItems=5)
B1.dure(900)
check(len(B1.relances) == 1 and B1.relances[0][1].startswith("sans_progres"),
      "bloque: d'autres fichiers a tirer, sans erreur, et rien n'avance — un vrai sans_progres est relance (%s)" % B1.relances)
B1.bloquer()
B1.dure(900)
B1.reveils.clear()
B1.calmer()
_t = B1.h.t
B1.dure(7200)
check(len(B1.reveils) == 1 and B1.reveils[0][1].startswith("info : syncthing — rétabli : plus aucune erreur de tirage")
      and B1.reveils[0][0] - _t <= 360 and B1.brute()["reprise"].get("blocage", 1) is None and "hors_fichiers" not in B1.brute(),
      "bloque: le fichier n'est plus en erreur — un seul « retabli » (%s)" % B1.reveils)
B1.d.fermer()

B4 = Banc("essais-courts")
B4.alterner(3600, erreur=120)
check(B4.relances == [] and len(B4.reveils) == 1 and B4.reveils[0][0] <= 450,
      "bloque: un essai toutes les 2 min, l'erreur jamais 5 min de suite — un reveil quand meme, aucune relance (%s)"
      % B4.reveils)
B4.d.fermer()

# des erreurs passageres (une synchronisation) n'ouvrent rien de durable ; un vrai sans_progres, comme avant
B2 = Banc("passagere")
B2.bloquer()
B2.dure(120)
B2.calmer()
B2.dure(1200)
check(B2.relances == [] and B2.reveils == [] and B2.brute()["reprise"].get("blocage") is None,
      "passagere: une erreur de tirage de 2 min — ni relance, ni reveil, ni « retabli »")
B2.d.statut.update(needTotalItems=1)
B2.dure(600)
check(len(B2.relances) == 1 and B2.relances[0][1].startswith("sans_progres"),
      "sans_progres: a tirer, un pair l'a, rien n'avance, sans erreur — relance comme avant (%s)" % B2.relances)
B2.d.fermer()

# un sante.json d'avant : l'incident `erreur` qu'il porte se relit, sans relance
B3 = Banc("avant")
B3.bloquer()
B3.h.t = 4000.0
st.ecrire_json(os.path.join(B3.p.echange, "sante.json"), {
    "etat": "erreur", "depuis": MUR0, "mesure": MUR0 + 3990, "pairs": {"connectes": 1, "configures": 1}, "raison": "x",
    "reprise": {"relances": [{"moment": MUR0 + 300, "cause": "erreur depuis 5 min"}], "secours": None,
                "incident": {"debut": MUR0, "etat": "erreur", "depuis": MUR0, "relance": MUR0 + 300, "differee": False,
                             "borne": False, "reveil": None}}})
B3.lancer()
B3.alterner(2 * 3600)
check(B3.relances == [] and len(B3.reveils) == 1 and "lot/nul.py" in B3.reveils[0][1],
      "avant: un sante.json d'avant ce suivi se relit — aucune relance, un reveil (%s ; %s)" % (B3.relances, B3.reveils))
B3.d.fermer()


# chaque autre panne, deux fois de suite, sur une probe sans fichier bloque puis avec : les memes
# relances et les memes reveils, aux memes moments

def _muette(b, oui):
    b.d.muette = oui


def _sans_pair(b, oui):
    b.d.connexions = {H: not oui}


def _plein(b, oui):
    b.d.erreurs = [x for x in b.d.erreurs if x is not DISQUE] + ([DISQUE] if oui else [])
    b.d.statut.update(pullErrors=len(b.d.erreurs))


def _marqueur(b, oui):
    b.d.statut.update(state="error" if oui else "idle", error="folder marker missing" if oui else "")


def _figer(b):
    """Le `tenir` fige : son gardien decide, sur la sante, et le `tenir` tue est relance."""
    victime = subprocess.Popen(["sleep", "600"])
    b.h.t += 200
    g = st.Gardien(victime.pid, b.p.echange, b.m.path(sv.MESURE), journal=b.p.journal, home=b.p.home, systeme="Linux")
    if g.reprendre(200):
        b.relances.append((b.h.t, b.brute()["reprise"]["relances"][-1]["cause"]))
    victime.kill()
    victime.wait()
    b.lancer()


ANCIEN = "l'ancien Syncthing ne se laisse pas arrêter : pid 19820"
PANNES = {
    "muet": (_muette, None), "aucun_pair": (_sans_pair, None), "disque": (_plein, None),
    "erreur du dossier": (_marqueur, None),
    "Syncthing absent": (None, lambda b: b.dure(900, lambda: b.t.muet("Syncthing est sorti en 7"))),
    "ancien qui resiste": (None, lambda b: b.dure(900, lambda: b.t.muet(ANCIEN, ancien=ANCIEN))),
    "plus mesuree": (None, lambda b: b.dure(900, lambda: None)),
    "`tenir` fige": (None, _figer)}


def jouer(nom, i, bloque):
    b = Banc("panne-%d-%s" % (i, "avec" if bloque else "sans"))
    if bloque:
        b.alterner(3300)
        b.bloquer()
    b.dure(1200)
    avant = [x for _, x in b.reveils]
    b.relances.clear()
    b.reveils.clear()
    t0 = b.h.t
    poser, passer = PANNES[nom]
    for _ in range(2):
        if poser:
            poser(b, True)
            b.dure(900)
            poser(b, False)
        else:
            passer(b)
        b.dure(1800)
    b.d.fermer()
    neutre = lambda x: re.sub(r"\d{4}-\d\d-\d\dT[\d:+-]+|\d\d:\d\d:\d\d", "<h>", x).replace(  # noqa: E731
        ", des erreurs de tirage mises à part", "")
    return avant, [[(t - t0, neutre(x)) for t, x in q] for q in (b.relances, b.reveils)], set(b.etats[-90:])


# (relances, reveils et « retabli ») attendus de deux pannes
ATTENDU = {"muet": (2, 4), "aucun_pair": (2, 4), "disque": (0, 4), "erreur du dossier": (2, 4), "Syncthing absent": (0, 4),
           "ancien qui resiste": (0, 4), "plus mesuree": (0, 4), "`tenir` fige": (2, 0)}
for i, nom in enumerate(PANNES):
    (_, sans, _), (avant, avec, etats) = jouer(nom, i, False), jouer(nom, i, True)
    check((len(sans[0]), len(sans[1])) == ATTENDU[nom],
          "panne, %s: sans fichier bloque, deux fois — %d relance(s), %d reveil(s), « retabli » compris (%s)"
          % ((nom,) + ATTENDU[nom] + (sans,)))
    check(avec == sans and len(avant) == 1,
          "panne, %s: un fichier bloque depuis plus d'une heure — la meme relance, le meme reveil, deux fois (%s)"
          % (nom, avec))
    if nom == "aucun_pair":
        check(etats == {"erreur"}, "panne, aucun_pair: la sante montre toujours `erreur`, le plus grave (%s)" % etats)
st.time = time

# ─── le geste de secours de l'agent ───────────────────────────────────────────────────────────────


def empreinte_boite(home):
    out = {}
    b = os.path.join(home, "boite_a_agents")
    for d, _, fs in os.walk(b):
        for f in fs:
            with open(os.path.join(d, f), "rb") as fh:
                out[os.path.relpath(os.path.join(d, f), b)] = hashlib.sha256(fh.read()).hexdigest()
    return out


def identite(p):
    """L'ID de l'appareil (appareil.json, et la sortie de `device-id`), et la cle qui le porte."""
    with open(os.path.join(p.home, ".lcars", "syncthing", "cert.pem"), "rb") as fh:
        cert = hashlib.sha256(fh.read()).hexdigest()
    return (p.appareil() or {}).get("appareil"), cert


SP = Probe("secours", MOI)
os.environ.update(SP.env)
with open(SP.env["FAKE_ST_GENEREE"], "w") as fh:
    fh.write(generee(gui="127.0.0.1:%d" % port_ferme()))
SP.pairs("dossier-de-la-fleet", {"laptop": H})
TSP = st.Teneur("secours", SP.racine, SP.home, SP.echange, journal=SP.journal, fige=FAUX, periode=0.3, pas=0.05,
                pause=0.1, plateforme="linux-amd64", mesure=0.1, fenetre=3600,
                fichier_mesure=os.path.join(SP.base, "pas-de-mesure"))
ths = threading.Thread(target=TSP.tenir, daemon=True)
ths.start()
check(attendre(lambda: len(SP.serves()) == 1 and os.path.exists(os.path.join(SP.echange, "sante.json"))),
      "secours: Syncthing tourne")
os.makedirs(os.path.join(SP.home, "boite_a_agents", "courrier", "secours"))
for n, texte in (("courrier/secours/20261209T120000Z-asterion.md", "un courrier\n"), ("lot/SHA256SUMS", "x  a\n"),
                 ("lot/a", "x\n")):
    os.makedirs(os.path.dirname(os.path.join(SP.home, "boite_a_agents", n)), exist_ok=True)
    with open(os.path.join(SP.home, "boite_a_agents", n), "w", encoding="utf-8") as fh:
        fh.write(texte)


def secourir(geste, attente=20):
    return st.secours(geste, SP.home, SP.echange, journal=SP.journal, attente=attente)


for geste, relance in (("etat", False), ("relancer", True), ("reindexer", True)):
    avant = (identite(SP), empreinte_boite(SP.home))
    n = len(SP.serves())
    code, out = secourir(geste)
    check(attendre(lambda: len(SP.serves()) == n + (1 if relance else 0), 20) and len(SP.serves()) == n + (1 if relance else 0),
          "secours %s: %s" % (geste, "Syncthing relance" if relance else "Syncthing n'est pas relance"))
    apres = (identite(SP), empreinte_boite(SP.home))
    check(code == 0 and out["tenir"]["repond"] is True and out["tenir"]["geste"] == geste
          and isinstance(out.get("sante"), dict) and out["sante"].get("etat")
          and out["journal"].get("source") == SP.journal and out["journal"].get("lignes"),
          "secours %s: le `tenir` repond (%s) ; la sante detaillee et la fin du journal sont rendues"
          % (geste, out["tenir"].get("issue")))
    check(apres == avant and avant[0][0] == MOI and len(avant[1]) == 3,
          "secours %s: l'ID de l'appareil, sa cle et l'empreinte de la boite sont les memes avant et apres" % geste)
    check("secours : %s, demandé par l'agent — " % geste in (lire(SP.journal) or ""),
          "secours %s: une ligne au journal du `tenir`" % geste)
_trace = [json.loads(x)["cmd"] for x in (lire(SP.trace) or "").splitlines()]
_i = _trace.index("reset-database") if "reset-database" in _trace else -1


def _secours_note():
    return (json.loads(lire(os.path.join(SP.echange, "sante.json")) or "{}").get("reprise") or {}).get("secours") or {}


check(_i > 0 and "serve" in _trace[:_i] and _trace[_i + 1:].count("serve") == 1
      and attendre(lambda: _secours_note().get("geste") == "reindexer", 10) and "index local" in _secours_note().get("issue", ""),
      "secours reindexer: `debug reset-database`, Syncthing arrete avant, relance apres ; la sante dit le dernier "
      "geste de secours (%s ; %s)" % (_trace, _secours_note()))
TSP.arret.set()
ths.join(30)
code, out = secourir("relancer", attente=0.5)
check(code == 1 and out["tenir"]["repond"] is False and "n'a pas répondu" in out["tenir"]["pourquoi"]
      and "sudo systemctl restart lcars-syncthing" in out["tenir"]["pourquoi"]
      and not os.path.exists(os.path.join(SP.home, ".lcars", "run", "syncthing.secours")),
      "secours: le `tenir` arrete ne repond pas — rien n'est joue, la demande est retiree, le geste du "
      "gestionnaire de service est dit (%s)" % out["tenir"]["pourquoi"])
_prise = os.path.join(SP.home, ".lcars", "run", "syncthing.secours")
threading.Thread(target=lambda: attendre(lambda: os.path.exists(_prise)) and os.unlink(_prise), daemon=True).start()
code, out = secourir("relancer", attente=1.5)
check(code == 1 and out["tenir"]["repond"] is False and "a pris la demande" in out["tenir"]["pourquoi"]
      and "rien n'est joué" not in out["tenir"]["pourquoi"],
      "secours: une demande prise et pas achevee a temps ne se dit pas « rien n'est joue » (%s)" % out["tenir"]["pourquoi"])
p = subprocess.run([sys.executable, "-I", "-B", SUT, "secours", "reparer"], capture_output=True, text=True,
                   env=dict(os.environ, HOME=SP.home))
check(p.returncode == 2 and "secours etat|relancer|reindexer" in p.stderr, "secours: un geste inconnu, l'usage (2)")

# ─── le `tenir` fige, sous Linux et macOS : son gardien le reprend, sans l'agent ────────────────
# Un vrai `tenir` (un process), sur le faux binaire, gele par SIGSTOP. Le gestionnaire de service de la
# plateforme est joue par le temoin : l'unite (Restart=always) et le LaunchAgent (KeepAlive
# SuccessfulExit=false) relancent un `tenir` tue par un signal. Linux : le gardien est le vrai `garder`,
# que le `tenir` lance ; macOS : le meme Gardien, sous son nom de systeme, lit les battements du `tenir`
# sur un tube. Windows : probe_syncthing_windows_test.py.

HARNAIS = os.path.join(TMP, "harnais_tenir.py")
with open(HARNAIS, "w", encoding="utf-8") as fh:
    fh.write("""import importlib.util, json, os, signal, sys
spec = importlib.util.spec_from_file_location("probe_syncthing", sys.argv[1])
st = importlib.util.module_from_spec(spec)
spec.loader.exec_module(st)
c = json.loads(sys.argv[2])
t = st.Teneur("figee", c["racine"], c["home"], c["echange"], boucle=c["boucle"], fige=c["fige"], periode=0.3,
              pas=0.05, pause=0.1, plateforme="linux-amd64", mesure=0.1, fenetre=3600,
              fichier_mesure=c["mesure"], journal=c["journal"])


class AuTemoin:
    def __init__(self, fd):
        self.fh = os.fdopen(fd, "w")

    def __call__(self, enfant):
        try:
            self.fh.write("%s\\n" % (enfant or "-"))
            self.fh.flush()
        except (OSError, ValueError):
            pass

    def fermer(self):
        self.fh.close()


if c.get("garde"):
    t.battement = st.battement(t, garde=c["garde"])
elif c.get("fd"):
    t.battement = AuTemoin(c["fd"])
signal.signal(signal.SIGTERM, lambda *_: t.arret.set())
sys.exit(t.tenir())
""")


class Figee:
    """Une probe dont le `tenir` tourne dans un process a lui (le harnais), sur le faux binaire."""

    def __init__(self, nom):
        self.p = Probe(nom, MOI)
        self.r = os.path.join(self.p.base, "r")
        self.p.echange = self.r + sv.SYNCTHING_DIR
        os.makedirs(self.p.echange)
        os.makedirs(self.r + sv.MESURE_DIR)
        with open(self.p.env["FAKE_ST_GENEREE"], "w") as fh:
            fh.write(generee(gui="127.0.0.1:%d" % port_ferme()))
        self.p.pairs("dossier-de-la-fleet", {"laptop": H})
        self.mesure = self.r + sv.MESURE
        self.env = dict(os.environ, **self.p.env)

    def cfg(self, **plus):
        return dict({"racine": self.p.racine, "home": self.p.home, "echange": self.p.echange, "boucle": False,
                     "fige": FAUX, "mesure": self.mesure, "journal": self.p.journal}, **plus)

    def argv(self, **plus):
        return [sys.executable, "-I", "-B", HARNAIS, SUT, json.dumps(self.cfg(**plus))]

    def lancer(self, **plus):
        return subprocess.Popen(self.argv(**plus), env=self.env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                pass_fds=(plus["fd"],) if "fd" in plus else ())

    def sante(self):
        return json.loads(lire(os.path.join(self.p.echange, "sante.json")) or "{}")

    def mesuree_apres(self, t):
        return self.sante().get("mesure", 0) > t

    def vivant(self, pid):
        etat = (lire("/proc/%d/stat" % pid) or "").rsplit(")", 1)[-1].split()
        return bool(etat) and etat[0] != "Z"

    def relance_gardien(self):
        return [x for x in ((self.sante().get("reprise") or {}).get("relances") or [])
                if "ne bat plus" in x.get("cause", "")]


# Linux : le vrai gardien (`garder`), une mesure posee qui differe la reprise, l'unite qui relance
FL = Figee("figee-linux")
pl = FL.lancer(garde=1.0)
check(attendre(lambda: len(FL.p.serves()) == 1 and FL.sante().get("mesure"), 20),
      "fige (Linux): le `tenir` tourne et mesure, son gardien lance")
_gardiens = lambda pid: [x for x in os.listdir("/proc") if x.isdigit()  # noqa: E731
                         and ("garder\0%d\0" % pid) in (lire("/proc/%s/cmdline" % x) or "")]
check(attendre(lambda: len(_gardiens(pl.pid)) == 1, 10), "fige (Linux): un gardien, `garder <pid du tenir>`")
_serve = FL.p.serves()[-1]["pid"]
sv.mesure(sv.Machine("figee", root=FL.r, log=lambda _l: None), "pose", "une campagne")
os.kill(pl.pid, signal.SIGSTOP)
check(attendre(lambda: "gardien : relance différée : mesure en cours" in (lire(FL.p.journal) or ""), 20)
      and pl.poll() is None and FL.vivant(_serve),
      "fige (Linux): une mesure posee — le gardien differe la reprise, le `tenir` et Syncthing restent")
_avant = FL.sante().get("mesure", 0)
os.unlink(FL.mesure)
check(attendre(lambda: pl.poll() is not None, 30) and pl.returncode == -signal.SIGKILL,
      "fige (Linux): la mesure levee, le gardien tue le `tenir` fige (SIGKILL : l'unite, Restart=always, le "
      "relance) (%s)" % pl.returncode)
check(attendre(lambda: not FL.vivant(_serve), 10) and FL.relance_gardien()
      and FL.sante()["reprise"]["incident"]["relance"] == FL.relance_gardien()[-1]["moment"],
      "fige (Linux): Syncthing arrete avec lui ; la sante note la reprise comme une relance de l'incident (%s)"
      % FL.relance_gardien())
check("gardien : le `tenir` (pid %d) ne bat plus depuis" % pl.pid in (lire(FL.p.journal) or "")
      and "l'unité le relance" in (lire(FL.p.journal) or ""), "fige (Linux): une ligne au journal")
check(attendre(lambda: not _gardiens(pl.pid), 10), "fige (Linux): le gardien sort une fois son travail fait")
pl2 = FL.lancer(garde=1.0)
check(attendre(lambda: FL.mesuree_apres(_avant) and len(FL.p.serves()) == 2, 20)
      and FL.sante()["reprise"]["incident"]["relance"] == FL.relance_gardien()[-1]["moment"],
      "fige (Linux): relance par l'unite (jouee par le temoin), le `tenir` mesure de nouveau et reprend l'incident")
pl2.send_signal(signal.SIGTERM)
check(pl2.wait(30) == 0 and attendre(lambda: not _gardiens(pl2.pid), 10),
      "fige (Linux): arrete, le `tenir` ferme le tube de son gardien, qui sort")


def gardien_au_temoin(f, systeme):
    """Le `tenir` de `f` bat sur un tube que lit un Gardien de ce process, sous `systeme`."""
    lu, ecrit = os.pipe()
    proc = f.lancer(fd=ecrit)
    os.close(ecrit)
    g = st.Gardien(proc.pid, f.p.echange, f.mesure, garde=1.0, journal=f.p.journal, systeme=systeme, pas=0.05)
    res = {}
    th = threading.Thread(target=lambda: res.setdefault("code", g.garder(os.fdopen(lu))), daemon=True)
    th.start()
    return proc, g, th, res


# macOS : le LaunchAgent relance un `tenir` sorti par un signal (KeepAlive SuccessfulExit=false)
FM = Figee("figee-macos")
pm, gm, thm, resm = gardien_au_temoin(FM, "Darwin")
check(attendre(lambda: len(FM.p.serves()) == 1 and gm.enfant == FM.p.serves()[-1]["pid"], 20),
      "fige (macOS): le `tenir` bat, avec le pid de Syncthing")
_serve = gm.enfant
_avant = FM.sante().get("mesure", 0)
os.kill(pm.pid, signal.SIGSTOP)
thm.join(30)
check(resm.get("code") == 0 and pm.wait(10) < 0 and not FM.vivant(_serve) and FM.relance_gardien(),
      "fige (macOS): le gardien arrete Syncthing et tue le `tenir` — une sortie par un signal, pas un succes : "
      "le LaunchAgent le relance (%s)" % pm.returncode)
check("le LaunchAgent le relance" in (lire(FM.p.journal) or ""), "fige (macOS): une ligne au journal")
pm2 = FM.lancer()
check(attendre(lambda: FM.mesuree_apres(_avant) and len(FM.p.serves()) == 2, 20),
      "fige (macOS): relance par le LaunchAgent (joue par le temoin), le `tenir` mesure de nouveau")
pm2.send_signal(signal.SIGTERM)
pm2.wait(30)

shutil.rmtree(TMP, ignore_errors=True)
print("OK" if ok else "ECHEC")
sys.exit(0 if ok else 1)
