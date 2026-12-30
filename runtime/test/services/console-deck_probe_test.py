#!/usr/bin/env python3
# La route des probes du deck (`POST /probe`) : qui entre, ce qui part au runtime, ce qui revient.
#
# CE QUI EST EPINGLE :
#   · un jeton du compte `probe` entre par cette route, jamais par le login OIDC ; la regle de cette
#     route CONSULTE `may_enter`, sans la recopier ;
#   · `/deposit` est la boite de depot des humains : le compte `probe` y est refuse (le depot d'une probe est
#     retire, #571), rien ne part ; la ligne d'un humain sur `deposit.sock` reste la meme, a l'octet ;
#   · l'appel part au runtime de la fleet declaree, sur sa porte `probe.sock`, dans la forme que la
#     porte du runtime lit (`test/fixtures/probe_door/poll.json`, la meme fixture que
#     `test/fleet/probe/door_test.exs` envoie a la vraie porte) ;
#   · sans ordre, l'appel revient vide au bout de l'attente ; un ordre depose pendant l'appel revient
#     en moins d'une seconde ; les resultats de la probe partent a l'appel suivant ;
#   · ce que la porte rend sous `syncthing` (le dossier et les pairs de la probe, la forme de la
#     fixture) revient a la probe tel quel ; ce qui n'est pas un objet n'est pas rendu ;
#   · une fleet eteinte et une fleet injoignable sont deux refus distincts, et rien ne reste au deck ;
#   · le jeton ne part jamais au runtime, ni dans aucune reponse ;
#   · les refus de la porte (401, 403, 502) ne font rien partir.
#
# Le runtime est une DOUBLURE qui rejoue le protocole de `Fleet.Probe.Door` sur une vraie socket
# AF_UNIX ; la vraie porte recoit la meme requete dans son temoin ExUnit. La forge est simulee,
# comme dans `console-deck_test.py`.

import hashlib
import http.client
import importlib.util
import json
import os
import re
import shutil
import socket
import socketserver
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")
EXECUTOR = os.path.join(HERE, "..", "..", "services", "catalogue-executor.py")
FIXTURE = os.path.join(HERE, "..", "fixtures", "probe_door", "poll.json")

