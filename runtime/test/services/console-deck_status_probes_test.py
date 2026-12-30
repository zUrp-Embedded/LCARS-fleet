#!/usr/bin/env python3
# La page Statut du deck liste les probes de chaque fleet (`GET /api/probes` du deck d'observation).
#
# CE QUI EST EPINGLE :
#   · `/api/state` porte, sous chaque humain, `probes_status` et ses probes : nom, age du dernier
#     appel, ordres en attente, dernier resultat (le PREMIER de `results`), resume de la description ;
#   · une liste non lue ne se dit jamais « aucune probe » : `off`, `denied`, `unknown`, `deaf` de la
#     fleet passent tels quels, et une lecture ratee de `/api/probes` sur une fleet vivante a son
#     propre etat ; seule une fleet vivante sans probe dit « aucune probe » ;
#   · `/api/probes` n'est lu que si la fleet repond (comme la projection) ;
#   · le resume de la description est borne (champs scalaires de premier niveau, nombre de champs,
#     longueur par valeur, coupe dite), et il s'affiche en TEXTE : une valeur hostile ne cree aucun
#     element ;
#   · la page se reconstruit au tick quand une probe apparait ou disparait, sans rechargement ;
#   · la sante du Syncthing de chaque probe (`syncthing.sante`, le seul champ nomme de la description) :
#     sur sa ligne, hors du resume generique et de ses 8 champs, l'etat, les pairs connectes sur
#     configures, depuis quand, la raison quand l'etat n'est pas sain — dans chacun des sept etats ;
#     une sante absente, ou une description d'avant la sante, se dit NON RENDUE, jamais saine ;
#   · la reprise de Syncthing (`syncthing.sante.reprise`), sur la meme ligne : la derniere relance
#     automatique, son moment et sa cause, le compte de l'heure ; la relance differee par une mesure ;
#     la borne atteinte ; le reveil de l'agent, remis ou non — bornee, et absente d'une sante d'avant.
#
# Le deck d'observation est une DOUBLURE sur une vraie socket AF_UNIX, comme dans
# `console-deck_test.py` ; la page est EXECUTEE dans node sur un faux DOM qui retient ce qu'on lui
# pose. Sans node, le rendu n'est pas verifie, et ce fichier le dit en SKIP.

import importlib.util
import json
import os
import re
import secrets
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(DECK):
    print("FAIL: console-deck.py introuvable (%s) — sujet manquant" % DECK)
    sys.exit(1)

_spec = importlib.util.spec_from_file_location("console_deck_status_probes", DECK)
deck = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(deck)

ROOT = tempfile.mkdtemp(dir="/tmp", prefix="lcsp.")
deck.CONSOLE_SOCK_ROOT = ROOT
_cleanup = []


