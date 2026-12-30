#!/usr/bin/env python3
# Le client de l'echange cote probe (`probe/bin/probe_enroll.py`), contre une DOUBLURE du deck.
#
# CE QUI EST EPINGLE :
#   · la requete part sur `POST /probe`, sans `Authorization`, le corps `{"name", "code"}` — la forme
#     que le deck lit (`console-deck_probe_enroll_test.py` la presente au vrai deck) ;
#   · le jeton et la fleet sont ranges dans le fichier, mode 0600, avec l'adresse du deck ;
#   · un champ que le client ne connait pas est recopie dans le fichier (la cle du siege, D21) ;
#   · ni le jeton ni la fleet ne paraissent sur stdout ou stderr, en succes comme en refus ;
#   · un refus du deck sort non nul, cause nommee, et n'ecrit aucun fichier ; un fichier precedent
#     n'est pas touche par un refus ;
#   · un deck muet, une reponse illisible, des arguments hors regle sortent non nul.

import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
CLIENT = os.path.join(HERE, "..", "..", "..", "probe", "bin", "probe_enroll.py")

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(CLIENT):
    print("FAIL: %s introuvable — sujet manquant" % CLIENT)
    sys.exit(1)

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

JETON = "jeton-%s" % os.urandom(10).hex()
FLEET = "fleet-%s" % os.urandom(4).hex()
CLE = "ssh-ed25519 AAAA-%s siege" % os.urandom(4).hex()
DECK = {"reponse": None, "recu": []}


class H(BaseHTTPRequestHandler):
    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get("content-length") or 0))
        DECK["recu"].append({"path": self.path, "headers": dict(self.headers), "raw": raw})
        code, corps = DECK["reponse"]
        b = corps if isinstance(corps, bytes) else json.dumps(corps).encode()
        self.send_response(code)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def log_message(self, *a):
        pass


_srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=_srv.serve_forever, daemon=True).start()
URL = "http://127.0.0.1:%d" % _srv.server_address[1]
WORK = tempfile.mkdtemp(prefix="probe-enroll-")


def client(*args):
    p = subprocess.run([sys.executable, CLIENT] + list(args), capture_output=True, text=True,
                       timeout=60)
    return p.returncode, p.stdout, p.stderr


def secret_dehors(out, err):
    return any(s in out or s in err for s in (JETON, FLEET))


# ─── CRITERE 6 — l'echange reussi : le fichier, son mode, rien sur les sorties ─────────────────
DECK["reponse"] = (200, {"ok": True, "name": "pi-bench", "fleet": FLEET, "token": JETON})
fichier = os.path.join(WORK, "etc", "lcars-probe", "enrollment.json")
rc, out, err = client("--out", fichier, URL, "pi-bench", "0427")
check(rc == 0, "echange: le client sort 0 (%s %r %r)" % (rc, out, err))
recu = DECK["recu"][-1] if DECK["recu"] else {}
check(recu.get("path") == "/probe" and "Authorization" not in recu.get("headers", {}),
      "echange: POST /probe, sans Authorization (%s)" % recu.get("path"))
check(recu and json.loads(recu["raw"]) == {"name": "pi-bench", "code": "0427"},
      "echange: le corps est {name, code} (%r)" % recu.get("raw"))
range_ = {}
if os.path.isfile(fichier):
    with open(fichier) as fh:
        range_ = json.load(fh)
check(range_ == {"name": "pi-bench", "fleet": FLEET, "token": JETON, "deck": URL},
      "fichier: le jeton, la fleet, le nom et l'adresse du deck (%s)" % sorted(range_))
mode = stat.S_IMODE(os.stat(fichier).st_mode) if os.path.exists(fichier) else None
check(mode == 0o600, "fichier: mode 0600 (%s)" % (oct(mode) if mode is not None else None))
check(not secret_dehors(out, err), "sorties: ni le jeton ni la fleet sur stdout/stderr")
check(fichier in out, "sorties: stdout dit ou le fichier est range (%r)" % out)
check(not [f for f in os.listdir(os.path.dirname(fichier)) if f.startswith(".enrollment-")],
      "fichier: aucun temporaire ne reste a cote")

