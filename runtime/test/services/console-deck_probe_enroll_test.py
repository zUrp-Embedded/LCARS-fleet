#!/usr/bin/env python3
# L'enregistrement d'une probe par code sur la route `POST /probe` du deck : l'echange d'un code
# contre le jeton `probe-<nom>` et la fleet, relaye aux runtimes par leur porte `probe.sock`.
#
# CE QUI EST EPINGLE :
#   · sans `Authorization`, un corps `{"name", "code"}` est un echange : le deck demande a chaque
#     fleet servie si elle tient le code, l'echange dans la seule qui le tient, et rend
#     `{"ok": true, "name", "fleet", "token"}` — le jeton que CETTE fleet a forge pour ce nom, et
#     son login ;
#   · un code deja echange, expire, inconnu est refuse avec sa cause, et rien n'est forge ;
#   · deux fleets : chacune resout ses codes ; un code tenu par les deux au meme moment est refuse
#     `code_ambiguous`, annule dans les deux, rien n'est forge, et il reste refuse ensuite ;
#   · une fleet eteinte ne bloque pas l'echange ; une fleet muette empeche de dire « inconnu » ;
#   · les requetes aux runtimes ont la forme que la vraie porte lit
#     (`test/fixtures/probe_door/enroll.json`, que `test/fleet/probe/door_test.exs` lui envoie) ;
#   · sans code, l'appel sans jeton reste refuse `no_token`, et rien ne part ;
#   · ni le jeton ni le code ne paraissent dans le journal du deck ;
#   · la cle PUBLIQUE du siege de la fleet (`seat_key`, D21) part avec le jeton, telle que `console.sh`
#     la publie a cote du deck de l'humain ; le client de la probe la range dans `enrollment.json` ;
#     une fleet sans cle publiee s'enregistre sans elle ; un fichier qui n'est pas une ligne de cle
#     publique — une cle privee posee la — n'est rendu ni cite nulle part, reponse ou journal.
#
# Les runtimes sont des DOUBLURES de `Fleet.Probe.Door` (routes `/enroll/*`) sur de vraies sockets
# AF_UNIX ; leur forge du jeton (`probe-token.sock`) est une doublure qui rend un jeton par nom.

import importlib.util
import io
import json
import os
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")
FIXTURE = os.path.join(HERE, "..", "fixtures", "probe_door", "enroll.json")
CLIENT = os.path.join(HERE, "..", "..", "..", "probe", "bin", "probe_enroll.py")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (DECK, FIXTURE, CLIENT):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("console_deck_probe_enroll", DECK)
deck = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(deck)
with open(FIXTURE) as _fh:
    FIX = json.load(_fh)

_cfg_dir = tempfile.mkdtemp(prefix="lcars-deck-enroll-cfg-")
# Une config OIDC qui n'existe pas : aucun echange ne doit avoir besoin de la forge du deck.
deck.OIDC_CONFIG = os.path.join(_cfg_dir, "absente.json")


def humans_sh(name, body):
    p = os.path.join(_cfg_dir, name)
    with open(p, "w") as fh:
        fh.write("#!/usr/bin/env bash\n" + body)
    os.chmod(p, 0o755)
    return p


# Trois humains servis : `zoe` et `max` ont un runtime (deux doublures), `eve` n'en a pas (eteinte).
deck.HUMANS_SH = humans_sh("ok.sh", "printf 'zoe 1015 /home/zoe\\nmax 1016 /home/max\\n"
                                    "eve 1017 /home/eve\\n'\n")
_root = tempfile.mkdtemp(dir="/tmp", prefix="lde.")
deck.CONSOLE_SOCK_ROOT = _root
MARQUEUR = os.urandom(6).hex()


class UnixHTTPServer(ThreadingHTTPServer):
    address_family = socket.AF_UNIX
    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "lcars"
        self.server_port = 0


