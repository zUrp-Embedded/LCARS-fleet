#!/usr/bin/env python3
# actif — le banc des entrees apprises du deck : de l'arrivee d'un navigateur a sa session ouverte
#
# POURQUOI CE FICHIER. Un humain du LAN entre par une adresse que personne n'a declaree (une adresse
# de la machine, un relais Windows devant un WSL, un port publie, une redirection de routeur). La
# forge ne renvoie que vers les `redirect_uris` enregistres de l'application OAuth2 du deck,
# compares a la chaine exacte : le deck apprend l'entree a l'arrivee, en la faisant enregistrer par
# le service d'autorite, et le `PATCH` qui l'enregistre REGENERE le secret du client.
#
# CE QUI EST JOUE, ET CONTRE QUOI. Le VRAI deck (`console-deck.py`) et le VRAI service d'autorite
# (`catalogue-executor.py`), relies par une vraie socket unix, contre une forge de banc qui se
# conduit comme Gitea 1.26.1 sur les trois points qui comptent :
#   · l'autorisation refuse un `redirect_uri` qui n'est pas, A LA CHAINE EXACTE, dans la liste ;
#   · chaque `PATCH /user/applications/oauth2/{id}` regenere le secret et le rend ;
#   · l'echange du code exige le secret EN VIGUEUR et le `redirect_uri` de l'autorisation.
# Le « navigateur » est ce fichier : il suit les redirections a la main, parce que la redirection
# EST la mesure.

import http.client
import importlib.util
import io
import json
import os
import secrets
import shutil
import socket
import sys
import tempfile
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Le banc parle a des serveurs de la loopback : un mandataire de l'environnement les intercepterait.
for _v in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_v, None)

HERE = os.path.dirname(os.path.abspath(__file__))
SERVICES = os.path.join(HERE, "..", "..", "services")
DECK_SRC = os.path.join(SERVICES, "console-deck.py")
AUTH_SRC = os.path.join(SERVICES, "catalogue-executor.py")

ok = True


def check(cond, label):
    global ok
    print(("PASS: " if cond else "FAIL: ") + label)
    if not cond:
        ok = False


for _src in (DECK_SRC, AUTH_SRC):
    if not os.path.isfile(_src):
        print("FAIL: %s introuvable — sujet manquant" % _src)
        sys.exit(1)

WORK = tempfile.mkdtemp(prefix="lcars-entree-")
OIDC = os.path.join(WORK, "deck-oidc.json")
ENTRANCES = os.path.join(WORK, "deck", "entrances.json")
os.makedirs(os.path.dirname(ENTRANCES))
SOCK = os.path.join(WORK, "run", "entrance.sock")
SYSTEM_TOKEN = os.path.join(WORK, "system.token")
SYSTEM_VALUE = "banc-jeton-systeme"
with open(SYSTEM_TOKEN, "w") as fh:
    fh.write(SYSTEM_VALUE + "\n")

# ─── LE JOURNAL, CAPTURE ────────────────────────────────────────────────────────────────────────
# Les deux services ecrivent sur `sys.stderr` au moment de l'appel : le remplacer ici capture les
# deux journaux, threads compris. On le recopie aussi, pour que le rouge se lise.


class Tee(io.TextIOBase):
    def __init__(self, real):
        self.real, self.buf, self.lock = real, [], threading.Lock()

    def write(self, s):
        with self.lock:
            self.buf.append(s)
        return self.real.write(s)

    def flush(self):
        self.real.flush()

    def text(self):
        with self.lock:
            return "".join(self.buf)


JOURNAL = Tee(sys.stderr)
sys.stderr = JOURNAL

