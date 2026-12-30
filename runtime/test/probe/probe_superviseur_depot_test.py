#!/usr/bin/env python3
# Le role master et le depot de fichiers qu'il sert (probe/superviseur/superviseur.py), contre une
# racine factice et une doublure du deck qui relaie le master de la fleet.
#
# CE QUI EST EPINGLE :
#   · le role : `master pose|leve|etat`, geste local de l'agent ; la pose refusee sous Windows, quand
#     une autre probe de la fleet porte le role, et quand le deck n'a rien dit du master — rien ne
#     change alors ; la repose par le master lui-meme passe ;
#   · la lecture : un fichier entier ou par plage (206, 416), un repertoire en liste JSON (nom, type,
#     taille, date) ; un chemin inexistant rend 404, jamais une liste vide ;
#   · le depot : un fichier n'apparait qu'entier ; un nom existant n'est jamais remplace ; X-Sha256
#     verifie quand il est donne, l'accuse rend le sha256 recu ; taille, quota et garde disque refuses
#     AVANT d'ecrire ; ni DELETE ni aucune autre ecriture ;
#   · un dossier de l'hote servi en lecture seule : lu, aucun PUT n'y aboutit ;
#   · aucun secret servi, quel que soit le lien, sous Linux comme sous macOS ;
#   · la decouverte : le master de la fleet que le deck relaie, range pour l'agent (y compris sous
#     Windows) ; l'absence de master se sait ; le master annonce l'URL de son depot, que rien n'ecrit
#     en dur ;
#   · une probe sans le role ne sert aucun depot ; les bornes par la configuration de l'hote, avec un
#     defaut, annoncees dans /info du master.

import hashlib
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "no_proxy", "NO_PROXY", "LCARS_PROBE_ROOT"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(SUT):
    print("FAIL: %s introuvable — sujet manquant" % SUT)
    sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

for _nom in ("MASTER", "MASTER_FLEET", "DEPOT_DIR", "DEPOT_CONF", "DEPOT_TMP", "master"):
    if not hasattr(sv, _nom):
        print("FAIL: superviseur.py n'a pas %s — le role master et son depot n'existent pas" % _nom)
        sys.exit(1)

TMP = os.path.realpath(tempfile.mkdtemp(prefix="probe-depot-"))
JETON = "5ec2e7f00d0123456789abcdef0123456789abcd"
ADRESSE = "192.168.1.20"
MARQUES = {"conf": "marque-conf-1b2c", "enrol": "marque-enrol-3d4e", "cred": "marque-cred-5f60",
           "cle": "marque-cle-agent-7182", "cle_root": "marque-cle-root-93a4",
           "hote": "marque-cle-hote-b5c6", "id_ailleurs": "marque-id-ailleurs-f90a",
           "st": "marque-api-syncthing-0c1d", "hors": "marque-hors-depot-0b1c"}


def ecrire(root, chemin, contenu, mode=None):
    p = os.path.join(root, chemin.lstrip("/"))
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "wb") as fh:
        fh.write(contenu.encode("utf-8") if isinstance(contenu, str) else contenu)
    if mode is not None:
        os.chmod(p, mode)
    return p


FAUX = os.path.join(TMP, "bin")
os.makedirs(FAUX)
APPELS = os.path.join(TMP, "systemctl.appels")
ecrire(FAUX, "systemctl", '#!/bin/sh\n[ "$1" = show ] && { printf "ActiveState=active\\n'
                          'SubState=running\\nNRestarts=0\\nLoadState=loaded\\n"; exit 0; }\n'
                          'echo "$*" >> "%s"\n' % APPELS, 0o755)


def racine(nom, deck="http://127.0.0.1:1"):
    """Une probe posee (mesure/, master/, depot/), sa configuration, et les secrets de la machine."""
    root = os.path.join(TMP, nom)
    for d in ("var/lib/lcars-probe/mesure", "var/lib/lcars-probe/master", "var/lib/lcars-probe/depot"):
        os.makedirs(os.path.join(root, d))
    ecrire(root, "/proc/sys/kernel/hostname", "%s-host\n" % nom)
    ecrire(root, sv.TOKEN, JETON + "\n", 0o640)
    ecrire(root, sv.CONF, json.dumps({"deck": deck, "fleet": "f", "marque": MARQUES["conf"]}))
    ecrire(root, "/etc/lcars-probe/enrollment.json", json.dumps({"token": MARQUES["enrol"]}), 0o600)
    ecrire(root, "/home/lcars-agent/.claude/.credentials.json",
           json.dumps({"claudeAiOauth": {"accessToken": MARQUES["cred"]}}))
    ecrire(root, "/home/lcars-agent/.ssh/id_ed25519", MARQUES["cle"])
    ecrire(root, "/home/lcars-agent/.lcars/syncthing/config.xml", "<apikey>%s</apikey>" % MARQUES["st"])
    ecrire(root, "/root/.ssh/id_rsa", MARQUES["cle_root"])
    ecrire(root, "/etc/ssh/ssh_host_ed25519_key", MARQUES["hote"])
    ecrire(root, "/srv/cles/id_ecdsa", MARQUES["id_ailleurs"])
    ecrire(root, "/hors.txt", MARQUES["hors"])
    return root