# Tout ce banc parle a 127.0.0.1 et a des sockets locales : un proxy du poste qui le lance (le deck
# appelle la forge par `urlopen`, qui lit l'environnement) n'a rien a y faire.
for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (DECK, EXECUTOR, FIXTURE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("console_deck_probe", DECK)
deck = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(deck)
with open(FIXTURE) as _fh:
    FIX = json.load(_fh)

# ─── LES MIROIRS : le compte et la forme d'un nom sont ceux du service d'autorite ──────────────
with open(EXECUTOR) as _fh:
    _executor = _fh.read()
_m_compte = re.search(r'^PROBE_ACCOUNT = "([^"]+)"$', _executor, re.M)
_m_nom = re.search(r'^PROBE_NAME_RX = re\.compile\(r"([^"]+)"\)$', _executor, re.M)
check(_m_compte is not None and _m_compte.group(1) == deck.PROBE_ACCOUNT,
      "miroir: PROBE_ACCOUNT du deck == celui de catalogue-executor.py (%s / %s)"
      % (deck.PROBE_ACCOUNT, _m_compte.group(1) if _m_compte else None))
check(_m_nom is not None and _m_nom.group(1) == deck.PROBE_NAME_RX.pattern,
      "miroir: PROBE_NAME_RX du deck == celui de catalogue-executor.py (%s / %s)"
      % (deck.PROBE_NAME_RX.pattern, _m_nom.group(1) if _m_nom else None))
check(deck.PROBE_WAIT_S == 50 and deck.PROBE_DESCRIPTION_MAX == 64 * 1024,
      "l'attente par defaut est de 50 s, la description bornee a 64 Kio (%s, %s)"
      % (deck.PROBE_WAIT_S, deck.PROBE_DESCRIPTION_MAX))

# ─── LE DECOR : forge, humains, racine des sockets ─────────────────────────────────────────────
MARQUEUR = "MARQUEUR-%s" % os.urandom(8).hex()
_org, _equipe = deck.HUMANS_TEAM.split(":", 1)
JETONS = {
    MARQUEUR + "-probe": {"login": deck.PROBE_ACCOUNT, "teams": [], "is_admin": False},
    MARQUEUR + "-zoe": {"login": "zoe", "teams": [(_org, _equipe)], "is_admin": False},
    MARQUEUR + "-guest": {"login": "guest", "teams": [("autre", "x")], "is_admin": False},
    MARQUEUR + "-adm": {"login": "adm", "teams": [], "is_admin": True},
}
T_PROBE, T_ZOE, T_GUEST, T_ADM = (MARQUEUR + s for s in ("-probe", "-zoe", "-guest", "-adm"))
OIDC_QUI = {"id": None}


def forge():
    class H(BaseHTTPRequestHandler):
        def _json(self, code, obj):
            b = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)

        def do_POST(self):
            self.rfile.read(int(self.headers.get("content-length") or 0))
            JETONS["at-oidc"] = OIDC_QUI["id"]
            self._json(200, {"access_token": "at-oidc", "token_type": "bearer"})

        def do_GET(self):
            qui = JETONS.get((self.headers.get("Authorization") or "").partition(" ")[2])
            if not qui:
                self._json(401, {"message": "user does not exist"})
                return
            chemin = self.path.partition("?")[0]
            if chemin == "/login/oauth/userinfo":
                groups = []
                for o, t in qui["teams"]:
                    groups += ([o] if o not in groups else []) + ["%s:%s" % (o, t)]
                self._json(200, {"sub": "1", "preferred_username": qui["login"], "groups": groups})
            elif chemin == "/api/v1/user":
                self._json(200, {"id": 1, "login": qui["login"], "is_admin": qui["is_admin"]})
            elif chemin == "/api/v1/user/teams":
                page = urllib.parse.parse_qs(self.path.partition("?")[2]).get("page", ["1"])[0]
                self._json(200, [{"id": i, "name": t, "organization": {"name": o, "username": o}}
                                 for i, (o, t) in enumerate(qui["teams"])] if page == "1" else [])
            else:
                self._json(404, {"message": "not found"})

        def log_message(self, *a):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1]


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


_cfg_dir = tempfile.mkdtemp(prefix="lcars-deck-probe-cfg-")
_forge_url = "http://127.0.0.1:%d" % forge()
_cfg = os.path.join(_cfg_dir, "oidc.json")
with open(_cfg, "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": _forge_url, "internal_url": _forge_url}, fh)
_cfg_morte = os.path.join(_cfg_dir, "oidc-morte.json")
with open(_cfg_morte, "w") as fh:
    _mort = "http://127.0.0.1:%d" % closed_port()
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": _mort, "internal_url": _mort}, fh)
deck.OIDC_CONFIG = _cfg


def humans_sh(name, body):
    p = os.path.join(_cfg_dir, name)
    with open(p, "w") as fh:
        fh.write("#!/usr/bin/env bash\n" + body)
    os.chmod(p, 0o755)
    return p


# Deux humains servis : `zoe` a un runtime (la doublure), `max` n'en a pas.
HUMANS_OK = humans_sh("ok.sh", "printf 'zoe 1015 /home/zoe\\nmax 1016 /home/max\\n'\n")
HUMANS_KO = humans_sh("ko.sh", "echo boom >&2\nexit 3\n")
deck.HUMANS_SH = HUMANS_OK

# Court sous /tmp : une adresse AF_UNIX tient en 107 octets.
_root = tempfile.mkdtemp(dir="/tmp", prefix="ldp.")
deck.CONSOLE_SOCK_ROOT = _root


class UnixHTTPServer(ThreadingHTTPServer):
    address_family = socket.AF_UNIX
    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "lcars"
        self.server_port = 0


