#!/usr/bin/env python3
"""
Syncthing d'une probe : le binaire à la version figée dans le dépôt, la configuration que le harnais
produit, et le process qui le tient sous le compte de l'agent (probe/README.md, « Syncthing »).

    probe_syncthing.py installer <plateforme> <racine>
        pose le binaire de la version figée (probe/syncthing.json) sous <racine>/<version>/, après
        avoir vérifié l'archive téléchargée contre le sha256 figé de <plateforme> (linux-amd64,
        linux-arm64, macos-arm64, windows-amd64). Une somme fausse n'écrit rien et sort en 3, avec
        la somme lue et la somme attendue. Déjà posé (le binaire et la somme de son archive), rien
        n'est téléchargé.
    probe_syncthing.py tenir <nom> <racine> [--boucle] [--journal <fichier>]
        le service, sous le compte de l'agent (l'unité lcars-syncthing, le LaunchAgent
        lcars-syncthing, la fenêtre lcars-syncthing.cmd sous Windows) : les clés de l'appareil
        générées la première fois, la configuration produite, puis `syncthing serve`. Toutes les
        PERIODE_S, il relit les pairs que le superviseur range (ECHANGE/pairs.json) et la version
        figée : changées, il arrête Syncthing, récrit la configuration et le relance. À chaque
        PERIODE_S aussi, il récrit ECHANGE/appareil.json s'il ne porte pas ce qui est appliqué (non
        écrit, ou perdu : l'écriture est réessayée sans relancer Syncthing). Toutes les
        MESURE_S, il mesure la SANTÉ de Syncthing (ci-dessous), y applique LA REPRISE (ci-dessous) et
        l'écrit dans ECHANGE. Syncthing sorti de lui-même, il sort avec son code : l'unité ou le
        LaunchAgent le relance. --boucle (Windows, sa fenêtre) : il relance Syncthing lui-même, après
        PAUSE_S, comme probe_tenir.sh. SIGTERM, ou la demande d'arrêt d'`arreter` : Syncthing arrêté,
        sortie 0. Il lance son GARDIEN (`garder`, ci-dessous) et lui bat à chaque passage court. Sous
        Windows, il ne lance Syncthing qu'une fois sûr qu'aucun ancien ne tourne sur sa base
        (`Anciens`, `Teneur.liberer`).
    probe_syncthing.py etat <racine>
        imprime ce que le harnais a appliqué (JSON) : version, appareil, boîte, dossier, pairs ; et
        la dernière santé mesurée (`sante`).
    probe_syncthing.py tenu
        sort en 0 quand un `tenir` tient Syncthing pour ce compte, en 1 sinon.
    probe_syncthing.py arreter
        Windows : demande l'arrêt du `tenir` qui tourne (un fichier, lu à chaque passage court), et
        attend ARRET_S au plus qu'il ait rendu son verrou. 0 arrêté (ou rien ne tournait), 1 sinon.
    probe_syncthing.py secours etat|relancer|reindexer [--journal <fichier>]
        LE GESTE DE SECOURS de l'agent, sous son compte : la demande part au `tenir` (un fichier, lu
        à chaque passage court), qui la joue et laisse sa ligne à son journal — `etat` : il dit qu'il
        répond ; `relancer` : Syncthing arrêté et relancé ; `reindexer` : Syncthing arrêté, son index
        local reconstruit (`syncthing debug reset-database`), Syncthing relancé. Imprime (JSON) la
        réponse du `tenir` (ou qu'il ne répond pas, et le geste du gestionnaire de service), la santé
        détaillée et les dernières lignes du journal de Syncthing. Aucun geste ne touche aux clés de
        l'appareil (son ID) ni au contenu de la boîte. 0 joué, 1 le `tenir` n'a pas répondu.
    probe_syncthing.py garder <pid> <echange> <mesure> [--garde <s>] [--journal <fichier>]
                              [--relancer <argv JSON>] [--racine <racine>]
        le gardien d'un `tenir` (lancé par lui, jamais à la main) : il lit ses battements sur son
        entrée ; l'entrée fermée, le `tenir` est parti, il sort. Aucun battement depuis --garde
        secondes : le `tenir` est figé, et le gardien le reprend (`Gardien`).

LA CONFIGURATION PRODUITE (`configurer`) part de celle que Syncthing génère (`syncthing generate`) et
n'y règle que ce qui est au harnais : le nom de l'appareil (`probe-<nom>`) ; un seul dossier partagé,
la BOÎTE, à son chemin fixé (`~/boite_a_agents` du compte de l'agent), sous l'ID que la configuration
de la fleet donne (aucune valeur ici) ; ses appareils, ceux des autres probes de la fleet et ceux que
l'humain déclare ; la découverte globale, la découverte locale, le NAT et les relais ACTIFS (Internet
reste ouvert, c'est l'intérêt de Syncthing) ; la mise à jour automatique COUPÉE
(`autoUpgradeIntervalH` 0, et `--no-upgrade` à `serve`) : un changement de version est un commit de
probe/syncthing.json, jamais un téléchargement de Syncthing lui-même ; le rapport d'usage refusé ;
l'interface et l'API sur l'adresse de bouclage seule.

LA SANTÉ (`relever`, `classer`, `Sante`) : ce qui marche, pas seulement ce qui est configuré. Le
`tenir` interroge l'API REST de Syncthing (les pairs connectés, l'état du dossier, ce qui reste à
tirer, les erreurs de tirage) et l'espace libre du volume de la boîte, puis déclare un état
(probe/README.md, « La santé ») : muet, sans_dossier, disque, erreur, aucun_pair, sans_progres, sain.
« aucun pair connecté » et « pas de progrès » attendent FENETRE_S de suite. Elle se lit (sante.json,
/info, le deck), et la reprise y répond.

LA REPRISE (`Reprise`, probe/README.md, « La reprise ») : ce que le `tenir` fait d'un incident, sans
l'agent ni l'humain. Une relance automatique de Syncthing quand une relance le soigne (muet alors que
Syncthing tourne, ou le dossier lui-même en erreur, FENETRE_S de suite ; aucun_pair, sans_progres dès
leur déclaration) ; au plus une par incident, RELANCES_MAX par heure glissante ; aucune tant qu'une
mesure est posée (elle est différée). Un FICHIER BLOQUÉ (des erreurs de tirage) ne se relance jamais :
Syncthing le retente de lui-même. L'agent en est réveillé une fois, et il est suivi à part de
l'incident : les autres pannes gardent leur reprise pendant qu'il dure. Le réveil de l'agent quand la
relance ne suffit pas, ou ne soigne pas : le `tenir` le DEMANDE dans la santé, et le veilleur de l'agent
(superviseur.py courrier veille) le remet par turn.flag. Le `tenir` figé (plus aucun battement), c'est
son gardien qui le reprend.

LA CLÉ D'API NE SORT PAS. Syncthing la génère dans config.xml (mode 0600, au compte de l'agent). Ce
programme la lit, sous le compte de l'agent, pour interroger l'API : elle ne part que dans l'en-tête
X-API-Key, vers l'adresse de bouclage. Elle n'est dans aucun argv, aucun fichier autre que config.xml,
aucun journal, ni dans ce qu'il écrit pour le superviseur.

L'ÉCHANGE AVEC LE SUPERVISEUR. Sous Linux, le superviseur tourne sous un autre compte : ils se parlent
par deux fichiers de ECHANGE (`/var/lib/lcars-probe/syncthing`, 2770 lcars-probe:lcars-agent ; sur un
Mac et sous Windows, `.lcars-probe/syncthing` du home du compte). Le superviseur écrit `pairs.json`
(l'ID du dossier et les pairs que le deck lui rend) ; ce programme écrit `appareil.json` (l'ID de
l'appareil, que le superviseur met dans sa description, et ce qui est appliqué) et `sante.json` (la
santé mesurée, à chaque mesure, et l'état de la reprise sous `reprise`). Il lit l'état de mesure que
l'agent déclare (MESURE_POSEE, sous la même racine).

ENV   LCARS_PROBE_ROOT           la racine sous laquelle ECHANGE se lit sous Linux (un témoin)
      LCARS_PROBE_SYNCTHING_FIGE un autre fichier de version figée que probe/syncthing.json (un témoin
                                 y pose une archive factice, sa somme et une source file://)
EXIT  installer : 0 posé ou déjà là · 2 usage · 3 somme fausse · 4 archive non téléchargée
      · 5 archive illisible ou binaire non écrit · 6 plateforme sans binaire figé
      tenir : 0 arrêt demandé ou un autre le tient déjà · 1 mise en place impossible · sinon le code
      de Syncthing
      secours : 0 le `tenir` a joué le geste · 1 il n'a pas répondu · 2 usage
"""

import copy
import hashlib
import http.client
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

try:
    import fcntl
except ImportError:
    fcntl = None
try:
    import msvcrt
except ImportError:
    msvcrt = None

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
FIGE = os.path.join(REPO, "probe", "syncthing.json")
FIGE_ENV = "LCARS_PROBE_SYNCTHING_FIGE"

NOM_RX = re.compile(r"[a-z0-9-]{1,32}")
PLATEFORMES = ("linux-amd64", "linux-arm64", "macos-arm64", "windows-amd64")
SHA_RX = re.compile(r"[0-9a-f]{64}")
VERSION_RX = re.compile(r"v[0-9]+\.[0-9]+\.[0-9]+")
# l'ID d'un appareil Syncthing : 8 groupes de 7 caractères de base32, séparés par des tirets
APPAREIL_RX = re.compile(r"[A-Z2-7]{7}(-[A-Z2-7]{7}){7}")
# l'ID d'un dossier, et le nom d'un pair : ce que la configuration de la fleet peut porter
DOSSIER_RX = re.compile(r"[A-Za-z0-9._-]{1,64}")
PAIR_RX = re.compile(r"[A-Za-z0-9._-]{1,64}")

# la boîte : sous le HOME du compte de l'agent, fixée par le harnais (le courrier la surveille d'office)
BOITE = "boite_a_agents"
# la configuration et les clés de Syncthing, sous le HOME de l'agent (0700)
HOME_SYNCTHING = os.path.join(".lcars", "syncthing")
VERROU = os.path.join(".lcars", "run", "syncthing.verrou")
ARRET = os.path.join(".lcars", "run", "syncthing.arret")
ECHANGE_LINUX = "/var/lib/lcars-probe/syncthing"
ECHANGE_AILLEURS = os.path.join(".lcars-probe", "syncthing")
PAIRS = "pairs.json"
APPAREIL = "appareil.json"
# la GUI et l'API de Syncthing : l'adresse de bouclage seule
GUI = "127.0.0.1:8384"

# le passage du `tenir` : les pairs et la version figée relus ; sous --boucle, la demande d'arrêt est
# lue à chaque PAS_S
PERIODE_S = 30
PAS_S = 2
PAUSE_S = 5
ARRET_S = 30
# un `syncthing serve` arrêté a ce temps pour sortir avant d'être tué ; sous Windows, le temps qu'un
# `tenir` à qui l'on demande l'arrêt insiste sur un Syncthing qui ne se laisse pas arrêter
SORTIE_S = 30
COMMANDE_S = 60
TELECHARGEMENT_S = 120

# LA SANTÉ (`Sante`, `relever`) : mesurée par le `tenir` toutes les MESURE_S tant que Syncthing tourne,
# écrite dans ECHANGE/SANTE. « aucun pair connecté » et « pas de progrès » ne sont déclarés qu'après
# FENETRE_S de suite : un pair qui redémarre laisse la santé saine. Une requête à l'API a API_S pour
# répondre ; au-delà, Syncthing est muet.
SANTE = "sante.json"
MESURE_S = 30
FENETRE_S = 300
API_S = 5
# les états que `classer` rend, du plus grave au moins grave ; ceux de DIFFERES attendent FENETRE_S de
# suite
ETATS = ("muet", "sans_dossier", "disque", "erreur", "aucun_pair", "sans_progres", "sain")
DIFFERES = ("aucun_pair", "sans_progres")
# les bornes de ce que la santé porte : les premiers messages d'erreur de Syncthing, chacun borné
MESSAGES_MAX = 3
MESSAGE_MAX = 200
RAISON_MAX = 400
# les erreurs lues pour y chercher l'arrêt faute de place (Syncthing les rend par page)
ERREURS_LUES = 100
# ce que Syncthing écrit quand l'espace libre passe sous son minDiskFree
ESPACE_INSUFFISANT = "insufficient space"

# LA REPRISE (`Reprise`) : ce qu'une relance soigne — un état de RELANCE_IMMEDIATE dès sa déclaration
# (déjà fenêtré par la santé), un état de RELANCE_FENETREE après FENETRE_S de suite ; `muet` ne se
# relance que si Syncthing tourne (sinon l'unité, le LaunchAgent ou la boucle le relancent déjà) ;
# `erreur` n'est ici que l'erreur du dossier lui-même (`ecarter`) : des erreurs de tirage de fichiers ne
# se relancent jamais (`Reprise.fichiers`). Au plus une relance par incident, RELANCES_MAX par HEURE_S
# glissante. « Persiste » : l'incident n'est pas clos FENETRE_S après la relance. Les moments gardés le sont en secondes de l'horloge murale (ils survivent à une
# relance du `tenir`) ; les durées se comptent sur l'horloge monotone tant que le `tenir` vit.
RELANCE_IMMEDIATE = ("aucun_pair", "sans_progres")
RELANCE_FENETREE = ("muet", "erreur")
RELANCES_MAX = 3
HEURE_S = 3600
# les relances gardées dans la santé : celles de l'heure, et la dernière toujours
RELANCES_GARDEES = 8
CAUSE_MAX = 200
# l'état de mesure que l'agent déclare (superviseur.py mesure pose) : son existence décide
MESURE_POSEE_LINUX = "/var/lib/lcars-probe/mesure/en-cours"
MESURE_POSEE_AILLEURS = os.path.join(".lcars-probe", "mesure", "en-cours")