def serve_fleet(login, cfg):
    """
    Le deck d'observation de `login`, sur sa socket. `cfg` est lu A CHAQUE requete (deux etats
    successifs = on change `cfg`), et chaque chemin demande est note dans `cfg["seen"]`.
      pods_code      code de `/api/pods` (200 par defaut)
      probes         la liste servie par `/api/probes`
      probes_code    son code (200 par defaut)
      probes_raw     un corps brut a la place du JSON
    """
    cfg.setdefault("seen", [])

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            cfg["seen"].append(self.path)
            code, payload, raw = 200, None, None
            if self.path.startswith("/api/pods"):
                code = cfg.get("pods_code", 200)
                payload = {"pods": [], "count": 0}
            elif self.path.startswith("/api/projection"):
                payload = {"_status": "live", "total": 0}
            elif self.path.startswith("/api/probes"):
                code = cfg.get("probes_code", 200)
                raw = cfg.get("probes_raw")
                probes = cfg.get("probes") or []
                payload = {"probes": probes, "count": len(probes)}
            else:
                code, payload = 404, {"error": "deck route not found"}
            body = raw if raw is not None else json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    class S(ThreadingHTTPServer):
        address_family = socket.AF_UNIX

        def server_bind(self):
            socketserver.TCPServer.server_bind(self)
            self.server_name = "lcars"
            self.server_port = 0

    d = os.path.join(ROOT, login)
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "deck.sock")
    if os.path.exists(path):
        os.unlink(path)
    srv = S(path, H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    _cleanup.append(srv)
    return srv


def probe(name, seen_at_ms, description=None, pending=None, results=None):
    return {"name": name, "description": description if description is not None else {},
            "seen_at_ms": seen_at_ms, "expires_at_ms": seen_at_ms + 150_000,
            "pending": pending or [], "results": results or []}


NOW = 1_800_000_000_000
ALPHA = probe(
    "alpha", NOW - 37_000,
    description={"os": "debian", "cpu": 4, "gpu": False, "disks": [1, 2], "net": {"ip": "x"}},
    pending=[{"id": "a1", "verb": "status", "args": {}, "queued_at_ms": NOW - 5000,
              "delivered_at_ms": NOW - 4000},
             {"id": "a2", "verb": "stop", "args": {}, "queued_at_ms": NOW - 3000,
              "delivered_at_ms": None}],
    # Le registre empile EN TETE : `restart` est le plus recent, `start` le plus ancien.
    results=[{"id": "r2", "verb": "restart", "args": {}, "ok": False, "sortie": "boom",
              "received_at_ms": NOW - 1000},
             {"id": "r1", "verb": "start", "args": {}, "ok": True, "sortie": "",
              "received_at_ms": NOW - 9000}])

# ─── 1. LA LECTURE : `fleet_probes` ────────────────────────────────────────────────────────────
c_live = {"probes": [ALPHA]}
serve_fleet("vivante", c_live)
st, ps = deck.fleet_probes({"human": "vivante"}, now_ms=NOW)
check(st == "live" and len(ps) == 1, "une fleet qui sert ses probes -> 'live', une probe (vu: %s, %d)"
      % (st, len(ps)))
p0 = ps[0] if ps else {}
check(p0.get("name") == "alpha", "le nom traverse (vu: %r)" % p0.get("name"))
check(p0.get("seen_age_s") == 37, "l'age du dernier appel, en secondes (vu: %r)" % p0.get("seen_age_s"))
check(p0.get("pending") == 2,
      "les ordres en attente comptent aussi le livre sans resultat (vu: %r)" % p0.get("pending"))
check(p0.get("last") == {"verb": "restart", "ok": False},
      "le dernier resultat est le PREMIER de `results` (vu: %r)" % (p0.get("last"),))
check([f["key"] for f in p0.get("summary", {}).get("fields", [])] == ["cpu", "gpu", "os"]
      and p0["summary"].get("hidden") == 2,
      "le resume ne garde que les scalaires de premier niveau, et compte le reste (vu: %r)"
      % (p0.get("summary"),))
check({f["key"]: f["value"] for f in p0["summary"]["fields"]} == {"cpu": "4", "gpu": "false",
                                                                  "os": "debian"},
      "chaque valeur est rendue en texte (vu: %r)" % (p0["summary"]["fields"],))
check("description" not in p0, "la description entiere ne voyage pas jusqu'a la page")

c_empty = {"probes": []}
serve_fleet("calme", c_empty)
check(deck.fleet_probes({"human": "calme"}) == ("live", []),
      "une fleet vivante sans probe -> ('live', [])")

# Les lectures ratees d'une fleet vivante : aucune n'est une liste vide qui dirait « aucune probe ».
for login, cfg, want, why in (
        ("avant", {"probes_code": 404}, "unsupported", "un runtime d'avant les probes (404)"),
        ("panne", {"probes_code": 500}, "deaf", "une reponse 500"),
        ("bruit", {"probes_raw": b"<html>pas du json"}, "deaf", "un corps illisible"),
        ("autre", {"probes_raw": b'{"pods": []}'}, "deaf", "un corps sans liste `probes`"),
        ("liste", {"probes_raw": b'{"probes": {"a": 1}}'}, "deaf", "`probes` qui n'est pas une liste")):
    serve_fleet(login, cfg)
    got = deck.fleet_probes({"human": login})
    check(got == (want, []), "%s -> %r (vu: %r)" % (why, want, got))

# ─── 2. `state()` : LES ETATS DE LA FLEET, ET LE COUT D'UNE FLEET QUI NE REPOND PAS ────────────
_reads = []
_real_unix_get = deck.unix_get


def _spy_unix_get(sock_path, path, timeout=2):
    _reads.append((sock_path, path))
    return _real_unix_get(sock_path, path, timeout=timeout)


deck.unix_get = _spy_unix_get


def state_of(login):
    _reads.clear()
    s = deck.state(only=login, people=[{"human": login, "uid": 1001, "home": "/nonexistent",
                                         "ports": {}}])
    h = s["humans"][0]
    probe_reads = [r for r in _reads if r[1] == "/api/probes"]
    return h, probe_reads


h, reads = state_of("vivante")
check(h["probes_status"] == "live" and [p["name"] for p in h["probes"]] == ["alpha"],
      "state() porte les probes d'une fleet vivante (vu: %s, %r)" % (h["probes_status"], h["probes"]))
check(len(reads) == 1, "et lit `/api/probes` une fois (vu: %d)" % len(reads))
for k in ("fleet", "fleet_status", "projection_status", "projection", "claude", "pods", "usage"):
    check(k in h, "le champ existant `%s` reste dans state()" % k)

h, reads = state_of("calme")
check(h["probes_status"] == "live" and h["probes"] == [],
      "fleet vivante sans probe : 'live' et liste vide — la seule qui dira « aucune probe »")

# off : pas de socket.
h, reads = state_of("eteinte")
check(h["fleet_status"] == "off" and h["probes_status"] == "off" and h["probes"] == [],
      "fleet eteinte -> probes_status 'off' (vu: %s / %s)" % (h["fleet_status"], h["probes_status"]))
check(reads == [], "fleet eteinte : AUCUNE lecture de /api/probes (vu: %r)" % reads)

# denied : la socket ecoute, le repertoire est ferme.
c_denied = {"probes": [ALPHA]}
serve_fleet("interdite", c_denied)
_dn = os.path.join(ROOT, "interdite")
os.chmod(_dn, 0o000)
try:
    h, reads = state_of("interdite")
finally:
    os.chmod(_dn, 0o755)
check(h["fleet_status"] == "denied" and h["probes_status"] == "denied" and h["probes"] == [],
      "acces refuse -> probes_status 'denied' (vu: %s / %s)" % (h["fleet_status"], h["probes_status"]))
check(reads == [] and "/api/probes" not in c_denied["seen"],
      "acces refuse : aucune lecture de /api/probes")

# unknown : la socket accepte et se tait.
_dm = os.path.join(ROOT, "muette")
os.makedirs(_dm, exist_ok=True)
_silent = socket.socket(socket.AF_UNIX)
_silent.bind(os.path.join(_dm, "deck.sock"))
_silent.listen(4)
_held = []
threading.Thread(target=lambda: _held.append(_silent.accept()), daemon=True).start()
h, reads = state_of("muette")
check(h["fleet_status"] == "unknown" and h["probes_status"] == "unknown" and h["probes"] == [],
      "deck muet -> probes_status 'unknown' (vu: %s / %s)" % (h["fleet_status"], h["probes_status"]))
check(reads == [], "deck muet : aucune lecture de /api/probes")
_silent.close()

# deaf : la socket repond autre chose que ce qu'on attend.
c_deaf = {"pods_code": 500, "probes": [ALPHA]}
serve_fleet("sourde", c_deaf)
h, reads = state_of("sourde")
check(h["fleet_status"] == "deaf" and h["probes_status"] == "deaf" and h["probes"] == [],
      "deck illisible -> probes_status 'deaf' (vu: %s / %s)" % (h["fleet_status"], h["probes_status"]))
check(reads == [] and "/api/probes" not in c_deaf["seen"],
      "deck illisible : aucune lecture de /api/probes (vu: %r)" % c_deaf["seen"])

# Lecture ratee sur une fleet vivante : son etat a elle, pas « aucune probe ».
h, _ = state_of("avant")
check(h["fleet_status"] == "live" and h["probes_status"] == "unsupported",
      "fleet vivante, /api/probes en 404 -> 'unsupported' (vu: %s)" % h["probes_status"])

deck.unix_get = _real_unix_get

# ─── 3. LE RESUME EST BORNE ─────────────────────────────────────────────────────────────────────
big = {"k%03d" % i: "v%d" % i for i in range(200)}
big["aaa"] = "x" * 10240
sm = deck.probe_summary(big)
check(len(sm["fields"]) == deck.PROBE_SUMMARY_FIELDS,
      "200 champs -> %d montres (vu: %d)" % (deck.PROBE_SUMMARY_FIELDS, len(sm["fields"])))
check(sm["hidden"] == 201 - deck.PROBE_SUMMARY_FIELDS,
      "et le reste est COMPTE (vu: %r)" % sm["hidden"])
_long = [f for f in sm["fields"] if f["key"] == "aaa"]
check(_long and len(_long[0]["value"]) == deck.PROBE_SUMMARY_VALUE and _long[0]["cut"] == 10240,
      "une valeur de 10 Kio est coupee a %d car., et la coupe porte la longueur d'origine (vu: %r)"
      % (deck.PROBE_SUMMARY_VALUE, (_long[0]["cut"] if _long else None)))
check(all(f["cut"] is None for f in sm["fields"] if f["key"] != "aaa"),
      "une valeur courte n'est pas marquee coupee")
_keys = deck.probe_summary({"k" * 5000: "v"})
check(len(_keys["fields"][0]["key"]) == deck.PROBE_SUMMARY_KEY, "une cle demesuree est bornee aussi")

# 64 Kio de description : la vue d'une probe reste petite.
huge = {"f%05d" % i: "y" * 60 for i in range(1000)}
huge["z"] = "w" * 64000
_view = deck.probe_view(probe("lourde", NOW, description=huge), NOW)
_size = len(json.dumps(_view))
check(len(json.dumps(huge)) > 64 * 1024 and _size < 4096,
      "une description de plus de 64 Kio donne une vue de %d octets" % _size)
check(deck.probe_summary("pas un objet") == {"fields": [], "hidden": 0}
      and deck.probe_summary(None) == {"fields": [], "hidden": 0},
      "une description qui n'est pas un objet ne fabrique aucun champ")

# ─── 3 bis. LA SANTE DE SYNCTHING : UN CHAMP NOMME, HORS DU RESUME ─────────────────────────────────
# La description que le superviseur de la probe envoie (`_syncthing`, `_sante`) : `syncthing.appareil`
# et `syncthing.sante`, dans chacun de ses etats.
APP = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
DEPUIS = "2026-12-09T03:12:00+0100"
SANTES = {
    "sain": {"etat": "sain", "depuis": DEPUIS, "mesure": DEPUIS, "pairs": {"connectes": 2, "configures": 3}},
    "muet": {"etat": "muet", "depuis": DEPUIS, "mesure": DEPUIS, "pairs": {"configures": 3},
             "raison": "l'API de Syncthing ne répond pas (timed out)"},
    "sans_dossier": {"etat": "sans_dossier", "depuis": DEPUIS, "pairs": {"connectes": 0, "configures": 0},
                     "raison": "le deck n'a pas encore donné l'ID du dossier de la fleet"},
    "disque": {"etat": "disque", "depuis": DEPUIS, "pairs": {"connectes": 1, "configures": 3},
               "raison": "Syncthing arrête le dossier faute de place : insufficient space",
               "disque": {"libre": 1024, "seuil": "1 %", "arret": True}},
    "erreur": {"etat": "erreur", "depuis": DEPUIS, "pairs": {"connectes": 3, "configures": 3},
               "raison": "dossier idle, 11 erreur(s) : d : delete dir: directory not empty",
               "erreurs": {"nombre": 11, "messages": ["d : delete dir: directory not empty"]}},
    "aucun_pair": {"etat": "aucun_pair", "depuis": DEPUIS, "pairs": {"connectes": 0, "configures": 3},
                   "raison": "aucun des 3 pair(s) configuré(s) n'est connecté"},
    "sans_progres": {"etat": "sans_progres", "depuis": DEPUIS, "pairs": {"connectes": 1, "configures": 3},
                     "raison": "4 élément(s) à tirer (9 octets), un pair connecté les a, et rien n'avance"},
}
# beaucoup de champs simples, pour que le resume generique en cache : la sante n'en depend pas
PLEINE = {"f%02d" % i: "v" for i in range(20)}
for etat, sante in SANTES.items():
    v = deck.probe_view(probe("p-" + etat.replace("_", "-"), NOW,
                              description=dict(PLEINE, syncthing={"appareil": APP, "sante": sante})), NOW)
    sy = v["syncthing"]
    want = {"rendue": True, "etat": etat, "connectes": sante["pairs"].get("connectes"),
            "configures": sante["pairs"]["configures"], "depuis": DEPUIS,
            "raison": None if etat == "sain" else sante["raison"], "reprise": None}
    check(sy == want, "sante %s : l'etat, les pairs connectes sur configures, depuis, la raison (vu: %r)" % (etat, sy))
    check(v["summary"]["hidden"] > 0 and len(v["summary"]["fields"]) == deck.PROBE_SUMMARY_FIELDS,
          "sante %s : la vue la porte meme quand le resume generique cache des champs" % etat)
NON_RENDUES = {
    "sans syncthing (superviseur d'avant Syncthing)": dict(PLEINE),
    "syncthing absent (pas d'appareil ecrit)": {"syncthing": {"absent": "appareil.json absent ou illisible"}},
    "sans sante (superviseur d'avant la sante)": {"syncthing": {"appareil": APP, "version": "v2.1.7"}},
    "sante absente (aucune mesure)": {"syncthing": {"appareil": APP, "sante": {"absent": "sante.json absent"}}},
    "sante sans etat": {"syncthing": {"appareil": APP, "sante": {"depuis": DEPUIS}}},
    "description qui n'est pas un objet": "texte",
}
for why, desc in NON_RENDUES.items():
    sy = deck.probe_syncthing(desc)
    check(sy.get("rendue") is False and sy.get("raison") and "etat" not in sy,
          "%s : la sante est dite non rendue, avec sa raison — jamais saine (vu: %r)" % (why, sy))
check("appareil.json absent" in deck.probe_syncthing(NON_RENDUES["syncthing absent (pas d'appareil ecrit)"])["raison"]
      and "sante.json absent" in deck.probe_syncthing(NON_RENDUES["sante absente (aucune mesure)"])["raison"],
      "une sante absente dit la raison que le superviseur donne")
_big = deck.probe_syncthing({"syncthing": {"sante": {"etat": "e" * 5000, "depuis": "d" * 5000, "raison": "r" * 90000,
                                                     "pairs": {"connectes": -1, "configures": "3"}}}})
check(len(json.dumps(_big)) < 700 and _big["connectes"] is None and _big["configures"] is None,
      "une sante demesuree est bornee, et un compte qui n'est pas un entier n'est pas montre (vu: %d octets)"
      % len(json.dumps(_big)))

# la reprise : `sante.reprise` du superviseur (`_reprise`), telle que la vue la porte
REPRISES = {
    "relancee": {"etat": "erreur", "depuis": DEPUIS, "pairs": {"connectes": 1, "configures": 1},
                 "raison": "dossier error, 1 erreur(s) : folder marker missing",
                 "reprise": {"relance": {"moment": "2026-12-09T03:17:00+0100", "cause": "erreur depuis 5 min — x"},
                             "relances_heure": 2, "relances_max": 3, "differee": False, "borne": False,
                             "reveil_demande": None, "reveil": None, "secours": None}},
    "differee": {"etat": "erreur", "depuis": DEPUIS, "pairs": {"connectes": 1, "configures": 1}, "raison": "x",
                 "reprise": {"relance": None, "relances_heure": 0, "relances_max": 3, "differee": True,
                             "borne": False, "reveil_demande": None, "reveil": None, "secours": None}},
    "bornee": {"etat": "aucun_pair", "depuis": DEPUIS, "pairs": {"connectes": 0, "configures": 1}, "raison": "x",
               "reprise": {"relance": {"moment": "2026-12-09T03:40:00+0100", "cause": "aucun_pair depuis 0 s — x"},
                           "relances_heure": 3, "relances_max": 3, "differee": False, "borne": True,
                           "reveil_demande": {"moment": "2026-12-09T03:50:00+0100", "motif": "borne atteinte"},
                           "reveil": {"genre": "incident", "moment": "2026-12-09T03:50:20+0100", "motif": "borne",
                                      "remis": False}}},
    "retablie": {"etat": "sain", "depuis": DEPUIS, "pairs": {"connectes": 1, "configures": 1},
                 "reprise": {"relance": None, "relances_heure": 0, "relances_max": 3, "differee": False,
                             "borne": False, "reveil_demande": None,
                             "reveil": {"genre": "retabli", "moment": "2026-12-09T04:00:00+0100", "motif": "sain",
                                        "remis": True}}},
}
_rv = {k: deck.probe_syncthing({"syncthing": {"appareil": APP, "sante": v}})["reprise"] for k, v in REPRISES.items()}
check(_rv["relancee"] == {"relance": {"moment": "2026-12-09T03:17:00+0100", "cause": "erreur depuis 5 min — x"},
                          "relances_heure": 2, "relances_max": 3, "differee": False, "borne": False, "reveil": None},
      "reprise : la derniere relance automatique, son moment, sa cause, et le compte de l'heure (vu: %r)" % _rv["relancee"])
check(_rv["differee"]["differee"] is True and _rv["differee"]["relance"] is None,
      "reprise : la relance differee par une mesure (vu: %r)" % _rv["differee"])
check(_rv["bornee"]["borne"] is True and _rv["bornee"]["reveil"] == {"genre": "incident",
                                                                     "moment": "2026-12-09T03:50:20+0100", "remis": False},
      "reprise : la borne atteinte, et le reveil de l'agent, pas encore remis (vu: %r)" % _rv["bornee"])
check(_rv["retablie"]["reveil"] == {"genre": "retabli", "moment": "2026-12-09T04:00:00+0100", "remis": True},
      "reprise : le reveil « retabli », remis (vu: %r)" % _rv["retablie"])
_bigr = deck.probe_syncthing({"syncthing": {"sante": {"etat": "erreur", "reprise": {
    "relance": {"moment": "m" * 5000, "cause": "c" * 90000}, "relances_heure": "3", "relances_max": True,
    "differee": "oui", "borne": 1, "reveil": {"genre": "<script>", "moment": "m" * 9000, "remis": "oui"}}}}})["reprise"]
check(len(json.dumps(_bigr)) < 600 and _bigr["relances_heure"] is None and _bigr["relances_max"] is None
      and _bigr["differee"] is False and _bigr["borne"] is False and _bigr["reveil"]["genre"] == "incident"
      and _bigr["reveil"]["remis"] is False,
      "reprise : demesuree, elle est bornee, et ce qui n'a pas sa forme n'est pas montre (vu: %d octets)"
      % len(json.dumps(_bigr)))

# ─── 4. `/api/state`, PAR LA ROUTE ──────────────────────────────────────────────────────────────
# La porte complete : un client OAuth2 pose, une session, un humain servi. La forge n'est pas
# appelee : `/api/state` ne lit que la session.
_cfg_dir = tempfile.mkdtemp(prefix="lcsp-oidc.")
_cfg = os.path.join(_cfg_dir, "client.json")
with open(_cfg, "w") as fh:
    json.dump({"client_id": "c", "client_secret": "s", "public_url": "http://forge.invalid"}, fh)
deck.OIDC_CONFIG = _cfg
deck.humans = lambda: [{"human": "vivante", "uid": 1001, "home": "/nonexistent", "ports": {}}]
_sid = secrets.token_urlsafe(16)
deck._sessions[_sid] = {"login": "vivante", "groups": [], "admin": False, "csrf": "c",
                        "exp": time.time() + 3600}
_dsrv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=_dsrv.serve_forever, daemon=True).start()
_cleanup.append(_dsrv)
c_live["probes"] = [dict(ALPHA, seen_at_ms=int(time.time() * 1000) - 37_000)]
_req = urllib.request.Request("http://127.0.0.1:%d/api/state" % _dsrv.server_address[1])
_req.add_header("Cookie", "%s=%s" % (deck.SESSION_COOKIE, _sid))
try:
    with urllib.request.urlopen(_req, timeout=10) as r:
        _api = json.loads(r.read())