class FakeDoor:
    """
    La doublure de `Fleet.Probe.Door` : `POST /poll` lit `{name, description, results, wait_ms}`,
    rend les ordres deposes, ou attend `wait_ms` et rend `[]`. Elle garde TOUT ce qu'elle recoit
    (chemin, en-tetes, corps) : c'est sur ces octets que se cherchent le jeton et la forme du fil.
    """

    def __init__(self, login):
        self.recu = []
        self.tout = []
        self.orders = []
        self.refus = None
        self.syncthing = None
        self.master = None
        self.cond = threading.Condition()
        porte = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self):
                raw = self.rfile.read(int(self.headers.get("content-length") or 0))
                vu = {"path": self.path, "headers": dict(self.headers), "raw": raw}
                porte.recu.append(vu)
                porte.tout.append(vu)
                if porte.refus:
                    code, payload = porte.refus[0], {"error": porte.refus[1]}
                else:
                    req = json.loads(raw)
                    with porte.cond:
                        if not porte.orders:
                            porte.cond.wait(req["wait_ms"] / 1000.0)
                        orders, porte.orders = porte.orders, []
                    code, payload = 200, {"orders": orders}
                    if porte.syncthing is not None:
                        payload["syncthing"] = porte.syncthing
                    if porte.master is not None:
                        payload["master"] = porte.master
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
        if os.path.exists(self.path):
            os.unlink(self.path)
        self.srv = UnixHTTPServer(self.path, H)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def deposit(self, order):
        with self.cond:
            self.orders.append(order)
            self.cond.notify_all()

    def close(self):
        self.srv.shutdown()
        self.srv.server_close()
        if os.path.exists(self.path):
            os.unlink(self.path)


_deck_srv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=_deck_srv.serve_forever, daemon=True).start()
DECK_PORT = _deck_srv.server_address[1]
_direct = urllib.request.build_opener(urllib.request.ProxyHandler({}))
REPONSES = []


def appel(auth, corps, path="/probe", timeout=30):
    """Un `POST /probe` tel que le client d'une probe le fait. Rend `(code, json)`."""
    data = corps if isinstance(corps, bytes) else json.dumps(corps).encode()
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (DECK_PORT, path), data=data,
                                 method="POST")
    req.add_header("Content-Type", "application/json")
    if auth is not None:
        req.add_header("Authorization", auth)
    try:
        with _direct.open(req, timeout=timeout) as r:
            texte = r.read().decode("utf-8")
            REPONSES.append(texte + repr(dict(r.headers)))
            return r.getcode(), json.loads(texte)
    except urllib.error.HTTPError as e:
        texte = e.read().decode("utf-8", "replace")
        REPONSES.append(texte + repr(dict(e.headers)))
        try:
            return e.code, json.loads(texte)
        except ValueError:
            return e.code, {}
    except (urllib.error.URLError, OSError) as e:
        return 0, {"why": "connexion coupee (%s)" % e}


def corps_probe(**surcharge):
    """Le corps d'un appel : celui de la fixture, plus la fleet de rattachement."""
    c = {"name": FIX["request"]["name"], "fleet": "zoe",
         "description": FIX["request"]["description"], "results": []}
    c.update(surcharge)
    return c


porte = FakeDoor("zoe")
deck.PROBE_WAIT_S = 0.4

# ─── CRITERE 1 — l'appel d'une probe arrive au runtime de sa fleet, et revient vide ─────────────
t0 = time.monotonic()
code, rep = appel("token " + T_PROBE, corps_probe())
duree = time.monotonic() - t0
check(code == 200 and rep == {"ok": True, "orders": []},
      "appel: un jeton `probe` valide, sans ordre -> 200 et une liste d'ordres vide (%s %s)"
      % (code, rep))
check(duree >= 0.35, "appel: la requete est restee ouverte le temps de l'attente (%.2f s)" % duree)
check(len(porte.recu) == 1 and porte.recu[0]["path"] == "/poll",
      "appel: une seule requete est partie, sur `POST /poll` de la porte (%s)"
      % [r["path"] for r in porte.recu])