# ─── LA FORGE DE BANC ───────────────────────────────────────────────────────────────────────────
CID = "c1d0c1d0-0000-4000-8000-00000000d0c1"
HOMONYME = "c1d0c1d0-0000-4000-8000-0000000a0a0a"
AUTRE = "c1d0c1d0-0000-4000-8000-0000000b0b0b"
APPS = {}
SECRETS = []          # tout secret que la forge a jamais emis — aucun ne doit fuir
PATCHES = []          # (id, corps) de chaque PATCH recu
API_AUTH = []         # l'en-tete Authorization de chaque appel a l'API
CODES = {}            # code -> (client_id, redirect_uri)
ECHANGES = []         # (ok, raison) de chaque echange de code


def nouveau_secret():
    s = "gto_" + secrets.token_hex(16)
    SECRETS.append(s)
    return s


def reset_forge(nos_retours, homonyme_retours=None):
    APPS.clear()
    PATCHES.clear()
    APPS[7] = {"id": 7, "name": "lcars-deck", "client_id": CID, "client_secret": nouveau_secret(),
               "redirect_uris": list(nos_retours), "confidential_client": True,
               "skip_secondary_authorization": False}
    APPS[9] = {"id": 9, "name": "lcars-deck", "client_id": HOMONYME,
               "client_secret": nouveau_secret(),
               "redirect_uris": list(homonyme_retours or ["http://10.9.9.9:20999/auth/callback"]),
               "confidential_client": True, "skip_secondary_authorization": False}
    APPS[11] = {"id": 11, "name": "autre-application", "client_id": AUTRE,
                "client_secret": nouveau_secret(), "redirect_uris": ["http://10.8.8.8/cb"],
                "confidential_client": True, "skip_secondary_authorization": False}
    return APPS[7]["client_secret"]


def vue(app, avec_secret):
    v = {k: app[k] for k in ("id", "name", "client_id", "redirect_uris", "confidential_client",
                             "skip_secondary_authorization")}
    # Gitea ne rend le secret qu'a la creation et a la mise a jour ; la liste porte un champ vide.
    v["client_secret"] = app["client_secret"] if avec_secret else ""
    return v


class Forge(BaseHTTPRequestHandler):
    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _corps(self):
        return self.rfile.read(int(self.headers.get("Content-Length") or 0))

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        q = urllib.parse.parse_qs(url.query)
        if url.path == "/api/v1/user/applications/oauth2":
            API_AUTH.append(self.headers.get("Authorization"))
            page = int((q.get("page") or ["1"])[0])
            return self._json(200, [vue(a, False) for a in APPS.values()] if page == 1 else [])
        if url.path == "/login/oauth/authorize":
            cid = (q.get("client_id") or [""])[0]
            retour = (q.get("redirect_uri") or [""])[0]
            app = next((a for a in APPS.values() if a["client_id"] == cid), None)
            # LA COMPARAISON EXACTE, sans motif : c'est elle qui fermait la porte.
            if app is None or retour not in app["redirect_uris"]:
                return self._json(400, {"error": "invalid_request", "uri": retour})
            code = secrets.token_hex(8)
            CODES[code] = (cid, retour)
            self.send_response(302)
            self.send_header("Location", retour + "?" + urllib.parse.urlencode(
                {"code": code, "state": (q.get("state") or [""])[0]}))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return None
        if url.path in ("/login/oauth/userinfo", "/api/v1/user"):
            return self._json(200, {"sub": "1", "preferred_username": "zoe", "login": "zoe",
                                    "groups": ["lcars", "lcars:humans"], "is_admin": False})
        return self._json(404, {})

    def do_POST(self):
        url = urllib.parse.urlsplit(self.path)
        if url.path != "/login/oauth/access_token":
            return self._json(404, {})
        f = {k: v[0] for k, v in urllib.parse.parse_qs(self._corps().decode()).items()}
        app = next((a for a in APPS.values() if a["client_id"] == f.get("client_id")), None)
        lie = CODES.pop(f.get("code", ""), None)
        if app is None or f.get("client_secret") != app["client_secret"]:
            ECHANGES.append((False, "secret"))
            return self._json(401, {"error": "invalid_client"})
        if lie is None or lie != (f.get("client_id"), f.get("redirect_uri")):
            ECHANGES.append((False, "code"))
            return self._json(400, {"error": "invalid_grant"})
        ECHANGES.append((True, ""))
        return self._json(200, {"access_token": "at-" + secrets.token_hex(4), "token_type": "bearer"})

    def do_PATCH(self):
        API_AUTH.append(self.headers.get("Authorization"))
        ident = int(self.path.rstrip("/").rsplit("/", 1)[-1])
        corps = json.loads(self._corps() or b"{}")
        PATCHES.append((ident, corps))
        app = APPS.get(ident)
        if app is None:
            return self._json(404, {})
        app["name"] = corps["name"]
        app["redirect_uris"] = list(corps["redirect_uris"])
        # Comme Gitea : un champ absent vaut false, et le secret est REGENERE a chaque mise a jour.
        app["confidential_client"] = bool(corps.get("confidential_client"))
        app["skip_secondary_authorization"] = bool(corps.get("skip_secondary_authorization"))
        app["client_secret"] = nouveau_secret()
        return self._json(200, vue(app, True))

    def log_message(self, *a):
        pass