except urllib.error.URLError as e:
    _api = {"error": str(e)}
_h = (_api.get("humans") or [{}])[0]
_p = (_h.get("probes") or [{}])[0]
check(_h.get("probes_status") == "live" and _p.get("name") == "alpha",
      "/api/state rend les probes de l'humain (vu: %r)" % (_h.get("probes_status"),))
check(_p.get("seen_age_s") in (36, 37, 38) and _p.get("pending") == 2
      and _p.get("last") == {"verb": "restart", "ok": False}
      and [f["key"] for f in (_p.get("summary") or {}).get("fields", [])] == ["cpu", "gpu", "os"],
      "/api/state rend age, ordres en attente, dernier resultat, resume (vu: %r)" % (_p,))

# ─── 5. LA PAGE, EXECUTEE ───────────────────────────────────────────────────────────────────────
_src = open(DECK, encoding="utf-8").read()
_page = re.search(r'PAGE = r"""(.*?)"""', _src, re.S)
check(_page is not None, "la page du deck est trouvable dans le source")
try:
    _page.group(1) % {"host": "h", "who": "w", "csrf": "c"}
    _renders = True
except Exception:  # noqa: BLE001
    _renders = False
check(_renders, "la page authentifiee se rend (aucun pour-cent nu ajoute)")
_js = "\n".join(re.findall(r"<script>(.*?)</script>", _page.group(1), re.S)).replace("%%", "%")