_envoye = json.loads(porte.recu[0]["raw"]) if porte.recu else {}
check(set(_envoye) == set(FIX["request"]),
      "appel: le corps a la forme de la fixture que la vraie porte recoit (%s)" % sorted(_envoye))
check(_envoye.get("name") == FIX["request"]["name"]
      and _envoye.get("description") == FIX["request"]["description"]
      and _envoye.get("results") == [] and _envoye.get("wait_ms") == 400,
      "appel: nom, description telle quelle, resultats, et l'attente du deck (%s)" % _envoye)
check("fleet" not in _envoye,
      "appel: la fleet est l'ADRESSE de l'appel, elle ne part pas dans le corps")

# Un humain de l'equipe entre aussi (D10 : le code de #130, plus le compte probe).
code, rep = appel("token " + T_ZOE, corps_probe())
check(code == 200 and rep.get("ok"), "appel: un jeton d'humain de l'equipe est admis (%s)" % code)

# ─── CRITERE 2 — un ordre depose pendant l'appel revient en moins d'une seconde ─────────────────
deck.PROBE_WAIT_S = 10
del porte.recu[:]
_ordre = FIX["response"]["orders"][0]
_fin = {}


def _appel_long():
    _fin["rep"] = appel("token " + T_PROBE, corps_probe())
    _fin["t"] = time.monotonic()


_th = threading.Thread(target=_appel_long)
_th.start()
_limite = time.monotonic() + 5
while not porte.recu and time.monotonic() < _limite:
    time.sleep(0.01)
time.sleep(0.1)
_depot = time.monotonic()
porte.deposit(_ordre)
_th.join(15)
check(_fin.get("rep") == (200, {"ok": True, "orders": [_ordre]}),
      "ordre: la reponse de la probe porte l'ordre, identifiant, verbe et arguments (%s)"
      % (_fin.get("rep"),))
check("t" in _fin and _fin["t"] - _depot < 1.0,
      "ordre: il revient en moins d'1 s apres son depot (%.3f s)" % (_fin.get("t", 99) - _depot))
deck.PROBE_WAIT_S = 0.4

# ─── SYNCTHING — le dossier et les pairs que la porte rend reviennent a la probe tels quels ─────
porte.syncthing = FIX["response"]["syncthing"]
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 200 and rep == {"ok": True, "orders": [], "syncthing": FIX["response"]["syncthing"]},
      "syncthing: le dossier et les pairs rendus par la porte reviennent a la probe tels quels (%s)" % (rep,))
porte.syncthing = "pas un objet"
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 200 and rep == {"ok": True, "orders": []},
      "syncthing: ce qui n'est pas un objet n'est pas rendu a la probe (%s)" % (rep,))
porte.syncthing = None

# ─── MASTER — la probe qui sert le depot de la fleet, et son URL, reviennent a la probe tels quels ─
porte.master = FIX["response"]["master"]
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 200 and rep == {"ok": True, "orders": [], "master": FIX["response"]["master"]},
      "master: l'absence de master dite par la porte revient a la probe telle quelle (%s)" % (rep,))
porte.master = {"probe": "macbenth", "url": "http://192.168.1.20:10090/depot/", "autres": []}
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 200 and rep.get("master") == porte.master,
      "master: le master de la fleet et l'URL de son depot reviennent a la probe tels quels (%s)" % (rep,))
porte.master = ["pas", "un", "objet"]
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 200 and rep == {"ok": True, "orders": []},
      "master: ce qui n'est pas un objet n'est pas rendu a la probe (%s)" % (rep,))
porte.master = None

# ─── CRITERE 3 — le resultat part a l'appel suivant ────────────────────────────────────────────
del porte.recu[:]
_resultat = {"id": _ordre["id"], "ok": True, "sortie": "active (running)"}
code, rep = appel("token " + T_PROBE, corps_probe(results=[_resultat]))
check(code == 200 and porte.recu and json.loads(porte.recu[0]["raw"])["results"] == [_resultat],
      "resultat: {id, ok, sortie} part tel quel au runtime a l'appel suivant (%s)" % code)