forge = ThreadingHTTPServer(("127.0.0.1", 0), Forge)
threading.Thread(target=forge.serve_forever, daemon=True).start()
FPORT = forge.server_port
FORGE_INTERNE = "http://127.0.0.1:%d" % FPORT

# ─── LES DEUX SERVICES, POUR DE VRAI ────────────────────────────────────────────────────────────
os.environ.update(
    LCARS_DECK_ENTRANCE_SOCKET=SOCK,
    LCARS_DECK_ENTRANCES_FILE=ENTRANCES,
    LCARS_SYSTEM_TOKEN_FILE=SYSTEM_TOKEN,
    FORGE_BASE_URL=FORGE_INTERNE,
    LCARS_CATALOGUE_SOCKET=os.path.join(WORK, "run", "catalogue.sock"),
    LCARS_DECK_OIDC_FILE=OIDC,
)


def charger(nom, src):
    spec = importlib.util.spec_from_file_location(nom, src)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


autorite = charger("autorite_banc", AUTH_SRC)
deck = charger("deck_banc", DECK_SRC)
MOI = autorite.login_of(os.getuid())
autorite.DEPOSIT_PEER = MOI
_srv = autorite.bind(SOCK, "lcars-banc-groupe-absent")
threading.Thread(target=autorite.serve_forever, args=(_srv, autorite.serve_entrance),
                 daemon=True).start()

dsrv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=dsrv.serve_forever, daemon=True).start()
DPORT = dsrv.server_port

LOOPBACK = ["http://127.0.0.1:%d/auth/callback" % DPORT, "http://localhost:%d/auth/callback" % DPORT]
REPONSES = []   # tout ce que le deck a rendu au navigateur : en-tetes et corps


def poser_config(public_url, retours=None, secret=None):
    with open(OIDC, "w") as fh:
        json.dump({"client_id": CID, "client_secret": secret or APPS[7]["client_secret"],
                   "public_url": public_url, "internal_url": FORGE_INTERNE,
                   "redirect_uris": list(retours if retours is not None else LOOPBACK)}, fh)
    deck.OIDC_CONFIG = OIDC


def vider_entrees(etat=None):
    if etat is None:
        if os.path.exists(ENTRANCES):
            os.unlink(ENTRANCES)
        return
    with open(ENTRANCES, "w") as fh:
        json.dump(etat, fh)


def entrees():
    try:
        with open(ENTRANCES) as fh:
            return json.load(fh)
    except FileNotFoundError:
        return None


def demander(port, path, host, cookie=None):
    """Une requete du navigateur, sous l'en-tete `Host` de son entree. Rend (code, en-tetes, corps)."""
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
    h = {"Host": host}
    if cookie:
        h["Cookie"] = cookie
    c.request("GET", path, headers=h)
    r = c.getresponse()
    corps = r.read().decode("utf-8", "replace")
    en_tetes = {k: v for k, v in r.getheaders()}
    c.close()
    if port == DPORT:
        REPONSES.append(json.dumps(en_tetes) + corps)
    return r.status, en_tetes, corps