class FakeRuntime:
    """
    La doublure du runtime d'un humain, cote echange : ses codes (`codes[code] = etat`), et sa forge
    du jeton, qui rend `jeton-<fleet>-<nom>-<n>-MARQUEUR` et note chaque nom forge (`forges`).
    `refus_forge` fait rendre `502 mint_failed` comme la vraie porte quand `probe-token.sock` dit
    FAIL.
    """

    def __init__(self, login):
        self.login = login
        self.codes = {}
        self.forges = []
        self.recu = []
        self.refus_forge = None
        rt = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("content-length") or 0))
                req = json.loads(raw)
                rt.recu.append((self.path, req))
                code, payload = rt.answer(self.path, req)
                b = json.dumps(payload).encode()
                self.send_response(code)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def log_message(self, *a):
                pass

        d = os.path.join(_root, login)
        os.makedirs(d, exist_ok=True)
        self.path = os.path.join(d, "probe.sock")
        self.srv = UnixHTTPServer(self.path, H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def answer(self, path, req):
        state = self.codes.get(req.get("code"), "unknown")
        if path == "/enroll/check":
            return 200, {"state": state}
        if path == "/enroll/void":
            if state == "live":
                self.codes[req["code"]] = "void"
            return 200, {"state": state}
        if path == "/enroll/redeem":
            refus = {"unknown": (404, "unknown_code"), "used": (409, "code_used"),
                     "expired": (410, "code_expired"), "void": (410, "code_void")}
            if state in refus:
                return refus[state][0], {"error": refus[state][1]}
            if self.refus_forge:
                return 502, {"error": "mint_failed", "detail": self.refus_forge}
            token = "jeton-%s-%s-%d-%s" % (self.login, req["name"], len(self.forges), MARQUEUR)
            self.forges.append((req["name"], token))
            self.codes[req["code"]] = "used"
            return 200, {"token": token, "fleet": self.login, "name": req["name"]}
        return 404, {"error": "probe door route not found"}

    def steps(self):
        return [p for p, _ in self.recu]


zoe, maxi = FakeRuntime("zoe"), FakeRuntime("max")

# La paire du siege de zoe, telle que `console.sh` la fait creer : la privee dans un home, la publique
# publiee a cote du deck de zoe. `max` n'a pas de cle publiee.
_home_zoe = tempfile.mkdtemp(prefix="lde-home.")
_cle_zoe = os.path.join(_home_zoe, "id_ed25519")
subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "lcars-seat:zoe@siege",
                "-f", _cle_zoe], check=True, stdin=subprocess.DEVNULL)
with open(_cle_zoe + ".pub") as _fh:
    PUB_ZOE = _fh.read().strip()
with open(_cle_zoe) as _fh:
    PRIVEE_ZOE = _fh.read()
# Ce qui identifie la partie privee : chacune de ses lignes de base64 (la publique n'en partage aucune).
PRIVEE_LIGNES = [x for x in PRIVEE_ZOE.splitlines() if x and not x.startswith("-----")]
_pub_zoe = os.path.join(_root, "zoe", deck.SEAT_KEY_FILE)
shutil.copyfile(_cle_zoe + ".pub", _pub_zoe)
_deck_srv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=_deck_srv.serve_forever, daemon=True).start()
DECK_PORT = _deck_srv.server_address[1]
_direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
REPONSES = []
JOURNAL = io.StringIO()
sys.stderr, _stderr = JOURNAL, sys.stderr


def appel(corps, auth=None):
    """Un `POST /probe` tel que le client de l'echange le fait. Rend `(code, json)`."""
    data = corps if isinstance(corps, bytes) else json.dumps(corps).encode()
    req = urllib.request.Request("http://127.0.0.1:%d/probe" % DECK_PORT, data=data,
                                 method="POST")
    req.add_header("Content-Type", "application/json")
    if auth:
        req.add_header("Authorization", auth)
    try:
        with _direct.open(req, timeout=30) as r:
            texte = r.read().decode("utf-8")
            REPONSES.append(texte)
            return r.getcode(), json.loads(texte)
    except urllib.error.HTTPError as e:
        texte = e.read().decode("utf-8", "replace")
        REPONSES.append(texte)
        try:
            return e.code, json.loads(texte)
        except ValueError:
            return e.code, {}


def raz():
    for rt in (zoe, maxi):
        rt.codes.clear()
        del rt.recu[:]
        del rt.forges[:]
        rt.refus_forge = None


def rien_forge():
    return not zoe.forges and not maxi.forges


def echange(code, name="pi-bench"):
    return appel({"name": name, "code": code})


# ─── CRITERE 2 — l'echange : le jeton forge pour ce nom, la fleet de l'humain emetteur ─────────
raz()
zoe.codes["0427"] = "live"
code, rep = echange("0427")
check(code == 200 and rep.get("ok") is True,
      "echange: un code valide, sans jeton -> 200 (%s %s)" % (code, rep))