# La porte juge le detail des resultats : son refus revient a la probe, cause comprise.
porte.refus = (400, "bad_results")
code, rep = appel("token " + T_PROBE, corps_probe(results=[{"id": 3}]))
check(code == 400 and rep.get("cause") == "bad_results",
      "resultat: un refus de la porte revient avec sa cause (%s %s)" % (code, rep))
porte.refus = (429, "too_many_probes")
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 429 and rep.get("cause") == "too_many_probes",
      "resultat: une liste pleine revient en 429 nomme (%s %s)" % (code, rep))
porte.refus = None

# ─── CRITERE 5 — la porte d'entree ─────────────────────────────────────────────────────────────
del porte.recu[:]
code, rep = appel("token " + T_GUEST, corps_probe())
check(code == 403 and rep.get("cause") == "not_admitted" and not porte.recu,
      "porte: ni humains, ni admin, ni probe -> 403, rien ne part (%s %s)" % (code, rep))
code, rep = appel("token pas-un-jeton-" + MARQUEUR, corps_probe())
check(code == 401 and rep.get("cause") == "token_refused" and not porte.recu,
      "porte: un jeton que la forge refuse -> 401, rien ne part (%s %s)" % (code, rep))
code, rep = appel(None, corps_probe())
check(code == 401 and rep.get("cause") == "no_token" and not porte.recu,
      "porte: sans jeton -> 401, rien ne part (%s %s)" % (code, rep))
deck.OIDC_CONFIG = _cfg_morte
code, rep = appel("token " + T_PROBE, corps_probe())
deck.OIDC_CONFIG = _cfg
check(code == 502 and rep.get("cause") == "forge_unreachable" and not porte.recu,
      "porte: une forge injoignable -> 502, rien ne part (%s %s)" % (code, rep))
code, rep = appel("token " + T_ADM, corps_probe())
check(code == 200 and len(porte.recu) == 1, "porte: l'admin de la forge entre (%s)" % code)

# Sur `/deposit`, le compte `probe` n'entre pas : la boite de depot est celle des humains (le detail
# est plus bas, « LE DEPOT DES HUMAINS »).
_depot_req = urllib.request.Request(
    "http://127.0.0.1:%d/deposit?project=samyang-reverse&name=f.bin" % DECK_PORT,
    data=b"\x7fELF", method="POST")
_depot_req.add_header("Authorization", "token " + T_PROBE)
try:
    with _direct.open(_depot_req, timeout=10) as r:
        _code_depot, _rep_depot = r.getcode(), json.loads(r.read())
except urllib.error.HTTPError as e:
    _code_depot, _rep_depot = e.code, json.loads(e.read() or b"{}")
check(_code_depot == 403 and "n'est pas membre" in _rep_depot.get("why", ""),
      "porte: `probe` est refuse sur /deposit (%s %s)" % (_code_depot, _rep_depot))


class _NoRedir(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a):
        return None


def oidc(qui):
    """La connexion du navigateur, jusqu'au callback : rend son code HTTP."""
    OIDC_QUI["id"] = qui
    o = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedir)
    try:
        o.open("http://127.0.0.1:%d/auth/login" % DECK_PORT, timeout=5)
        return None
    except urllib.error.HTTPError as e:
        st = urllib.parse.parse_qs(urllib.parse.urlparse(e.headers["Location"]).query)["state"][0]
    try:
        o.open("http://127.0.0.1:%d/auth/callback?state=%s&code=abc" % (DECK_PORT, st), timeout=5)
        return 200
    except urllib.error.HTTPError as e:
        return e.code


check(oidc(JETONS[T_PROBE]) == 403, "porte: `probe` est refuse au login OIDC du navigateur")
check(oidc(JETONS[T_ZOE]) == 302, "porte: (temoin) un humain de l'equipe, lui, entre au login")