HOSTILE = "<img src=x onerror=alert(1)>"
HOSTILE_KEY = "<script>alert(2)</script>"

_harness = r"""
const created = [];
const htmlWrites = [];
const mk = (tag) => {
  const e = { tag, dataset: {}, style: {}, hidden: false, kids: [], className: '', _text: '', _html: '',
    classList: { toggle() {}, add() {}, remove() {} },
    querySelectorAll: () => [], addEventListener() {}, focus() {}, remove() {}, removeChild() {},
    appendChild(c) { e.kids.push(c); return c; } };
  Object.defineProperty(e, 'textContent', { get() { return e._text; },
    set(v) { e._text = String(v); e.kids = []; } });
  Object.defineProperty(e, 'innerHTML', { get() { return e._html; },
    set(v) { e._html = String(v); if (v) htmlWrites.push(String(v)); e.kids = []; } });
  return e;
};
const byId = {};
globalThis.document = {
  getElementById: (id) => (byId[id] ||= mk('#' + id)),
  createElement: (t) => { created.push(String(t).toLowerCase()); return mk(String(t).toLowerCase()); },
  createTextNode: (t) => ({ nodeValue: String(t) }),
  querySelectorAll: () => [], title: '', execCommand: () => true };
document.getElementById('who')._text = 'zoe';
globalThis.window = globalThis;
globalThis.location = { protocol: 'http:', host: 'container:20999', reload() { throw new Error('reload'); } };
globalThis.CSS = { escape: (s) => s };
globalThis.ResizeObserver = class { observe() {} disconnect() {} };
globalThis.addEventListener = () => {};
globalThis.setInterval = () => 0;
let nextState = null;
globalThis.fetch = () => (nextState === null ? new Promise(() => {})
  : Promise.resolve({ ok: true, json: async () => nextState }));
globalThis.WebSocket = class { constructor() { this.readyState = 1; } send() {} close() {} };
globalThis.WebSocket.OPEN = 1;
globalThis.Terminal = class { constructor() { this.cols = 80; this.rows = 24; }
  loadAddon() {} open() {} focus() {} dispose() {} write() {} onData() {} onResize() {}
  onSelectionChange() {} getSelection() { return ''; } };
globalThis.FitAddon = { FitAddon: class { activate() {} fit() {} dispose() {} } };

__PAGE__

let builds = 0;
const realBuild = build;
build = (s) => { builds++; return realBuild(s); };

const texts = (n) => {
  if (!n) return [];
  if (n.nodeValue !== undefined) return [n.nodeValue];
  return [n._text, n._html].filter(Boolean).concat(...(n.kids || []).map(texts));
};
const rowsOf = (n) => {
  const out = [];
  const walk = (x) => { if (!x || !x.kids) return;
    if (x.tag === 'tr') out.push(x.kids.map((c) => c._text || c._html)); else x.kids.forEach(walk); };
  walk(n);
  return out;
};
const H = (extra) => Object.assign({ human: 'zoe', uid: 1001, fleet: true, fleet_status: 'live',
  claude: 'present', pods: [], projection_status: 'live', projection: {}, usage: null,
  probes_status: 'live', probes: [] }, extra);
const S = (humans) => ({ hostname: 'c', admin: false, humans, deposit: { max_bytes: 1 } });
const P = (name, age, summary, syncthing) => ({ name, seen_age_s: age, pending: 2, results: 2,
  last: { verb: 'restart', ok: false }, summary: summary || { fields: [], hidden: 0 }, syncthing });
const out = {};

// 1 + 4 : une fleet vivante, deux probes, dont une a la description hostile.
created.length = 0; htmlWrites.length = 0;
const hostile = { fields: [{ key: 'os', value: 'debian', cut: null },
                           { key: 'note', value: __HOSTILE__, cut: null },
                           { key: __HOSTILE_KEY__, value: 'x', cut: null }], hidden: 2 };
const sp = statusPanel(S([H({ probes: [P('alpha', 37, hostile), P('beta', 9000, null)] })]));
out.rows = rowsOf(sp);
out.created = [...new Set(created)].sort();
out.htmlWrites = htmlWrites.slice();
out.texts = texts(sp);

// 3 : les etats, un par un.
out.labels = {};
for (const st of ['live', 'off', 'denied', 'unknown', 'deaf', 'unsupported']) {
  const r = rowsOf(statusPanel(S([H({ fleet_status: st === 'unsupported' ? 'live' : st,
                                     probes_status: st, probes: [] })])));
  out.labels[st] = r.filter((x) => /probes$/.test(x[0] || '')).map((x) => x[1]);
}
// Un etat non vivant ne montre aucune ligne de probe, meme si une liste trainait.
out.offRows = rowsOf(statusPanel(S([H({ fleet_status: 'off', probes_status: 'off',
                                        probes: [P('fantome', 1, null)] })])));

// 5 : le rendu d'un resume borne (le serveur l'a coupe ; la page dit la coupe et le reste).
const cut = { fields: [{ key: 'aaa', value: 'x'.repeat(120), cut: 10240 }], hidden: 193 };
out.cutRows = rowsOf(statusPanel(S([H({ probes: [P('lourde', 1, cut)] })])));

// La sante de Syncthing, une probe par etat, et des probes dont la sante n'est pas rendue.
out.syncRows = rowsOf(statusPanel(S([H({ probes: __SYNC__.map(([n, v]) => P(n, 1, null, v)) })])));

// 2 : deux etats successifs, par `tick`, et la page reconstruite au second.
(async () => {
  try {
    nextState = S([H({ probes: [P('alpha', 10, null)] })]);
    await tick();
    out.b1 = builds;
    out.p1 = texts(document.getElementById('panel'));
    nextState = S([H({ probes: [P('beta', 10, null)] })]);
    await tick();
    out.b2 = builds;
    out.p2 = texts(document.getElementById('panel'));
    // Meme liste, l'age seul bouge : pas de reconstruction du rail, mais l'age affiche suit.
    nextState = S([H({ probes: [P('beta', 70, null)] })]);
    await tick();
    out.b3 = builds;
    out.p3 = texts(document.getElementById('panel'));
    // Une probe qui disparait : la page la retire.
    nextState = S([H({ probes: [] })]);
    await tick();
    out.b4 = builds;
    out.p4 = texts(document.getElementById('panel'));
  } catch (e) { out.err = String(e && e.stack || e); }
  console.log(JSON.stringify(out));
})();
"""