check(zoe.forges and rep.get("token") == zoe.forges[0][1] and zoe.forges[0][0] == "pi-bench",
      "echange: le jeton rendu est celui que la forge de la fleet a forge pour ce nom (%s)"
      % zoe.forges)
check(rep.get("fleet") == "zoe" and rep.get("name") == "pi-bench",
      "echange: la fleet rendue est celle de l'humain qui a emis le code (%s)" % rep.get("fleet"))
check(set(rep) == {"ok", "name", "fleet", "token", "seat_key"},
      "echange: la reponse est un objet {ok, name, fleet, token, seat_key} (%s)" % sorted(rep))
check(rep.get("seat_key") == PUB_ZOE,
      "echange: seat_key est la cle publique du siege de la fleet de l'humain, telle que publiee (%r)"
      % rep.get("seat_key"))
check(not maxi.forges and maxi.steps() == ["/enroll/check"],
      "echange: l'autre fleet n'a ete que questionnee (%s)" % maxi.steps())
check(zoe.steps() == ["/enroll/check", "/enroll/redeem"],
      "echange: la fleet qui tient le code est questionnee, puis l'echange (%s)" % zoe.steps())
_check_req = next((r for p, r in zoe.recu if p == "/enroll/check"), {})
_redeem_req = next((r for p, r in zoe.recu if p == "/enroll/redeem"), {})
check(set(_check_req) == set(FIX["check"]["request"])
      and set(_redeem_req) == set(FIX["redeem"]["request"])
      and _redeem_req == {"code": "0427", "name": "pi-bench"},
      "fil: check et redeem ont la forme de la fixture que la vraie porte recoit (%s, %s)"
      % (_check_req, _redeem_req))

# ─── CRITERE 3 — usage unique ──────────────────────────────────────────────────────────────────
del zoe.forges[:]
code, rep = echange("0427")
check(code == 409 and rep.get("cause") == "code_used" and rep.get("why") and rien_forge(),
      "usage unique: le meme code une deuxieme fois -> 409 code_used, rien forge (%s %s)"
      % (code, rep))

# ─── CRITERE 4 — expire, faux ──────────────────────────────────────────────────────────────────
raz()
zoe.codes["0427"] = "expired"
code, rep = echange("0427")
check(code == 410 and rep.get("cause") == "code_expired" and rien_forge()
      and "/enroll/redeem" not in zoe.steps(),
      "expire: un code expire -> 410 code_expired, rien forge, aucun echange tente (%s %s)"
      % (code, rep))
raz()
zoe.codes["0427"] = "live"
code, rep = echange("9999")
check(code == 404 and rep.get("cause") == "unknown_code" and rien_forge()
      and "/enroll/redeem" not in zoe.steps() + maxi.steps(),
      "faux: un code qu'aucune fleet ne tient -> 404 unknown_code, rien forge (%s %s)" % (code, rep))
check(zoe.codes["0427"] == "live", "faux: le vrai code n'est pas touche")

# ─── CRITERE 5 — plusieurs fleets ──────────────────────────────────────────────────────────────
raz()
zoe.codes["1111"] = "live"
maxi.codes["2222"] = "live"
code_z, rep_z = echange("1111", "pi-zoe")
code_m, rep_m = echange("2222", "pi-max")
check(rep_z.get("seat_key") == PUB_ZOE and "seat_key" not in rep_m,
      "fleets: la cle rendue est celle de la fleet du code ; max, sans cle publiee, s'enregistre "
      "sans elle (%r / %r)" % (rep_z.get("seat_key"), sorted(rep_m)))
check(code_z == 200 and rep_z.get("fleet") == "zoe" and rep_z.get("token") == zoe.forges[0][1],
      "fleets: le code de zoe se resout chez zoe, par sa forge (%s %s)" % (code_z, rep_z.get("fleet")))
check(code_m == 200 and rep_m.get("fleet") == "max" and maxi.forges
      and rep_m.get("token") == maxi.forges[0][1],
      "fleets: le code de max se resout chez max, par sa forge (%s %s)" % (code_m, rep_m.get("fleet")))