# La regle de la route CONSULTE la regle commune : la fermer ferme aussi cette route aux humains,
# et l'ouvrir n'y change rien pour `probe`, qui y entre de toute facon.
_regle = deck.may_enter
deck.may_enter = lambda groups, admin: False
_ferme = (appel("token " + T_ZOE, corps_probe())[0], appel("token " + T_PROBE, corps_probe())[0])
deck.may_enter = lambda groups, admin: True
_ouvert = appel("token " + T_GUEST, corps_probe())[0]
deck.may_enter = _regle
check(_ferme == (403, 200) and _ouvert == 200,
      "porte: la route consulte `may_enter`, plus le compte probe (fermee %s, ouverte %s)"
      % (_ferme, _ouvert))

# ─── LES GARDES DU CORPS — rien ne part ────────────────────────────────────────────────────────
del porte.recu[:]
for _corps, _code, _cause, _quoi in (
        (corps_probe(name="Pi_Bench"), 400, "bad_name", "un nom hors [a-z0-9-]"),
        (corps_probe(name="x" * 33), 400, "bad_name", "un nom de 33 caracteres"),
        (corps_probe(fleet=None), 400, "bad_fleet", "sans fleet"),
        (corps_probe(description="pi"), 400, "bad_description", "une description non objet"),
        (corps_probe(results={"id": "x"}), 400, "bad_results", "des resultats non liste"),
        (b"pas du json", 400, "bad_request", "un corps illisible"),
        (corps_probe(fleet="nul"), 422, "unknown_fleet", "un login que ce siege ne sert pas")):
    code, rep = appel("token " + T_PROBE, _corps)
    check(code == _code and rep.get("cause") == _cause and not porte.recu,
          "garde: %s -> %d %s, rien ne part (%s %s)" % (_quoi, _code, _cause, code, rep))
deck.HUMANS_SH = HUMANS_KO
code, rep = appel("token " + T_PROBE, corps_probe())
deck.HUMANS_SH = HUMANS_OK
check(code == 503 and rep.get("cause") == "humans_unreadable" and not porte.recu,
      "garde: une liste des humains illisible n'est pas « humain non servi » (%s %s)" % (code, rep))

# ─── CRITERE 8 — la description bornee, le jeton nulle part ────────────────────────────────────
_pile = {"blob": "a" * (deck.PROBE_DESCRIPTION_MAX - len('{"blob":""}'))}
code, rep = appel("token " + T_PROBE, corps_probe(description=_pile))
check(code == 200 and len(porte.recu) == 1,
      "taille: une description d'exactement 64 Kio passe (%s)" % code)
del porte.recu[:]
_pile["blob"] += "a"
code, rep = appel("token " + T_PROBE, corps_probe(description=_pile))
check(code == 413 and rep.get("cause") == "description_too_big" and not porte.recu,
      "taille: un octet de plus -> 413, rien ne part (%s %s)" % (code, rep))
code, rep = appel("token " + T_PROBE, b" " * (deck.PROBE_BODY_MAX + 1))
check(code in (413, 0) and not porte.recu, "taille: un corps au-dela de la borne -> 413 (%s)" % code)
code, rep = appel("token " + T_PROBE, corps_probe(description={"jeton": T_PROBE}))
check(code == 400 and rep.get("cause") == "token_in_body" and not porte.recu,
      "jeton: recopie dans la description, il est refuse et ne part pas (%s %s)" % (code, rep))

# ─── CRITERE 7 — la fleet eteinte, distincte de la fleet injoignable ───────────────────────────
del porte.recu[:]
code, rep = appel("token " + T_PROBE, corps_probe(fleet="max"))
check(code == 503 and rep.get("cause") == "fleet_off",
      "fleet: un humain servi dont le runtime n'ecoute pas -> 503 fleet_off (%s %s)" % (code, rep))
porte.close()
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 503 and rep.get("cause") == "fleet_off",
      "fleet: la porte retiree a l'arret du runtime -> fleet_off (%s %s)" % (code, rep))