# LE GESTE DE SECOURS (`secours`) : la demande de l'agent, sa réponse par le `tenir`, et le temps que
# l'agent l'attend (un `reset-database`, puis Syncthing relancé)
SECOURS = os.path.join(".lcars", "run", "syncthing.secours")
SECOURS_REPONSE = SECOURS + ".fait"
GESTES = ("etat", "relancer", "reindexer")
SECOURS_S = 90
JOURNAL_LIGNES = 30
JOURNAL_FIN_OCTETS = 64 * 1024
# le journal du `tenir`, de son gardien et de Syncthing : journald sous Linux (l'unité), un fichier
# ailleurs (le LaunchAgent y met leurs sorties ; la fenêtre de Windows : `ouvrir_journal`)
JOURNAL_AILLEURS = os.path.join(".lcars", "log", "syncthing.log")
UNITE = "lcars-syncthing.service"
JOURNALCTL = "/usr/bin/journalctl"
# ce qui relance Syncthing quand le `tenir` ne répond plus, par système (le geste dit, pas joué)
RELANCE_MANUELLE = {
    "Linux": "sudo systemctl restart lcars-syncthing",
    "Darwin": "launchctl kickstart -k gui/$(id -u)/lcars-syncthing",
    "Windows": "fermer la fenêtre lcars-syncthing, puis rouvrir lcars-syncthing.cmd du dossier Démarrage",
}

# LE GARDIEN (`Gardien`) : le `tenir` lui bat à chaque passage court ; sans battement depuis GARDE_S,
# le `tenir` est figé. Le gardien arrête alors Syncthing (SORTIE_S pour sortir) et le
# `tenir`, que l'unité ou le LaunchAgent relance — sous --boucle (la fenêtre de Windows), le gardien
# le relance lui-même.
GARDE_S = 180

# ce que le harnais règle dans <options> : la découverte et les relais actifs, la mise à jour coupée
OPTIONS = (
    ("globalAnnounceEnabled", "true"),
    ("localAnnounceEnabled", "true"),
    ("relaysEnabled", "true"),
    ("natEnabled", "true"),
    ("autoUpgradeIntervalH", "0"),
    ("urAccepted", "-1"),
    ("startBrowser", "false"),
)


# ─── le journal ────────────────────────────────────────────────────────────────────────────────────

# les droits, le partage et la création que CreateFileW lit (winnt.h, fileapi.h)
FILE_APPEND_DATA = 0x0004
FILE_READ_ATTRIBUTES = 0x0080
SYNCHRONIZE = 0x00100000
FILE_SHARE_READ = 0x1
FILE_SHARE_WRITE = 0x2
OPEN_ALWAYS = 4
FILE_ATTRIBUTE_NORMAL = 0x80


def creer_fichier_windows(chemin, acces, partage, creation):
    """CreateFileW → le handle, ou OSError."""
    import ctypes
    from ctypes import wintypes as wt
    creer = ctypes.WinDLL("kernel32", use_last_error=True).CreateFileW
    creer.argtypes = [wt.LPCWSTR, wt.DWORD, wt.DWORD, ctypes.c_void_p, wt.DWORD, wt.DWORD, wt.HANDLE]
    creer.restype = wt.HANDLE
    h = creer(chemin, acces, partage, None, creation, FILE_ATTRIBUTE_NORMAL, None)
    if h is None or h == ctypes.c_void_p(-1).value:
        raise ctypes.WinError(ctypes.get_last_error())
    return h


def ouvrir_journal(chemin):
    """
    Le journal, ouvert en ajout → un descripteur, dont chaque écriture va à la fin du fichier du
    moment, pour ce process comme pour celui qui en hérite : plusieurs y écrivent à la fois (le
    `tenir`, son gardien, Syncthing), et aucun ne recouvre les lignes d'un autre.

    Sous Linux et sur un Mac, c'est O_APPEND. Sous Windows, le mode « a » de Python (et O_APPEND) n'est
    qu'un déplacement à la fin que le process fait avant chaque écriture : un autre process peut écrire
    entre les deux, et celui qui hérite du fichier écrit à sa propre position. Windows ne tient l'ajout
    lui-même que sur un handle qui a FILE_APPEND_DATA sans FILE_WRITE_DATA (ni GENERIC_WRITE) ; le
    droit suit le handle hérité. Le partage laisse les autres lire et écrire, pas supprimer.
    """
    if platform.system() != "Windows":
        return os.open(chemin, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o666)
    h = creer_fichier_windows(chemin, FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_ALWAYS)
    return msvcrt.open_osfhandle(h, 0)


def dire(ligne, journal=None):
    ligne = "probe_syncthing: " + ligne
    print(ligne, flush=True)
    if journal:
        # la ligne entière en une seule écriture : c'est l'écriture qui va à la fin d'un bloc
        octets = ("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), ligne)).replace("\n", os.linesep).encode("utf-8")
        try:
            fd = ouvrir_journal(journal)
            try:
                os.write(fd, octets)
            finally:
                os.close(fd)
        except OSError:
            pass


# ─── la version figée ──────────────────────────────────────────────────────────────────────────────

def lire_fige(chemin=None):
    """La version figée → (dict, None), ou (None, ce qui ne va pas)."""
    chemin = chemin or os.environ.get(FIGE_ENV) or FIGE
    try:
        with open(chemin, encoding="utf-8") as fh:
            d = json.load(fh)
    except (OSError, ValueError) as exc:
        return None, "%s illisible (%s)" % (chemin, exc)
    if not isinstance(d, dict) or not VERSION_RX.fullmatch(str(d.get("version", ""))):
        return None, "%s : `version` est une version de Syncthing (vX.Y.Z)" % chemin
    if not isinstance(d.get("source"), str) or not d["source"]:
        return None, "%s : `source` est l'adresse de la publication officielle" % chemin
    pl = d.get("plateformes")
    if not isinstance(pl, dict):
        return None, "%s : `plateformes` est un objet" % chemin
    for nom, p in pl.items():
        if (not isinstance(p, dict) or not isinstance(p.get("archive"), str)
                or "/" in p["archive"] or "\\" in p["archive"]
                or not SHA_RX.fullmatch(str(p.get("sha256", "")))):
            return None, "%s : la plateforme %s porte `archive` (un nom de fichier) et `sha256`" % (chemin, nom)
    return d, None


def nom_binaire(plateforme):
    return "syncthing.exe" if plateforme.startswith("windows-") else "syncthing"


def chemin_binaire(racine, version, plateforme):
    return os.path.join(racine, version, nom_binaire(plateforme))


def plateforme_courante():
    """La plateforme de cette machine, sous la forme des clés de probe/syncthing.json, ou None."""
    s = platform.system()
    m = platform.machine().lower()
    arch = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}.get(m)
    os_ = {"Linux": "linux", "Darwin": "macos", "Windows": "windows"}.get(s)
    if not arch or not os_:
        return None
    p = "%s-%s" % (os_, arch)
    return p if p in PLATEFORMES else None


# ─── installer ─────────────────────────────────────────────────────────────────────────────────────

def _membre(noms, binaire):
    """Le membre de l'archive qui est le binaire : `<dossier>/syncthing[.exe]`, au premier niveau."""
    for n in noms:
        parts = n.replace("\\", "/").strip("/").split("/")
        if len(parts) == 2 and parts[1] == binaire:
            return n
    return None


def extraire(archive, binaire):
    """Les octets du binaire dans l'archive (tar.gz ou zip) → (octets, None) ou (None, pourquoi)."""
    try:
        if zipfile.is_zipfile(archive):
            with zipfile.ZipFile(archive) as z:
                n = _membre(z.namelist(), binaire)
                if n is None:
                    return None, "l'archive ne porte pas %s" % binaire
                return z.read(n), None
        with tarfile.open(archive, "r:gz") as t:
            membres = {m.name: m for m in t.getmembers() if m.isfile()}
            n = _membre(list(membres), binaire)
            if n is None:
                return None, "l'archive ne porte pas %s" % binaire
            return t.extractfile(membres[n]).read(), None
    except (OSError, tarfile.TarError, zipfile.BadZipFile, EOFError) as exc:
        return None, "archive illisible (%s)" % exc


def installer(plateforme, racine, fige=None, log=dire):
    """Pose le binaire de la version figée sous <racine>/<version>/ → code de sortie."""
    d, pourquoi = lire_fige(fige)
    if d is None:
        log("ÉCHEC — version figée %s" % pourquoi)
        return 5
    if plateforme not in d["plateformes"]:
        log("ÉCHEC — aucune archive figée pour la plateforme %s (figées : %s) : Syncthing n'est pas "
            "posé" % (plateforme, ", ".join(sorted(d["plateformes"]))))
        return 6
    p = d["plateformes"][plateforme]
    version = d["version"]
    dest = os.path.join(racine, version)
    binaire = chemin_binaire(racine, version, plateforme)
    marque = binaire + ".sha256"
    try:
        with open(marque, encoding="ascii") as fh:
            deja = fh.read().strip() == p["sha256"]
    except OSError:
        deja = False
    if deja and os.path.isfile(binaire):
        log("syncthing %s (%s) déjà en place : %s" % (version, plateforme, binaire))
        return 0
    url = d["source"].rstrip("/") + "/" + p["archive"]
    try:
        os.makedirs(dest, mode=0o755, exist_ok=True)
        fd, tmp = tempfile.mkstemp(prefix=".archive.", dir=dest)
    except OSError as exc:
        log("ÉCHEC — %s ne se crée pas (%s)" % (dest, exc.strerror or exc))
        return 5
    try:
        h = hashlib.sha256()
        try:
            with os.fdopen(fd, "wb") as out, urllib.request.urlopen(url, timeout=TELECHARGEMENT_S) as rep:
                while True:
                    bloc = rep.read(1 << 16)
                    if not bloc:
                        break
                    h.update(bloc)
                    out.write(bloc)
        except (OSError, ValueError) as exc:
            log("ÉCHEC — %s non téléchargée (%s) : Syncthing n'est pas posé" % (url, exc))
            return 4
        lue = h.hexdigest()
        if lue != p["sha256"]:
            log("ÉCHEC — somme sha256 fausse pour %s : lue %s, attendue %s (probe/syncthing.json, "
                "%s) — l'archive n'est pas celle de la publication figée, rien n'est posé"
                % (p["archive"], lue, p["sha256"], plateforme))
            return 3
        octets, pourquoi = extraire(tmp, nom_binaire(plateforme))
        if octets is None:
            log("ÉCHEC — %s : %s" % (p["archive"], pourquoi))
            return 5
        try:
            fd2, tmpb = tempfile.mkstemp(prefix=".binaire.", dir=dest)
            with os.fdopen(fd2, "wb") as out:
                out.write(octets)
            os.chmod(tmpb, 0o755)
            os.replace(tmpb, binaire)
            with open(marque + ".tmp", "w", encoding="ascii") as fh:
                fh.write(p["sha256"] + "\n")
            os.chmod(marque + ".tmp", 0o644)
            os.replace(marque + ".tmp", marque)
        except OSError as exc:
            log("ÉCHEC — %s non écrit (%s)" % (binaire, exc.strerror or exc))
            return 5
    finally:
        for f in (tmp,):
            try:
                os.unlink(f)
            except OSError:
                pass
    log("syncthing %s (%s) posé : %s — sha256 de %s vérifié" % (version, plateforme, binaire, p["archive"]))
    return 0


# ─── la configuration produite ─────────────────────────────────────────────────────────────────────

def _texte(parent, balise, valeur):
    el = parent.find(balise)
    if el is None:
        el = ET.SubElement(parent, balise)
    el.text = valeur
    return el


def _appareil_de(gabarit, ident, nom):
    el = copy.deepcopy(gabarit) if gabarit is not None else ET.Element("device")
    el.tag = "device"
    el.set("id", ident)
    el.set("name", nom)
    el.set("compression", el.get("compression") or "metadata")
    el.set("introducer", "false")
    el.set("introducedBy", "")
    if el.find("address") is None:
        ET.SubElement(el, "address").text = "dynamic"
    if el.find("autoAcceptFolders") is not None:
        el.find("autoAcceptFolders").text = "false"
    return el