check([n for n, _ in zoe.forges] == ["pi-zoe"] and [n for n, _ in maxi.forges] == ["pi-max"],
      "fleets: chaque fleet n'a forge que pour sa probe")

raz()
zoe.codes["3333"] = "live"
maxi.codes["3333"] = "live"
code, rep = echange("3333")
check(code == 409 and rep.get("cause") == "code_ambiguous" and rep.get("why") and rien_forge(),
      "ambigu: le meme code tenu par deux fleets -> 409 code_ambiguous, rien forge (%s %s)"
      % (code, rep))
check("/enroll/redeem" not in zoe.steps() + maxi.steps()
      and "/enroll/void" in zoe.steps() and "/enroll/void" in maxi.steps(),
      "ambigu: aucun echange tente, le code est annule dans les deux fleets (%s / %s)"
      % (zoe.steps(), maxi.steps()))
code, rep = echange("3333")
check(code == 410 and rep.get("cause") == "code_void" and rien_forge(),
      "ambigu: represente ensuite, il reste refuse — l'humain redemande un code (%s %s)"
      % (code, rep))
_void_req = next((r for p, r in zoe.recu if p == "/enroll/void"), None)
check(_void_req is not None and set(_void_req) == set(FIX["void"]["request"]),
      "fil: void a la forme de la fixture (%s)" % _void_req)

# ─── Une fleet eteinte ne compte pas ; une fleet muette empeche de dire « inconnu » ────────────
raz()
zoe.codes["0427"] = "live"
code, rep = echange("0427")
check(code == 200 and rep.get("fleet") == "zoe",
      "eteinte: `eve` n'a pas de runtime, l'echange chez zoe se fait (%s %s)" % (code, rep))
maxi.srv.shutdown()
maxi.srv.server_close()
os.unlink(maxi.path)
_muette = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
_muette.bind(maxi.path)
_muette.listen(4)
_borne = deck.PROBE_ENROLL_CHECK_S
deck.PROBE_ENROLL_CHECK_S = 0.3
raz()
code, rep = echange("5555")
check(code == 504 and rep.get("cause") == "fleet_unreachable" and rien_forge(),
      "muette: une fleet qui accepte et se tait -> 504, pas « inconnu » (%s %s)" % (code, rep))
zoe.codes["5555"] = "live"
code, rep = echange("5555")
check(code == 200 and rep.get("fleet") == "zoe",
      "muette: un code tenu ailleurs s'echange quand meme (%s %s)" % (code, rep))
deck.PROBE_ENROLL_CHECK_S = _borne
_muette.close()
os.unlink(maxi.path)

# ─── La forge du jeton refuse : le refus revient nomme ─────────────────────────────────────────
raz()
zoe.codes["0427"] = "live"
zoe.refus_forge = "not_a_worker"
code, rep = echange("0427")
check(code == 502 and rep.get("cause") == "mint_failed" and "not_a_worker" in rep.get("why", ""),
      "forge: un refus de probe-token.sock revient en 502 mint_failed, sa cause dite (%s %s)"
      % (code, rep))

# ─── Les gardes du corps : rien ne part ────────────────────────────────────────────────────────
raz()
for corps, cause, quoi in (({"name": "Pi_Bench", "code": "0427"}, "bad_name", "un nom hors regle"),
                           ({"code": "0427"}, "bad_name", "sans nom"),
                           ({"name": "pi-bench", "code": "427"}, "bad_code", "3 chiffres"),
                           ({"name": "pi-bench", "code": 427}, "bad_code", "un nombre"),
                           ({"name": "pi-bench", "code": "04a7"}, "bad_code", "non decimal")):
    code, rep = appel(corps)
    check(code == 400 and rep.get("cause") == cause and not zoe.recu,
          "garde: %s -> 400 %s, rien ne part (%s %s)" % (quoi, cause, code, rep))

# ─── CRITERE 8 — sans code, l'appel sans jeton reste celui d'avant ─────────────────────────────
raz()
zoe.codes["0427"] = "live"
_corps_appel = {"name": "pi-bench", "fleet": "zoe", "description": {}, "results": []}
code, rep = appel(_corps_appel)
check(code == 401 and rep == {"ok": False, "cause": "no_token",
                              "why": deck.PROBE_TOKEN_DOOR["no_token"]} and not zoe.recu,
      "temoin: sans jeton ni code -> 401 no_token, a l'octet de la phrase, rien ne part (%s %s)"
      % (code, rep))