_residu = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
_residu.bind(porte.path)
_residu.close()
code, rep = appel("token " + T_PROBE, corps_probe())
check(code == 503 and rep.get("cause") == "fleet_off",
      "fleet: une socket residuelle que personne n'accepte -> fleet_off (%s %s)" % (code, rep))
os.unlink(porte.path)
_muette = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
_muette.bind(porte.path)
_muette.listen(4)
deck.PROBE_WAIT_S, _marge = 0.2, deck.PROBE_MARGIN_S
deck.PROBE_MARGIN_S = 0.3
code, rep = appel("token " + T_PROBE, corps_probe())
deck.PROBE_MARGIN_S = _marge
check(code == 504 and rep.get("cause") == "fleet_unreachable",
      "fleet: une porte qui accepte et se tait -> 504 fleet_unreachable, PAS eteinte (%s %s)"
      % (code, rep))
_muette.close()
check(deck.PROBE_CAUSES["fleet_off"] != deck.PROBE_CAUSES["fleet_unreachable"],
      "fleet: les deux refus se disent differemment")

# Rien n'est garde cote deck : ni session, ni etat du module, apres tous ces appels.
_nom = FIX["request"]["name"]
check(not deck._sessions or all(s.get("login") != deck.PROBE_ACCOUNT
                                for s in deck._sessions.values()),
      "deck: aucun appel de probe n'a ouvert de session")
_etat = [k for k, v in vars(deck).items() if not k.startswith("__") and not callable(v)
         and k not in ("FIX",) and (MARQUEUR in repr(v) or "pi-bench" in repr(v))]
check(not _etat, "deck: ni le jeton ni la probe dans aucun etat du module (%s)" % _etat)

# ─── CRITERE 8 (suite) — le jeton n'a jamais quitte le deck vers le runtime ────────────────────
check(not any(MARQUEUR in repr(r["headers"]) or MARQUEUR.encode() in r["raw"]
              for r in porte.tout) and len(porte.tout) >= 10,
      "jeton: dans aucune requete recue par la porte du runtime, en-tetes et corps (%d requetes)"
      % len(porte.tout))
check(not any(MARQUEUR in r for r in REPONSES),
      "jeton: dans aucune reponse du deck (%d reponses)" % len(REPONSES))

# ─── LE DEPOT DES HUMAINS ; LA PROBE N'Y ENTRE PAS ─────────────────────────────────────────────
#
# La porte `deposit.sock` est une DOUBLURE : elle note les deux lignes du fil et rend un verdict.
# La vraie porte lit les memes lignes dans `catalogue-executor_test.py` (« 10 quater »).
_dep_sock = os.path.join(_root, "deposit.sock")
_dep_spool = os.path.join(_root, "spool")
os.makedirs(_dep_spool, exist_ok=True)
deck.DEPOSIT_SOCKET = _dep_sock
deck.DEPOSIT_SPOOL = _dep_spool
FIL = []
_VERDICT = "OK:cafe1234 reverse/samyang-reverse ready-room/f.bin"


def _fausse_porte():
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(_dep_sock)
    srv.listen(4)

    def boucle():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                return
            with conn:
                f = conn.makefile("rw", encoding="utf-8", newline="\n")
                tete = f.readline()
                chemin = f.readline()
                FIL.append(tete + chemin)
                f.write(_VERDICT + "\n")
                f.flush()

    threading.Thread(target=boucle, daemon=True).start()
    return srv


_porte_depot = _fausse_porte()
deck._sessions["s-zoe-depot"] = {"login": "zoe", "groups": [deck.HUMANS_TEAM], "csrf": "jp",
                                 "exp": time.time() + 600}
SESSION_ZOE = deck.SESSION_COOKIE + "=s-zoe-depot"
_CONTENU = b"\x7fELF"
_SHA = hashlib.sha256(_CONTENU).hexdigest()