def commencer(host):
    """`/auth/login` par cette entree, puis l'autorisation de la forge. Rend (code, Location, retour)."""
    code, h, corps = demander(DPORT, "/auth/login", host)
    if code != 302:
        return code, None, corps
    loc = h.get("Location", "")
    u = urllib.parse.urlsplit(loc)
    # Le navigateur joint la forge a l'adresse que le deck lui donne ; dans ce banc elle ecoute sur
    # la loopback, et c'est l'hote de `Location` qui se mesure (`browser_forge`), pas son reseau.
    fcode, fh, fcorps = demander(FPORT, u.path + "?" + u.query, u.netloc)
    if fcode != 302:
        return fcode, loc, fcorps
    return 302, loc, fh["Location"]


def finir(host, retour):
    """Le retour de la forge vers le deck : l'echange du code. Rend (code, cookie de session)."""
    u = urllib.parse.urlsplit(retour)
    code, h, _ = demander(DPORT, u.path + "?" + u.query, host)
    cookie = h.get("Set-Cookie", "")
    return code, cookie if cookie.startswith(deck.SESSION_COOKIE + "=") else ""


def parcours(host, label):
    """De bout en bout. Rend True si la session est ouverte."""
    code, loc, retour = commencer(host)
    attendu = "http://%s/auth/callback" % host
    check(code == 302 and retour and retour.startswith(attendu + "?"),
          "%s : la forge renvoie vers %s (vu: %s %s)" % (label, attendu, code, (retour or "")[:80]))
    if code != 302:
        return False
    fin, cookie = finir(host, retour)
    check(fin == 302 and bool(cookie), "%s : l'echange du code reussit, la session est ouverte (vu: %d)"
          % (label, fin))
    return bool(cookie)


# ─── 0. LA BORNE, LA MEME DES DEUX COTES ────────────────────────────────────────────────────────
TABLE = [
    ("10.1.2.3:8080", True), ("10.0.0.1", True), ("172.16.0.1:20999", True),
    ("172.31.255.255", True), ("192.168.7.20", True), ("169.254.3.4:9000", True),
    ("[fd12:3456::7]:8443", True), ("[fc00::1]", True),
    ("172.15.0.1", False), ("172.32.0.1", False), ("192.169.0.1", False), ("11.0.0.1", False),
    ("203.0.113.5:20999", False), ("8.8.8.8", False),
    ("127.0.0.1:20999", False), ("localhost:20999", False), ("[::1]:20999", False),
    ("[fe80::1]", False), ("[::ffff:10.0.0.1]", False),
    ("macbook.local:20999", False), ("poste", False), ("10.0.0.1.nip.io", False),
    ("[FD12::7]", False), ("[fd12:0:0::7]", False), ("[fd12:0000::7]", False), ("fd12::7", False), ("[10.0.0.1]", False), ("010.0.0.1", False),
    ("10.0.0.1:0", False), ("10.0.0.1:65536", False), ("10.0.0.1:080", False), ("10.0.0.1:", False),
    ("10.0.0.1 x", False), ("", False),
]
for h, attendu in TABLE:
    d, a = deck.entrance_learnable(h), autorite.entrance_learnable(h)
    check(d == attendu and a == attendu,
          "borne « %s » : %s des deux cotes (deck %s, autorite %s)" % (h, attendu, d, a))

# ─── 1. UNE ENTREE PRIVEE EST APPRISE ET ABOUTIT ────────────────────────────────────────────────
S0 = reset_forge(LOOPBACK)
vider_entrees()
poser_config("http://localhost:%d" % FPORT)