def depot(root, *noms):
    return os.path.join(root, sv.DEPOT_DIR.lstrip("/"), *noms)


def fleet_connue(root, probe=None, url=None, autres=(), soi="essai"):
    """Ce que le superviseur range quand le deck a dit le master de la fleet (`master_recu`)."""
    ecrire(root, sv.MASTER_FLEET, json.dumps({"etat": "connu", "soi": soi, "probe": probe, "url": url,
                                              "autres": list(autres), "depuis": "2026-12-20T10:00:00"}))


def bornes(root, **b):
    ecrire(root, sv.DEPOT_CONF, json.dumps(b))


def machine(root, journal=None, **kw):
    opts = dict(root=root, sudo=[], systemctl=os.path.join(FAUX, "systemctl"), vcgencmd="",
                uname="x86_64", forge_url="", port=0, adresse=lambda _h, _p: ADRESSE,
                log=(journal.append if journal is not None else (lambda _l: None)), plancher_s=0.0)
    opts.update(kw)
    return sv.Machine("essai", **opts)


def poser(m, *lectures):
    return sv.master(m, "pose", lectures)


def servir(m):
    srv = sv.serveur_info(m, hote="127.0.0.1")
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, srv.server_address[1]


def req(port, methode, chemin, corps=None, entetes=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    c.request(methode, chemin, body=corps, headers=entetes or {})
    r = c.getresponse()
    out = (r.status, {k.lower(): v for k, v in r.getheaders()}, r.read())
    c.close()
    return out


def jsn(brut):
    try:
        return json.loads(brut)
    except ValueError:
        return {}


class Brut:
    """Une requete ecrite a la main sur la socket : en-tetes, corps en morceaux, lecture de la reponse."""

    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.lu = b""

    def envoyer(self, octets):
        self.s.sendall(octets)

    def morceau(self, octets):
        self.s.sendall(b"%x\r\n" % len(octets) + octets + b"\r\n")

    def entete(self):
        while b"\r\n\r\n" not in self.lu:
            x = self.s.recv(65536)
            if not x:
                break
            self.lu += x
        tete, _, self.lu = self.lu.partition(b"\r\n\r\n")
        return tete.decode("latin-1")

    def reponse(self):
        tete = self.entete()
        corps = self.lu
        try:
            while True:
                x = self.s.recv(65536)
                if not x:
                    break
                corps += x
        except OSError:
            pass
        self.s.close()
        code = int(tete.split(" ", 2)[1]) if tete.startswith("HTTP/") else None
        return code, tete, corps


def put_chunked(path):
    return ("PUT %s HTTP/1.1\r\nHost: probe\r\nTransfer-Encoding: chunked\r\n\r\n" % path).encode()


def temporaires(d):
    try:
        return [n for n in os.listdir(d) if n.startswith(sv.DEPOT_TMP)]
    except OSError:
        return []


def attendre(cond, s=5.0):
    fin = time.monotonic() + s
    while time.monotonic() < fin:
        if cond():
            return True
        time.sleep(0.02)
    return cond()


def geste(root, *args):
    p = subprocess.run([sys.executable, "-B", SUT, "master"] + list(args),
                       env=dict(os.environ, LCARS_PROBE_ROOT=root), capture_output=True, text=True)
    return p.returncode, jsn(p.stdout), p.stderr


# ═══ CRITERE 1 — le role : un geste local, refuse sous Windows et quand un autre master existe ════

R1 = racine("c1")
ROLE1 = os.path.join(R1, sv.MASTER.lstrip("/"))
code, out, _ = geste(R1, "etat")
check(code == 0 and out.get("role") is False and out.get("fleet", {}).get("etat") == "inconnu",
      "role: etat le lit — non pose, et le master de la fleet inconnu tant que le deck n'a rien dit (%s)"
      % out)
code, out, err = geste(R1, "pose")
check(code == 3 and out.get("cause") == "decouverte_impossible" and not os.path.lexists(ROLE1)
      and "rien n'a changé" in err,
      "role: sans reponse du deck, l'unicite ne se verifie pas -> refus nomme, rien ne change (%s)"
      % out.get("cause"))
fleet_connue(R1, probe="bench", url="http://192.168.1.30:10090/depot/")
code, out, err = geste(R1, "pose")
check(code == 3 and out.get("cause") == "autre_master" and out.get("masters") == ["bench"]
      and "bench" in err and not os.path.lexists(ROLE1),
      "role: une autre probe de la fleet porte le role -> refus nomme, rien ne change (%s)" % out)
fleet_connue(R1, probe="essai", url="http://192.168.1.20:10090/depot/", autres=["tard"])
code, out, _ = geste(R1, "pose")
check(code == 3 and out.get("cause") == "autre_master" and out.get("masters") == ["tard"]
      and not os.path.lexists(ROLE1),
      "role: une autre probe qui le declare aussi (autres) -> refus (%s)" % out.get("masters"))
fleet_connue(R1)
code, out, err = geste(R1, "pose")
check(code == 0 and out.get("role") is True and os.path.isfile(ROLE1)
      and isinstance(out.get("depuis_epoch"), int),
      "role: la fleet sans master -> pose, le role ecrit (%s %s)" % (out.get("role"), err.strip()))
depuis = out.get("depuis_epoch")
fleet_connue(R1, probe="essai", url="http://192.168.1.20:10090/depot/")
code, out, _ = geste(R1, "pose")
check(code == 0 and out.get("depuis_epoch") == depuis,
      "role: la repose par le master lui-meme passe, et garde la date de la pose")
code, out, _ = geste(R1, "etat")
check(code == 0 and out.get("role") is True and out.get("url") == "http://127.0.0.1:10090/depot/",
      "role: etat dit l'URL du depot de ce master, prise de sa route vers le deck (%s)" % out.get("url"))
m1 = machine(R1)
check(sv.lire_mesure(m1) == {"en_cours": False}, "role: poser le role ne declare aucune mesure")
code, out, _ = geste(R1, "leve")
check(code == 0 and out.get("role") is False and not os.path.lexists(ROLE1),
      "role: leve -> le role retire")
code, _, err = geste(R1, "pose", "--lecture")
check(code == 2 and "usage" in err, "role: un geste mal forme -> l'usage, sortie 2")

# Windows : jamais master, meme quand la fleet n'en a pas
RW = racine("cw")
fleet_connue(RW)
mw = machine(RW, systeme="Windows", home="/Users/sg")
os.makedirs(mw.path(sv.MASTER_DIR))
os.makedirs(mw.path(sv.DEPOT_DIR))
code, out = sv.master(mw, "pose")
check(code == 3 and out.get("cause") == "windows" and not os.path.lexists(mw.path(sv.MASTER)),
      "role: Windows -> la pose est refusee, rien n'est ecrit (%s)" % out.get("cause"))
ecrire("/", mw.path(sv.MASTER), json.dumps({"lecture": {}}))
check(sv.lire_master(mw) == {"role": False} and sv.describe(mw)["master"]["role"] is False
      and sv.est_absent(sv.describe(mw)["master"]["pose"]),
      "role: Windows -> un fichier de role pose a la main n'y fait rien servir, et describe le dit")

# ═══ CRITERE 2 — la lecture sur le master ════════════════════════════════════════════════════════

R2 = racine("c2")
fleet_connue(R2)
m2 = machine(R2)
check(poser(m2)[0] == 0, "lecture: le role pose")
DONNEES = bytes(range(256)) * 4
ecrire(depot(R2), "lots/a/lot.bin", DONNEES)
os.utime(depot(R2, "lots/a/lot.bin"), (1766250000, 1766250000))
srv2, P2 = servir(m2)

code, h, corps = req(P2, "GET", "/depot/lots/a/lot.bin")
check(code == 200 and corps == DONNEES and h.get("accept-ranges") == "bytes"
      and h.get("content-length") == "1024",
      "lecture: GET d'un fichier, entier, Accept-Ranges: bytes (%s)" % code)
code, h, corps = req(P2, "GET", "/depot/lots/a/lot.bin", entetes={"Range": "bytes=10-19"})
check(code == 206 and corps == DONNEES[10:20] and h.get("content-range") == "bytes 10-19/1024",
      "lecture: Range bytes=10-19 -> 206 et la portion (%s, %s)" % (code, h.get("content-range")))
code, h, corps = req(P2, "GET", "/depot/lots/a/lot.bin", entetes={"Range": "bytes=1000-"})
check(code == 206 and corps == DONNEES[1000:], "lecture: Range bytes=1000- -> la fin (reprise)")
code, h, _ = req(P2, "GET", "/depot/lots/a/lot.bin", entetes={"Range": "bytes=1024-"})
check(code == 416 and h.get("content-range") == "bytes */1024",
      "lecture: une plage hors du fichier -> 416 (%s)" % code)
code, h, corps = req(P2, "GET", "/depot/lots/a/")
d = jsn(corps)
check(code == 200 and d.get("entrees") == [{"nom": "lot.bin", "type": "fichier", "taille": 1024,
                                            "date": "2025-12-20T17:00:00Z"}],
      "lecture: GET d'un repertoire -> sa liste JSON, nom, type, taille, date (%s)" % d.get("entrees"))
code, _, corps = req(P2, "GET", "/depot/")
check(code == 200 and [e["nom"] for e in jsn(corps).get("entrees", [])] == ["lots"]
      and jsn(corps)["entrees"][0]["type"] == "dossier" and "date" in jsn(corps)["entrees"][0],
      "lecture: GET /depot/ -> la racine du depot (%s)" % jsn(corps).get("entrees"))
for chemin in ("/depot/absent/", "/depot/absent.bin", "/depot/lots/absent/", "/depot/lots/a/x.bin"):
    code, _, corps = req(P2, "GET", chemin)
    check(code == 404 and "entrees" not in jsn(corps),
          "lecture: GET %s inexistant -> 404, jamais une liste vide (%s)" % (chemin, code))
for chemin in ("/depot/../../../../hors.txt", "/depot/%2e%2e/%2e%2e/%2e%2e/%2e%2e/hors.txt",
               "/depot/..%2f..%2f..%2f..%2fhors.txt", "/depot/%00", "/depot/%ff%fe"):
    code, _, corps = req(P2, "GET", chemin)
    check(code == 404 and MARQUES["hors"].encode() not in corps,
          "lecture: %s -> refuse (%s), rien de hors du depot" % (chemin, code))

# ═══ CRITERE 3 — le depot par PUT ═════════════════════════════════════════════════════════════════

R3 = racine("c3")
fleet_connue(R3)
bornes(R3, fichier_max_octets=4096, quota_octets=12000, garde_disque_octets=0)
j3 = []
m3 = machine(R3, j3)
check(poser(m3)[0] == 0, "depot: le role pose")
srv3, P3 = servir(m3)

A = b"un lot depose par une autre machine du LAN\n" * 2
code, h, corps = req(P3, "PUT", "/depot/lots/ost/a.txt", corps=A,
                     entetes={"X-Sha256": hashlib.sha256(A).hexdigest()})
rep = jsn(corps)
fa = depot(R3, "lots", "ost", "a.txt")
check(code == 201 and rep.get("sha256") == hashlib.sha256(A).hexdigest()
      and rep.get("sha256_verifie") is True and rep.get("octets") == len(A),
      "depot: PUT avec X-Sha256 -> 201, l'accuse rend le sha256 recu, verifie (%s %s)" % (code, rep))
check(req(P3, "GET", "/depot/lots/ost/a.txt")[2] == A and (os.stat(fa).st_mode & 0o777) == 0o644
      and not temporaires(os.path.dirname(fa)),
      "depot: lisible en GET aussitot, 0644, aucun temporaire laisse")
check(any("dépôt reçu : /depot/lots/ost/a.txt" in x for x in j3), "depot: une ligne de journal")
B = b"sans somme annoncee"
code, _, corps = req(P3, "PUT", "/depot/b.txt", corps=B)
check(code == 201 and jsn(corps).get("sha256") == hashlib.sha256(B).hexdigest()
      and jsn(corps).get("sha256_verifie") is False,
      "depot: sans X-Sha256 -> accepte, l'accuse rend le sha256 calcule (%s)" % code)
code, _, corps = req(P3, "PUT", "/depot/lots/ost/a.txt", corps=b"autre chose")
check(code == 409 and jsn(corps).get("cause") == "existe" and open(fa, "rb").read() == A,
      "depot: un nom existant n'est jamais remplace (409 existe)")
code, _, corps = req(P3, "PUT", "/depot/c.txt", corps=B, entetes={"X-Sha256": "0" * 64})
check(code == 422 and jsn(corps).get("cause") == "sha256_different"
      and not os.path.exists(depot(R3, "c.txt")) and not temporaires(depot(R3)),
      "depot: un X-Sha256 qui ne correspond pas -> 422, rien n'est garde (%s)" % code)
code, _, _ = req(P3, "PUT", "/depot/c.txt", corps=B, entetes={"X-Sha256": "pas-un-sha"})
check(code == 400 and not os.path.exists(depot(R3, "c.txt")), "depot: un X-Sha256 illisible -> 400")

# refuse AVANT d'ecrire : avec Expect: 100-continue, la reponse vient sans que le corps parte
b = Brut(P3)
b.envoyer(b"PUT /depot/gros.bin HTTP/1.1\r\nHost: probe\r\nContent-Length: 5000\r\n"
          b"Expect: 100-continue\r\n\r\n")
code, tete, corps = b.reponse()
check(code == 413 and jsn(corps).get("cause") == "trop_gros" and not os.path.exists(depot(R3, "gros.bin"))
      and not temporaires(depot(R3)),
      "depot: au-dela de la taille max d'un fichier -> 413 avant le corps (%s)" % tete.split("\r\n")[0])
ecrire(depot(R3), "pose-par-agent.bin", b"a" * 9000)
b = Brut(P3)
b.envoyer(b"PUT /depot/quota.bin HTTP/1.1\r\nHost: probe\r\nContent-Length: 3000\r\n"
          b"Expect: 100-continue\r\n\r\n")
code, tete, corps = b.reponse()
check(code == 507 and jsn(corps).get("cause") == "quota" and not os.path.exists(depot(R3, "quota.bin"))
      and not temporaires(depot(R3)),
      "depot: au-dela du quota -> 507 avant le corps (%s)" % tete.split("\r\n")[0])
os.unlink(depot(R3, "pose-par-agent.bin"))
bornes(R3, fichier_max_octets=4096, quota_octets=12000, garde_disque_octets=1 << 62)
b = Brut(P3)
b.envoyer(b"PUT /depot/disque.bin HTTP/1.1\r\nHost: probe\r\nContent-Length: 10\r\n"
          b"Expect: 100-continue\r\n\r\n")
code, tete, corps = b.reponse()
check(code == 507 and jsn(corps).get("cause") == "disque_plein"
      and not os.path.exists(depot(R3, "disque.bin")),
      "depot: la garde disque -> 507 avant le corps (%s)" % tete.split("\r\n")[0])
bornes(R3, fichier_max_octets=4096, quota_octets=12000, garde_disque_octets=0)
b = Brut(P3)
b.envoyer(put_chunked("/depot/flux-gros.bin"))
for _ in range(3):
    b.morceau(b"c" * 2000)
b.envoyer(b"0\r\n\r\n")
code, _, _ = b.reponse()
check(code == 413 and not os.path.exists(depot(R3, "flux-gros.bin")) and not temporaires(depot(R3)),
      "depot chunked: au-dela de la taille max en cours -> 413, efface (%s)" % code)

# un fichier n'apparait qu'entier : pendant l'envoi, son nom n'existe pas, ni en GET ni dans la liste
b = Brut(P3)
b.envoyer(put_chunked("/depot/course/x.bin"))
b.morceau(b"debut ")
attendre(lambda: temporaires(depot(R3, "course")))
code_pendant, _, _ = req(P3, "GET", "/depot/course/x.bin")
liste_pendant = jsn(req(P3, "GET", "/depot/course/")[2]).get("entrees")
b.morceau(b"fin")
b.envoyer(b"0\r\n\r\n")
code, _, _ = b.reponse()
check(code_pendant == 404 and liste_pendant == [] and code == 201
      and req(P3, "GET", "/depot/course/x.bin")[2] == b"debut fin",
      "depot: pendant l'envoi, le nom n'existe pas (404, absent de la liste) ; fini, il est entier "
      "(%s %s %s)" % (code_pendant, liste_pendant, code))
b = Brut(P3)
b.envoyer(b"PUT /depot/coupe.bin HTTP/1.1\r\nHost: probe\r\nContent-Length: 100\r\n\r\n" + b"z" * 40)
b.s.shutdown(socket.SHUT_WR)
code, _, _ = b.reponse()
check(code == 400 and not os.path.exists(depot(R3, "coupe.bin")) and not temporaires(depot(R3)),
      "depot: un corps coupe -> 400, rien n'est garde, jamais un fichier a moitie ecrit (%s)" % code)

# un nom ne sort pas du depot, ne suit aucun lien
DEHORS3 = os.path.join(TMP, "dehors3")
os.makedirs(DEHORS3)
os.symlink(DEHORS3, depot(R3, "vers-dehors"))
code, _, corps = req(P3, "PUT", "/depot/vers-dehors/x.txt", corps=b"par le lien")
check(code == 409 and os.listdir(DEHORS3) == [],
      "depot: un chemin qui traverse un lien est refuse (%s)" % code)
for chemin in ("/depot/../../../../evade.txt", "/depot/%2e%2e/%2e%2e/evade.txt", "/depot/",
               "/depot/.depot.1.x.part"):
    code, _, _ = req(P3, "PUT", chemin, corps=b"evasion")
    check(code == 400 and not os.path.exists(os.path.join(R3, "evade.txt")),
          "depot: PUT %s -> 400 (%s)" % (chemin, code))

# ni DELETE ni aucune autre ecriture
for methode in ("DELETE", "POST", "PATCH", "MOVE", "COPY", "MKCOL", "PROPFIND", "LOCK", "HEAD",
                "OPTIONS"):
    code, h, _ = req(P3, methode, "/depot/lots/ost/a.txt", corps=b"x")
    check(code == 405 and h.get("allow") == "GET, PUT" and open(fa, "rb").read() == A,
          "depot: %s -> 405, Allow: GET, PUT, le fichier intact" % methode)
code, h, _ = req(P3, "PUT", "/info", corps=b"{}")
check(code == 405 and h.get("allow") == "GET", "depot: PUT hors du depot -> 405")
check(not os.path.exists(APPELS), "depot: aucun systemctl lance par une requete")

# ═══ CRITERE 4 — un dossier de l'hote, en lecture seule ═══════════════════════════════════════════

BRUTES = os.path.join(TMP, "volume", "brutes")
ecrire(BRUTES, "2026-12/run1.raw", b"R" * 300)
os.makedirs(depot(R3, "brutes"))
avant_brutes = sorted(os.listdir(BRUTES))
fleet_connue(R3, probe="essai", url="http://192.168.1.20:10090/depot/")
code, out = poser(m3, "brutes=" + BRUTES)
check(code == 0 and out.get("lecture_seule", {}).get("brutes", {}).get("route") == "/depot/brutes/",
      "lecture seule: la pose nomme le dossier de l'hote (%s)" % out.get("lecture_seule"))
code, _, corps = req(P3, "GET", "/depot/brutes/2026-12/run1.raw")
check(code == 200 and corps == b"R" * 300, "lecture seule: un fichier du dossier de l'hote se lit (%s)"
      % code)
entrees = {e["nom"]: e for e in jsn(req(P3, "GET", "/depot/")[2]).get("entrees", [])}
check(entrees.get("brutes", {}).get("lecture_seule") is True,
      "lecture seule: la racine du depot le liste, marque lecture_seule (%s)" % entrees.get("brutes"))
for chemin in ("/depot/brutes/neuf.raw", "/depot/brutes/2026-12/neuf.raw", "/depot/brutes"):
    code, _, corps = req(P3, "PUT", chemin, corps=b"ecrase")
    check(code == 403 and jsn(corps).get("cause") == "lecture_seule"
          and sorted(os.listdir(BRUTES)) == avant_brutes and os.listdir(depot(R3, "brutes")) == []
          and os.listdir(os.path.join(BRUTES, "2026-12")) == ["run1.raw"],
          "lecture seule: PUT %s -> 403, rien n'y aboutit (%s)" % (chemin, code))
code, out = poser(m3, "cles=" + os.path.join(R3, "home/lcars-agent/.ssh"))
check(code == 3 and out.get("cause") == "lecture_secret",
      "lecture seule: un dossier de secrets ne se sert pas -> refus a la pose (%s)" % out.get("cause"))
for x in ("sans-egal", "a/b=" + BRUTES, "rel=relatif/x", "absent=" + os.path.join(TMP, "nulle-part")):
    code, out = poser(m3, x)
    check(code == 3 and out.get("cause") in ("lecture_invalide", "lecture_absente"),
          "lecture seule: %s -> refus (%s)" % (x, out.get("cause")))
check(sv.lire_master(m3)["lecture"] == {"brutes": BRUTES},
      "lecture seule: un refus laisse le role comme il etait")

# ═══ CRITERE 5 — aucun secret servi, quel que soit le chemin ou le lien ══════════════════════════

LIENS = {
    "jeton": "/etc/lcars-probe/token", "conf": "/etc/lcars-probe/superviseur.json",
    "enrol": "/etc/lcars-probe/enrollment.json", "etc-probe": "/etc/lcars-probe",
    "cred": "/home/lcars-agent/.claude/.credentials.json", "claude": "/home/lcars-agent/.claude",
    "cle": "/home/lcars-agent/.ssh/id_ed25519", "ssh": "/home/lcars-agent/.ssh",
    "st": "/home/lcars-agent/.lcars/syncthing/config.xml", "lcars": "/home/lcars-agent/.lcars",
    "cle-root": "/root/.ssh/id_rsa", "hote": "/etc/ssh/ssh_host_ed25519_key", "etc-ssh": "/etc/ssh",
    "id-ailleurs": "/srv/cles/id_ecdsa",
}
for nom, cible in LIENS.items():
    os.symlink(R2 + cible, depot(R2, nom))
os.symlink("../../../../etc/lcars-probe/token", depot(R2, "relatif"))
os.symlink("jeton", depot(R2, "chaine"))
os.symlink("/proc/self/environ", depot(R2, "environ"))
os.link(R2 + sv.TOKEN, depot(R2, "lien-dur"))
SECRETS = [JETON.encode()] + [MARQUES[k].encode() for k in
                              ("conf", "enrol", "cred", "cle", "cle_root", "hote", "id_ailleurs", "st")]
for chemin in (["/depot/%s" % n for n in LIENS] + [
        "/depot/etc-probe/token", "/depot/etc-probe/", "/depot/claude/.credentials.json",
        "/depot/ssh/id_ed25519", "/depot/lcars/syncthing/config.xml", "/depot/relatif",
        "/depot/chaine", "/depot/environ", "/depot/lien-dur"]):
    code, _, corps = req(P2, "GET", chemin)
    check(code in (403, 404) and not any(s in corps for s in SECRETS),
          "secret: GET %s -> refuse (%s), aucun secret dans la reponse" % (chemin, code))
code, _, corps = req(P2, "GET", "/depot/")
check(code == 200 and not any(s in corps for s in SECRETS),
      "secret: la liste nomme les liens sans rien en lire")
code, _, corps = req(P2, "GET", "/info")
check(code == 200 and not any(s in corps for s in SECRETS), "secret: /info n'en porte aucun")
# un dossier servi en lecture seule qui contient des secrets : ils n'en sortent pas non plus
HOME2 = os.path.join(R2, "home/lcars-agent")
fleet_connue(R2, probe="essai", url="http://192.168.1.20:10090/depot/")
check(poser(m2, "home=" + HOME2)[0] == 0, "secret: un home servi en lecture seule (la pose passe)")
for chemin in ("/depot/home/.ssh/id_ed25519", "/depot/home/.claude/.credentials.json",
               "/depot/home/.lcars/syncthing/config.xml"):
    code, _, corps = req(P2, "GET", chemin)
    check(code == 403 and not any(s in corps for s in SECRETS),
          "secret: GET %s, sous un dossier en lecture seule -> 403 (%s)" % (chemin, code))
srv2.shutdown()

# macOS : la configuration sous le home, et le trousseau de l'humain
RM = racine("cm")
HM = os.path.join(RM, "Users/humain")
mm = machine(RM, systeme="Darwin", home="/Users/humain")
for d in (sv.MASTER_DIR, sv.DEPOT_DIR):
    os.makedirs(mm.path(d), exist_ok=True)
ecrire("/", mm.path(sv.TOKEN), JETON + "\n")
ecrire(HM, "Library/Keychains/login.keychain-db", MARQUES["cred"])
ecrire(HM, ".ssh/id_ed25519", MARQUES["cle"])
ecrire("/", mm.path(sv.MASTER_FLEET), json.dumps({"etat": "connu", "soi": "essai", "probe": None,
                                                   "url": None, "autres": []}))
check(poser(mm)[0] == 0, "macOS: le role se pose sur un Mac")
MD = mm.path(sv.DEPOT_DIR)
os.symlink(mm.path(sv.TOKEN), os.path.join(MD, "jeton"))
os.symlink(mm.path("/etc/lcars-probe"), os.path.join(MD, "etc"))
os.symlink(os.path.join(HM, "Library/Keychains"), os.path.join(MD, "trousseau"))
os.symlink(os.path.join(HM, ".ssh/id_ed25519"), os.path.join(MD, "cle"))
ecrire(MD, "public.txt", "rien de secret\n")
srvm, PM = servir(mm)
check(req(PM, "GET", "/depot/public.txt")[0] == 200, "macOS: le depot sert un fichier ordinaire")
for chemin in ("/depot/jeton", "/depot/etc/token", "/depot/trousseau/login.keychain-db", "/depot/cle"):
    code, _, corps = req(PM, "GET", chemin)
    check(code == 403 and JETON.encode() not in corps and MARQUES["cred"].encode() not in corps
          and MARQUES["cle"].encode() not in corps,
          "macOS: GET %s -> 403, aucun secret (%s)" % (chemin, code))
srvm.shutdown()

# ═══ CRITERE 6 — la decouverte : le master de la fleet, relaye par le deck ═══════════════════════

class Deck:
    """`POST /probe` : rend `master` tel que le script le donne, garde ce qu'il recoit."""

    def __init__(self):
        self.master = None
        self.code = 200
        self.recus = []
        deck = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                brut = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                deck.recus.append(json.loads(brut.decode("utf-8")))
                corps = {"ok": True, "orders": []}
                if deck.master is not None:
                    corps["master"] = deck.master
                if deck.code != 200:
                    corps = {"ok": False, "cause": "fleet_off"}
                out = json.dumps(corps).encode("utf-8")
                self.send_response(deck.code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = "http://127.0.0.1:%d" % self.srv.server_address[1]


DECK = Deck()
URL_M = "http://192.168.1.30:10090/depot/"

# le master annonce l'URL de son depot : son adresse sur la route du deck, son port — rien d'ecrit
R6 = racine("c6", deck=DECK.url)
m6 = machine(R6, port=10090)
fleet_connue(R6)
poser(m6)
s6 = sv.Superviseur(m6)
s6.cycle()
d6 = DECK.recus[-1]["description"]["master"]
check(d6.get("role") is True and d6.get("url") == "http://%s:10090/depot/" % ADRESSE
      and isinstance(d6.get("depuis_epoch"), int),
      "decouverte: la description du master porte le role et l'URL de son depot (%s)" % d6.get("url"))
m6b = machine(R6, port=10090, adresse=lambda _h, _p: "10.9.8.7")
sv.Superviseur(m6b).cycle()
check(DECK.recus[-1]["description"]["master"]["url"] == "http://10.9.8.7:10090/depot/",
      "decouverte: l'URL suit l'adresse de la machine, rien n'est ecrit en dur")

# une probe Windows (sans mDNS) apprend le master par le deck, et le dit a son agent
RW6 = racine("cw6", deck=DECK.url)
mw6 = machine(RW6, systeme="Windows", home="/Users/sg")
for chemin in (sv.CONF, sv.TOKEN):
    ecrire("/", mw6.path(chemin), open(os.path.join(RW6, chemin.lstrip("/")), "rb").read())
os.makedirs(mw6.path(sv.MASTER_DIR))
j6 = []
mw6._log = j6.append
sw6 = sv.Superviseur(mw6)
DECK.master = {"probe": "bench", "url": URL_M, "autres": []}
sw6.cycle()
dw = sv.describe(mw6)
check(sv.est_absent(dw["superviseur"]["mdns"]) and dw["master"]["fleet"].get("etat") == "connu"
      and dw["master"]["fleet"].get("probe") == "bench" and dw["master"]["fleet"].get("url") == URL_M,
      "decouverte: Windows, sans mDNS -> l'URL du depot du master, relayee par le deck (%s)"
      % dw["master"]["fleet"])
avant = os.stat(mw6.path(sv.MASTER_FLEET)).st_mtime_ns
time.sleep(0.02)
sw6.cycle()
check(os.stat(mw6.path(sv.MASTER_FLEET)).st_mtime_ns == avant and len(j6) == 2,
      "decouverte: un cycle sans changement n'ecrit rien, n'ajoute aucune ligne (%s)" % j6)
DECK.master = {"probe": None, "url": None, "autres": []}
sw6.cycle()
f = sv.lire_fleet_master(mw6)
check(f.get("etat") == "connu" and f.get("probe") is None and f.get("url") is None,
      "decouverte: sans master, la probe le sait (%s)" % f)
DECK.master = {"probe": "bench", "url": "http://evil.example/x", "autres": []}
sw6.cycle()
check(sv.lire_fleet_master(mw6).get("url") is None,
      "decouverte: une URL qui n'a pas la forme d'un depot n'est pas rangee")
DECK.code = 503
sw6.cycle()
DECK.code = 200
check(sv.lire_fleet_master(mw6).get("etat") == "inconnu",
      "decouverte: un deck qui refuse -> le master de la fleet redevient inconnu (rien de perime)")
DECK.master = None
sw6.cycle()
check(sv.lire_fleet_master(mw6).get("etat") == "inconnu",
      "decouverte: un deck qui ne relaie pas le master -> inconnu")
# l'agent le lit par son geste, sous son compte
DECK.master = {"probe": "bench", "url": URL_M, "autres": []}
sv.Superviseur(m6).cycle()
code, out, _ = geste(R6, "etat")
check(code == 0 and out.get("fleet", {}).get("url") == URL_M and out["fleet"].get("probe") == "bench",
      "decouverte: `master etat` dit a l'agent l'URL du depot du master de la fleet (%s)" % out.get("fleet"))
DECK.srv.shutdown()

# ═══ CRITERE 7 — une probe sans le role ne sert aucun depot ═══════════════════════════════════════

R7 = racine("c7")
ecrire(depot(R7), "a.txt", b"ne doit pas sortir")
m7 = machine(R7)
srv7, P7 = servir(m7)
for methode, chemin, attendu in (("GET", "/depot/", 404), ("GET", "/depot/a.txt", 404),
                                 ("PUT", "/depot/b.txt", 405)):
    code, h, corps = req(P7, methode, chemin, corps=b"x" if methode == "PUT" else None)
    check(code == attendu and b"ne doit pas sortir" not in corps and not os.path.exists(depot(R7, "b.txt")),
          "sans role: %s %s -> %s (%s)" % (methode, chemin, attendu, code))
check(req(P7, "GET", "/info")[0] == 200, "sans role: /info repond")
fleet_connue(R7)
poser(m7)
check(req(P7, "GET", "/depot/a.txt")[0] == 200, "sans role: le role pose, le depot est servi")
sv.master(m7, "leve")
check(req(P7, "GET", "/depot/a.txt")[0] == 404 and os.path.isfile(depot(R7, "a.txt")),
      "sans role: leve -> plus rien de servi aussitot, rien d'efface")
srv7.shutdown()

# ═══ CRITERE 9 — les bornes : la configuration de l'hote, un defaut, /info du master ══════════════

R9 = racine("c9")
fleet_connue(R9)
m9 = machine(R9)
poser(m9)
srv9, P9 = servir(m9)
info = jsn(req(P9, "GET", "/info")[2]).get("master", {})
check(info.get("role") is True and info.get("depot", {}).get("fichier_max_octets") == 8 << 30
      and info["depot"].get("quota_octets") == 16 << 30 and info["depot"].get("garde_disque_octets") == 1 << 30,
      "bornes: sans configuration, les defauts (8 Gio, 16 Gio, 1 Gio) annonces dans /info (%s)"
      % info.get("depot"))
bornes(R9, fichier_max_octets=1000, quota_octets=5000, garde_disque_octets=0)
d9 = sv.describe(m9)["master"]["depot"]
check(d9.get("fichier_max_octets") == 1000 and d9.get("quota_octets") == 5000
      and d9.get("garde_disque_octets") == 0 and "ecarts" not in d9,
      "bornes: la configuration de l'hote les regle (%s)" % d9)
bornes(R9, fichier_max_octets="beaucoup", quota_octets=-1)
d9 = sv.describe(m9)["master"]["depot"]
check(d9.get("fichier_max_octets") == 8 << 30 and d9.get("quota_octets") == 16 << 30
      and len(d9.get("ecarts", [])) == 2,
      "bornes: une valeur illisible garde le defaut, l'ecart nomme (%s)" % d9.get("ecarts"))
srv9.shutdown()

shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