code, rep = appel(b"pas du json")
check(code == 401 and rep.get("cause") == "no_token" and not zoe.recu,
      "temoin: sans jeton, un corps illisible -> 401 no_token (%s %s)" % (code, rep))
code, rep = appel(dict(_corps_appel, pad="x" * deck.PROBE_ENROLL_BODY_MAX, code="0427"))
check(code == 401 and rep.get("cause") == "no_token" and not zoe.recu,
      "temoin: un corps trop gros pour un echange reste un appel sans jeton (%s %s)" % (code, rep))
check(zoe.codes["0427"] == "live", "temoin: aucun de ces appels n'a touche au code")

# ─── La cle du siege : la partie publique seule, et elle seule ─────────────────────────────────
# Le client de la probe, contre le vrai deck : la cle arrive dans `enrollment.json`.
raz()
zoe.codes["6161"] = "live"
_out = os.path.join(_cfg_dir, "probe", "enrollment.json")
_cl = subprocess.run([sys.executable, CLIENT, "--out", _out, "http://127.0.0.1:%d" % DECK_PORT,
                      "pi-client", "6161"], capture_output=True, text=True, timeout=60)
try:
    with open(_out) as _fh:
        _range = json.load(_fh)
except (OSError, ValueError):
    _range = {}
check(_cl.returncode == 0 and _range.get("seat_key") == PUB_ZOE and _range.get("fleet") == "zoe",
      "client: probe_enroll.py range la cle du siege dans enrollment.json (%s %r)"
      % (_cl.returncode, sorted(_range)))
with open(_out) as _fh:
    _fichier = _fh.read()
check(not any(x in _fichier for x in PRIVEE_LIGNES), "client: enrollment.json ne porte rien de la partie privee")

# Un fichier publie qui n'est pas une ligne de cle publique : ni rendu, ni cite.
for _contenu, _quoi in ((PRIVEE_ZOE, "une cle privee"), (PUB_ZOE + "\n" + PUB_ZOE, "deux lignes"),
                        ('command="sh" ' + PUB_ZOE, "des options en tete")):
    with open(_pub_zoe, "w") as _fh:
        _fh.write(_contenu)
    raz()
    zoe.codes["7272"] = "live"
    code, rep = echange("7272")
    check(code == 200 and rep.get("token") and "seat_key" not in rep,
          "cle: %s publiee a la place de la cle -> l'echange reussit sans seat_key (%s %s)"
          % (_quoi, code, sorted(rep)))
with open(_pub_zoe, "w") as _fh:
    _fh.write(PUB_ZOE + "\n")
check(deck.seat_key_of("zoe") == PUB_ZOE and deck.seat_key_of("../zoe") is None
      and deck.seat_key_of("max") is None,
      "cle: seat_key_of rend la ligne publiee, rien pour un login hors forme ou sans fichier")

# ─── Le journal du deck : ni jeton, ni code ────────────────────────────────────────────────────
sys.stderr = _stderr
_journal = JOURNAL.getvalue()
check("enregistree par code dans la fleet zoe" in _journal,
      "journal: l'echange y est, avec la probe et la fleet")
check(MARQUEUR not in _journal, "journal: aucun jeton forge n'y figure")
check(not any(c in _journal for c in ("0427", "1111", "2222", "3333", "5555", "9999")),
      "journal: aucun code n'y figure")
check(not any(MARQUEUR in r for r in REPONSES if '"ok": true' not in r),
      "jeton: dans aucune reponse de refus")
check(not any(x in r for r in REPONSES for x in PRIVEE_LIGNES),
      "cle: aucune reponse ne porte rien de la partie privee (%d reponses lues)" % len(REPONSES))
check(not any(x in _journal for x in PRIVEE_LIGNES),
      "cle: le journal du deck ne porte rien de la partie privee")
check("REFUSEE" in _journal and "non lue" in _journal,
      "cle: le journal dit la cle refusee et la cle absente, sans leur contenu")

_deck_srv.shutdown()
shutil.rmtree(_root, ignore_errors=True)
shutil.rmtree(_cfg_dir, ignore_errors=True)
shutil.rmtree(_home_zoe, ignore_errors=True)
sys.exit(0 if ok else 1)