CAS = [("10.1.2.3:8080", "IPv4 de 10/8, port different de celui du deck"),
       ("192.168.7.20", "IPv4 de 192.168/16, sans port"),
       ("[fd12:3456::7]:8443", "ULA IPv6"),
       ("172.20.1.1:%d" % DPORT, "IPv4 de 172.16/12, au port du deck"),
       ("169.254.3.4:9000", "IPv4 de 169.254/16")]
for host, label in CAS:
    avant = len(PATCHES)
    parcours(host, label)
    check(len(PATCHES) == avant + 1, "%s : UNE ecriture sur la forge (vu: %d)" % (label, len(PATCHES) - avant))
    check("http://%s/auth/callback" % host in APPS[7]["redirect_uris"],
          "%s : le retour est enregistre sur l'application du deck" % label)

etat = entrees()
check(etat is not None and etat.get("entrances") == ["http://%s/auth/callback" % h for h, _ in CAS],
      "les entrees apprises sont tenues, de la plus ancienne a la plus recente")
check(etat is not None and etat.get("client_id") == CID and etat.get("client_secret") == APPS[7]["client_secret"],
      "le fichier porte le secret EN VIGUEUR, lie a notre client_id")
check(all(u in APPS[7]["redirect_uris"] for u in LOOPBACK), "la loopback declaree reste enregistree")
check(all(p[1].get("confidential_client") is True for p in PATCHES),
      "chaque PATCH garde le client CONFIDENTIEL (un champ absent vaudrait false)")
check(APPS[7]["confidential_client"] is True, "et la forge le voit toujours confidentiel")

# Un second passage par une entree deja apprise : aucune ecriture.
avant = len(PATCHES)
for host, label in CAS[:3]:
    parcours(host, "second passage, " + label)
check(len(PATCHES) == avant, "un second passage par la meme entree n'ecrit RIEN sur la forge (vu: %d)"
      % (len(PATCHES) - avant))

# ─── 2. LE NAVIGATEUR VA VERS LA FORGE PAR L'HOTE DE SON ENTREE ─────────────────────────────────
code, loc, _ = commencer("10.1.2.3:8080")
check(loc and loc.startswith("http://10.1.2.3:%d/login/oauth/authorize?" % FPORT),
      "public_url loopback : l'autorisation porte l'hote de la requete, au port de la forge (vu: %s)"
      % (loc or "")[:60])
code, _, corps = demander(DPORT, "/", "10.1.2.3:8080")
check(code == 200 and ('href="http://10.1.2.3:%d"' % FPORT) in corps,
      "public_url loopback : la page de login mene a la forge par l'hote de la requete")
code, h, _ = demander(DPORT, "/auth/logout", "10.1.2.3:8080")
check(h.get("Location") == "http://10.1.2.3:%d/user/logout" % FPORT,
      "public_url loopback : la deconnexion aussi (vu: %s)" % h.get("Location"))
code, h, _ = demander(DPORT, "/auth/logout", "macbook.local:%d" % DPORT)
check(h.get("Location") == "http://macbook.local:%d/user/logout" % FPORT,
      "un nom d'entree vaut aussi pour la forge (vu: %s)" % h.get("Location"))
code, h, _ = demander(DPORT, "/auth/logout", "127.0.0.1:%d" % DPORT)
check(h.get("Location") == "http://localhost:%d/user/logout" % FPORT,
      "un Host loopback laisse public_url tel quel (vu: %s)" % h.get("Location"))

for public, nature in (("http://192.168.1.50:3000", "privee"), ("http://203.0.113.9:3000", "publique")):
    poser_config(public, retours=APPS[7]["redirect_uris"])
    code, h, _ = demander(DPORT, "/auth/login", "10.1.2.3:8080")
    check(h.get("Location", "").startswith(public + "/login/oauth/authorize?"),
          "public_url %s non loopback : l'autorisation reste sur %s (vu: %s)"
          % (nature, public, h.get("Location", "")[:50]))
    code, _, corps = demander(DPORT, "/", "10.1.2.3:8080")
    check(('href="%s"' % public) in corps, "public_url %s : la page de login aussi" % nature)
    code, h, _ = demander(DPORT, "/auth/logout", "10.1.2.3:8080")
    check(h.get("Location") == public + "/user/logout", "public_url %s : la deconnexion aussi" % nature)