def configurer(xml, nom, appareil, dossier, boite, pairs):
    """
    La configuration produite par le harnais, à partir de celle de Syncthing (`xml`) : le nom de cet
    appareil, ses pairs (`{nom: id}`, rien d'autre), la boîte partagée avec chacun quand `dossier`
    est connu, les options du harnais. Rend le texte du nouveau config.xml.
    """
    racine = ET.fromstring(xml)
    defauts = racine.find("defaults")
    gabarit_appareil = defauts.find("device") if defauts is not None else None
    gabarit_dossier = defauts.find("folder") if defauts is not None else None

    # les appareils : celui-ci, puis ses pairs — tout autre est retiré (la configuration est au harnais)
    soi = None
    for el in list(racine.findall("device")):
        if el.get("id") == appareil:
            soi = el
        else:
            racine.remove(el)
    if soi is None:
        soi = _appareil_de(gabarit_appareil, appareil, "probe-" + nom)
        racine.insert(0, soi)
    soi.set("name", "probe-" + nom)
    pairs = {n: i for n, i in sorted(pairs.items()) if i != appareil}
    position = list(racine).index(soi) + 1
    for n, i in pairs.items():
        racine.insert(position, _appareil_de(gabarit_appareil, i, n))
        position += 1

    # la boîte : un seul dossier, partagé avec chaque pair
    for el in list(racine.findall("folder")):
        if el.get("id") != dossier:
            racine.remove(el)
    if dossier:
        f = racine.find("folder")
        if f is None:
            f = copy.deepcopy(gabarit_dossier) if gabarit_dossier is not None else ET.Element("folder")
            f.tag = "folder"
            racine.insert(position, f)
        f.set("id", dossier)
        f.set("label", BOITE)
        f.set("path", boite)
        f.set("type", "sendreceive")
        for d in list(f.findall("device")):
            f.remove(d)
        for i in [appareil] + list(pairs.values()):
            d = ET.Element("device", {"id": i, "introducedBy": ""})
            ET.SubElement(d, "encryptionPassword").text = ""
            f.insert(0, d)

    # les options : Internet ouvert, la mise à jour automatique coupée
    options = racine.find("options")
    if options is None:
        options = ET.SubElement(racine, "options")
    for balise, valeur in OPTIONS:
        _texte(options, balise, valeur)
    for balise in ("listenAddress", "globalAnnounceServer"):
        els = options.findall(balise)
        if not els:
            ET.SubElement(options, balise).text = "default"
        elif not any((e.text or "").strip() for e in els):
            els[0].text = "default"

    # l'interface et l'API : sur l'adresse de bouclage seule
    gui = racine.find("gui")
    if gui is not None:
        adresse = (gui.findtext("address") or "").strip()
        if not (adresse.startswith("127.0.0.1:") or adresse.startswith("[::1]:")):
            _texte(gui, "address", GUI)
    return ET.tostring(racine, encoding="unicode") + "\n"


# ce que `lire_config` rend des options : une liste à part de OPTIONS, que les témoins lisent
OPTIONS_LUES = ("globalAnnounceEnabled", "localAnnounceEnabled", "relaysEnabled", "natEnabled",
                "autoUpgradeIntervalH", "urAccepted", "startBrowser", "listenAddress", "globalAnnounceServer")


def lire_config(chemin):
    """Ce que la configuration de Syncthing dit des options du harnais, des appareils et du dossier —
    jamais la clé d'API. Pour `etat` et les témoins."""
    racine = ET.parse(chemin).getroot()
    options = racine.find("options")
    return {
        "appareils": {el.get("id"): el.get("name") for el in racine.findall("device")},
        "dossiers": [{"id": f.get("id"), "path": f.get("path"),
                      "appareils": sorted(d.get("id") for d in f.findall("device"))}
                     for f in racine.findall("folder")],
        "options": {b: (options.findtext(b) if options is not None else None) for b in OPTIONS_LUES},
        "gui": (racine.findtext("gui/address") or "").strip(),
    }


# ─── l'échange avec le superviseur ─────────────────────────────────────────────────────────────────

def lire_pairs(chemin):
    """pairs.json → (dossier ou None, {nom: id}). Une entrée malformée est ignorée."""
    try:
        with open(chemin, encoding="utf-8") as fh:
            d = json.load(fh)
    except (OSError, ValueError):
        return None, {}
    if not isinstance(d, dict):
        return None, {}
    dossier = d.get("dossier") if isinstance(d.get("dossier"), str) and DOSSIER_RX.fullmatch(d["dossier"]) else None
    pairs = {}
    if isinstance(d.get("pairs"), dict):
        for n, i in d["pairs"].items():
            if isinstance(n, str) and PAIR_RX.fullmatch(n) and isinstance(i, str) and APPAREIL_RX.fullmatch(i):
                pairs[n] = i
    return dossier, pairs


def ecrire_json(chemin, d):
    """Écrit d'un coup (temporaire puis renommé), 0644 : le superviseur, sous un autre compte, le lit."""
    tmp = "%s.%d.tmp" % (chemin, os.getpid())
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(json.dumps(d, ensure_ascii=False, indent=1, sort_keys=True) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, chemin)


# ─── le verrou du compte : un seul `tenir` ─────────────────────────────────────────────────────────