if shutil.which("node"):
    _dir = tempfile.mkdtemp(prefix="lcsp-js.")
    _drive = os.path.join(_dir, "drive.js")
    with open(_drive, "w", encoding="utf-8") as fh:
        _sync = [["p-" + e.replace("_", "-"), deck.probe_syncthing({"syncthing": {"sante": v}})]
                 for e, v in SANTES.items()]
        _sync += [["nr-%d" % i, deck.probe_syncthing(d)] for i, d in enumerate(NON_RENDUES.values())]
        _sync += [["sans-vue", None]]
        _sync += [["r-" + k, deck.probe_syncthing({"syncthing": {"sante": v}})] for k, v in REPRISES.items()]
        fh.write(_harness.replace("__SYNC__", json.dumps(_sync)).replace("__HOSTILE__", json.dumps(HOSTILE))
                 .replace("__HOSTILE_KEY__", json.dumps(HOSTILE_KEY))
                 .replace("__PAGE__", _js))
    _r = subprocess.run(["node", _drive], capture_output=True, text=True)
    check(_r.returncode == 0, "la page s'execute dans node : %s"
          % (_r.stderr.strip().splitlines() or [""])[-1])
    try:
        _o = json.loads(_r.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        _o = {"err": "aucune sortie : %r" % _r.stdout[-300:]}
    check("err" not in _o, "le pilote de la page n'a pas leve : %s" % _o.get("err", ""))
    rows = _o.get("rows", [])
    by_head = {(r[0] or "").strip(): r[1] for r in rows if r}
    check(by_head.get("probes") == "2 probe(s)",
          "sous l'humain, la ligne des probes dit leur nombre (vu: %r)" % by_head.get("probes"))
    _alpha = by_head.get("probe alpha") or ""
    check("il y a 37 s" in _alpha and "2 ordre(s) en attente" in _alpha
          and "restart" in _alpha and "ECHEC" in _alpha,
          "la ligne d'une probe : age, ordres en attente, dernier resultat (verbe, ok) (vu: %r)" % _alpha)
    check("il y a 2 h" in (by_head.get("probe beta") or ""),
          "un age long se dit en heures (vu: %r)" % by_head.get("probe beta"))
    _heads = [(r[0] or "").strip() for r in rows]
    _at = lambda k: _heads.index(k) if k in _heads else -1  # noqa: E731
    check(-1 < _at("humain zoe (uid 1001)") < _at("probe alpha") < _at("probe beta"),
          "les probes s'affichent sous leur humain (vu: %r)" % _heads)
    _descs = [r[1] for r in rows if (r[0] or "").strip() == "description"]
    check(len(_descs) == 2 and "os : debian" in _descs[0] and "2 champ(s) non montre(s)" in _descs[0],
          "la description est resumee, et ce qui n'est pas montre est compte (vu: %r)" % _descs)

    # 4 — la description hostile est du TEXTE.
    check(bool(_descs) and HOSTILE in _descs[0] and HOSTILE_KEY in _descs[0],
          "la valeur et la cle hostiles s'affichent telles quelles, en texte")
    check(not any(t in _o.get("created", []) for t in ("img", "script", "iframe", "a", "button",
                                                         "input", "form")),
          "la page n'a cree aucun element issu de la description, ni aucun geste (vu: %r)"
          % _o.get("created"))
    check(not any("<img" in w or "<script" in w or "alert(" in w for w in _o.get("htmlWrites", [])),
          "aucune ecriture HTML ne porte la valeur hostile (vu: %r)"
          % [w[:60] for w in _o.get("htmlWrites", [])])

    # 3 — chaque etat a sa phrase, et seule une fleet vivante dit « aucune probe ».
    labels = {k: (v or [None])[0] for k, v in _o.get("labels", {}).items()}
    check(labels.get("live") == "aucune probe",
          "fleet vivante sans probe -> « aucune probe » (vu: %r)" % labels.get("live"))
    _others = [labels.get(k) for k in ("off", "denied", "unknown", "deaf", "unsupported")]
    check(all(x and "aucune" not in x for x in _others),
          "aucun etat non vivant ne dit « aucune probe » (vu: %r)" % _others)
    check(len(set(_others)) == 5, "et chacun a sa phrase, distincte des autres (vu: %r)" % _others)
    check("eteinte" in (labels.get("off") or "") and "refuse" in (labels.get("denied") or "")
          and "MESUREE" in (labels.get("unknown") or "") and "ILLISIBLE" in (labels.get("deaf") or ""),
          "off / denied / unknown / deaf se disent pour ce qu'ils sont (vu: %r)" % labels)
    check(not any("fantome" in (r[0] or "") for r in _o.get("offRows", [])),
          "une fleet eteinte ne montre aucune ligne de probe")

    # la sante de Syncthing, sur sa ligne
    _srows = _o.get("syncRows", [])
    _heads = [(r[0] or "").strip() for r in _srows]
    _sline = {}
    for _i, _h in enumerate(_heads):
        if _h.startswith("probe "):
            _sline[_h[6:]] = next((r[1] for r in _srows[_i + 1:] if (r[0] or "").strip() == "syncthing"), None)
    for _e, _v in SANTES.items():
        _l = _sline.get("p-" + _e.replace("_", "-")) or ""
        _conn = "%s/%d pair(s) connecte(s)" % (_v["pairs"].get("connectes", "?"), _v["pairs"]["configures"])
        check(_l.startswith("sain — " if _e == "sain" else _e.upper() + " — ") and _conn in _l
              and "depuis " + DEPUIS in _l and (_e == "sain" or _v["raison"] in _l),
              "la page : %s — l'etat, %s, depuis quand%s (vu: %r)"
              % (_e, _conn, "" if _e == "sain" else ", la raison", _l))
    check("raison" not in (_sline.get("p-sain") or "x") and (_sline.get("p-sain") or "").count(" — ") == 2,
          "la page : une probe saine ne porte pas de raison (vu: %r)" % _sline.get("p-sain"))
    _nr = [_sline.get("nr-%d" % i) or "" for i in range(len(NON_RENDUES))] + [_sline.get("sans-vue") or ""]
    check(all(_l.startswith("sante NON RENDUE — ") and "sain —" not in _l for _l in _nr),
          "la page : une sante non rendue (6 formes, et une vue sans sante) se dit NON RENDUE, jamais saine (vu: %r)"
          % _nr)
    check(_heads.index("syncthing") == _heads.index("probe p-sain") + 1 if "syncthing" in _heads else False,
          "la page : la ligne syncthing suit la ligne de sa probe")
    # la reprise, sur la meme ligne
    _r = {k: _sline.get("r-" + k) or "" for k in REPRISES}
    check("relance auto 2026-12-09T03:17:00+0100 (erreur depuis 5 min — x), 2/3 sur l'heure" in _r["relancee"]
          and "differee" not in _r["relancee"] and "BORNE" not in _r["relancee"] and "reveille" not in _r["relancee"],
          "la page : la derniere relance automatique, son moment, sa cause, 2/3 sur l'heure (vu: %r)" % _r["relancee"])
    check(_r["differee"].endswith(" — relance differee : mesure en cours") and "relance auto" not in _r["differee"],
          "la page : la relance differee par une mesure (vu: %r)" % _r["differee"])
    check("BORNE ATTEINTE : 3 relances sur l'heure, plus aucune" in _r["bornee"]
          and _r["bornee"].endswith(" — agent reveille 2026-12-09T03:50:20+0100 (pas encore remis)"),
          "la page : la borne atteinte, et l'agent reveille, pas encore remis (vu: %r)" % _r["bornee"])
    check(_r["retablie"].startswith("sain — ")
          and _r["retablie"].endswith(" — agent informe du retablissement 2026-12-09T04:00:00+0100"),
          "la page : le reveil « retabli », remis (vu: %r)" % _r["retablie"])

    # 5 — la coupe se voit.
    _cut = [r[1] for r in _o.get("cutRows", []) if (r[0] or "").strip() == "description"]
    check(_cut and "coupe, 10240 car." in _cut[0] and "193 champ(s) non montre(s)" in _cut[0]
          and len(_cut[0]) < 400,
          "une valeur coupee est dite coupee, et le reste compte (vu: %r)" % (_cut[:1],))

    # 2 — sans rechargement.
    _p1, _p2, _p3, _p4 = (" ".join(_o.get(k) or []) for k in ("p1", "p2", "p3", "p4"))
    check(_o.get("b1") == 1 and "probe alpha" in _p1,
          "premier tick : la page montre alpha (builds %r)" % _o.get("b1"))
    check(_o.get("b2") == 2 and "probe beta" in _p2 and "probe alpha" not in _p2,
          "second tick, alpha partie et beta arrivee : la page est RECONSTRUITE (builds %r)"
          % _o.get("b2"))
    check(_o.get("b3") == 2 and "il y a 70 s" in _p3,
          "l'age seul bouge : pas de reconstruction, mais la page Statut montre le nouvel age "
          "(builds %r)" % _o.get("b3"))
    check(_o.get("b4") == 3 and "probe beta" not in _p4 and "aucune probe" in _p4,
          "la derniere probe disparait : la page la retire au tick (builds %r)" % _o.get("b4"))
else:
    print("SKIP: node absent — le rendu des probes sur la page Statut N'A PAS ete execute")

for _s in _cleanup:
    _s.shutdown()
    _s.server_close()
shutil.rmtree(ROOT, ignore_errors=True)
shutil.rmtree(_cfg_dir, ignore_errors=True)

sys.exit(0 if ok else 1)