check(deck.browser_forge("http://localhost:3000/", "[fd12::7]:20999") == "http://[fd12::7]:3000",
      "browser_forge : un hote IPv6 garde ses crochets")
check(deck.browser_forge("http://127.0.0.1", "10.1.2.3:20999") == "http://10.1.2.3",
      "browser_forge : sans port dans public_url, aucun port n'est invente")
check(deck.browser_forge("http://localhost:3000", "evil.example/x:1") == "http://localhost:3000",
      "browser_forge : un Host d'une forme inattendue n'est pas recopie")
check(deck.browser_forge("http://localhost:3000", None) == "http://localhost:3000",
      "browser_forge : sans Host, public_url")

# ─── 3. LE SECRET SUIT ──────────────────────────────────────────────────────────────────────────
# Deux entrees nouvelles, et un login commence ENTRE les deux : son code s'echange apres la seconde
# regeneration du secret.
S0 = reset_forge(LOOPBACK)
vider_entrees()
poser_config("http://localhost:%d" % FPORT, secret=S0)
code, _, retour_e1 = commencer("10.20.0.1:20999")
secret_e1 = APPS[7]["client_secret"]
check(code == 302 and secret_e1 != S0, "premiere entree nouvelle : apprise, le secret a change")
code2, _, retour_e2 = commencer("192.168.20.2:20999")
check(code2 == 302 and APPS[7]["client_secret"] not in (S0, secret_e1),
      "seconde entree nouvelle : apprise, le secret a change encore")
fin, cookie = finir("10.20.0.1:20999", retour_e1)
check(fin == 302 and bool(cookie),
      "le login commence AVANT la seconde regeneration s'echange avec le secret en vigueur (vu: %d)" % fin)
check(ECHANGES and ECHANGES[-1] == (True, ""), "et la forge a accepte ce secret-la")
fin, cookie = finir("192.168.20.2:20999", retour_e2)
check(fin == 302 and bool(cookie), "le login de la seconde entree aboutit aussi")

# Contre-epreuve : le secret de deck-oidc.json, seul, ne passe plus — c'est bien l'etat appris qui
# porte le secret vivant.
cfg, _ = deck.oidc_config()
check(cfg["client_secret"] == APPS[7]["client_secret"], "oidc_config rend le secret en vigueur")
with open(OIDC) as fh:
    check(json.load(fh)["client_secret"] != APPS[7]["client_secret"],
          "contre-epreuve : deck-oidc.json porte encore l'ancien secret")
# Un client repose par deck-oidc.sh (autre client_id) : le secret appris ne s'applique plus.
_cfg = {"client_id": "repose", "client_secret": "neuf", "redirect_uris": ["a"]}
deck.merge_entrances(_cfg, entrees())
check(_cfg["client_secret"] == "neuf" and _cfg["redirect_uris"][0] == "a"
      and len(_cfg["redirect_uris"]) == 3,
      "un secret appris pour un AUTRE client_id est ignore ; les retours appris restent")

# ─── 5. LA BORNE ────────────────────────────────────────────────────────────────────────────────
avant = len(PATCHES)
for host, label in (("203.0.113.5:20999", "un hote public"), ("macbook.local:20999", "un nom .local"),
                    ("poste:20999", "un nom de machine"), ("127.0.0.1:12345", "une autre loopback")):
    code, _, corps = demander(DPORT, "/auth/login", host)
    check(code == 409 and "CETTE ENTREE N'EST PAS DECLAREE" in corps and "LCARS_DECK_ORIGINS" in corps,
          "%s : la page de refus actuelle, qui nomme LCARS_DECK_ORIGINS (vu: %d)" % (label, code))