# ─── CRITERE 7 — un champ inconnu est garde, et se retrouve dans le fichier ────────────────────
DECK["reponse"] = (200, {"ok": True, "name": "pi-bench", "fleet": FLEET, "token": JETON,
                         "seat_key": CLE, "plus": {"n": 1}})
rc, out, err = client("--out", fichier, URL, "pi-bench", "0427")
with open(fichier) as fh:
    range_ = json.load(fh)
check(rc == 0 and range_.get("seat_key") == CLE and range_.get("plus") == {"n": 1}
      and range_.get("token") == JETON,
      "inconnu: le client reussit et recopie les champs inconnus (%s %s)" % (rc, sorted(range_)))
check(stat.S_IMODE(os.stat(fichier).st_mode) == 0o600 and not secret_dehors(out, err),
      "inconnu: le fichier remplace reste 0600, rien sur les sorties")

# ─── Les refus : sortie non nulle, cause nommee, aucun fichier, rien de secret ─────────────────
avant = open(fichier).read()
for code_http, cause in ((409, "code_used"), (410, "code_expired"), (404, "unknown_code"),
                         (409, "code_ambiguous")):
    DECK["reponse"] = (code_http, {"ok": False, "cause": cause, "why": "phrase de %s" % cause})
    rc, out, err = client("--out", fichier, URL, "pi-bench", "0427")
    check(rc == 3 and cause in err and not secret_dehors(out, err),
          "refus: %s -> sortie 3, cause nommee (%s %r)" % (cause, rc, err))
check(open(fichier).read() == avant, "refus: le fichier d'avant n'est pas touche")
neuf = os.path.join(WORK, "neuf", "enrollment.json")
DECK["reponse"] = (409, {"ok": False, "cause": "code_used", "why": "deja servi"})
rc, out, err = client("--out", neuf, URL, "pi-bench", "0427")
check(rc == 3 and not os.path.exists(neuf), "refus: aucun fichier n'est cree")

# Une reponse reussie mais incomplete ou pour un autre nom n'est pas rangee.
for corps, quoi in (({"ok": True, "name": "pi-bench", "fleet": FLEET}, "sans jeton"),
                    ({"ok": True, "name": "autre", "fleet": FLEET, "token": JETON},
                     "pour un autre nom"),
                    (b"pas du json", "illisible")):
    DECK["reponse"] = (200, corps)
    rc, out, err = client("--out", neuf, URL, "pi-bench", "0427")
    check(rc == 4 and not os.path.exists(neuf) and not secret_dehors(out, err),
          "inattendu: une reponse %s -> sortie 4, rien range (%s %r)" % (quoi, rc, err))

# Un deck muet.
_s = socket.socket()
_s.bind(("127.0.0.1", 0))
_mort = "http://127.0.0.1:%d" % _s.getsockname()[1]
_s.close()
rc, out, err = client("--out", neuf, _mort, "pi-bench", "0427")
check(rc == 4 and "ne repond pas" in err and not os.path.exists(neuf),
      "deck muet: sortie 4, rien range (%s %r)" % (rc, err))

# Les arguments hors regle ne partent pas.
n = len(DECK["recu"])
for args, quoi in ((["--out", neuf, URL, "Pi_Bench", "0427"], "un nom hors regle"),
                   (["--out", neuf, URL, "pi-bench", "427"], "un code de 3 chiffres"),
                   (["--out", neuf, URL, "pi-bench", "04a7"], "un code non decimal"),
                   (["--out", neuf, "siege:8080", "pi-bench", "0427"], "un deck sans schema"),
                   (["--out", neuf, URL, "pi-bench"], "un argument manquant")):
    rc, out, err = client(*args)
    check(rc == 2, "usage: %s -> sortie 2 (%s)" % (quoi, rc))
check(len(DECK["recu"]) == n, "usage: rien n'est parti au deck")

_srv.shutdown()
shutil.rmtree(WORK, ignore_errors=True)
sys.exit(0 if ok else 1)