def depot(auth=None, cookie=None, csrf=None, nom="f.bin"):
    """Un `POST /deposit`. Rend (code, json)."""
    conn = http.client.HTTPConnection("127.0.0.1", DECK_PORT, timeout=10)
    try:
        conn.putrequest("POST", "/deposit?project=samyang-reverse&name=%s" % urllib.parse.quote(nom))
        conn.putheader("Content-Length", str(len(_CONTENU)))
        conn.putheader("Content-Type", "application/octet-stream")
        if auth:
            conn.putheader("Authorization", auth)
        if cookie:
            conn.putheader("Cookie", cookie)
        if csrf is not None:
            conn.putheader("X-Deck-Csrf", csrf)
        conn.endheaders(_CONTENU)
        r = conn.getresponse()
        texte = r.read().decode("utf-8")
        REPONSES.append(texte)
        return r.status, json.loads(texte or "{}")
    except (OSError, http.client.HTTPException) as e:
        return 0, {"why": "connexion coupee (%s)" % e}
    finally:
        conn.close()


def transits():
    return [f for f in os.listdir(_dep_spool) if f.startswith("depot-")]


# CRITERE 1 — le compte `probe` ne depose pas : 403, rien ne part, rien ne transite.
del FIL[:]
code, rep = depot("token " + T_PROBE)
check(code == 403 and "n'est pas membre" in rep.get("why", "") and not FIL and not transits(),
      "depot: le compte `probe` est refuse sur /deposit, rien ne part, aucun transit (%s %s)"
      % (code, rep))

# CRITERE 4 — LE TEMOIN : le depot d'un humain ecrit la ligne d'avant, a l'octet. Les deux formes
# sont epinglees EN LITTERAL : `deposit <login> <slug> <sha256> <taille> <nom>`, puis le chemin du
# transit.
check(deck.deposit_wire("zoe", "samyang-reverse", "f.bin", "/spool/depot-1", 4, "ab12")
      == "deposit zoe samyang-reverse ab12 4 f.bin\n/spool/depot-1\n",
      "temoin: la ligne d'un humain, en litteral (%r)"
      % deck.deposit_wire("zoe", "samyang-reverse", "f.bin", "/spool/depot-1", 4, "ab12"))
for _auth, _cookie, _csrf, _quoi in (("token " + T_ZOE, None, None, "par jeton"),
                                     (None, SESSION_ZOE, "jp", "par session")):
    del FIL[:]
    code, rep = depot(_auth, _cookie, _csrf)
    check(code == 200 and rep == {"ok": True, "sha": "cafe1234", "repo": "reverse/samyang-reverse",
                                  "path": "ready-room/f.bin", "sha256": _SHA},
          "temoin: le depot d'un humain %s rend la reponse d'avant (%s %s)" % (_quoi, code, rep))
    _ligne = FIL[0] if FIL else ""
    _transit = _ligne.split("\n")[1] if _ligne.count("\n") == 2 else ""
    check(_ligne == "deposit zoe samyang-reverse %s 4 f.bin\n%s\n" % (_SHA, _transit)
          and _transit.startswith(_dep_spool + os.sep),
          "temoin: le depot d'un humain %s ecrit sur le fil la ligne d'avant, a l'octet (%r)"
          % (_quoi, _ligne))

# La regle de `/deposit` CONSULTE `may_enter`, et elle seule : fermee, l'humain est refuse — et la
# probe aussi, qui n'y a pas d'entree a elle.
_regle = deck.may_enter
deck.may_enter = lambda groups, admin: False
_ferme = (depot("token " + T_ZOE)[0], depot("token " + T_PROBE)[0])
deck.may_enter = _regle
check(_ferme == (403, 403),
      "depot: la route consulte `may_enter`, sans le compte probe (fermee %s)" % (_ferme,))
check(oidc(JETONS[T_PROBE]) == 403,
      "depot: `probe` reste refuse au login OIDC")
_porte_depot.close()

_deck_srv.shutdown()
shutil.rmtree(_root, ignore_errors=True)
shutil.rmtree(_cfg_dir, ignore_errors=True)
sys.exit(0 if ok else 1)