check(len(PATCHES) == avant, "aucun de ces refus n'ecrit sur la forge")

# Une entree declaree par LCARS_DECK_ORIGINS (un nom) passe sans rien apprendre.
poser_config("http://localhost:%d" % FPORT, retours=LOOPBACK + ["http://poste:20999/auth/callback"],
             secret=S0)
APPS[7]["redirect_uris"].append("http://poste:20999/auth/callback")
code, h, _ = demander(DPORT, "/auth/login", "poste:20999")
check(code == 302 and len(PATCHES) == avant, "un nom DECLARE passe, sans ecriture (vu: %d)" % code)

# La 33e entree : la plus ancienne sort, de la forge comme du fichier ; les declarees restent.
trente_deux = ["http://10.33.0.%d:20999/auth/callback" % i for i in range(1, 33)]
S0 = reset_forge(LOOPBACK + trente_deux)
vider_entrees({"client_id": CID, "client_secret": S0, "entrances": trente_deux})
poser_config("http://localhost:%d" % FPORT, secret=S0)
parcours("10.33.1.1:20999", "la 33e entree")
etat = entrees()
check(len(etat["entrances"]) == 32 and etat["entrances"][0] == trente_deux[1]
      and etat["entrances"][-1] == "http://10.33.1.1:20999/auth/callback",
      "au plus 32 apprises : la plus ancienne sort du fichier")
check(trente_deux[0] not in APPS[7]["redirect_uris"] and trente_deux[1] in APPS[7]["redirect_uris"],
      "et de la forge")
check(all(u in APPS[7]["redirect_uris"] for u in LOOPBACK), "les entrees declarees ne sortent pas")
code, _, _ = demander(DPORT, "/auth/login", "10.33.0.1:20999")
check(code == 302 and trente_deux[0] in APPS[7]["redirect_uris"],
      "l'entree sortie revient si on repasse par elle")

# ─── 6. LES ECRITURES NE VISENT QUE L'APPLICATION DU DECK ──────────────────────────────────────
check(PATCHES and all(p[0] == 7 for p in PATCHES), "chaque PATCH vise l'id de NOTRE client_id")
check(APPS[9]["redirect_uris"] == ["http://10.9.9.9:20999/auth/callback"],
      "l'application homonyme garde ses retours")
check(all(a == "token " + SYSTEM_VALUE for a in API_AUTH), "la forge n'est appelee que sous le jeton systeme")


def fil(ligne, attente=0.0):
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.settimeout(30)
    c.connect(SOCK)
    # `attente` : le client ecrit en retard. Une porte qui refuserait AVANT d'avoir lu sa ligne
    # aurait deja ferme, et l'ecriture leverait EPIPE — la course vue sur le runner (2026-11-28).
    time.sleep(attente)
    f = c.makefile("rw", encoding="utf-8", newline="\n")
    f.write(ligne + "\n")
    f.flush()
    r = f.readline().rstrip("\n")
    c.close()
    return r


avant = len(PATCHES)
check(fil("entrance %s 10.4.4.4" % AUTRE) == "FAIL:unknown_client",
      "un client_id d'une application d'un autre nom est refuse")
check(fil("entrance %s 10.4.4.4" % "inconnu-0000") == "FAIL:unknown_client",
      "un client_id que la forge ne connait pas est refuse")
check(fil("entrance %s 203.0.113.5" % CID) == "FAIL:not_private",
      "l'autorite REJUGE la borne : une adresse publique sur le fil est refusee")
check(fil("entrance %s macbook.local" % CID) == "FAIL:not_private", "un nom aussi")
check(fil("entrance %s" % CID) == "FAIL:bad_request", "une requete incomplete est refusee")
check(fil("entrance ../x 10.4.4.4") == "FAIL:bad_request", "un client_id d'une forme inattendue aussi")
check(len(PATCHES) == avant, "aucun de ces refus n'ecrit sur la forge")
# Une entree que la forge porte deja (une reponse perdue, un etat repris) : rien n'est reecrit, le
# secret en place reste le bon, et le fichier apprend qu'elle est des notres.
APPS[7]["redirect_uris"].append("http://10.6.6.6/auth/callback")
_secret = APPS[7]["client_secret"]
check(fil("entrance %s 10.6.6.6" % CID) == "OK:known" and len(PATCHES) == avant
      and APPS[7]["client_secret"] == _secret,
      "une entree deja enregistree n'est pas reecrite (OK:known, aucun PATCH, secret intact)")