class Verrou:
    def __init__(self, chemin):
        self.chemin = chemin
        self.fh = None

    def prendre(self):
        """Vrai si ce process tient désormais le verrou ; faux si un autre le tient."""
        os.makedirs(os.path.dirname(self.chemin), exist_ok=True)
        fh = open(self.chemin, "a+b")
        try:
            if fcntl is not None:
                fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            else:
                fh.seek(0)
                msvcrt.locking(fh.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            fh.close()
            return False
        self.fh = fh
        return True

    def rendre(self):
        if self.fh is not None:
            self.fh.close()
            self.fh = None


def tenu(home):
    v = Verrou(os.path.join(home, VERROU))
    if v.prendre():
        v.rendre()
        return False
    return True


# ─── la santé : ce qui marche, pas seulement ce qui est configuré ─────────────────────────────────

def borne(texte, n):
    texte = " ".join(str(texte).split())
    return texte if len(texte) <= n else texte[:n - 1] + "…"


# l'API est sur l'adresse de bouclage : jamais par un mandataire de l'environnement (http_proxy)
OUVREUR = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class Api:
    """
    L'API REST de Syncthing, lue dans sa configuration : l'adresse de la GUI et la clé d'API. La clé
    ne part que dans l'en-tête X-API-Key, vers l'adresse de bouclage ; elle n'est ni rendue, ni
    écrite, ni dite. La GUI est celle que `syncthing generate` pose et que le harnais garde, en HTTP
    sur la bouclage : en TLS, la configuration n'est plus celle du harnais, et la mesure le dit.
    """

    def __init__(self, conf):
        racine = ET.parse(conf).getroot()
        gui = racine.find("gui")
        if gui is None or not (gui.findtext("address") or "").strip() or not (gui.findtext("apikey") or "").strip():
            raise ValueError("la configuration de Syncthing ne porte ni l'adresse de la GUI ni la clé d'API")
        if gui.get("tls") == "true":
            raise ValueError("la GUI de Syncthing est en TLS (tls=\"true\") : ce n'est plus la configuration "
                             "du harnais")
        self._base = "http://" + gui.findtext("address").strip()
        self._cle = gui.findtext("apikey").strip()
        # le seuil de disque de chaque dossier : celui que Syncthing applique (son minDiskFree)
        self.seuils = {}
        for f in racine.findall("folder"):
            m = f.find("minDiskFree")
            if m is not None and (m.text or "").strip():
                self.seuils[f.get("id")] = borne("%s %s" % (m.text.strip(), m.get("unit") or ""), 32)

    def get(self, chemin, **params):
        url = self._base + chemin + ("?" + urllib.parse.urlencode(params) if params else "")
        req = urllib.request.Request(url, headers={"X-API-Key": self._cle})
        with OUVREUR.open(req, timeout=API_S) as rep:
            d = json.loads(rep.read(1 << 22))
        if not isinstance(d, dict):
            raise ValueError("%s : la réponse n'est pas un objet" % chemin)
        return d


def _entier(v):
    return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else 0


def _erreurs(nombre, messages):
    return {"nombre": nombre, "messages": [borne(m, MESSAGE_MAX) for m in messages[:MESSAGES_MAX]]}


def relever(api, dossier, pairs):
    """
    Un relevé de Syncthing par son API → dict : `pairs` (connectés sur configurés), et quand le dossier
    est donné, son état, ce qui reste à tirer, les erreurs (le nombre, les premiers messages) et s'il
    est arrêté faute de place ; `fournisseur` : un pair connecté a tout ce que ce dossier doit tirer.
    Les erreurs s'y lisent aussi séparées : `bloques`, les fichiers que Syncthing ne tire pas, et
    `autres`, l'erreur du dossier lui-même et l'arrêt faute de place.
    Syncthing qui ne répond pas → `{"muet": pourquoi}`.
    """
    ids = set(pairs.values())
    try:
        conns = api.get("/rest/system/connections").get("connections")
        connectes = sorted(i for i, c in (conns if isinstance(conns, dict) else {}).items()
                           if i in ids and isinstance(c, dict) and c.get("connected") is True)
        r = {"pairs": {"connectes": len(connectes), "configures": len(ids)}}
        if not dossier:
            return r
        s = api.get("/rest/db/status", folder=dossier)
        erreur = s.get("error") if isinstance(s.get("error"), str) else ""
        r["dossier"] = borne(s.get("state") or "?", 32)
        r["a_tirer"] = {"elements": _entier(s.get("needTotalItems")), "octets": _entier(s.get("needBytes"))}
        r["progres"] = (s.get("sequence"), s.get("needTotalItems"), s.get("needBytes"))
        messages = []
        nombre = _entier(s.get("pullErrors"))
        if nombre:
            e = api.get("/rest/folder/errors", folder=dossier, perpage=ERREURS_LUES).get("errors")
            messages = ["%s : %s" % (x.get("path"), x.get("error")) for x in (e if isinstance(e, list) else [])
                        if isinstance(x, dict)]
        du_dossier = [erreur] if erreur else []
        place = [m for m in messages if ESPACE_INSUFFISANT in m]
        fichiers = [m for m in messages if ESPACE_INSUFFISANT not in m]
        r["erreurs"] = _erreurs(nombre + len(du_dossier), du_dossier + messages)
        r["bloques"] = _erreurs(len(fichiers) if place else nombre, fichiers)
        r["autres"] = _erreurs(len(du_dossier + place), du_dossier + place)
        r["arret_disque"] = any(ESPACE_INSUFFISANT in m for m in [erreur] + messages)
        r["fournisseur"] = False
        if r["a_tirer"]["elements"]:
            for i in connectes:
                c = api.get("/rest/db/completion", folder=dossier, device=i)
                if c.get("remoteState") == "valid" and c.get("needItems") == 0:
                    r["fournisseur"] = True
                    break
        return r
    except (OSError, ValueError, http.client.HTTPException) as exc:
        cause = exc.reason if isinstance(exc, urllib.error.URLError) and not isinstance(exc, urllib.error.HTTPError) else exc
        return {"muet": "l'API de Syncthing ne répond pas (%s)" % borne(cause, MESSAGE_MAX)}


def classer(r, dossier):
    """L'état que remplit un relevé (le plus grave : muet, sans_dossier, disque, erreur, aucun_pair,
    sans_progres, sain), et sa raison."""
    if "muet" in r:
        return "muet", r["muet"]
    p = r["pairs"]
    if not dossier:
        return "sans_dossier", "le deck n'a pas encore donné l'ID du dossier de la fleet : aucune boîte partagée"
    e = r["erreurs"]
    if r["arret_disque"]:
        return "disque", "Syncthing arrête le dossier faute de place : %s" % " ; ".join(e["messages"])
    if e["nombre"]:
        return "erreur", "dossier %s, %d erreur(s) : %s" % (r["dossier"], e["nombre"], " ; ".join(e["messages"]))
    if not p["connectes"]:
        return "aucun_pair", ("aucun des %d pair(s) configuré(s) n'est connecté" % p["configures"]
                              if p["configures"] else "aucun pair configuré")
    if r["a_tirer"]["elements"] and r["fournisseur"]:
        return "sans_progres", ("%d élément(s) à tirer (%d octets), un pair connecté les a, et rien n'avance"
                                % (r["a_tirer"]["elements"], r["a_tirer"]["octets"]))
    return "sain", None


def ecarter(cond, raison, r, blocage):
    """
    L'état du relevé `r` les fichiers bloqués mis à part, et sa raison : ce à quoi la reprise répond
    pendant un `blocage` (`Reprise.fichiers`). `classer` rend `erreur` avant de regarder les pairs : un
    fichier bloqué y cache `aucun_pair`. Un fichier bloqué reste à tirer, et rien n'avance : ce n'est pas
    `sans_progres` tant que Syncthing le dit en erreur, ni pendant qu'il le retente ou scanne la boîte
    (sa liste d'erreurs est alors vide) s'il ne reste rien d'autre à tirer.
    """
    if blocage is None or cond in ("muet", "sans_dossier"):
        return cond, raison
    cond, raison = classer(dict(r, erreurs=r["autres"]), True)
    if cond == "sans_progres" and (r["bloques"]["nombre"] or (
            r["dossier"] != "idle" and r["a_tirer"]["elements"] <= blocage["nombre"])):
        return "sain", None
    return cond, raison


class Sante:
    """
    L'état déclaré, d'un relevé à l'autre. Un état de DIFFERES n'est déclaré qu'après `fenetre`
    secondes de suite (« pas de progrès » : sans que le dossier bouge — sa séquence, ce qui reste à
    tirer) ; jusque-là, la santé reste saine. `depuis` est le moment où l'état déclaré a commencé.
    Les durées se comptent sur l'horloge monotone (une horloge murale qui saute au démarrage d'un
    Raspberry Pi sans RTC ne déclare rien) ; les moments rendus sont ceux de l'horloge murale.
    """

    def __init__(self, fenetre=FENETRE_S):
        self.fenetre = fenetre
        self.etat = None
        self.depuis = None
        self.cond = None
        self.cond_mono = None
        self.cond_mur = None
        self.progres = None

    def suivre(self, cond, mono, mur, progres=None):
        if cond != self.cond or (cond == "sans_progres" and progres != self.progres):
            self.cond, self.cond_mono, self.cond_mur = cond, mono, mur
        self.progres = progres
        declare = cond if cond not in DIFFERES or mono - self.cond_mono >= self.fenetre else "sain"
        if declare != self.etat:
            self.etat = declare
            self.depuis = self.cond_mur if declare == cond else mur
        return self.etat, self.depuis


def duree(s):
    """Une durée telle qu'un message la dit : en minutes à partir d'une minute."""
    return "%g min" % round(s / 60.0, 1) if s >= 60 else "%g s" % round(s, 1)


def _moment(v):
    return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else None


class Reprise:
    """
    LA REPRISE d'un incident, d'un état déclaré à l'autre (probe/README.md, « La reprise »).

    UN INCIDENT commence quand l'état déclaré quitte `sain` pour un autre que `sans_dossier`, et finit
    au premier `sain` déclaré — un passage d'un état à un autre (muet, puis erreur) reste le même
    incident. Une relance faite, l'incident n'est pas clos avant FENETRE_S : Syncthing relancé
    reconnecte ses pairs, et ses premières mesures saines ne disent pas encore qu'il est soigné.

    `suivre` rend la cause d'une relance à jouer, ou None ; il note l'incident (son état, depuis
    quand, la relance, la relance différée par une mesure, la borne atteinte) et le réveil de l'agent
    qu'il demande (`reveil`, un par incident). Le veilleur de l'agent remet ce réveil. `etat` est ce
    que la santé en écrit, et ce qu'un `tenir` relancé reprend (`charger`).

    UN BLOCAGE (`fichiers`) est à côté de l'incident, et ne l'ouvre pas : des fichiers que Syncthing
    ne tire pas. Aucune relance, un réveil. L'état que `suivre` reçoit est celui d'`ecarter` : une autre
    panne, pendant un blocage, est un incident comme un autre.
    """

    def __init__(self, fenetre=FENETRE_S):
        self.fenetre = fenetre
        self.relances = []
        self.incident = None
        self.secours = None
        self._etat_mono = None
        self._relance_mono = None
        self.blocage = None
        self._blocage_mono = None
        # depuis quand le blocage a l'air fini
        self._calme_mono = None
        # ce que le journal doit dire depuis le dernier passage
        self.dits = []

    @staticmethod
    def _mono(mur_garde, mono, mur):
        """Le moment monotone d'un moment mural gardé : un moment à venir (l'horloge murale a reculé)
        compte pour maintenant."""
        return mono - max(0.0, mur - mur_garde)

    @staticmethod
    def _reveil(r):
        if not isinstance(r, dict) or _moment(r.get("moment")) is None:
            return None
        return {"moment": r["moment"], "motif": borne(r.get("motif") or "?", CAUSE_MAX)}

    def charger(self, d, mono, mur):
        """La reprise qu'un `tenir` précédent a écrite (sante.json, `reprise`), relue bornée."""
        if not isinstance(d, dict):
            return
        rel = d.get("relances") if isinstance(d.get("relances"), list) else []
        self.relances = [{"moment": x["moment"], "cause": borne(x.get("cause") or "?", CAUSE_MAX)}
                         for x in rel if isinstance(x, dict) and _moment(x.get("moment")) is not None
                         and isinstance(x.get("cause", ""), str)][-RELANCES_GARDEES:]
        inc = d.get("incident")
        if isinstance(inc, dict) and inc.get("etat") in ETATS and inc["etat"] != "sain" \
                and _moment(inc.get("debut")) is not None and _moment(inc.get("depuis")) is not None:
            self.incident = {"debut": inc["debut"], "etat": inc["etat"], "depuis": inc["depuis"],
                             "relance": _moment(inc.get("relance")),
                             "differee": inc.get("differee") is True, "borne": inc.get("borne") is True,
                             "reveil": self._reveil(inc.get("reveil"))}
            self._etat_mono = self._mono(inc["depuis"], mono, mur)
            if self.incident["relance"] is not None:
                self._relance_mono = self._mono(self.incident["relance"], mono, mur)
        b = d.get("blocage")
        if isinstance(b, dict) and _moment(b.get("debut")) is not None:
            messages = b.get("messages") if isinstance(b.get("messages"), list) else []
            self.blocage = {"debut": b["debut"], "nombre": _entier(b.get("nombre")),
                            "messages": [borne(x, MESSAGE_MAX) for x in messages if isinstance(x, str)][:MESSAGES_MAX],
                            "reveil": self._reveil(b.get("reveil"))}
            self._blocage_mono = self._mono(b["debut"], mono, mur)
        s = d.get("secours")
        if isinstance(s, dict) and _moment(s.get("moment")) is not None and s.get("geste") in GESTES:
            self.secours = {"moment": s["moment"], "geste": s["geste"],
                            "issue": borne(s.get("issue") or "?", CAUSE_MAX)}

    def etat(self, mur):
        """Ce que la santé écrit : les relances de l'heure (et la dernière, toujours), l'incident
        ouvert, le blocage, le dernier geste de secours."""
        heure = [x for x in self.relances if mur - HEURE_S < x["moment"] <= mur]
        self.relances = (heure or self.relances[-1:])[-RELANCES_GARDEES:]
        return {"relances": list(self.relances), "incident": dict(self.incident) if self.incident else None,
                "blocage": dict(self.blocage) if self.blocage else None, "secours": self.secours}

    def relances_heure(self, mur):
        return sum(1 for x in self.relances if mur - HEURE_S < x["moment"] <= mur)

    def fichiers(self, r, mono, mur):
        """
        Le blocage, d'après un relevé : ouvert à la première erreur de tirage, son réveil demandé une fois
        qu'il dure `fenetre`, quel que soit le nombre de fichiers. Rend le blocage ouvert, ou None.

        Syncthing vide sa liste d'erreurs quand il retente un tirage : un relevé sans erreur ne dit pas que
        le fichier est passé. Le blocage finit après `fenetre` de suite sans erreur ; l'agent réveillé,
        il faut aussi que rien ne reste à tirer et que le dossier soit au repos (un essai peut durer, avec
        d'autres fichiers à tirer). Un relevé muet, ou un dossier arrêté, ne dit rien des fichiers.
        """
        b, bloques = self.blocage, r.get("bloques")
        if bloques and bloques["nombre"]:
            self._calme_mono = None
            if b is None:
                b = self.blocage = {"debut": int(mur), "nombre": 0, "messages": [], "reveil": None}
                self._blocage_mono = mono
                self.dits.append("%d erreur(s) de tirage : Syncthing retente, aucune relance — %s"
                                 % (bloques["nombre"], " ; ".join(bloques["messages"])))
            b.update(nombre=bloques["nombre"], messages=bloques["messages"])
            dure = mono - self._blocage_mono
            if b["reveil"] is None and dure >= self.fenetre:
                motif = "des erreurs de tirage durent depuis %s" % duree(dure)
                b["reveil"] = {"moment": int(mur), "motif": borne(motif, CAUSE_MAX)}
                self.dits.append("réveil de l'agent demandé — %s" % motif)
        elif b is not None:
            calme = bloques is not None and not r["autres"]["nombre"]
            if b["reveil"] is not None:
                calme = calme and r["dossier"] == "idle" and not r["a_tirer"]["elements"]
            if not calme:
                self._calme_mono = None
            elif self._calme_mono is None:
                self._calme_mono = mono
            elif mono - self._calme_mono >= self.fenetre:
                self.blocage = self._calme_mono = None
                self.dits.append("plus aucune erreur de tirage depuis %s" % duree(self.fenetre))
        return self.blocage

    def appeler(self, motif, mur):
        """Le réveil de l'agent, demandé une fois par incident."""
        if self.incident["reveil"] is None:
            self.incident["reveil"] = {"moment": int(mur), "motif": borne(motif, CAUSE_MAX)}
            self.dits.append("réveil de l'agent demandé — %s" % motif)

    def relancer(self, cause, mono, mur):
        """La relance accordée si les bornes la laissent : sa cause, ou None (la borne atteinte, et
        l'agent réveillé)."""
        inc = self.incident
        if self.relances_heure(mur) >= RELANCES_MAX:
            if not inc["borne"]:
                inc["borne"] = True
                self.dits.append("borne atteinte : %d relances automatiques sur l'heure, plus aucune"
                                 % RELANCES_MAX)
            self.appeler("borne atteinte : %d relances automatiques sur l'heure, plus aucune — %s"
                         % (RELANCES_MAX, cause), mur)
            return None
        inc["relance"] = int(mur)
        self._relance_mono = mono
        self.relances.append({"moment": int(mur), "cause": borne(cause, CAUSE_MAX)})
        return borne(cause, CAUSE_MAX)

    def differer(self, mesure, cause):
        """Vrai quand une mesure est posée : la relance attend sa levée (dit une fois)."""
        inc = self.incident
        if mesure and not inc["differee"]:
            self.dits.append("relance différée : mesure en cours (%s)" % cause)
        elif not mesure and inc["differee"]:
            self.dits.append("mesure levée : la relance différée est jouée")
        inc["differee"] = bool(mesure)
        return inc["differee"]

    def ouvrir(self, etat, mono, mur):
        """L'incident ouvert, ou passé à `etat`."""
        inc = self.incident
        if inc is None:
            inc = self.incident = {"debut": int(mur), "etat": etat, "depuis": int(mur), "relance": None,
                                   "differee": False, "borne": False, "reveil": None}
            self._etat_mono, self._relance_mono = mono, None
            self.dits.append("incident ouvert : %s" % etat)
        elif etat != inc["etat"]:
            inc["etat"], inc["depuis"] = etat, int(mur)
            self._etat_mono = mono
        return inc

    def suivre(self, etat, raison, vivant, mesure, mono, mur, ancien=None):
        """L'état déclaré `etat`, les fichiers bloqués mis à part, et sa raison (`ecarter`) ; `vivant` :
        Syncthing tourne ; `mesure` : une mesure est posée ; `ancien` : ce qui dit l'ancien Syncthing qui empêche le lancement (Windows). Rend
        la cause de la relance à jouer maintenant, ou None."""
        inc = self.incident
        if etat == "sain":
            if inc is not None and (inc["relance"] is None or mono - self._relance_mono >= self.fenetre):
                self.incident = None
                self.dits.append("incident clos : sain")
            return None
        if etat == "sans_dossier" and inc is None:
            return None
        inc = self.ouvrir(etat, mono, mur)
        dure = mono - self._etat_mono
        if etat == "disque":
            self.appeler("disque : Syncthing arrête la boîte faute de place, une relance n'y fait rien", mur)
            return None
        if inc["relance"] is not None:
            if mono - self._relance_mono >= self.fenetre:
                self.appeler("l'incident persiste %s après la relance automatique de %s"
                             % (duree(self.fenetre), time.strftime("%H:%M:%S", time.localtime(inc["relance"]))),
                             mur)
            return None
        if etat == "muet" and not vivant:
            if dure >= self.fenetre and ancien:
                self.appeler("muet depuis %s : %s" % (duree(dure), ancien), mur)
            elif dure >= self.fenetre:
                self.appeler("Syncthing ne tourne pas depuis %s : l'unité, le LaunchAgent ou la boucle "
                             "ne le relancent pas" % duree(dure), mur)
            return None
        if not (etat in RELANCE_IMMEDIATE or (etat in RELANCE_FENETREE and dure >= self.fenetre)):
            return None
        cause = "%s depuis %s — %s" % (etat, duree(dure), raison or "?")
        if self.differer(mesure, cause):
            return None
        cause = self.relancer(cause, mono, mur)
        if cause:
            self.dits.append("relance automatique : %s" % cause)
        return cause

    def fige(self, silence, mesure, mono, mur):
        """Le `tenir` figé, vu par son gardien : la cause de sa reprise, ou None (une relance déjà
        faite pour cet incident, une mesure posée, la borne). Le gardien ne déclare pas d'état : la
        santé n'est plus mesurée, l'incident est `muet`."""
        inc = self.ouvrir(self.incident["etat"] if self.incident else "muet", mono, mur)
        if inc["relance"] is not None:
            return None
        cause = "le `tenir` ne bat plus depuis %s : figé, repris par son gardien" % duree(silence)
        if self.differer(mesure, cause):
            return None
        return self.relancer(cause, mono, mur)


def espace_libre(boite):
    try:
        return shutil.disk_usage(boite).free
    except OSError:
        return None


# ─── arrêter Syncthing, et ce qu'il a lancé ───────────────────────────────────────────────────────

def _ps(*args):
    """Les lignes de `ps` (POSIX), découpées, ou None s'il ne se lance pas."""
    try:
        p = subprocess.run(["ps"] + list(args), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=COMMANDE_S, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    return [x.split() for x in p.stdout.decode("utf-8", "replace").splitlines() if x.strip()]


def arbre(pid):
    """`pid` et ses descendants (POSIX) : `serve` lance un enfant, dans un groupe à lui."""
    parents = {int(p[0]): int(p[1]) for p in _ps("-axo", "pid=,ppid=") or [] if len(p) == 2
               and p[0].isdigit() and p[1].isdigit()}
    out, a_voir = [pid], [pid]
    while a_voir:
        p = a_voir.pop()
        for e, pp in parents.items():
            if pp == p and e not in out:
                out.append(e)
                a_voir.append(e)
    return out


def vivants(pids):
    """Ceux de `pids` qui tournent encore (POSIX) — un zombie, sorti et pas encore relevé, est sorti.
    Sans `ps`, ceux qui existent encore."""
    if not pids:
        return []
    lu = _ps("-o", "pid=,stat=", "-p", ",".join(str(x) for x in pids))
    if lu is None:
        out = []
        for p in pids:
            try:
                os.kill(p, 0)
                out.append(p)
            except OSError:
                pass
        return out
    return [int(p[0]) for p in lu if len(p) == 2 and p[0].isdigit() and not p[1].startswith("Z")]


def _signaler(pids, sig):
    for p in pids:
        try:
            os.kill(p, sig)
        except OSError:
            pass


def arreter_arbre(pid, sortie=SORTIE_S, pas=0.2):
    """
    Syncthing (`pid`) et ce qu'il a lancé, arrêtés (POSIX) : SIGTERM à tout l'arbre, et SIGCONT (un
    process suspendu reçoit ainsi le SIGTERM), `sortie` secondes pour sortir de lui-même, puis SIGKILL
    à ce qui reste. Sous Windows, c'est `Anciens`.
    """
    pids = arbre(pid)
    _signaler(pids, signal.SIGTERM)
    _signaler(pids, signal.SIGCONT)
    fin = time.monotonic() + sortie
    while vivants(pids) and time.monotonic() < fin:
        time.sleep(pas)
    _signaler(vivants(pids), signal.SIGKILL)


# ─── Windows : aucun ancien Syncthing sur la base de la probe ─────────────────────────────────────

class ProcessusWindows:
    """
    Les process de Windows par son API (ctypes, sans élévation, sans commande externe : une machine
    saturée fait attendre un `taskkill` plus d'une minute). Un process ouvert (`ouvrir`) garde son pid
    tant qu'il n'est pas fermé (`fermer`) : ce qui est arrêté est ce qui a été reconnu, jamais un autre
    process à qui Windows aurait redonné le même pid.
    """

    SYNCHRONIZE = 0x00100000
    PROCESS_TERMINATE = 0x0001
    PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
    TH32CS_SNAPPROCESS = 0x2
    ERROR_NO_MORE_FILES = 18
    WAIT_OBJECT_0 = 0
    LIGNE_DE_COMMANDE = 60
    CHEMIN_MAX = 32768

    def __init__(self):
        import ctypes
        from ctypes import wintypes
        self.ct, self.wt = ct, wt = ctypes, wintypes

        class Entree(ct.Structure):
            _fields_ = [("dwSize", wt.DWORD), ("cntUsage", wt.DWORD), ("pid", wt.DWORD),
                        ("tas", ct.c_size_t), ("module", wt.DWORD), ("fils", wt.DWORD),
                        ("parent", wt.DWORD), ("priorite", wt.LONG), ("drapeaux", wt.DWORD),
                        ("exe", wt.WCHAR * 260)]

        class Chaine(ct.Structure):
            _fields_ = [("Length", wt.USHORT), ("MaximumLength", wt.USHORT), ("Buffer", ct.c_void_p)]

        self.Entree, self.Chaine = Entree, Chaine
        self.k32 = ct.WinDLL("kernel32", use_last_error=True)
        self.nt = ct.WinDLL("ntdll")
        self.shell = ct.WinDLL("shell32", use_last_error=True)
        H, D, B = wt.HANDLE, wt.DWORD, wt.BOOL
        for dll, nom, args, res in (
                (self.k32, "CreateToolhelp32Snapshot", [D, D], H),
                (self.k32, "Process32FirstW", [H, ct.POINTER(Entree)], B),
                (self.k32, "Process32NextW", [H, ct.POINTER(Entree)], B),
                (self.k32, "OpenProcess", [D, B, D], H),
                (self.k32, "CloseHandle", [H], B),
                (self.k32, "GetProcessId", [H], D),
                (self.k32, "QueryFullProcessImageNameW", [H, D, wt.LPWSTR, ct.POINTER(D)], B),
                (self.k32, "TerminateProcess", [H, wt.UINT], B),
                (self.k32, "WaitForSingleObject", [H, D], D),
                (self.k32, "LocalFree", [ct.c_void_p], ct.c_void_p),
                (self.nt, "NtQueryInformationProcess",
                 [H, wt.ULONG, ct.c_void_p, wt.ULONG, ct.POINTER(wt.ULONG)], wt.LONG),
                (self.shell, "CommandLineToArgvW", [wt.LPCWSTR, ct.POINTER(ct.c_int)],
                 ct.POINTER(wt.LPWSTR))):
            f = getattr(dll, nom)
            f.argtypes, f.restype = args, res

    def _erreur(self, appel):
        code = self.ct.get_last_error()
        return "%s : %s (%d)" % (appel, self.ct.FormatError(code).strip(), code)

    def syncthings(self):
        """Les pid des process nommés syncthing.exe — un tri, pas une identité. OSError quand la liste
        des process ne se lit pas."""
        h = self.k32.CreateToolhelp32Snapshot(self.TH32CS_SNAPPROCESS, 0)
        if not h or h == self.ct.c_void_p(-1).value:
            raise OSError(self._erreur("CreateToolhelp32Snapshot"))
        out = []
        try:
            e = self.Entree()
            e.dwSize = self.ct.sizeof(e)
            suite = self.k32.Process32FirstW(h, self.ct.byref(e))
            while suite:
                if e.exe.lower() == "syncthing.exe":
                    out.append(e.pid)
                suite = self.k32.Process32NextW(h, self.ct.byref(e))
            if self.ct.get_last_error() != self.ERROR_NO_MORE_FILES:
                raise OSError(self._erreur("Process32NextW"))
        finally:
            self.k32.CloseHandle(h)
        return out

    def ouvrir(self, pid):
        """Le process `pid`, ouvert, ou None (sorti, ou celui d'un autre compte)."""
        return self.k32.OpenProcess(self.PROCESS_QUERY_LIMITED_INFORMATION | self.SYNCHRONIZE, False, pid) or None

    def fermer(self, h):
        self.k32.CloseHandle(h)

    def identite(self, h):
        """(le chemin de l'exécutable, ses arguments, argv[0] compris) ; à la place des arguments, une
        phrase quand ils ne se lisent pas ; None quand l'exécutable lui-même ne se lit pas."""
        ct, wt = self.ct, self.wt
        n = wt.DWORD(self.CHEMIN_MAX)
        exe = ct.create_unicode_buffer(n.value)
        if not self.k32.QueryFullProcessImageNameW(h, 0, exe, ct.byref(n)):
            return None
        taille, lu = 4096, wt.ULONG(0)
        for _ in range(3):
            buf = ct.create_string_buffer(taille)
            statut = self.nt.NtQueryInformationProcess(h, self.LIGNE_DE_COMMANDE, buf, taille, ct.byref(lu))
            if statut >= 0 or lu.value <= taille:
                break
            taille = lu.value
        if statut < 0:
            return exe.value, "NtQueryInformationProcess : 0x%08x" % (statut & 0xFFFFFFFF)
        s = self.Chaine.from_buffer(buf)
        ligne = ct.wstring_at(s.Buffer, s.Length // 2) if s.Buffer else ""
        if not ligne:
            return exe.value, "NtQueryInformationProcess : aucune ligne de commande"
        nombre = ct.c_int(0)
        argv = self.shell.CommandLineToArgvW(ligne, ct.byref(nombre))
        if not argv:
            return exe.value, self._erreur("CommandLineToArgvW")
        try:
            return exe.value, [argv[i] for i in range(nombre.value)]
        finally:
            self.k32.LocalFree(ct.cast(argv, ct.c_void_p))

    def terminer(self, h):
        """L'arrêt demandé à Windows : None quand il l'accepte, sinon pourquoi. Le process n'est sorti
        que quand `sorti` le dit."""
        t = self.k32.OpenProcess(self.PROCESS_TERMINATE, False, self.k32.GetProcessId(h))
        if not t:
            return self._erreur("OpenProcess")
        try:
            return None if self.k32.TerminateProcess(t, 1) else self._erreur("TerminateProcess")
        finally:
            self.k32.CloseHandle(t)

    def sorti(self, h, s):
        """Vrai quand le process est sorti, attendu `s` secondes au plus : ses fichiers sont fermés."""
        return self.k32.WaitForSingleObject(h, int(s * 1000)) == self.WAIT_OBJECT_0


def processus_windows(systeme=None):
    return ProcessusWindows() if (systeme or platform.system()) == "Windows" else None


def binaire_de_la_probe(exe, racine, chemin=os.path):
    """
    Vrai quand `exe` est un binaire que le harnais pose : <racine>/<une version>/syncthing.exe — une
    version quelconque, car après un changement de version l'ancien tourne encore sous la sienne. Les
    chemins se comparent normalisés (`/` et `\\`, la casse, sous Windows).
    """
    version, nom = chemin.split(chemin.normcase(chemin.realpath(exe)))
    base, version = chemin.split(version)
    return (nom in ("syncthing.exe", "syncthing") and bool(VERSION_RX.fullmatch(version))
            and base == chemin.normcase(chemin.realpath(racine)))


def est_de_la_probe(exe, argv, racine, st_home, chemin=os.path):
    """
    Vrai quand un process est un Syncthing de la probe : son exécutable est l'un des siens
    (`binaire_de_la_probe`) ET il tourne sur son `--home`. Le Syncthing d'un humain, même de ce binaire,
    a un autre `--home`.
    """
    home = None
    for i, a in enumerate(argv):
        if a == "--home" and i + 1 < len(argv):
            home = argv[i + 1]
        elif a.startswith("--home="):
            home = a[len("--home="):]
    return (bool(home) and chemin.normcase(chemin.realpath(home)) == chemin.normcase(chemin.realpath(st_home))
            and binaire_de_la_probe(exe, racine, chemin))


class Anciens:
    """
    Les Syncthing de la probe qui tournent (Windows), cherchés parmi les process et reconnus par leur
    exécutable et leur `--home` (`est_de_la_probe`), pas par leur parent : `serve` a un enfant, qui
    tient la base et survit à son parent. Un process reconnu reste ouvert jusqu'à sa sortie. Un binaire
    de la probe dont la ligne de commande ne se lit pas n'est pas arrêté (il a peut-être un autre
    `--home`), mais il est dit, et compte pour un ancien : il tient peut-être la base.
    """

    def __init__(self, win, racine, st_home):
        self.win = win
        self.racine = racine
        self.st_home = st_home
        self.reconnus = {}
        # ceux dont Windows a accepté l'arrêt, et qui ne sont pas encore sortis
        self.acceptes = set()
        # les pid sortis, dans l'ordre : à celui qui appelle de les dire et de les oublier
        self.partis = []

    def chercher(self):
        """Les Syncthing de la probe, ouverts dans `reconnus` ; rend {pid: pourquoi} de ceux dont la
        ligne de commande ne se lit pas."""
        illisibles = {}
        for pid in self.win.syncthings():
            if pid in self.reconnus:
                continue
            h = self.win.ouvrir(pid)
            if h is None:
                continue
            ident = self.win.identite(h)
            if ident is not None and isinstance(ident[1], str):
                if binaire_de_la_probe(ident[0], self.racine) and not self.win.sorti(h, 0):
                    illisibles[pid] = "sa ligne de commande ne se lit pas, il n'est pas arrêté — %s" % ident[1]
            elif ident is not None and est_de_la_probe(ident[0], ident[1], self.racine, self.st_home):
                self.reconnus[pid] = h
                continue
            self.win.fermer(h)
        return illisibles

    def arreter(self, attente, enfant=None):
        """Un essai, `attente` secondes au plus : tous arrêtés, et `enfant`, le `serve` que ce process
        a lancé. None quand une recherche n'en trouve plus aucun ; sinon (les pid qui restent, la
        phrase qui les dit)."""
        fin = time.monotonic() + attente
        while True:
            pourquoi, illisible = {}, None
            try:
                pourquoi = self.chercher()
            except OSError as exc:
                illisible = "la liste des process ne se lit pas (%s) : un ancien Syncthing tourne peut-être" % exc
            en_vie = enfant is not None and enfant.poll() is None
            inconnus = {p for p in pourquoi if not en_vie or p != enfant.pid}
            if not self.reconnus and not en_vie and not inconnus:
                return ([], illisible) if illisible else None
            for pid, h in self.reconnus.items():
                refus = self.win.terminer(h)
                if refus is None:
                    self.acceptes.add(pid)
                pourquoi[pid] = "arrêt accepté par Windows, pas encore sorti" if pid in self.acceptes else refus
            if en_vie:
                try:
                    enfant.kill()
                except OSError as exc:
                    pourquoi.setdefault(enfant.pid, str(exc))
            for pid, h in list(self.reconnus.items()):
                if self.win.sorti(h, max(0.0, fin - time.monotonic())):
                    self.win.fermer(self.reconnus.pop(pid))
                    self.acceptes.discard(pid)
                    self.partis.append(pid)
            if en_vie:
                try:
                    enfant.wait(max(0.0, fin - time.monotonic()))
                except subprocess.TimeoutExpired:
                    pourquoi.setdefault(enfant.pid, "pas encore sorti")
            reste = sorted(set(self.reconnus) | inconnus | ({enfant.pid} if en_vie and enfant.poll() is None else set()))
            if reste:
                return reste, "l'ancien Syncthing ne se laisse pas arrêter : %s" % ", ".join(
                    "pid %d (%s)" % (p, pourquoi[p]) for p in reste)


# ─── le gardien du `tenir` ────────────────────────────────────────────────────────────────────────

class Gardien:
    """
    LE GARDIEN d'un `tenir`, un process à part qu'il lance (`Battement`), dans une session à lui : un
    `tenir` suspendu ne le suspend pas. Il lit ses battements sur son entrée, une ligne à chaque
    passage court du `tenir` : le pid de Syncthing, ou « - ». L'entrée fermée, le `tenir` est parti :
    il sort. Aucun battement depuis `garde` secondes, le `tenir` est figé, et la reprise décide
    (`Reprise.fige` : une relance par incident, aucune pendant une mesure, sous la borne), notée dans
    la santé et au journal. Accordée : Syncthing arrêté, puis le `tenir` tué — l'unité
    (Restart=always) ou le LaunchAgent (KeepAlive : une sortie par un signal n'est pas un succès) le
    relance ; sous --boucle (la fenêtre de Windows, que rien ne relancerait), le gardien le relance
    lui-même (`relancer`, son argv), une fois son verrou rendu. Refusée : il garde, et redécide tant
    que le silence dure — la mesure levée, la relance est jouée.

    Windows : le `tenir` n'est relancé qu'une fois sorti, son arrêt rejoué jusque-là. Un Syncthing qui
    ne se laisse pas arrêter ne retient pas le gardien : le `tenir` relancé insiste (`Teneur.liberer`),
    en battant et en le disant dans la santé.
    """

    def __init__(self, pid, echange, mesure, garde=GARDE_S, journal=None, relancer=None, home=None,
                 systeme=None, pas=PAS_S, sortie=SORTIE_S, racine=None):
        self.pid = pid
        self.echange = echange
        self.mesure = mesure
        self.garde = garde
        self.journal = journal
        self.relancer = relancer
        self.home = home
        self.systeme = systeme or platform.system()
        self.pas = pas
        self.sortie = sortie
        self.win = processus_windows(self.systeme)
        self.anciens = (Anciens(self.win, racine, os.path.join(home, HOME_SYNCTHING))
                        if self.win is not None and racine and home else None)
        # le `tenir`, ouvert (Windows) : son pid reste le sien tant que le gardien le tient ouvert
        self.tenir = None
        self.dernier = time.monotonic()
        self.enfant = None
        self.fin = threading.Event()

    def lire(self, entree):
        for ligne in entree:
            self.dernier = time.monotonic()
            mot = ligne.strip()
            self.enfant = int(mot) if mot.isdigit() else None
        self.fin.set()

    def garder(self, entree):
        threading.Thread(target=self.lire, args=(entree,), name="battements", daemon=True).start()
        if self.win is not None:
            self.tenir = self.win.ouvrir(self.pid)
        while not self.fin.wait(self.pas):
            silence = time.monotonic() - self.dernier
            if silence >= self.garde and self.reprendre(silence):
                return 0
        return 0

    def reprendre(self, silence):
        """La reprise d'un `tenir` figé, si la reprise l'accorde : vrai quand elle est jouée."""
        chemin = os.path.join(self.echange, SANTE)
        try:
            with open(chemin, encoding="utf-8") as fh:
                d = json.load(fh)
        except (OSError, ValueError):
            d = None
        d = d if isinstance(d, dict) else {}
        mono, mur = time.monotonic(), time.time()
        r = Reprise()
        r.charger(d.get("reprise"), mono, mur)
        cause = r.fige(silence, os.path.lexists(self.mesure), mono, mur)
        for ligne in r.dits:
            dire("gardien : " + ligne, self.journal)
        neuf = r.etat(mur)
        if neuf != d.get("reprise"):
            try:
                ecrire_json(chemin, dict(d, reprise=neuf))
            except OSError as exc:
                dire("gardien : %s non écrit (%s)" % (chemin, exc.strerror or exc), self.journal)
        if cause is None:
            return False
        qui = ("le gardien le relance" if self.relancer else
               "le LaunchAgent le relance" if self.systeme == "Darwin" else "l'unité le relance")
        dire("gardien : le `tenir` (pid %d) ne bat plus depuis %s — Syncthing arrêté, le `tenir` tué, %s"
             % (self.pid, duree(silence), qui), self.journal)
        if self.win is not None:
            self.terminer()
        else:
            if self.enfant:
                arreter_arbre(self.enfant, self.sortie)
            _signaler([self.pid], signal.SIGKILL)
        if self.relancer:
            fin = time.monotonic() + ARRET_S
            while tenu(self.home) and time.monotonic() < fin:
                time.sleep(0.2)
            subprocess.Popen(self.relancer, stdin=subprocess.DEVNULL)
        return True

    def terminer(self):
        """Windows : les Syncthing de la probe arrêtés, puis le `tenir`, jusqu'à ce que son tube se
        ferme — il est alors sorti. Le tube encore ouvert, le pid est toujours celui du `tenir`."""
        reste = self.anciens.arreter(self.sortie) if self.anciens is not None else None
        if reste is not None:
            dire("gardien : %s — le `tenir` relancé rejoue l'arrêt, et n'en lance aucun d'ici là" % reste[1],
                 self.journal)
        dit = False
        while not self.fin.is_set():
            if self.tenir is None:
                self.tenir = self.win.ouvrir(self.pid)
            refus = self.win.terminer(self.tenir) if self.tenir is not None else "il ne s'ouvre pas"
            if not self.fin.wait(self.pas) and not dit:
                dit = True
                dire("gardien : le `tenir` (pid %d) n'est pas encore sorti (%s) : l'arrêt est rejoué, il n'est "
                     "relancé qu'une fois sorti" % (self.pid, refus or "arrêt accepté par Windows"), self.journal)


class Battement:
    """Le `tenir` bat à son gardien (`Gardien`), qu'il lance : une ligne sur son entrée à chaque
    passage court. Un gardien mort est relancé au battement suivant."""

    def __init__(self, argv):
        self.argv = argv
        self.p = None

    def __call__(self, enfant):
        if self.p is None or self.p.poll() is not None:
            try:
                self.p = subprocess.Popen(self.argv, stdin=subprocess.PIPE, start_new_session=os.name != "nt")
            except OSError:
                self.p = None
                return
        try:
            self.p.stdin.write(b"%s\n" % (str(enfant).encode() if enfant else b"-"))
            self.p.stdin.flush()
        except OSError:
            pass

    def fermer(self):
        if self.p is not None:
            try:
                self.p.stdin.close()
            except OSError:
                pass
            try:
                self.p.wait(SORTIE_S)
            except subprocess.TimeoutExpired:
                self.p.kill()


def battement(teneur, garde=GARDE_S, relancer=None):
    """Le battement d'un `tenir` vers son gardien, `garder` de ce programme : son pid, l'échange et
    l'état de mesure qu'il lit, la racine du binaire, son journal ; `relancer`, sous --boucle, l'argv
    qui relance le `tenir`."""
    argv = [sys.executable, "-I", "-B", os.path.abspath(__file__), "garder", str(os.getpid()),
            teneur.echange, teneur.fichier_mesure, "--garde", str(garde), "--racine", teneur.racine]
    if teneur.journal:
        argv += ["--journal", teneur.journal]
    if relancer:
        argv += ["--relancer", json.dumps(relancer)]
    return Battement(argv)


# ─── le process qui tient Syncthing ────────────────────────────────────────────────────────────────

class Teneur:
    """
    `tenir` : la configuration produite, puis `syncthing serve`, relancé sur une configuration
    récrite quand les pairs ou la version figée changent, ou quand la reprise le décide (`Reprise`),
    ou quand l'agent le demande (`secours`). Les chemins viennent du HOME du compte de l'agent et de
    la racine du binaire ; ECHANGE de `echange` (Linux : sous LCARS_PROBE_ROOT), l'état de mesure de
    `fichier_mesure` (le même). `battement` : ce qui bat au gardien à chaque passage court.
    """

    def __init__(self, nom, racine, home, echange, boucle=False, journal=None, fige=None,
                 periode=PERIODE_S, pas=PAS_S, pause=PAUSE_S, plateforme=None, mesure=MESURE_S,
                 fenetre=FENETRE_S, fichier_mesure=None, battement=None):
        self.nom = nom
        self.racine = racine
        self.home = home
        self.echange = echange
        self.boucle = boucle
        self.journal = journal
        self.fige = fige
        self.periode = periode
        self.pas = pas
        self.pause = pause
        self.plateforme = plateforme or plateforme_courante()
        self.st_home = os.path.join(home, HOME_SYNCTHING)
        self.boite = os.path.join(home, BOITE)
        self.arret = threading.Event()
        self.enfant = None
        self.dit = None
        self.mesure = mesure
        self.sante = Sante(fenetre)
        # la même, les fichiers bloqués mis à part (`ecarter`) : ce que la reprise suit
        self.hors_fichiers = Sante(fenetre)
        self.reprise = Reprise(fenetre)
        self.fichier_mesure = fichier_mesure or mesure_de(home)
        self.battement = battement
        # ce que la configuration de Syncthing porte depuis la dernière application : (dossier, pairs)
        self.applique = None
        # ce qu'appareil.json doit porter depuis la dernière application, et si son écriture a échoué
        self.appareil = None
        self.appareil_echec = False
        self.sante_dite = None
        self.sante_echec = None
        # Windows : les Syncthing de la probe à arrêter avant tout lancement ; `renonce` : l'arrêt
        # demandé, l'un d'eux n'est pas parti à temps
        win = processus_windows()
        self.anciens = Anciens(win, racine, self.st_home) if win is not None else None
        self.renonce = False

    def log(self, ligne, cle=None):
        """Une ligne au journal — à un changement d'état seulement quand `cle` est donnée."""
        if cle is not None and cle == self.dit:
            return
        self.dit = cle
        dire(ligne, self.journal)

    def binaire(self):
        d, pourquoi = lire_fige(self.fige)
        if d is None:
            return None, None, "version figée %s" % pourquoi
        if not self.plateforme:
            return None, None, "plateforme sans binaire figé (%s %s)" % (platform.system(), platform.machine())
        b = chemin_binaire(self.racine, d["version"], self.plateforme)
        if not os.path.isfile(b):
            return None, d["version"], ("%s absent : Syncthing %s n'est pas posé (probe_pose.sh l'installe)"
                                        % (b, d["version"]))
        return b, d["version"], None

    def commande(self, binaire, *args):
        p = subprocess.run([binaire] + list(args) + ["--home", self.st_home], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=COMMANDE_S,
                           env=dict(os.environ, STNODEFAULTFOLDER="1", STNOUPGRADE="1"))
        return p.returncode, p.stdout.decode("utf-8", "replace")

    def preparer(self, binaire):
        """Les clés générées une fois, l'ID de cet appareil → (id, None) ou (None, pourquoi)."""
        os.makedirs(self.st_home, mode=0o700, exist_ok=True)
        if hasattr(os, "chmod"):
            os.chmod(self.st_home, 0o700)
        conf = os.path.join(self.st_home, "config.xml")
        if not (os.path.isfile(conf) and os.path.isfile(os.path.join(self.st_home, "cert.pem"))):
            code, sortie = self.commande(binaire, "generate", "--no-port-probing")
            if code != 0:
                return None, "`syncthing generate` sorti en %d : %s" % (code, sortie.strip()[-400:])
            self.log("clés et configuration de l'appareil générées sous %s" % self.st_home)
        code, sortie = self.commande(binaire, "device-id")
        ident = sortie.strip().splitlines()[-1].strip() if sortie.strip() else ""
        if code != 0 or not APPAREIL_RX.fullmatch(ident):
            return None, "`syncthing device-id` n'a pas rendu d'ID (sortie %d : %s)" % (code, sortie.strip()[-200:])
        return ident, None

    def appliquer(self, appareil, version):
        """La configuration produite écrite si elle change ; appareil.json pour le superviseur.
        Rend la signature de ce qui a été appliqué (pairs et version)."""
        dossier, pairs = lire_pairs(os.path.join(self.echange, PAIRS))
        os.makedirs(self.boite, exist_ok=True)
        conf = os.path.join(self.st_home, "config.xml")
        with open(conf, encoding="utf-8") as fh:
            avant = fh.read()
        apres = configurer(avant, self.nom, appareil, dossier, self.boite, pairs)
        if apres != avant:
            tmp = conf + ".lcars.tmp"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(apres)
            os.replace(tmp, conf)
            self.log("configuration appliquée : dossier %s à %s, %d pair(s)%s"
                     % (dossier or "(pas encore donné par le deck)", self.boite, len(pairs),
                        (" — " + ", ".join(sorted(pairs))) if pairs else ""))
        self.applique = (dossier, pairs)
        self.appareil = {"appareil": appareil, "nom": "probe-" + self.nom, "version": version,
                         "boite": self.boite, "dossier": dossier, "pairs": sorted(pairs),
                         "decouverte_globale": True, "relais": True, "mise_a_jour_auto": False}
        self.publier()
        return self.signature()

    def publier(self):
        """appareil.json pour le superviseur, quand il ne porte pas ce qui est appliqué — écrit à
        l'application, puis vérifié à chaque période du `tenir` : un fichier non écrit (l'échange
        absent, pas encore à ses droits, recréé, le disque plein) l'est dès que la cause disparaît,
        sans attendre un changement des pairs ni relancer Syncthing. Inchangé, il n'est pas réécrit."""
        if self.appareil is None:
            return
        chemin = os.path.join(self.echange, APPAREIL)
        try:
            precedent = None
            with open(chemin, encoding="utf-8") as fh:
                precedent = json.load(fh)
        except (OSError, ValueError):
            pass
        if precedent == self.appareil:
            return
        try:
            ecrire_json(chemin, self.appareil)
        except OSError as exc:
            self.appareil_echec = True
            self.log("%s non écrit (%s) : le superviseur ne connaît pas cet appareil, le deck ne le "
                     "donne pas aux autres probes — réessayé toutes les %g s"
                     % (chemin, exc.strerror or exc, self.periode), cle="echange")
            return
        if self.appareil_echec:
            self.appareil_echec = False
            self.log("%s écrit : le superviseur connaît de nouveau cet appareil" % chemin)

    def mesurer(self):
        """Un relevé de Syncthing par son API, l'état déclaré, la reprise, la santé écrite pour le
        superviseur. Rend la cause d'une relance à jouer, ou None."""
        dossier, pairs = self.applique or lire_pairs(os.path.join(self.echange, PAIRS))
        seuil = None
        try:
            api = Api(os.path.join(self.st_home, "config.xml"))
        except (OSError, ValueError, ET.ParseError) as exc:
            r = {"muet": "la configuration de Syncthing ne se lit pas (%s)" % borne(exc, MESSAGE_MAX)}
        else:
            seuil = api.seuils.get(dossier)
            r = relever(api, dossier, pairs)
        cond, raison = classer(r, dossier)
        return self.noter(cond, raison, r, len(pairs), seuil, vivant=True)

    def noter(self, cond, raison, r, configures, seuil=None, vivant=False, ancien=None):
        """L'état `cond` du relevé `r` suivi, la reprise appliquée (`vivant` : Syncthing tourne ;
        `ancien` : la phrase qui dit l'ancien Syncthing qui empêche le lancement), la santé écrite dans
        ECHANGE/SANTE (0644 : le superviseur la lit sous son compte ; pendant un blocage,
        `hors_fichiers` y dit l'état auquel la reprise répond), et une ligne au journal quand l'état
        déclaré change. Rend la cause d'une relance à jouer, ou None."""
        mur, mono = time.time(), time.monotonic()
        etat, depuis = self.sante.suivre(cond, mono, mur, r.get("progres"))
        blocage = self.reprise.fichiers(r, mono, mur)
        hcond, hraison = ecarter(cond, raison, r, blocage)
        hetat, hdepuis = self.hors_fichiers.suivre(hcond, mono, mur, r.get("progres"))
        cause = self.reprise.suivre(hetat, hraison, vivant, os.path.lexists(self.fichier_mesure), mono, mur,
                                    ancien)
        d = {"etat": etat, "depuis": int(depuis), "mesure": int(mur),
             "pairs": r.get("pairs") or {"configures": configures},
             "disque": {"libre": espace_libre(self.boite), "seuil": seuil, "arret": bool(r.get("arret_disque"))},
             "reprise": self.reprise.etat(mur)}
        if etat != "sain":
            d["raison"] = borne(raison, RAISON_MAX)
        if blocage is not None:
            d["hors_fichiers"] = {"etat": hetat, "depuis": int(hdepuis),
                                  "raison": borne(hraison, RAISON_MAX) if hetat != "sain" else None}
        if "dossier" in r:
            d["dossier"] = r["dossier"]
            d["a_tirer"] = r["a_tirer"]
        if r.get("erreurs", {}).get("nombre"):
            d["erreurs"] = r["erreurs"]
        if etat != self.sante_dite:
            self.sante_dite = etat
            dire("santé : %s%s" % (etat, " — " + d["raison"] if etat != "sain" else ""), self.journal)
        for ligne in self.reprise.dits:
            dire("reprise : " + ligne, self.journal)
        self.reprise.dits = []
        self.ecrire_sante(d)
        return cause

    def ecrire_sante(self, d):
        try:
            ecrire_json(os.path.join(self.echange, SANTE), d)
            self.sante_echec = None
        except OSError as exc:
            if self.sante_echec is None:
                dire("%s non écrit (%s) : le superviseur ne dit pas la santé de Syncthing"
                     % (os.path.join(self.echange, SANTE), exc.strerror or exc), self.journal)
            self.sante_echec = exc

    def muet(self, raison, ancien=None):
        """Syncthing ne tourne pas, ou un ancien empêche de le lancer (`ancien`) : le `tenir` le sait
        sans le demander à l'API."""
        _, pairs = self.applique or lire_pairs(os.path.join(self.echange, PAIRS))
        self.noter("muet", raison, {}, len(pairs), ancien=ancien)

    def reprendre(self):
        """La reprise qu'un `tenir` précédent (ou son gardien) a laissée dans la santé : ses relances
        de l'heure, l'incident ouvert, le blocage, le dernier geste de secours."""
        try:
            with open(os.path.join(self.echange, SANTE), encoding="utf-8") as fh:
                d = json.load(fh)
        except (OSError, ValueError):
            return
        if isinstance(d, dict):
            self.reprise.charger(d.get("reprise"), time.monotonic(), time.time())

    def battre(self):
        if self.battement is not None:
            self.battement(self.enfant.pid if self.enfant is not None and self.enfant.poll() is None else None)

    def signature(self):
        try:
            with open(os.path.join(self.echange, PAIRS), "rb") as fh:
                pairs = hashlib.sha256(fh.read()).hexdigest()
        except OSError:
            pairs = None
        d, _ = lire_fige(self.fige)
        return pairs, d and d.get("version")

    def demarrer(self, binaire):
        # Syncthing écrit lui-même au journal, sans tube : un tube que le `tenir` relirait se remplirait
        # s'il se fige, et Syncthing se bloquerait sur sa sortie
        sortie = None
        if self.journal:
            sortie = ouvrir_journal(self.journal)
        try:
            self.enfant = subprocess.Popen(
                [binaire, "serve", "--home", self.st_home, "--no-browser", "--no-restart", "--no-upgrade"],
                stdin=subprocess.DEVNULL, stdout=sortie, stderr=None if sortie is None else subprocess.STDOUT,
                env=dict(os.environ, STNODEFAULTFOLDER="1", STNOUPGRADE="1"))
        finally:
            if sortie is not None:
                os.close(sortie)

    def arreter_enfant(self, borne=None):
        """Syncthing arrêté, et ce qu'il a lancé : `serve` a un enfant, et un `serve` suspendu ne sort
        pas d'un SIGTERM seul (`arreter_arbre`) ; sous Windows, `liberer`, `borne` secondes au plus
        quand elle est donnée. Faux quand l'ancien tourne encore (Windows)."""
        e, self.enfant = self.enfant, None
        if self.anciens is not None:
            return self.liberer(e, borne)
        if e is None or e.poll() is not None:
            return True
        self.battre_pour(e.pid)
        arreter_arbre(e.pid)
        try:
            e.wait(SORTIE_S)
        except subprocess.TimeoutExpired:
            e.kill()
            e.wait()
        return True

    def battre_pour(self, pid):
        if self.battement is not None:
            self.battement(pid)

    def liberer(self, enfant=None, borne=None):
        """
        Windows : la base de la probe libérée de tout Syncthing (`Anciens`) — `enfant`, le `serve` à
        arrêter, ce qu'il a lancé, et un orphelin laissé par un arrêt manqué ou un `tenir` mort. L'arrêt
        est rejoué tant que l'un d'eux tourne, sans fin : un Syncthing lancé par-dessus sortirait en
        erreur en boucle. Pendant ce temps le `tenir` bat, mesure (muet, avec le pid), et répond à
        l'agent. L'arrêt du `tenir` demandé, il renonce après SORTIE_S. Vrai quand rien ne reste.
        """
        if self.renonce:
            return False
        fin = time.monotonic() + borne if borne is not None else None
        dits, prochaine = None, None
        while True:
            tour = time.monotonic()
            self.battre_pour(enfant.pid if enfant is not None else None)
            reste = self.anciens.arreter(self.pas, enfant)
            partis, self.anciens.partis = self.anciens.partis, []
            if partis and (enfant is None or dits is not None):
                self.log("un ancien Syncthing de la probe tournait encore sur %s : arrêté (pid %s)"
                         % (self.st_home, ", ".join(str(p) for p in partis)))
            if reste is None:
                return True
            pids, quoi = reste
            phrase = quoi + " — aucun nouveau n'est lancé d'ici là, l'arrêt est rejoué"
            if fin is None and self.arret_demande():
                fin = time.monotonic() + SORTIE_S
            if fin is not None and time.monotonic() >= fin:
                self.renonce = True
                phrase = quoi + " — le `tenir` sort ; au prochain, l'arrêt est rejoué avant tout lancement"
                self.log(phrase)
                self.muet(phrase, ancien=phrase)
                return False
            if pids != dits:
                self.log(phrase)
            if pids != dits or tour >= prochaine:
                self.muet(phrase, ancien=phrase)
                prochaine = tour + self.mesure
            dits = pids
            demande = self.secours_demande()
            if demande is not None:
                self.repondre(demande, "le `tenir` répond%s ; %s"
                              % ("" if demande["geste"] == "etat" else ", le geste n'est pas joué", phrase))
            time.sleep(max(0.0, tour + self.pas - time.monotonic()))

    def arret_demande(self):
        if self.arret.is_set():
            return True
        f = os.path.join(self.home, ARRET)
        if os.path.exists(f):
            try:
                os.unlink(f)
            except OSError:
                pass
            self.arret.set()
            return True
        return False

    def attendre(self, s):
        """Attend `s` secondes, par pas, en battant : vrai si l'arrêt est demandé entre-temps."""
        fin = time.monotonic() + s
        while time.monotonic() < fin:
            self.battre()
            if self.arret_demande():
                return True
            self.arret.wait(min(self.pas, max(0.0, fin - time.monotonic())))
        return self.arret_demande()

    # ─── le geste de secours, joué pour l'agent ───

    def secours_demande(self):
        """La demande de l'agent (`secours`), retirée une fois lue : {geste, id}, ou None."""
        p = os.path.join(self.home, SECOURS)
        try:
            with open(p, encoding="utf-8") as fh:
                d = json.load(fh)
        except (OSError, ValueError):
            return None
        try:
            os.unlink(p)
        except OSError:
            pass
        if not isinstance(d, dict) or d.get("geste") not in GESTES or not isinstance(d.get("id"), str):
            return None
        return d

    def reindexer(self, binaire):
        """L'index local de Syncthing reconstruit, Syncthing arrêté : `debug reset-database` retire sa
        base, qu'il refait au lancement suivant par un nouveau scan. Ni les clés de l'appareil, ni la
        configuration, ni la boîte ne sont touchées."""
        code, sortie = self.commande(binaire, "debug", "reset-database")
        if code != 0:
            return "l'index local n'est pas reconstruit (`syncthing debug reset-database` sorti en %d : %s)" \
                % (code, borne(sortie, MESSAGE_MAX))
        return "Syncthing arrêté, son index local retiré (`syncthing debug reset-database`) : il le refait à son lancement"

    def repondre(self, demande, issue):
        """La réponse à l'agent, et la ligne au journal du `tenir`."""
        mur = time.time()
        self.reprise.secours = {"moment": int(mur), "geste": demande["geste"], "issue": borne(issue, CAUSE_MAX)}
        dire("secours : %s, demandé par l'agent — %s" % (demande["geste"], issue), self.journal)
        try:
            ecrire_json(os.path.join(self.home, SECOURS_REPONSE),
                        {"id": demande["id"], "geste": demande["geste"], "issue": issue, "moment": int(mur)})
        except OSError as exc:
            dire("secours : la réponse à l'agent n'est pas écrite (%s)" % (exc.strerror or exc), self.journal)

    def secourir(self, binaire, en_cours):
        """Une demande de l'agent, Syncthing arrêté : (demande, ce qui est fait) à conclure une fois
        Syncthing relancé, ou `en_cours` quand il n'y en a pas."""
        demande = self.secours_demande()
        if demande is None:
            return en_cours
        if demande["geste"] == "reindexer":
            return demande, self.reindexer(binaire)
        if demande["geste"] == "relancer":
            return demande, "Syncthing (re)lancé"
        return demande, "le `tenir` répond, Syncthing n'est pas lancé"

    def conclure(self, en_cours, pourquoi=None):
        if en_cours is not None:
            demande, fait = en_cours
            self.repondre(demande, "%s ; %s" % (fait, pourquoi or "Syncthing lancé, pid %d" % self.enfant.pid))

    def tenir(self):
        verrou = Verrou(os.path.join(self.home, VERROU))
        if not verrou.prendre():
            self.log("Syncthing de la probe %s : un autre process le tient déjà pour ce compte — "
                     "celui-ci ne lance rien" % self.nom)
            return 0
        try:
            os.unlink(os.path.join(self.home, ARRET))
        except OSError:
            pass
        self.reprendre()
        try:
            return self._tenir()
        finally:
            self.arreter_enfant(borne=SORTIE_S)
            verrou.rendre()
            if self.battement is not None:
                self.battement.fermer()

    def finir(self, arrete):
        """L'arrêt demandé, joué : dit au journal et dans la santé (`liberer` a déjà dit un Syncthing
        qui tourne encore)."""
        if arrete:
            self.log("arrêt demandé : Syncthing arrêté, et pas relancé")
            self.muet("arrêt demandé : Syncthing arrêté")
        return 0

    def _tenir(self):
        en_cours = None
        while True:
            self.battre()
            if self.anciens is not None:
                libre = self.liberer()
                if not libre or self.arret.is_set():
                    self.conclure(en_cours, "arrêt demandé : Syncthing n'est pas relancé")
                    return self.finir(libre)
            binaire, version, pourquoi = self.binaire()
            if binaire is None:
                self.log(pourquoi, cle=("binaire", pourquoi))
                self.muet(pourquoi)
                self.conclure(en_cours, pourquoi)
                en_cours = None
                if not self.boucle or self.attendre(self.periode):
                    return 0 if self.arret.is_set() else 1
                continue
            try:
                appareil, pourquoi = self.preparer(binaire)
                self.battre()
                if appareil is None:
                    self.log(pourquoi, cle=("preparer", pourquoi))
                    self.muet(pourquoi)
                    self.conclure(en_cours, pourquoi)
                    en_cours = None
                    if not self.boucle or self.attendre(self.pause):
                        return 0 if self.arret.is_set() else 1
                    continue
                signature = self.appliquer(appareil, version)
                en_cours = self.secourir(binaire, en_cours)
            except (OSError, subprocess.SubprocessError, ET.ParseError) as exc:
                self.log("mise en place impossible : %s" % exc, cle=("mise", str(exc)))
                self.muet("mise en place impossible : %s" % exc)
                self.conclure(en_cours, "mise en place impossible : %s" % exc)
                en_cours = None
                if not self.boucle or self.attendre(self.pause):
                    return 0 if self.arret.is_set() else 1
                continue
            self.demarrer(binaire)
            self.log("Syncthing %s lancé (appareil %s, probe-%s), pid %d"
                     % (version, appareil, self.nom, self.enfant.pid))
            self.conclure(en_cours)
            en_cours = None
            dernier = prochaine = time.monotonic()
            prochaine += self.mesure
            while True:
                try:
                    code = self.enfant.wait(self.pas)
                except subprocess.TimeoutExpired:
                    code = None
                self.battre()
                if self.arret_demande():
                    return self.finir(self.arreter_enfant())
                if code is not None:
                    self.enfant = None
                    self.muet("Syncthing est sorti en %d" % code)
                    if not self.boucle:
                        self.log("Syncthing est sorti en %d — l'unité (ou le LaunchAgent) le relance" % code)
                        return code or 1
                    self.log("Syncthing est sorti en %d — relancé dans %g s" % (code, self.pause))
                    if self.attendre(self.pause):
                        return 0
                    break
                demande = self.secours_demande()
                if demande is not None:
                    if demande["geste"] == "etat":
                        self.repondre(demande, "le `tenir` répond, Syncthing tourne (pid %d)" % self.enfant.pid)
                        continue
                    if not self.arreter_enfant():
                        en_cours = (demande, "l'ancien Syncthing tourne encore, le geste n'est pas joué")
                    else:
                        en_cours = (demande, self.reindexer(binaire) if demande["geste"] == "reindexer"
                                    else "Syncthing arrêté")
                    break
                if time.monotonic() >= prochaine:
                    cause = self.mesurer()
                    prochaine = time.monotonic() + self.mesure
                    if cause:
                        self.arreter_enfant()
                        break
                if time.monotonic() - dernier >= self.periode:
                    dernier = time.monotonic()
                    self.publier()
                    if self.signature() != signature:
                        self.log("les pairs ou la version figée ont changé : Syncthing est relancé sur "
                                 "la configuration récrite")
                        self.arreter_enfant()
                        break


def mesure_de(home):
    """L'état de mesure que l'agent déclare (superviseur.py mesure) : sous Linux, celui du superviseur,
    sous LCARS_PROBE_ROOT ; sur un Mac et sous Windows, sous le home du compte."""
    if platform.system() == "Linux":
        return os.environ.get("LCARS_PROBE_ROOT", "").rstrip("/") + MESURE_POSEE_LINUX
    return os.path.join(home, MESURE_POSEE_AILLEURS)


def echange_de(home):
    if platform.system() == "Linux":
        return os.environ.get("LCARS_PROBE_ROOT", "").rstrip("/") + ECHANGE_LINUX
    return os.path.join(home, ECHANGE_AILLEURS)


def home_agent():
    # sous Windows, Python lit USERPROFILE et ignore HOME : la fenêtre pose HOME au profil ; un HOME qui
    # n'est pas un répertoire pour Python (celui de Git Bash, `/c/Users/…`, sous le shell de l'agent)
    # laisse le profil
    h = os.environ.get("HOME")
    return h if h and os.path.isdir(h) else os.path.expanduser("~")


def etat(racine, home):
    d, pourquoi = lire_fige()
    p = plateforme_courante()
    out = {"version": d["version"] if d else None, "plateforme": p, "boite": os.path.join(home, BOITE),
           "tenu": tenu(home)}
    if d and p:
        b = chemin_binaire(racine, d["version"], p)
        out["binaire"] = b if os.path.isfile(b) else None
    for cle, nom in (("applique", APPAREIL), ("sante", SANTE)):
        try:
            with open(os.path.join(echange_de(home), nom), encoding="utf-8") as fh:
                out[cle] = json.load(fh)
        except (OSError, ValueError):
            out[cle] = None
    conf = os.path.join(home, HOME_SYNCTHING, "config.xml")
    if os.path.isfile(conf):
        try:
            out["configuration"] = lire_config(conf)
        except (OSError, ET.ParseError) as exc:
            out["configuration"] = {"illisible": str(exc)}
    if pourquoi:
        out["fige"] = pourquoi
    return out


def arreter(home):
    if not tenu(home):
        dire("aucun Syncthing tenu pour ce compte : rien à arrêter")
        return 0
    f = os.path.join(home, ARRET)
    os.makedirs(os.path.dirname(f), exist_ok=True)
    with open(f, "w", encoding="utf-8") as fh:
        fh.write("arrêt demandé par probe_syncthing.py arreter\n")
    fin = time.monotonic() + ARRET_S
    while time.monotonic() < fin:
        if not tenu(home):
            dire("Syncthing arrêté")
            return 0
        time.sleep(0.2)
    dire("ÉCHEC — Syncthing tenu ne s'est pas arrêté en %d s" % ARRET_S)
    return 1


def journal_fin(home, journal=None, systeme=None, n=JOURNAL_LIGNES):
    """Les dernières lignes du journal du `tenir` et de Syncthing : le fichier `journal` (sur un Mac et
    sous Windows, JOURNAL_AILLEURS par défaut), ou journald sous Linux (l'unité ; l'agent l'y lit, par
    son sudo s'il le faut) → {"source", "lignes"}, ou {"absent": pourquoi}."""
    systeme = systeme or platform.system()
    if journal is None and systeme != "Linux":
        journal = os.path.join(home, JOURNAL_AILLEURS)
    if journal is not None:
        try:
            with open(journal, "rb") as fh:
                fh.seek(max(0, os.fstat(fh.fileno()).st_size - JOURNAL_FIN_OCTETS))
                lignes = fh.read().decode("utf-8", "replace").splitlines()
        except OSError as exc:
            return {"absent": "%s ne se lit pas (%s)" % (journal, exc.strerror or exc)}
        return {"source": journal, "lignes": [borne(x, MESSAGE_MAX) for x in lignes[-n:]]}
    argv = [JOURNALCTL, "-u", UNITE, "-n", str(n), "--no-pager", "-q", "-o", "short-iso"]
    pourquoi = None
    for essai in (argv, ["sudo", "-n"] + argv):
        try:
            p = subprocess.run(essai, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                               timeout=COMMANDE_S, check=False)
        except (OSError, subprocess.SubprocessError) as exc:
            pourquoi = "%s : %s" % (essai[0], exc)
            continue
        lignes = p.stdout.decode("utf-8", "replace").splitlines()
        if p.returncode == 0 and lignes and not any("insufficient permissions" in x.lower() for x in lignes):
            return {"source": "journalctl -u %s" % UNITE, "lignes": [borne(x, MESSAGE_MAX) for x in lignes[-n:]]}
        pourquoi = "%s sorti en %d : %s" % (" ".join(essai[:2]), p.returncode, borne(" ".join(lignes[-2:]), MESSAGE_MAX))
    return {"absent": "le journal de %s ne se lit pas (%s)" % (UNITE, pourquoi)}


def secours(geste, home, echange, journal=None, attente=None, systeme=None):
    """
    LE GESTE DE SECOURS de l'agent : la demande écrite pour le `tenir` (SECOURS, d'un coup), sa réponse
    attendue `attente` secondes au plus, puis ce que l'agent lit — la réponse (ou qu'il n'a pas
    répondu, et le geste du gestionnaire de service), la santé détaillée, l'appareil, la fin du
    journal. Une demande que le `tenir` n'a pas lue est retirée : elle ne se joue pas plus tard ; une
    demande qu'il a prise sans l'avoir achevée se dit telle.
    → (code de sortie, ce que l'agent lit).
    """
    systeme = systeme or platform.system()
    attente = (SECOURS_S if geste != "etat" else 10) if attente is None else attente
    ident = "%d-%d" % (int(time.time() * 1000), os.getpid())
    demande = os.path.join(home, SECOURS)
    os.makedirs(os.path.dirname(demande), exist_ok=True)
    ecrire_json(demande, {"geste": geste, "id": ident})
    reponse = None
    fin = time.monotonic() + attente
    while time.monotonic() < fin:
        try:
            with open(os.path.join(home, SECOURS_REPONSE), encoding="utf-8") as fh:
                r = json.load(fh)
            if isinstance(r, dict) and r.get("id") == ident:
                reponse = r
                break
        except (OSError, ValueError):
            pass
        time.sleep(0.2)
    pourquoi = ("le `tenir` n'a pas répondu en %d s : arrêté, ou figé (son gardien le reprend) — "
                "rien n'est joué. Relancer le service : %s" % (attente, RELANCE_MANUELLE.get(systeme, "?")))
    if reponse is None:
        try:
            os.unlink(demande)
        except FileNotFoundError:
            pourquoi = ("le `tenir` a pris la demande et ne l'a pas achevée en %d s : la santé et le journal "
                        "disent où il en est" % attente)
        except OSError:
            pass
    out = {"geste": geste,
           "tenir": dict(reponse, repond=True) if reponse else {"repond": False, "pourquoi": pourquoi}}
    for cle, nom in (("sante", SANTE), ("applique", APPAREIL)):
        try:
            with open(os.path.join(echange, nom), encoding="utf-8") as fh:
                out[cle] = json.load(fh)
        except (OSError, ValueError):
            out[cle] = None
    out["journal"] = journal_fin(home, journal, systeme)
    return (0 if reponse else 1), out


def garder(argv):
    """`garder <pid> <echange> <mesure> [--garde <s>] [--journal <fichier>] [--relancer <argv JSON>]
    [--racine <racine>]`."""
    if len(argv) < 3 or not argv[0].isdigit():
        return None
    opts = {"--garde": None, "--journal": None, "--relancer": None, "--racine": None}
    reste = argv[3:]
    while reste:
        if reste[0] not in opts or len(reste) < 2:
            return None
        opts[reste[0]], reste = reste[1], reste[2:]
    try:
        garde = float(opts["--garde"]) if opts["--garde"] is not None else GARDE_S
        relancer = json.loads(opts["--relancer"]) if opts["--relancer"] is not None else None
    except ValueError:
        return None
    if relancer is not None and not (isinstance(relancer, list) and relancer and all(isinstance(x, str) for x in relancer)):
        return None
    g = Gardien(int(argv[0]), argv[1], argv[2], garde=garde, journal=opts["--journal"], relancer=relancer,
                home=home_agent(), racine=opts["--racine"])
    return g.garder(sys.stdin)


USAGE = ("usage : probe_syncthing.py installer <plateforme> <racine> | tenir <nom> <racine> [--boucle] "
         "[--journal <fichier>] | etat <racine> | tenu | arreter | secours etat|relancer|reindexer "
         "[--journal <fichier>] | garder <pid> <echange> <mesure> [--garde <s>] [--journal <fichier>] "
         "[--relancer <argv JSON>] [--racine <racine>]")


def main(argv):
    if os.name == "nt":
        sys.stdout.reconfigure(encoding="utf-8")
    if len(argv) == 3 and argv[0] == "installer":
        return installer(argv[1], argv[2])
    if argv[:1] == ["tenir"] and len(argv) >= 3 and NOM_RX.fullmatch(argv[1]):
        reste = argv[3:]
        boucle = "--boucle" in reste
        if boucle:
            reste.remove("--boucle")
        journal = None
        if reste[:1] == ["--journal"] and len(reste) == 2:
            journal, reste = reste[1], []
        if reste:
            print(USAGE, file=sys.stderr)
            return 2
        home = home_agent()
        t = Teneur(argv[1], argv[2], home, echange_de(home), boucle=boucle, journal=journal)
        if journal:
            os.makedirs(os.path.dirname(journal) or ".", exist_ok=True)
        # le gardien du `tenir` ; sous --boucle, il le relance lui-même par son argv
        t.battement = battement(t, relancer=[sys.executable] + sys.orig_argv[1:] if boucle else None)
        signal.signal(signal.SIGTERM, lambda *_: t.arret.set())
        if hasattr(signal, "SIGBREAK"):
            signal.signal(signal.SIGBREAK, lambda *_: t.arret.set())
        return t.tenir()
    if argv[:1] == ["garder"]:
        code = garder(argv[1:])
        if code is not None:
            return code
    if argv[:1] == ["secours"] and len(argv) in (2, 4) and argv[1] in GESTES \
            and (len(argv) == 2 or argv[2] == "--journal"):
        home = home_agent()
        code, out = secours(argv[1], home, echange_de(home), journal=argv[3] if len(argv) == 4 else None)
        print(json.dumps(out, ensure_ascii=False, indent=1))
        return code
    if len(argv) == 2 and argv[0] == "etat":
        print(json.dumps(etat(argv[1], home_agent()), ensure_ascii=False, indent=1))
        return 0
    if argv == ["tenu"]:
        return 0 if tenu(home_agent()) else 1
    if argv == ["arreter"]:
        return arreter(home_agent())
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