check("http://10.6.6.6/auth/callback" in entrees()["entrances"], "et elle compte parmi les apprises")
autorite.DEPOSIT_PEER = "un-autre-service"
check(fil("entrance %s 10.4.4.4" % CID, attente=0.3) == "FAIL:not_the_deck",
      "seul le compte du deck est entendu — et le refus arrive meme a un client qui ecrit en retard")
autorite.DEPOSIT_PEER = MOI
check(fil("entrance %s 10.4.4.4" % HOMONYME) == "OK:learned" and APPS[9]["redirect_uris"][-1]
      == "http://10.4.4.4/auth/callback" and all(p[0] in (7, 9) for p in PATCHES),
      "temoin du temoin : le client_id DESIGNE l'application — c'est lui qui borne l'ecriture")

# L'autorite en panne : la page dit la cause, et ne renvoie personne vers la forge.
S0 = reset_forge(LOOPBACK)
vider_entrees()
poser_config("http://localhost:%d" % FPORT, secret=S0)
_sock = deck.ENTRANCE_SOCKET
deck.ENTRANCE_SOCKET = os.path.join(WORK, "run", "personne.sock")
code, _, corps = demander(DPORT, "/auth/login", "10.5.5.5:20999")
check(code == 503 and "PAS PU ETRE ENREGISTREE" in corps and "porte_fermee" in corps,
      "service d'autorite eteint : la page nomme la cause (vu: %d)" % code)
deck.ENTRANCE_SOCKET = _sock
os.rename(SYSTEM_TOKEN, SYSTEM_TOKEN + ".parti")
code, _, corps = demander(DPORT, "/auth/login", "10.5.5.5:20999")
check(code == 503 and "no_authority" in corps, "sans jeton systeme : la cause est nommee (vu: %d)" % code)
os.rename(SYSTEM_TOKEN + ".parti", SYSTEM_TOKEN)
check(not PATCHES, "ni l'une ni l'autre panne n'a ecrit sur la forge")
# Un service qui dit « apprise » sans que l'etat relu la porte : le recit se contredit, le deck
# n'envoie personne vers un retour qu'il ne voit pas enregistre.
_fichier = autorite.ENTRANCES_FILE
autorite.ENTRANCES_FILE = os.path.join(WORK, "ailleurs.json")
code, _, corps = demander(DPORT, "/auth/login", "10.5.5.6:20999")
check(code == 503 and "toujours_absente" in corps,
      "apprise selon le service, absente de l'etat relu : la cause est nommee (vu: %d)" % code)
autorite.ENTRANCES_FILE = _fichier

# ─── AUCUN SECRET NE FUIT ───────────────────────────────────────────────────────────────────────
journal = JOURNAL.text()
check(len(SECRETS) > 10, "garde d'instrument : la forge a emis %d secrets" % len(SECRETS))
check(not any(s in journal for s in SECRETS), "aucun secret n'apparait dans le journal des deux services")
check(not any(s in r for s in SECRETS for r in REPONSES),
      "aucun secret n'apparait dans une reponse du deck au navigateur (%d reponses lues)" % len(REPONSES))
check(SYSTEM_VALUE not in journal and not any(SYSTEM_VALUE in r for r in REPONSES),
      "ni le jeton systeme")

sys.stderr = JOURNAL.real
shutil.rmtree(WORK, ignore_errors=True)
print("ALL PASS" if ok else "SOME FAIL")
sys.exit(0 if ok else 1)
