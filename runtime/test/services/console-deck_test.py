#!/usr/bin/env python3
# actif — la sonde du deck du conteneur, et sa distinction a trois etats
#
# POURQUOI CE FICHIER. `console-deck.py` interrogeait le deck d'un humain avec `timeout=2` et
# rendait `None` sur n'importe quelle exception ; l'appelant en faisait `fleet=False` et la page
# affichait « fleet eteinte ». Un silence de deux secondes devenait donc une ASSERTION
# d'extinction. C'est le piege que le read-model du runtime a ferme par
# `:live | :deaf | :unavailable`, refait a deux cents lignes de la.
#
# CE QUI EST EPINGLE : la CAUSE discrimine, pas l'echec. Connexion refusee = personne n'ecoute =
# eteinte, et c'est une mesure. Timeout = on n'a PAS mesure, et la page doit le dire.
#
# Les trois etats sont produits contre de vraies sockets — un serveur qui repond, un port ferme, un
# socket qui accepte et se tait — parce qu'un stub d'exception prouverait seulement que le `except`
# est bien ecrit, pas que la bibliotheque leve ce qu'on croit.

import atexit
import hashlib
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


def load_deck():
    spec = importlib.util.spec_from_file_location("console_deck", DECK)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def serve_pods(pods):
    """Un vrai serveur HTTP qui rend la charge attendue. Rend son port."""

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps({"pods": pods}).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1], srv


def closed_port():
    """Un port sur lequel PERSONNE n'ecoute : bind pour le reserver, puis relache."""
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def silent_port():
    """Un socket qui ACCEPTE la connexion et ne repond jamais — le cas du timeout."""
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    port = s.getsockname()[1]

    def hold():
        try:
            conn, _ = s.accept()
            time.sleep(30)
            conn.close()
        except OSError:
            pass

    threading.Thread(target=hold, daemon=True).start()
    return port, s


# Un sujet absent est un ECHEC NOMME, pas un `FileNotFoundError` a l'import : celui-la sortirait 1
# sans une seule ligne `FAIL:`, un rouge qui n'explique pas de quoi il est fait.
if not os.path.isfile(DECK):
    print("FAIL: console-deck.py introuvable (%s) — sujet manquant" % DECK)
    sys.exit(1)

deck = load_deck()
check(hasattr(deck, "fleet_pods"), "console-deck.py se charge et expose fleet_pods")

# ─── LA SONDE PARLE A UNE SOCKET, PLUS A UN PORT — 6-072 ───────────────────────────────────────
# CE BLOC EST REMPLACE, PAS COMPLETE. Il epinglait `{"ports": {"deck": <port>}}` : ce contrat
# n'existe plus, le deck d'observation n'a plus d'adresse. Garder les deux formes aurait epingle un
# transport que plus rien n'honore.
#
# CE QUI SURVIT INTACT, ET C'EST L'ESSENTIEL DE CE FICHIER : la discrimination par la CAUSE. Une
# fleet eteinte est un etat NOMINAL ; un deck qu'on n'a pas pu joindre est une mesure RATEE. Les
# causes changent de nature avec AF_UNIX, la regle non.
#
# ⚠ ET IL Y EN A UNE DE PLUS, SANS EQUIVALENT TCP : `EACCES`. Sur un port, ne pas avoir le droit de
# se connecter n'existe pas ; sur une socket, c'est le mode du repertoire qui tranche. La ranger
# dans « eteinte » aurait recree exactement le mensonge que ce fichier a ferme.
sock_probe_root = tempfile.mkdtemp(dir="/tmp", prefix="lcp.")
deck.CONSOLE_SOCK_ROOT = sock_probe_root


def serve_pods_unix(login, pods, projection=None, claude=None, usage=None, history=None):
    """
    Un vrai serveur HTTP sur la socket AF_UNIX de cet humain, servant LES DEUX routes du deck.

    Les deux, parce que le landing en consomme deux : `/api/pods` alimente un panneau, la projection
    les six autres. Une doublure qui n'aurait servi que les pods aurait laisse passer un rendu qui
    perd six panneaux. Et `/api/claude-login` quand `claude` le dit (sinon 404, une fleet d'avant).
    """

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            code = 200
            if self.path.startswith("/api/projection"):
                payload = projection if projection is not None else {"_status": "live", "total": 0}
            elif self.path.startswith("/api/claude-login"):
                payload = {"status": claude} if claude is not None else {"error": "not found"}
                code = 200 if claude is not None else 404
            elif self.path.startswith("/api/claude-usage"):
                payload = usage if usage is not None else {"error": "not found"}
                code = 200 if usage is not None else 404
            elif self.path.startswith("/api/usage-history"):
                payload = history if history is not None else {"error": "not found"}
                code = 200 if history is not None else 404
            else:
                payload = {"pods": pods}
            body = json.dumps(payload).encode()
            self.send_response(code)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    class S(ThreadingHTTPServer):
        address_family = socket.AF_UNIX

        # `HTTPServer.server_bind` derive un nom d'hote de `server_address[:2]`, ce qui n'a aucun
        # sens pour un chemin. On garde le bind de socketserver et on pose les deux champs a la main.
        def server_bind(self):
            socketserver.TCPServer.server_bind(self)
            self.server_name = "lcars"
            self.server_port = 0

    d = os.path.join(sock_probe_root, login)
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "deck.sock")
    if os.path.exists(path):
        os.unlink(path)
    srv = S(path, H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


live_srv = serve_pods_unix("zoe", [{"pod_id": "a"}, {"pod_id": "b"}])
status, pods = deck.fleet_pods({"human": "zoe"})
check(status == "live", "un deck qui repond sur SA socket -> 'live' (vu: %s)" % status)
check(len(pods) == 2, "les pods rendus sont ceux du deck (vu: %d)" % len(pods))
live_srv.shutdown()
live_srv.server_close()

# PAS DE SOCKET = personne n'ecoute, et c'est une MESURE : le listener retire son fichier en
# s'arretant, precisement pour rendre cet etat lisible.
status, pods = deck.fleet_pods({"human": "absent"})
check(status == "off", "socket ABSENTE -> 'off' : personne n'ecoute (vu: %s)" % status)
check(pods == [], "'off' ne fabrique aucun pod")

# SOCKET RESIDUELLE d'un BEAM tue : le fichier survit, plus personne n'accepte. Meme verdict, autre
# chemin — et c'est le cas qui n'existait pas du tout avec un port, ou le noyau reclame la ressource.
_d = os.path.join(sock_probe_root, "residu")
os.makedirs(_d, exist_ok=True)
_stale = socket.socket(socket.AF_UNIX)
_stale.bind(os.path.join(_d, "deck.sock"))
_stale.close()
status, _ = deck.fleet_pods({"human": "residu"})
check(status == "off", "socket RESIDUELLE (fichier sans ecoutant) -> 'off' (vu: %s)" % status)

# ⚠ L'ETAT NEUF. Le deck ecoute ; on n'a pas le droit d'ouvrir. Le repertoire en 0000 reproduit
# exactement ce que produirait un landing sans son groupe supplementaire, ou un repertoire d'humain
# au mauvais mode.
_dn = os.path.join(sock_probe_root, "interdit")
os.makedirs(_dn, exist_ok=True)
_denied_srv = None
try:
    _denied_srv = serve_pods_unix("interdit", [])
    os.chmod(_dn, 0o000)
    status, pods = deck.fleet_pods({"human": "interdit"})
    check(status == "denied",
          "ouverture REFUSEE -> 'denied', jamais 'off' : le deck ecoute, c'est nous qui n'entrons "
          "pas (vu: %s)" % status)
    check(pods == [], "'denied' ne fabrique aucun pod")
finally:
    os.chmod(_dn, 0o755)
    if _denied_srv:
        _denied_srv.shutdown()
        _denied_srv.server_close()

# UN ECOUTANT QUI SE TAIT -> 'unknown', jamais 'off'. LE test de ce fichier : ce cas rendait
# « fleet eteinte », c'est-a-dire une assertion d'extinction tiree d'une absence de reponse.
_ds = os.path.join(sock_probe_root, "muet")
os.makedirs(_ds, exist_ok=True)
_silent = socket.socket(socket.AF_UNIX)
_silent.bind(os.path.join(_ds, "deck.sock"))
_silent.listen(1)
threading.Thread(target=lambda: (_silent.accept(), time.sleep(30)), daemon=True).start()
t0 = time.monotonic()
status_muet, pods = deck.fleet_pods({"human": "muet"})
elapsed = time.monotonic() - t0
check(status_muet == "unknown",
      "une socket qui accepte et se TAIT -> 'unknown', jamais 'off' (vu: %s)" % status_muet)
check(elapsed < 10, "la sonde reste bornee par son timeout (%.1fs)" % elapsed)
_silent.close()

# LES ETATS SONT DISTINCTS, ET ON COMPARE LES VERDICTS DEJA RENDUS — pas de nouvelle sonde. Premiere
# version de ce garde : il re-sondait « muet » APRES avoir ferme son ecoutant, ce qui rendait 'off'
# et faisait echouer un test qui avait raison. Un temoin qui mesure autre chose que ce qu'il annonce
# accuse le code a la place du harnais.
_seen = {status_muet, deck.fleet_pods({"human": "absent"})[0]}
check(len(_seen) == 2, "eteinte et non-mesuree ne sont PAS le meme etat (vu: %s)" % _seen)

# ─── LA PROJECTION : LA SECONDE SOURCE, ET SA CICATRICE ────────────────────────────────────────
# Six des sept panneaux du deck d'observation viennent de `/api/projection`, que ce landing
# n'appelait pas. Ce qui est epingle ici n'est pas « on l'appelle » mais ce qui rend l'appel utile :
# un read-model MORT rend `total:0` et des listes vides — exactement ce que rend une fleet paisible.
# Sans le `_status`, la page affirme le calme sur un aveuglement.
_ps = serve_pods_unix("proj_live", [], {"_status": "live", "total": 7, "stream": ["e1"]})
st, proj = deck.fleet_projection({"human": "proj_live"})
check(st == "live" and proj.get("total") == 7,
      "une projection saine remonte avec son contenu (vu: %s, total=%s)" % (st, proj.get("total")))
_ps.shutdown()
_ps.server_close()

_pd = serve_pods_unix("proj_deaf", [], {"_status": "deaf", "total": 0, "stream": []})
st, proj = deck.fleet_projection({"human": "proj_deaf"})
check(st == "deaf",
      "un read-model SOURD est rendu 'deaf', PAS 'live' : flux fige, pas flotte calme (vu: %s)" % st)
check(proj.get("total") == 0,
      "et sa charge vide traverse quand meme — c'est le statut qui la qualifie, pas l'inverse")
_pd.shutdown()
_pd.server_close()

st, _ = deck.fleet_projection({"human": "absent"})
check(st == "off", "pas de socket -> 'off' pour la projection aussi (vu: %s)" % st)

# `state()` EXPOSE LES DEUX STATUTS SEPAREMENT. Le transport peut etre bon et le flux fige : un seul
# champ ne peut pas porter les deux, et les aplatir rendrait le cas sourd invisible depuis la page.
_full = serve_pods_unix("zoe", [{"pod_id": "a"}], {"_status": "deaf", "total": 0})
# ─── `humans()` DEMANDE LA LISTE, IL NE LA RECONSTRUIT PLUS ──────────────────────────────────────
# Ce bloc execute le VRAI chemin. La fonction portait sa propre regle (`/etc/passwd`, uid < 65000,
# shell en bash|sh|zsh) en affirmant servir « la meme population que console.sh » — faux sur trois
# bornes, dont celle qui mordait : un compte SANS home etait liste ici et refuse par le script, donc
# le deck affichait un siege dont aucune console n'avait jamais ete demarree.
#
# ⚠ ET RIEN N'EXECUTAIT CE CHEMIN : les 14 sites de test remplacent `deck.humans`. Une fonction que
# toute la suite stube est une fonction que la suite ne verifie pas — c'est l'onglet admin de ce
# matin, dans un autre fichier.
_hdir = tempfile.mkdtemp(prefix="lcars-humans.")
atexit.register(shutil.rmtree, _hdir, ignore_errors=True)


def _fake_humans_sh(name, body):
    p = os.path.join(_hdir, name)
    with open(p, "w") as fh:
        fh.write("#!/usr/bin/env bash\n" + body)
    os.chmod(p, 0o755)
    return p


_humans_sh_saved = deck.HUMANS_SH
deck.HUMANS_SH = _fake_humans_sh("ok.sh", "printf 'zoe 1015 /home/zoe\\nmax 1016 /home/max\\n'\n")
_parsed = deck.humans()
check([h["human"] for h in _parsed] == ["zoe", "max"],
      "humans() rend ce que le SCRIPT dit, dans l'ordre des uid (vu: %s)"
      % [h["human"] for h in _parsed])
check(_parsed[0]["uid"] == 1015 and _parsed[0]["home"] == "/home/zoe",
      "et il en prend l'uid ET le home — le home est deja VALIDE par le script, on ne le re-derive pas")

# ⚠ LA DISTINCTION QUI PORTE TOUT : un script qui echoue n'est pas un conteneur sans humains. Repondre
# `[]` ferait dire a la porte « tu n'as pas de siege » a tout le monde, ce qui accuse le convergeur
# d'un tort qui n'est pas le sien, aupres de gens qui n'ont rien a corriger.
deck.HUMANS_SH = _fake_humans_sh("bad.sh", "echo boom >&2\nexit 3\n")
try:
    deck.humans()
    check(False, "un script en ECHEC doit lever, pas rendre une liste vide")
except OSError as _e:
    check("exited 3" in str(_e), "un script en ECHEC leve et NOMME son code de sortie (vu: %s)" % _e)

deck.HUMANS_SH = _fake_humans_sh("junk.sh", "printf 'pas-un-uid abc /home/x\\nzoe 1015 /home/zoe\\n'\n")
check([h["human"] for h in deck.humans()] == ["zoe"],
      "une ligne qui n'a pas la forme attendue est IGNOREE, elle ne fabrique pas un humain")

deck.HUMANS_SH = _humans_sh_saved

_real_humans = deck.humans
deck.humans = lambda: [{"human": "zoe", "uid": 1001, "home": "/nonexistent", "ports": {}}]
try:
    st = deck.state(only="zoe")
    h0 = st["humans"][0]
    check(h0["fleet_status"] == "live",
          "le transport est vivant (vu: %s)" % h0["fleet_status"])
    check(h0["projection_status"] == "deaf",
          "ET la projection est sourde — deux champs, deux verites (vu: %s)"
          % h0["projection_status"])
finally:
    deck.humans = _real_humans
    _full.shutdown()
    _full.server_close()

# ─── LE RATTACHEMENT PROJET ────────────────────────────────────────────────────────────────────
# Le deck le derivait d'un montage `/home/projects.ops/` que `pod_mounts_env` a retire de tous les
# pods de projet : le scan ne repondait plus que pour les architectes, et son repli AFFIRMAIT
# « fleet-level » la ou il voulait dire « je ne sais pas ». Le slug vient desormais du runtime, qui
# le sait. Ces deux cas etaient MUETS dans ce corpus — c'est ce silence qui a laisse la derive
# vivre le temps qu'il a fallu pour la voir a l'oeil.
psrv = serve_pods_unix("proj", [
    {"pod_id": "p1", "role": "engineer", "phase": "ready", "project_slug": "vitrine"},
    {"pod_id": "p2", "role": "starfleet", "phase": "ready"},
])
_, pods = deck.fleet_pods({"human": "proj"})
by_id = {p["pod_id"]: p for p in pods}
check(
    by_id["p1"].get("project_slug") == "vitrine",
    "le slug publie par le runtime traverse la sonde (vu: %s)" % by_id["p1"].get("project_slug"),
)
check(
    by_id["p2"].get("project_slug") is None,
    "un pod fleet-level n'a pas de projet, et c'est une reponse du runtime",
)
psrv.shutdown()
psrv.server_close()



# ─── LA PORTE ──────────────────────────────────────────────────────────────────────────────────
# Le deck servait l'annuaire COMPLET des humains a qui l'ouvrait. La fleet etait deja cloisonnee
# par uid (un bloc de ports chacun) : identifier ne cree donc pas la separation, ca rend l'INDEX
# personnel. Ce qui est epingle ici, c'est exactement ce qu'une relecture ne verifie pas a l'oeil :
#
#  1. sans configuration, le deck ne sert RIEN — pas d'annuaire de repli qui rendrait l'absence
#     de configuration invisible ;
#  2. `/api/state` est filtre A LA SOURCE — un index qui n'affiche qu'un humain pendant que l'API
#     les sert tous n'a rien rendu personnel, il a cache une liste a un fetch de distance ;
#  3. un `state` inconnu au retour est REFUSE — sans ca, un tiers pose sa session dans le
#     navigateur de quelqu'un d'autre ;
#  4. un compte forge hors de l'equipe est reconnu ET refuse, et les deux se disent ;
#  5. membre de l'equipe SANS utilisateur systeme = le convergeur n'est pas passe, et ca se dit
#     autrement qu'un refus.
#
# La forge est simulee : le sujet du test est la porte, pas Gitea (dont le comportement est mesure
# sur banc, pas devine ici).
import urllib.error
import urllib.request

FAKE = {"login": "zoe", "groups": ["fleet", "lcars:humans"]}


def fake_forge():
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
            self._json(200, {"access_token": "at-probe", "token_type": "bearer",
                             "expires_in": 3600, "refresh_token": "rt-probe"})

        def do_GET(self):
            # Sert l'userinfo OIDC ET le /api/v1/user que forge_is_admin lit. `is_admin` defaut False
            # -> les tests qui ne le posent pas voient une session ordinaire (comportement d'avant).
            self._json(200, {"sub": "1", "preferred_username": FAKE["login"],
                             "groups": FAKE["groups"], "is_admin": FAKE.get("is_admin", False)})

        def log_message(self, *a):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1], srv


def start_deck():
    srv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1], srv


def fetch(port, path, cookie=None):
    """Rend (code, corps, headers) SANS suivre les redirections — la redirection EST la mesure."""

    class NoRedir(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a):
            return None

    req = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path))
    if cookie:
        req.add_header("Cookie", cookie)
    try:
        with urllib.request.build_opener(NoRedir).open(req, timeout=5) as r:
            return r.getcode(), r.read().decode("utf-8", "replace"), dict(r.headers)
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), dict(e.headers)


forge_port, forge_srv = fake_forge()
FORGE = "http://127.0.0.1:%d" % forge_port
# ⚠ HORS DU DEPOT, ET NETTOYE PAR `atexit` — LES DEUX MOITIES COMPTENT. Ces fichiers etaient ecrits
# dans la RACINE du depot (`HERE/..`) et effaces par un `os.unlink` en DERNIERE ligne du script.
# Deux consequences composees : (1) un run qui meurt avant la fin — une assertion qui leve, un
# module qui a perdu une fonction pendant une contre-epreuve — ne nettoie rien ; (2) le debris
# atterrit dans `git status`, c'est-a-dire exactement dans ce qu'un `git add -A` emporte sans qu'on
# l'ait regarde. Un test qui salit l'arbre de travail est un piege pour le commit suivant, pas une
# nuisance esthetique.
#
# LES DEUX MOITIES NE FONT PAS LE MEME TRAVAIL, et la mesure le dit : sous `SIGKILL`, `atexit` NE
# TOURNE PAS et le repertoire de /tmp reste — mais l'arbre du depot, lui, est propre. C'est donc
# l'EMPLACEMENT qui porte la garantie ; `atexit` n'est que l'hygiene, sur les sorties qu'il peut
# voir (fin normale et exception).
_cfg_dir = tempfile.mkdtemp(prefix="lcars-deck-oidc.")
atexit.register(shutil.rmtree, _cfg_dir, ignore_errors=True)
cfg_path = os.path.join(_cfg_dir, "client.json")

# (1) NON CONFIGURE : aucun repli, et le refus nomme ce qui manque.
deck.OIDC_CONFIG = cfg_path + ".absent"
dport, dsrv = start_deck()
code, body, _ = fetch(dport, "/")
check(code == 503, "sans client OAuth2 pose, le deck refuse de servir (vu: %d)" % code)
check("NON CONFIGURE" in body and "absent" in body,
      "le refus NOMME le fichier manquant, il ne dit pas seulement non")
check(fetch(dport, "/health")[0] == 200,
      "/health repond AVANT la porte — la sonde du conteneur n'a pas de session")

with open(cfg_path, "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": FORGE, "internal_url": FORGE}, fh)
deck.OIDC_CONFIG = cfg_path

cfg, why = deck.oidc_config()
check(cfg is not None and why is None, "une config complete se charge (why: %s)" % why)
with open(cfg_path + ".partial", "w") as fh:
    json.dump({"client_id": "cid", "public_url": FORGE}, fh)
deck.OIDC_CONFIG = cfg_path + ".partial"
_, why = deck.oidc_config()
check(why is not None and "client_secret" in why,
      "un champ manquant est NOMME (vu: %s)" % why)
deck.OIDC_CONFIG = cfg_path

# (1-bis) L'ENTREE NON DECLAREE, REFUSEE ICI ET PAS PAR LA FORGE. OAuth2 compare le `redirect_uri`
# a une liste enregistree ; une entree absente donne une 400 de Gitea au titre generique qui ne
# nomme meme pas `redirect_uri` (mesure 2026-08-12), APRES l'identification, sur une page qui n'est
# pas la notre. On a la liste : on tranche avant d'y envoyer quelqu'un.
with open(cfg_path, "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": FORGE, "internal_url": FORGE,
               "redirect_uris": ["http://declaree:20999/auth/callback"]}, fh)
code, body, _ = fetch(dport, "/auth/login")
check(code == 409 and "CETTE ENTREE N'EST PAS DECLAREE" in body,
      "une entree hors liste est refusee AVANT la forge (vu: %d)" % code)
check("declaree:20999" in body, "et le refus ENUMERE les entrees declarees")
check("LCARS_DECK_ORIGINS" in body, "et nomme le reglage qui l'ajouterait")
# Une config d'avant cette version n'a pas la liste : on n'invente aucun refus, la forge tranche.
with open(cfg_path, "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": FORGE, "internal_url": FORGE}, fh)
check(fetch(dport, "/auth/login")[0] == 302,
      "sans liste dans la config, on laisse passer — l'absence n'accuse rien")

# (2) PAS DE SESSION : la page invite, l'API refuse. Les deux, pas l'une des deux.
code, body, _ = fetch(dport, "/")
check(code == 200 and "identifier sur la forge" in body,
      "sans session, la page propose la forge (vu: %d)" % code)
check(fetch(dport, "/api/state")[0] == 401,
      "sans session, /api/state refuse — la porte n'est pas qu'un habillage de page")

# (2-bis) LA DECONNEXION DOIT DECONNECTER, et le lien vers la forge ferme la boucle. On ne fermait
# que NOTRE session ; celle de la forge survivait, et comme l'app est deja autorisee le login suivant
# traverse sans une question. Vu du dehors : un aller-retour avec des etapes en plus. Et le deck ne
# montrait aucun lien vers la forge — donc sans connaitre son URL, impossible d'aller s'y deconnecter.
code, body, _ = fetch(dport, "/")
check(FORGE in body, "la page d'invite PORTE l'adresse de la forge (sortie de boucle)")

# (3) LE RETOUR NON SOLLICITE. Un `state` qu'on n'a pas emis n'ouvre pas de session.
code, _, hdrs = fetch(dport, "/auth/callback?state=jamais-emis&code=x")
check(code == 400, "un `state` inconnu au retour est REFUSE (vu: %d)" % code)
check("Set-Cookie" not in hdrs, "et il ne pose AUCUN cookie")

# Le depart : une redirection vers la forge qui emporte un `state` et demande `groups`.
code, _, hdrs = fetch(dport, "/auth/login")
loc = hdrs.get("Location", "")
check(code == 302 and loc.startswith(FORGE + "/login/oauth/authorize"),
      "/auth/login redirige vers la forge PUBLIQUE (vu: %d %s)" % (code, loc[:60]))
qs = urllib.parse.parse_qs(urllib.parse.urlparse(loc).query)
check("groups" in (qs.get("scope") or [""])[0],
      "le scope demande `groups` — c'est lui qui porte l'appartenance a l'equipe")
issued = (qs.get("state") or [""])[0]
check(bool(issued), "un `state` est emis")

# (4) RECONNU, PAS MEMBRE. Le compte existe et fonctionne ; il n'ouvre rien ici.
FAKE["groups"] = ["fleet"]
code, body, hdrs = fetch(dport, "/auth/callback?state=%s&code=abc" % issued)
check(code == 403, "hors de l'equipe humans -> refuse (vu: %d)" % code)
check("COMPTE RECONNU" in body,
      "et le refus dit que le compte EXISTE — c'est un enrollment qui manque, pas une panne")
check("Set-Cookie" not in hdrs, "aucune session n'est ouverte pour un non-membre")

# (4-bis) ADMIRAL : hors de l'equipe humans MAIS site-admin (is_admin) -> il ENTRE par la porte ADMIN.
# admiral est le master/sysadmin : il n'est pas un worker (pas dans lcars:humans), mais il a sa
# console web (root via sudo une fois dedans, Guard B lui interdisant de lancer une fleet).
FAKE["groups"] = ["fleet"]        # PAS lcars:humans
FAKE["is_admin"] = True
code, _, hdrs = fetch(dport, "/auth/login")
issued = (urllib.parse.parse_qs(urllib.parse.urlparse(hdrs["Location"]).query)["state"])[0]
code, body, hdrs = fetch(dport, "/auth/callback?state=%s&code=abc" % issued)
check(code == 302, "admiral (site-admin hors lcars:humans) ENTRE par is_admin (vu: %d)" % code)
check(hdrs.get("Set-Cookie", "").startswith(deck.SESSION_COOKIE + "="),
      "et recoit sa session (la porte admin s'ouvre)")
FAKE["is_admin"] = False   # reset : les cas suivants sont des workers ordinaires

# (5) MEMBRE, MAIS AUCUN UTILISATEUR SYSTEME : le convergeur n'est pas passe.
FAKE["groups"] = ["fleet", "lcars:humans"]
deck.humans = lambda: []
code, _, hdrs = fetch(dport, "/auth/login")
issued = (urllib.parse.parse_qs(urllib.parse.urlparse(hdrs["Location"]).query)["state"])[0]
code, body, hdrs = fetch(dport, "/auth/callback?state=%s&code=abc" % issued)
check(code == 302, "un membre de l'equipe OUVRE une session (vu: %d)" % code)
cookie = hdrs.get("Set-Cookie", "").split(";")[0]
check(cookie.startswith(deck.SESSION_COOKIE + "="), "et recoit son cookie de session")
code, body, _ = fetch(dport, "/", cookie)
check(code == 200 and "PAS ENCORE DE BLOC" in body,
      "membre sans utilisateur systeme : on le DIT, on ne refuse pas (vu: %d)" % code)
check(fetch(dport, "/api/state", cookie)[0] == 409,
      "et l'API porte le meme etat, distinct d'un 401")

# (5-ter) ADMIN SANS BLOC LOCAL : il n'est PAS dans la liste, et c'est l'etat nominal.
# `console-humans.sh` ecarte le siege de la population ; un admin absent de `people` n'attend donc
# aucun convergeur — GUARD A ne posera jamais son compte. Servir « ca converge tout seul » ici
# accuse le convergeur d'un retard qui n'existe pas, aupres de quelqu'un qui n'a rien a corriger.
FAKE["is_admin"] = True
FAKE["groups"] = ["fleet", "lcars:humans"]
deck.humans = lambda: []
code, _, hdrs = fetch(dport, "/auth/login")
issued = (urllib.parse.parse_qs(urllib.parse.urlparse(hdrs["Location"]).query)["state"])[0]
code, body, hdrs = fetch(dport, "/auth/callback?state=%s&code=abc" % issued)
# ⚠ SA PROPRE VARIABLE : `cookie` est la session que les cas suivants REUTILISENT. L'ecraser ici
# leur donnerait une session admin, donc le fall-through qu'on vient d'ouvrir, et leurs refus
# passeraient au vert sans mesurer quoi que ce soit.
admin_cookie = hdrs.get("Set-Cookie", "").split(";")[0]
code, body, _ = fetch(dport, "/", admin_cookie)
check(code == 200 and "PAS ENCORE DE BLOC" not in body,
      "admin sans bloc local : la page du deck, jamais l'accusation du convergeur (vu: %d)" % code)
code, body, _ = fetch(dport, "/api/state", admin_cookie)
check(code == 200 and '"admin": true' in body.replace('"admin":true', '"admin": true'),
      "et l'API rend l'etat avec son drapeau admin, pas un 409 (vu: %d)" % code)
FAKE["is_admin"] = False   # reset : les cas suivants sont des workers ordinaires

# (5-bis) MEMBRE, ET LE CONVERGEUR A REFUSE SON LOGIN. Etat DIFFERENT du precedent, et c'est tout
# l'objet de ce cas : Gitea accepte des logins qui ne peuvent PAS devenir un compte Unix (33
# caracteres, par exemple), donc une personne peut etre enrolee et ne converger JAMAIS. Dire
# « ca converge tout seul » a celle-la est un mensonge que personne ne revient verifier.
# Meme raison que `cfg_path` plus haut : hors du depot. Ce fichier-ci etait efface juste apres son
# usage, donc il ne trainait que sur un run mort — c'est-a-dire exactement les runs d'une
# contre-epreuve, ceux qu'on enchaine sans regarder l'arbre entre deux.
refused_path = os.path.join(_cfg_dir, "refused")
with open(refused_path, "w") as fh:
    fh.write("zoe\tce login ne peut pas devenir un compte Unix : il faut 1 a 32 caracteres\n")
deck.REFUSED_FILE = refused_path
code, body, _ = fetch(dport, "/", cookie)
check(code == 200 and "CE LOGIN NE PEUT PAS ABOUTIR" in body,
      "refus publie par le convergeur -> une page qui le DIT (vu: %d)" % code)
check("1 a 32 caracteres" in body,
      "et elle porte la RAISON du convergeur, pas un refus generique")
check("converge tout seul" not in body,
      "elle ne promet SURTOUT pas que ca se debloquera seul")
check(fetch(dport, "/api/state", cookie)[0] == 422,
      "et l'API distingue 422 (n'aboutira jamais) de 409 (pas encore converge)")
deck.REFUSED_FILE = refused_path + ".absent"
check(fetch(dport, "/api/state", cookie)[0] == 409,
      "sans fichier de refus, on retombe sur « pas encore converge » — l'absence n'accuse rien")
os.unlink(refused_path)   # il vit dans `_cfg_dir` : `atexit` ramasserait le reste de toute facon

# (6) LE FILTRE EST A LA SOURCE. Deux humains sur le conteneur, une seule ligne servie.
deck.humans = lambda: [
    {"human": "zoe", "uid": 1001, "home": "/home/zoe", "ports": deck.block(1001)},
    {"human": "autre", "uid": 1002, "home": "/home/autre", "ports": deck.block(1002)},
]
code, body, _ = fetch(dport, "/api/state", cookie)
served = json.loads(body)["humans"]
check(code == 200 and len(served) == 1 and served[0]["human"] == "zoe",
      "/api/state ne sert QUE l'humain de la session (vu: %s)"
      % [h["human"] for h in served])
check("autre" not in body, "le voisin n'apparait nulle part dans la charge")
check(len(deck.state()["humans"]) == 2,
      "et le filtre est un ARGUMENT, pas une amputation : state() sans filtre voit les deux")

# (6-bis) P5 — CE QUE L'ENROLLMENT NE PEUT PAS FABRIQUER. Un humain converge n'a AUCUNE capacite a
# spawner tant qu'il n'a pas fait son `claude /login`, et rien dans la chaine ne le lui disait : il
# le rencontrait sous forme de pod mort. Trois etats, et « absent » est une AFFIRMATION qu'on ne
# prononce que si on a pu regarder.
import tempfile
hbase = tempfile.mkdtemp(prefix="deck-homes-")
h_ok = os.path.join(hbase, "avec"); h_no = os.path.join(hbase, "sans"); h_blind = os.path.join(hbase, "aveugle")
os.makedirs(os.path.join(h_ok, ".claude-pods")); os.makedirs(h_no); os.makedirs(h_blind)
open(os.path.join(h_ok, ".claude-pods", ".credentials.json"), "w").write("{}")
check(deck.claude_credentials(h_ok) == "present",
      "credentials posees -> 'present' (vu: %s)" % deck.claude_credentials(h_ok))
check(deck.claude_credentials(h_no) == "absent",
      "home traversable et rien dedans -> 'absent' : on a REGARDE (vu: %s)" % deck.claude_credentials(h_no))
os.chmod(h_blind, 0o000)
# root TRAVERSE tout : sous uid 0 ce cas n'est pas mesurable, et le cocher quand meme serait un
# vert creux. On le DIT plutot que de le faire passer.
if os.geteuid() == 0:
    print("SKIP: home non traversable — non mesurable sous root (root ignore les permissions)")
else:
    check(deck.claude_credentials(h_blind) == "unknown",
          "home non traversable -> 'unknown', JAMAIS 'absent' (vu: %s)" % deck.claude_credentials(h_blind))
os.chmod(h_blind, 0o755)
check(deck.claude_credentials(None) == "unknown", "pas de home -> 'unknown'")
check(deck.claude_credentials(os.path.join(hbase, "inexistant")) == "unknown",
      "home inexistant -> 'unknown' : une absence de home n'est pas une absence de credentials")
# Le login de l'humain seul ne compte pas : la sonde parle du fichier des pods.
h_humain = os.path.join(hbase, "humain")
os.makedirs(os.path.join(h_humain, ".claude"))
open(os.path.join(h_humain, ".claude", ".credentials.json"), "w").write("{}")
check(deck.claude_credentials(h_humain) == "absent",
      "~/.claude seul -> 'absent' : les pods n'ont pas de login (vu: %s)" % deck.claude_credentials(h_humain))
# Un repertoire de login non traversable (`0700` au nom d'un autre, ici 000 pour le proprietaire
# qui joue) : ni present ni absent. C'est le faux « absent » que `os.path.exists` rendrait sur EACCES.
h_tight = os.path.join(hbase, "serre")
os.makedirs(os.path.join(h_tight, ".claude-pods"))
open(os.path.join(h_tight, ".claude-pods", ".credentials.json"), "w").write("{}")
os.chmod(os.path.join(h_tight, ".claude-pods"), 0o000)
if os.geteuid() == 0:
    print("SKIP: repertoire de login non traversable — non mesurable sous root (root ignore les permissions)")
else:
    check(deck.claude_credentials(h_tight) == "unknown",
          "repertoire de login non traversable -> 'unknown', JAMAIS 'absent' (vu: %s)" % deck.claude_credentials(h_tight))
os.chmod(os.path.join(h_tight, ".claude-pods"), 0o755)
# Le geste est nomme la ou un humain le lit : le libelle et la note de la page.
check("AUCUN login dedie aux pods" in deck.PAGE and deck.PAGE.count("CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login") >= 3,
      "le libelle et la note nomment la commande du login dedie")
check("pods deja lances : il faut alors les relancer" in deck.PAGE,
      "la note dit qu'un nouveau login peut ne pas atteindre les pods deja lances")
# Le contenu n'est JAMAIS lu — la validite se tranche au spawn, pas ici.
open(os.path.join(h_ok, ".claude-pods", ".credentials.json"), "w").write("")
check(deck.claude_credentials(h_ok) == "present",
      "un fichier VIDE reste 'present' : cette sonde ne juge pas la validite, elle constate")
deck.humans = lambda: [{"human": "zoe", "uid": 1001, "home": h_no, "ports": deck.block(1001)}]
code, body, _ = fetch(dport, "/api/state", cookie)
check(code == 200 and json.loads(body)["humans"][0]["claude"] == "absent",
      "l'etat claude voyage dans /api/state (vu: %s)" % body[:80])

# (6-ter) LA FLEET DE L'HUMAIN TRANCHE QUAND ELLE TOURNE. Beta, 2026-10-04 : le landing, compte de
# service, ne traverse pas un home en 0750 (le defaut d'Ubuntu) et disait « NON MESUREES » pour tout
# le monde. La fleet tourne SOUS l'humain : elle lit le fichier la ou sa garde de spawn le lit.
for said, seen in (("logged_in", "present"), ("not_logged_in", "absent"), ("unreadable", "unreadable")):
    srv = serve_pods_unix("zoe", [], claude=said)
    check(deck.fleet_claude_login({"human": "zoe"}) == seen,
          "la fleet dit %s -> %r (vu: %r)" % (said, seen, deck.fleet_claude_login({"human": "zoe"})))
    srv.shutdown(); srv.server_close()
def serve_claude_raw(login, payload):
    """Une fleet qui repond a /api/claude-login un corps donne tel quel."""
    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            body = json.dumps(payload).encode()
            self.send_response(200)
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

    path = os.path.join(sock_probe_root, login, "deck.sock")
    if os.path.exists(path):
        os.unlink(path)
    s = S(path, H)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return s


# La fleet qui n'a pas resolu le home (NSS) ne dit rien du login : retomber sur la sonde, ne pas
# afficher « ILLISIBLES ... claude /login », un conseil faux.
srv = serve_claude_raw("zoe", {"status": "unreadable", "reason": "claude_dir_unresolved"})
check(deck.fleet_claude_login({"human": "zoe"}) is None,
      "home non resolu par la fleet -> None : la sonde du fichier tranche")
srv.shutdown(); srv.server_close()

# Un pod qui n'a pas repondu se dit tel quel dans la phase affichee.
srv = serve_pods_unix("zoe", [{"pod_id": "fleet-demo-issue-1-engineer", "role": "engineer",
                               "phase": "launching", "unreachable": True}])
deck.humans = lambda: [{"human": "zoe", "uid": 1001, "home": h_no, "ports": deck.block(1001)}]
_p = deck.state()["humans"][0]["pods"]
check(_p and _p[0]["phase"] == "launching (ne repond pas)",
      "un pod muet est affiche « launching (ne repond pas) » (vu: %s)" % _p)
srv.shutdown(); srv.server_close()

# LE TICKET D'UN POD D'ETAPE TRAVERSE LE LANDING (lot deck-jauges, 2026-10-19). `issue_id` etait dans
# `/api/pods` et `state()` le jetait : le rail ne pouvait dire que le nom brut du pod. Un architecte porte
# son propre nom a cette place — ce n'est pas un ticket.
srv = serve_pods_unix("zoe", [
    {"pod_id": "fleet-demo-issue-177-engineer", "role": "engineer", "phase": "monitoring",
     "issue_id": "issue-177", "project_slug": "demo"},
    {"pod_id": "architect-demo", "role": "architect", "phase": "monitoring",
     "issue_id": "architect-demo", "project_slug": "demo"}])
_p = {p["pod_id"]: p for p in deck.state()["humans"][0]["pods"]}
check(_p["fleet-demo-issue-177-engineer"]["issue"] == 177,
      "le numero du ticket traverse state() (vu: %r)" % _p["fleet-demo-issue-177-engineer"].get("issue"))
check(_p["architect-demo"]["issue"] is None,
      "le nom d'un architecte n'est pas lu comme un ticket (vu: %r)" % _p["architect-demo"].get("issue"))
srv.shutdown(); srv.server_close()
for _bad in ("issue-0", "issue-01", "issue--5", "issue-12x", "issue-", 177, None):
    check(deck.issue_number(_bad) is None,
          "issue_number(%r) -> None : seule la forme que le pilote compose est un ticket" % (_bad,))

# LES QUOTAS DE L'HUMAIN (lot C du chantier deck-jauges, 2026-10-19 ; echeance, 2026-11-12). La
# fleet les lit dans les instantanes de ses pods ; le landing laisse passer le pourcentage ET
# l'echeance, et y ajoute la part ecoulee de la fenetre, calculee sur l'horloge du runtime. Un quota
# sans echeance a venir n'est pas un quota : il ne traverse pas.
_H, _D = 5 * 3600, 7 * 24 * 3600
_NOW = 1_800_000_000
srv = serve_pods_unix("zoe", [], usage={
    "seven_day": {"pct": 82, "resets_at": _NOW + _D // 4},
    "five_hour": {"pct": 15, "resets_at": _NOW + _H}})
_u = deck.fleet_claude_usage({"human": "zoe"}, now=_NOW)
check(_u == {"seven_day": {"pct": 82, "resets_at": _NOW + _D // 4, "elapsed": 0.75},
             "five_hour": {"pct": 15, "resets_at": _NOW + _H, "elapsed": 0.0}},
      "les deux fenetres traversent : pourcentage, echeance, part ecoulee (vu: %r)" % (_u,))
srv.shutdown(); srv.server_close()
# state() lit l'horloge vraie : on lui donne des echeances A VENIR, relatives a maintenant.
_t = int(time.time())
srv = serve_pods_unix("zoe", [], usage={
    "seven_day": {"pct": 82, "resets_at": _t + _D // 2},
    "five_hour": {"pct": 15, "resets_at": _t + 3600}})
_su = deck.state()["humans"][0].get("usage") or {}
check({k: {f: v for f, v in (w or {}).items() if f != "elapsed"} for k, w in _su.items()}
      == {"seven_day": {"pct": 82, "resets_at": _t + _D // 2}, "five_hour": {"pct": 15, "resets_at": _t + 3600}}
      and abs(_su["seven_day"]["elapsed"] - 0.5) < 0.01 and abs(_su["five_hour"]["elapsed"] - 0.8) < 0.01,
      "state() porte les quotas en cours de l'humain d'une fleet vivante (vu: %r)" % (_su,))
srv.shutdown(); srv.server_close()

# (crit. 1) UN QUOTA SANS ECHEANCE N'EXISTE PAS : il faut le pourcentage ET l'echeance, entiere et
# strictement dans les bornes du runtime (`claude_usage.ex`), sinon la fenetre tombe EN ENTIER.
_ok_r = _NOW + 3600
for _bad in ({"pct": 101, "resets_at": _ok_r}, {"pct": -1, "resets_at": _ok_r},
             {"pct": "82", "resets_at": _ok_r}, {"pct": True, "resets_at": _ok_r},
             {"pct": 8.5, "resets_at": _ok_r}, {"resets_at": _ok_r},
             {"pct": 82}, {"pct": 82, "resets_at": None}, {"pct": 82, "resets_at": "1800003600"},
             {"pct": 82, "resets_at": float(_ok_r)}, {"pct": 82, "resets_at": True},
             {"pct": 82, "resets_at": 1_577_836_800}, {"pct": 82, "resets_at": 4_102_444_800},
             {"pct": 82, "resets_at": 4_102_444_801},
             {}, None, "82"):
    check(deck._usage_window(_bad, _H, _NOW) is None,
          "une fenetre %r n'est pas un quota : None" % (_bad,))
# Le plancher se mesure a un `now` ANTERIEUR : sinon une echeance de 2020 tomberait comme echue, et
# le test passerait sans la borne.
check(deck._usage_window({"pct": 82, "resets_at": 1_577_836_800}, _H, 1_500_000_000) is None,
      "une echeance EGALE au plancher du runtime est rejetee, meme a venir")
for _r in (1_577_836_801, 4_102_444_799):
    _w = deck._usage_window({"pct": 3, "resets_at": _r}, _H, 1_577_836_000)
    check(_w is not None and _w["pct"] == 3 and _w["resets_at"] == _r,
          "une echeance %d, juste dans les bornes, est acceptee et traverse (vu: %r)" % (_r, _w))

# (crit. 2) UN QUOTA DONT L'ECHEANCE EST PASSEE N'EST PLUS EN COURS. C'est la barre figee a 0 % :
# le runtime ramene une fenetre echue a 0 en gardant son echeance, et rien ne la remplace si le
# vendor ne la renvoie plus.
check(deck._usage_window({"pct": 0, "resets_at": _NOW}, _H, _NOW) is None,
      "une echeance EGALE a maintenant : la fenetre est close, None")
check(deck._usage_window({"pct": 0, "resets_at": _NOW - 86400}, _D, _NOW) is None,
      "une echeance passee : None")
srv = serve_pods_unix("zoe", [], usage={
    "seven_day": {"pct": 40, "resets_at": _NOW + _D // 2},
    "five_hour": {"pct": 0, "resets_at": _NOW - 3600}})
_u = deck.fleet_claude_usage({"human": "zoe"}, now=_NOW)
check(_u == {"seven_day": {"pct": 40, "resets_at": _NOW + _D // 2, "elapsed": 0.5}, "five_hour": None},
      "une fenetre echue tombe, l'autre reste (vu: %r)" % (_u,))
srv.shutdown(); srv.server_close()

# (crit. 4) LA PART ECOULEE : (maintenant - (echeance - duree)) / duree, bornee a 0..1 ; 5 h pour
# `five_hour`, 7 jours pour `seven_day`.
check(deck.USAGE_SPANS == {"five_hour": _H, "seven_day": _D},
      "les durees des fenetres : 5 h et 7 jours (vu: %r)" % (deck.USAGE_SPANS,))
for _left, _span, _want in ((_H, _H, 0.0), (_H // 2, _H, 0.5), (1, _H, 1 - 1 / _H),
                            (_D // 7, _D, 6 / 7), (_H * 2, _H, 0.0), (_D * 3, _D, 0.0)):
    _w = deck._usage_window({"pct": 10, "resets_at": _NOW + _left}, _span, _NOW)
    check(_w is not None and abs(_w["elapsed"] - _want) < 1e-9,
          "echeance dans %ds sur une fenetre de %ds : %.4f ecoule (vu: %r)" % (_left, _span, _want, _w))
srv = serve_pods_unix("zoe", [])          # une fleet d'avant la route : 404
check(deck.fleet_claude_usage({"human": "zoe"}) is None,
      "une fleet sans la route -> None, la zone des jauges reste vide")
srv.shutdown(); srv.server_close()
check(deck.fleet_claude_usage({"human": "absent"}) is None, "pas de fleet -> None")

# L'HISTORIQUE DE CONSOMMATION (ticket #445) : deux anneaux, 300 cases d'une minute et 336 de 30 min,
# lus par la socket du deck. La FORME est celle du runtime ou l'anneau tombe en entier ; une CASE
# illisible est seulement vide. Les dollars viennent des instantanes des pods : seul un nombre fini
# et borne traverse -- le JSON de Python lit `NaN` et `Infinity`.
check(deck.USAGE_RINGS == {"minute": (60, 300), "half_hour": (1800, 336)},
      "les anneaux : 300 x 1 min et 336 x 30 min (vu: %r)" % (deck.USAGE_RINGS,))


def _ring(step, size, usd=None, start=None):
    usd = usd if usd is not None else [None] * (size - 2) + [0.0, 1.25]
    return {"step": step, "size": size, "start": start if start is not None else _NOW - (size - 1) * step,
            "usd": usd, "five_hour": [None] * (size - 1) + [15], "seven_day": [None] * (size - 1) + [91]}


_hist = {"minute": _ring(60, 300), "half_hour": _ring(1800, 336)}
srv = serve_pods_unix("zoe", [], history=_hist)
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and _h["minute"]["usd"][-2:] == [0.0, 1.25] and _h["minute"]["step"] == 60
      and _h["minute"]["start"] == _NOW - 299 * 60 and len(_h["half_hour"]["usd"]) == 336
      and _h["half_hour"]["seven_day"][-1] == 91 and _h["minute"]["five_hour"][-1] == 15,
      "les deux anneaux traversent : debut, duree de case, $ et quotas par case (vu: %r)"
      % ({k: (v or {}).get("usd", [])[-2:] for k, v in (_h or {}).items()},))
check(set(_h["minute"]) == {"start", "step", "usd", "five_hour", "seven_day"},
      "un anneau ne porte que ses cinq champs (vu: %r)" % (sorted(_h["minute"]),))
srv.shutdown(); srv.server_close()

# L'ETALONNAGE (ticket #460) : k, les points du quota hebdo par $, passe a cote des anneaux -- un anneau ne
# porte que ses cinq champs. Seul un nombre fini, positif et borne traverse ; sinon None, et les anneaux
# restent : la page dessine alors en $.
check(_h is not None and _h.get("k") is None,
      "une fleet qui n'a pas encore de k : None, les anneaux traversent (vu: %r)" % ((_h or {}).get("k"),))
srv = serve_pods_unix("zoe", [], history=dict(_hist, k=0.02))
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and _h.get("k") == 0.02 and set(_h["minute"]) == {"start", "step", "usd", "five_hour", "seven_day"},
      "k traverse a cote des anneaux, pas dedans (vu: %r)" % ((_h or {}).get("k"),))
srv.shutdown(); srv.server_close()
for _bad_k in (float("nan"), float("inf"), 0, -0.02, 1e-9, 101, True, "0.02", [0.02], {"k": 1}):
    srv = serve_pods_unix("zoe", [], history=dict(_hist, k=_bad_k))
    _h = deck.fleet_claude_usage_history({"human": "zoe"})
    check(_h is not None and _h.get("k") is None and _h["minute"] is not None and _h["half_hour"] is not None,
          "un k qui n'est pas un nombre fini borne (%r) tombe a None, les anneaux restent (vu: %r)"
          % (_bad_k, (_h or {}).get("k")))
    srv.shutdown(); srv.server_close()
srv = serve_pods_unix("zoe", [], history={"minute": None, "half_hour": None, "k": 0.02})
check(deck.fleet_claude_usage_history({"human": "zoe"}) is None,
      "un k sans anneau lisible n'est pas un historique : None")
srv.shutdown(); srv.server_close()

# Une case illisible est vide ; ses voisines restent.
_bad_cases = [float("nan"), float("inf"), -0.5, 2e9, True, "1.5", {"usd": 1}, None, 3]
srv = serve_pods_unix("zoe", [], history={
    "minute": dict(_ring(60, 300, usd=[None] * (300 - len(_bad_cases)) + _bad_cases),
                   five_hour=[None] * 296 + [101, -1, 15.5, True], seven_day=[1] * 300),
    "half_hour": _ring(1800, 336)})
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and _h["minute"]["usd"][-len(_bad_cases):] == [None] * 8 + [3],
      "un $ qui n'est pas un nombre fini et borne (NaN, infini, negatif, hors borne, booleen, "
      "texte) laisse sa case VIDE, ses voisines restent (vu: %r)"
      % ((_h or {}).get("minute", {}).get("usd", [])[-len(_bad_cases):],))
check(_h is not None and _h["minute"]["five_hour"][-4:] == [None] * 4 and _h["minute"]["seven_day"][0] == 1,
      "un quota hors 0..100 ou non entier est vide (vu: %r)" % ((_h or {}).get("minute", {}).get("five_hour", [])[-4:],))
srv.shutdown(); srv.server_close()

# Une forme qui n'est pas celle du runtime : l'anneau tombe EN ENTIER, l'autre reste.
for _what, _bad in (("duree de case", dict(_ring(60, 300), step=30)),
                    ("nombre de cases", dict(_ring(60, 300), size=299)),
                    ("liste trop courte", dict(_ring(60, 300), usd=[1.0] * 299)),
                    ("liste trop longue", dict(_ring(60, 300), usd=[1.0] * 301)),
                    ("debut non aligne", _ring(60, 300, start=_NOW - 299 * 60 + 1)),
                    ("debut hors bornes", _ring(60, 300, start=1_577_836_800)),
                    ("debut booleen", dict(_ring(60, 300), start=True)),
                    ("duree booleenne", dict(_ring(60, 300), step=True)),
                    ("pas un objet", [1, 2, 3])):
    srv = serve_pods_unix("zoe", [], history={"minute": _bad, "half_hour": _ring(1800, 336)})
    _h = deck.fleet_claude_usage_history({"human": "zoe"})
    check(_h is not None and _h["minute"] is None and _h["half_hour"] is not None,
          "%s : l'anneau des minutes tombe en entier, l'autre reste (vu: %r)"
          % (_what, None if _h is None else {k: v is not None for k, v in _h.items()}))
    srv.shutdown(); srv.server_close()
srv = serve_pods_unix("zoe", [], history={"minute": None, "half_hour": "x"})
check(deck.fleet_claude_usage_history({"human": "zoe"}) is None,
      "aucun anneau lisible -> None : la bulle reste celle d'avant")
srv.shutdown(); srv.server_close()
srv = serve_pods_unix("zoe", [])          # une fleet d'avant la route : 404
check(deck.fleet_claude_usage_history({"human": "zoe"}) is None,
      "une fleet sans la route -> None")
srv.shutdown(); srv.server_close()
check(deck.fleet_claude_usage_history({"human": "absent"}) is None, "pas de fleet -> None")

# state() porte l'historique a cote des quotas -- et ne le demande pas sans quota en cours.
_t = int(time.time())
srv = serve_pods_unix("zoe", [], usage={"seven_day": {"pct": 82, "resets_at": _t + 3600}},
                      history={"minute": _ring(60, 300, start=(_t // 60) * 60 - 299 * 60),
                               "half_hour": _ring(1800, 336, start=(_t // 1800) * 1800 - 335 * 1800)})
_sh = deck.state()["humans"][0]
check((_sh.get("usage_history") or {}).get("minute", {}).get("usd", [])[-1:] == [1.25],
      "state() porte l'historique d'une fleet vivante qui a un quota en cours (vu: %r)"
      % ((_sh.get("usage_history") or {}).keys(),))
srv.shutdown(); srv.server_close()
srv = serve_pods_unix("zoe", [], usage={"seven_day": None, "five_hour": None}, history=_hist)
_sh = deck.state()["humans"][0]
check(_sh.get("usage_history") is None,
      "sans quota en cours, pas de jauge, pas de bulle : l'historique n'est pas demande (vu: %r)"
      % (type(_sh.get("usage_history")),))
srv.shutdown(); srv.server_close()

# LES TOKENS (ticket #494) : un runtime qui les compte porte `tokens` dans chaque anneau, `size` cases de
# quatre compteurs [entree, cache ecrit, cache lu, sortie], et `bars` dit ce que la page dessine. Seuls
# des entiers bornes traversent ; une case illisible est vide. `bars` ne passe que pour dire "tokens", et
# seulement quand un anneau en porte : sinon la page dessine comme avant.
def _tok_ring(step, size, toks):
    return dict(_ring(step, size), tokens=[None] * (size - len(toks)) + toks)


_tokh = {"minute": _tok_ring(60, 300, [[0, 0, 0, 0], [100, 2000, 50000, 900]]),
         "half_hour": _tok_ring(1800, 336, [[1000, 20000, 3000000, 5000]]), "bars": "tokens"}
srv = serve_pods_unix("zoe", [], history=_tokh)
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and _h.get("bars") == "tokens"
      and _h["minute"]["tokens"][-2:] == [[0, 0, 0, 0], [100, 2000, 50000, 900]]
      and _h["minute"]["tokens"][0] is None and len(_h["half_hour"]["tokens"]) == 336
      and _h["half_hour"]["tokens"][-1] == [1000, 20000, 3000000, 5000] and _h["minute"]["usd"][-1] == 1.25,
      "les tokens traversent, case par case, a cote des $ et des quotas ; `bars` dit tokens (vu: %r)"
      % ({k: (v.get("tokens", [])[-2:] if isinstance(v, dict) else v) for k, v in (_h or {}).items()},))
srv.shutdown(); srv.server_close()
for _bars in ("quota", None, "TOKENS", 1, ["tokens"]):
    srv = serve_pods_unix("zoe", [], history=dict(_tokh, bars=_bars))
    _h = deck.fleet_claude_usage_history({"human": "zoe"})
    check(_h is not None and "bars" not in _h and _h["minute"]["usd"][-1] == 1.25,
          "un runtime qui ne dit pas `bars: tokens` (%r) : pas de `bars`, la page dessine comme avant (vu: %r)"
          % (_bars, None if _h is None else _h.get("bars")))
    srv.shutdown(); srv.server_close()
srv = serve_pods_unix("zoe", [], history=dict(_hist, bars="tokens"))
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and "bars" not in _h and set(_h["minute"]) == {"start", "step", "usd", "five_hour", "seven_day"},
      "`bars: tokens` sans anneau qui porte des tokens : pas de `bars`, les anneaux a leurs cinq champs (vu: %r)"
      % (None if _h is None else (_h.get("bars"), sorted(_h["minute"])),))
srv.shutdown(); srv.server_close()
_bad_toks = [[1, 2, 3], [1, 2, 3, 4, 5], [1, 2, 3.0, 4], [1, -2, 3, 4], [True, 0, 0, 0], ["1", 0, 0, 0],
             [10 ** 15 + 1, 0, 0, 0], {"input": 1}, 7, [float("nan"), 0, 0, 0], [10 ** 15, 0, 0, 0]]
srv = serve_pods_unix("zoe", [], history={"minute": _tok_ring(60, 300, _bad_toks), "half_hour": _ring(1800, 336),
                                          "bars": "tokens"})
_h = deck.fleet_claude_usage_history({"human": "zoe"})
check(_h is not None and _h.get("bars") == "tokens"
      and _h["minute"]["tokens"][-len(_bad_toks):] == [None] * 10 + [[10 ** 15, 0, 0, 0]]
      and "tokens" not in _h["half_hour"],
      "une case de tokens qui n'est pas quatre entiers bornes est VIDE, ses voisines restent ; un anneau sans "
      "tokens reste sans (vu: %r)" % ((_h or {}).get("minute", {}).get("tokens", [])[-len(_bad_toks):],))
srv.shutdown(); srv.server_close()
for _what, _bad in (("liste trop courte", [[1, 2, 3, 4]] * 299), ("pas une liste", {"0": [1, 2, 3, 4]})):
    srv = serve_pods_unix("zoe", [], history={"minute": dict(_ring(60, 300), tokens=_bad), "half_hour": None,
                                              "bars": "tokens"})
    _h = deck.fleet_claude_usage_history({"human": "zoe"})
    check(_h is not None and "bars" not in _h and _h["minute"] is not None and "tokens" not in _h["minute"]
          and _h["minute"]["usd"][-1] == 1.25,
          "des tokens de travers (%s) : l'anneau reste, sans eux, et la page dessine comme avant (vu: %r)"
          % (_what, None if _h is None else sorted(_h["minute"] or {})))
    srv.shutdown(); srv.server_close()
_t = int(time.time())
srv = serve_pods_unix("zoe", [], usage={"seven_day": {"pct": 82, "resets_at": _t + 3600}},
                      history={"minute": dict(_tok_ring(60, 300, [[1, 2, 3, 4]]), start=(_t // 60) * 60 - 299 * 60),
                               "half_hour": _ring(1800, 336, start=(_t // 1800) * 1800 - 335 * 1800), "bars": "tokens"})
_sh = deck.state()["humans"][0]
check((_sh.get("usage_history") or {}).get("bars") == "tokens"
      and (_sh.get("usage_history") or {}).get("minute", {}).get("tokens", [])[-1:] == [[1, 2, 3, 4]],
      "state() porte les tokens et `bars` jusqu'a la page (vu: %r)" % ((_sh.get("usage_history") or {}).get("bars"),))
srv.shutdown(); srv.server_close()

srv = serve_pods_unix("zoe", [])          # une fleet d'avant : pas de route
check(deck.fleet_claude_login({"human": "zoe"}) is None,
      "une fleet sans la route (404) -> None : on retombe sur la sonde du fichier")
srv.shutdown(); srv.server_close()
check(deck.fleet_claude_login({"human": "absent"}) is None, "pas de fleet -> None")

os.chmod(h_blind, 0o000)
srv = serve_pods_unix("zoe", [], claude="logged_in")
deck.humans = lambda: [{"human": "zoe", "uid": 1001, "home": h_blind, "ports": deck.block(1001)}]
code, body, _ = fetch(dport, "/api/state", cookie)
check(code == 200 and json.loads(body)["humans"][0]["claude"] == "present",
      "home NON traversable, fleet vivante qui dit logged_in -> 'present' dans /api/state (vu: %s)"
      % body[:120])
srv.shutdown(); srv.server_close()
os.chmod(h_blind, 0o755)

# (7) SORTIR. La session meurt cote serveur, pas seulement dans le navigateur.
code, _, hdrs = fetch(dport, "/auth/logout", cookie)
check(code == 302, "/auth/logout redirige (vu: %d)" % code)
check(fetch(dport, "/api/state", cookie)[0] == 401,
      "et le MEME cookie ne vaut plus rien — la session est tuee au serveur")
_, _, lo = fetch(dport, "/auth/logout", cookie)
check(lo.get("Location", "").endswith("/user/logout"),
      "et la deconnexion PROPAGE a la forge (vu: %s)" % lo.get("Location"))

# (8) L'EXPIRATION EST LUE, PAS PLANIFIEE. Une session perimee ne survit pas a sa relecture.
deck._sessions["perime"] = {"login": "zoe", "groups": [], "exp": time.time() - 1}
check(deck.session_of(deck.SESSION_COOKIE + "=perime") is None,
      "une session expiree est refusee A LA LECTURE (aucun timer a rater)")

# ════════════════════════════════════════════════════════════════════════════════════════════════
# (9) LE RELAIS — 6-072 / 6-098
#
# CE QUI EST PROUVE ICI : les DECISIONS du relais (qui atteint quoi, ce qui est transmis en amont)
# et le fait qu'il transporte bien des octets apres le `101`.
#
# CE QUI NE PEUT PAS L'ETRE ICI, ET QUI EST MESURE AILLEURS : que le noyau refuse un `connect(2)` a
# un repertoire qu'on ne peut pas traverser, et que ttyd rende 407 sans l'en-tete. Les deux ont ete
# mesures DANS L'IMAGE le 2026-08-14 (C-09 : le lieu fait partie de la mesure). L'amont simule
# ci-dessous n'a aucune autorite sur ces deux points — il n'en a pas besoin : ce qu'on lui demande,
# c'est de RAPPORTER ce que le relais lui a envoye.
sock_root = tempfile.mkdtemp(dir="/tmp", prefix="lcd.")
deck.CONSOLE_SOCK_ROOT = sock_root
seen_headers = {}


def fake_ttyd(login, name="console.sock"):
    """Un faux amont sur AF_UNIX : il enregistre les en-tetes recus, bascule en 101, puis renvoie."""
    d = os.path.join(sock_root, login)
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, name)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(path)
    srv.listen(4)

    def serve():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                return
            head = b""
            while b"\r\n\r\n" not in head:
                c = conn.recv(4096)
                if not c:
                    conn.close()
                    break
                head += c
            else:
                lines = head.decode("latin-1").split("\r\n")
                # ⚠ UNE LISTE, PAS UN DICT, ET LA PREMIERE VERSION DE CETTE DOUBLURE ETAIT UN DICT.
                # Avec un dict, un en-tete envoye DEUX fois s'ecrase et seule la derniere valeur
                # subsiste : le test lisait alors la semantique de la doublure au lieu de la garantie
                # du relais. Prouve par mutation — en laissant `x-lcars-human` passer depuis le
                # client, l'amont recevait DEUX lignes, le dict n'en gardait qu'une (la notre), et
                # toutes les assertions restaient vertes. Un vrai serveur peut retenir la PREMIERE.
                pairs = []
                for ln in lines[1:]:
                    if ": " in ln:
                        k, v = ln.split(": ", 1)
                        pairs.append((k.lower(), v))
                seen_headers[(login, name)] = (lines[0], pairs)
                conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\n"
                             b"Upgrade: websocket\r\nConnection: Upgrade\r\n"
                             b"Sec-WebSocket-Accept: probe\r\n\r\n")
                # Echo : c'est ce qui prouve que les octets circulent DANS LES DEUX SENS apres le
                # basculement. Un relais qui n'aurait branche qu'un seul sens passerait tout test
                # qui se contente de lire la ligne de statut.
                while True:
                    b = conn.recv(4096)
                    if not b:
                        break
                    conn.sendall(b"<" + b)
                conn.close()

    threading.Thread(target=serve, daemon=True).start()
    return srv


def ws_get(port, path, cookie=None, extra=None):
    """Un GET d'upgrade a la main : urllib ne sait pas basculer. Rend (ligne de statut, socket)."""
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    req = ["GET %s HTTP/1.1" % path, "Host: 127.0.0.1", "Upgrade: websocket",
           "Connection: Upgrade", "Sec-WebSocket-Key: cHJvYmVwcm9iZXByb2JlMTI=",
           "Sec-WebSocket-Version: 13"]
    if cookie:
        req.append("Cookie: " + cookie)
    for k, v in (extra or {}).items():
        req.append("%s: %s" % (k, v))
    s.sendall(("\r\n".join(req) + "\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        c = s.recv(4096)
        if not c:
            break
        head += c
    return head.split(b"\r\n")[0].decode("latin-1", "replace"), s


t_zoe = fake_ttyd("zoe")
t_zoe_pod = fake_ttyd("zoe", "pod.sock")
t_max = fake_ttyd("max")

deck._sessions["s-zoe"] = {"login": "zoe", "groups": ["fleet", "lcars:humans"],
                           "exp": time.time() + 600}
deck._sessions["s-max"] = {"login": "max", "groups": ["fleet", "lcars:humans"],
                           "exp": time.time() + 600}
# L'ADMINITE EST UN CHAMP DE SESSION, pose au callback depuis `is_admin` de la forge — plus une
# equipe lue dans `groups`. Les groupes de cette session sont donc ceux de n'importe quel humain :
# si un jour ce test repassait au vert en remettant `fleet:admins` ici, c'est que la seconde source
# de verite serait revenue.
deck._sessions["s-adm"] = {"login": "adm", "groups": ["fleet", "lcars:humans"], "admin": True,
                           "exp": time.time() + 600}
c_zoe = deck.SESSION_COOKIE + "=s-zoe"
c_max = deck.SESSION_COOKIE + "=s-max"
c_adm = deck.SESSION_COOKIE + "=s-adm"

# Le relais vit DERRIERE la porte : il faut aussi que le bloc local existe, sinon on mesure le
# refus du convergeur au lieu de mesurer l'autorisation.
_humans_real = deck.humans
deck.humans = lambda: [{"human": "zoe"}, {"human": "max"}, {"human": "adm"}]

# (9a) SANS SESSION, RIEN NE PART EN AMONT. Le code seul ne suffirait pas comme preuve : la page de
# login rend 200. Ce qui tranche, c'est que l'amont n'a VU personne.
seen_headers.clear()
status, s = ws_get(dport, "/console/zoe/ws")
s.close()
check(("zoe", "console.sock") not in seen_headers,
      "sans session, le relais ne touche meme pas la socket amont (vu: %s)" % status)

# (9b) LE CHEMIN NOMINAL — sans lui, un relais qui refuserait TOUT passerait tous les refus.
seen_headers.clear()
status, s = ws_get(dport, "/console/zoe/ws", c_zoe)
check("101" in status, "zoe atteint SA console et le relais bascule (vu: %s)" % status)
s.sendall(b"ping")
echoed = s.recv(64)
s.close()
check(echoed == b"<ping",
      "et les octets circulent dans les DEUX sens apres le 101 (vu: %r)" % echoed)

# (9c) L'IDENTITE EST POSEE PAR LE RELAIS, ET UNE VERSION CLIENTE EST ECRASEE. ttyd ne verifie que
# la PRESENCE de l'en-tete (mesure dans l'image) : s'il suffisait de l'envoyer soi-meme, la garde ne
# vaudrait rien. C'est le test le plus important du fichier.
seen_headers.clear()
_, s = ws_get(dport, "/console/zoe/ws", c_zoe, {"X-LCARS-Human": "max"})
s.close()
line, pairs = seen_headers[("zoe", "console.sock")]
ident = [v for k, v in pairs if k == "x-lcars-human"]
# LA PROPRIETE N'EST PAS « LA VALEUR EST BONNE », C'EST « L'EN-TETE EST LA UNE SEULE FOIS ». Deux
# occurrences laissent le choix au serveur d'amont, et ce choix n'est pas le notre : rien ne dit
# qu'il retient la derniere. Compter est la seule assertion qui ne depende d'aucun amont.
check(ident == ["zoe"],
      "l'en-tete d'identite est present UNE SEULE FOIS et vient de la session, "
      "l'en-tete forge par le client est JETE (vu: %r)" % ident)
check(line.startswith("GET /ws "),
      "et le prefixe de montage est retire avant l'amont (vu: %s)" % line)
check(not [k for k, _ in pairs if k == "cookie"],
      "le cookie de session ne part PAS en amont — il n'a rien a y faire")

# (9d) 6-098 : LA CONSOLE D'UN AUTRE HUMAIN N'EST PAS ATTEIGNABLE.
seen_headers.clear()
status, s = ws_get(dport, "/console/max/ws", c_zoe)
s.close()
check("404" in status, "zoe n'atteint pas la console de max (vu: %s)" % status)
check(("max", "console.sock") not in seen_headers,
      "et le refus a lieu AVANT toute connexion a la socket de max")

# (9e) 6-098 : idem pour la console de POD, qui est la cible que la fiche nomme.
seen_headers.clear()
status, s = ws_get(dport, "/pod/max/ws", c_zoe)
s.close()
check("404" in status, "zoe n'atteint pas les pods de max (vu: %s)" % status)
check(("max", "pod.sock") not in seen_headers, "et rien n'a touche la socket de pod de max")
status, s = ws_get(dport, "/pod/zoe/ws", c_zoe)
s.close()
check("101" in status, "TEMOIN : zoe atteint SES pods (vu: %s)" % status)

# LA QUERY DOIT SURVIVRE AU RELAIS, et son absence serait une panne MUETTE. `do_GET` coupe sur `?`
# des sa premiere ligne ; sans recollage, `?arg=<pod_id>` n'atteint jamais ttyd, dont `--url-arg`
# est justement ce qui laisse le client nommer le pod. L'onglet se serait ouvert sur un terminal
# sans cible, sans une seule erreur nulle part. Trouve en relisant le code, pas en le voyant casser.
seen_headers.clear()
_, s = ws_get(dport, "/pod/zoe/ws?arg=pod_architect-x", c_zoe)
s.close()
line, _pairs = seen_headers[("zoe", "pod.sock")]
check(line.startswith("GET /ws?arg=pod_architect-x "),
      "la query traverse le relais jusqu'a ttyd (vu: %s)" % line)

# (9f) ⚠ L'ARBITRAGE LE PLUS FACILE A TRAHIR — L'ADMIN N'ATTEINT PAS LES CONSOLES DES AUTRES.
# *Ce serait un geste de panoptique, pas un geste d'admin.* La regle est ECRITE dans `authorize`,
# elle n'est pas une clause oubliee — et ce test porte la phrase pour que personne ne la « repare ».
seen_headers.clear()
status, s = ws_get(dport, "/console/zoe/ws", c_adm)
s.close()
check("404" in status,
      "un ADMIN n'atteint PAS la console d'un autre humain — panoptique, pas admin (vu: %s)" % status)
check(("zoe", "console.sock") not in seen_headers, "et rien n'a touche la socket de zoe")
# ⚠ TEMOIN INDISPENSABLE, ET LA PREMIERE VERSION DE CE TEST ETAIT FAUSSE. Sans lui, le 404 ci-dessus
# passerait aussi sur une regle qui bloquerait les admins PARTOUT — ce qui serait un autre bug, et
# l'arbitrage dit exactement le contraire. Un admin est un humain comme les autres : il atteint SA
# console. Ce qui lui est refuse, c'est celle d'AUTRUI, et rien de plus.
t_adm = fake_ttyd("adm")
status, s = ws_get(dport, "/console/adm/ws", c_adm)
s.close()
check("101" in status,
      "TEMOIN : l'admin atteint SA PROPRE console — le refus porte sur autrui, pas sur son role "
      "(vu: %s)" % status)

# (9g) LE TIER ADMIN EXISTE POURTANT, et il s'exerce sur les cibles SYSTEME. La table est vide en
# livraison — le mecanisme est ecrit et teste, aucun backend systeme n'existe encore. On en publie
# un le temps du test : c'est exactement le geste que demandera la page de configuration.
sys_srv = fake_ttyd("admin-backend")
deck.SYSTEM_TARGETS["admin"] = os.path.join(sock_root, "admin-backend", "console.sock")
try:
    status, s = ws_get(dport, "/admin/ws", c_adm)
    s.close()
    check("101" in status, "un admin atteint une cible SYSTEME (vu: %s)" % status)
    status, s = ws_get(dport, "/admin/ws", c_zoe)
    s.close()
    check("404" in status, "un humain non-admin ne l'atteint pas (vu: %s)" % status)

    # ⚠ ET L'ADMINITE NE SE DEDUIT PLUS D'UN GROUPE. Le tier a ete une equipe (`fleet:admins`) avant
    # d'etre `is_admin` : une session qui porte le groupe SANS le champ doit etre refusee, sinon les
    # deux sources de verite coexistent encore et personne ne s'en apercoit.
    #
    # ⚠ ET IL LUI FAUT SON BLOC LOCAL, comme au relais plus haut : la porte du convergeur est AVANT
    # l'autorisation. Sans cette ligne le refus arrive quand meme, mais c'est celui du bloc absent
    # (200, page « pas de bloc ») — un vert qui aurait repondu a une autre question que la sienne.
    deck._sessions["s-grp"] = {"login": "grp", "groups": ["lcars:humans", "fleet:admins"],
                               "exp": time.time() + 600}
    deck.humans = lambda: [{"human": "zoe"}, {"human": "max"}, {"human": "adm"}, {"human": "grp"}]
    status, s = ws_get(dport, "/admin/ws", deck.SESSION_COOKIE + "=s-grp")
    s.close()
    check("404" in status,
          "le GROUPE fleet:admins n'ouvre plus rien — seule la forge dit qui est admin (vu: %s)"
          % status)
    check(deck.authorize({"login": "grp", "groups": ["fleet:admins"]}, ("admin", "", "/ws")) is False,
          "une session SANS le champ admin vaut « pas admin » — l'absence de reponse est un refus")
finally:
    deck._sessions.pop("s-grp", None)
    deck.humans = lambda: [{"human": "zoe"}, {"human": "max"}, {"human": "adm"}]
    deck.SYSTEM_TARGETS.pop("admin", None)
    sys_srv.close()

# (9g-bis) D'OU VIENT LE CHAMP : `is_admin`, rendu par la forge, lu au callback avec le jeton deja en
# main. Les trois cas qui comptent sont la forge qui dit oui, la forge qui dit non, et la forge qui ne
# repond pas — ce dernier est le seul ou un defaut permissif se serait vu trop tard.
_cfg = {"internal_url": "http://forge:3000/"}
_get_json_real = deck._get_json
try:
    deck._get_json = lambda url, tok: {"login": "adm", "is_admin": True}
    check(deck.forge_is_admin(_cfg, "tok") is True, "la forge dit is_admin -> la session est admin")
    deck._get_json = lambda url, tok: {"login": "zoe", "is_admin": False}
    check(deck.forge_is_admin(_cfg, "tok") is False, "la forge dit non -> session ordinaire")
    deck._get_json = lambda url, tok: {"login": "zoe"}
    check(deck.forge_is_admin(_cfg, "tok") is False,
          "un champ ABSENT n'est pas un oui — on ne promeut pas sur un silence")

    # ⚠ FAIL-CLOSED. Une panne de cet appel ne doit pas ouvrir le tier : sinon il se prend en faisant
    # tomber l'endpoint, ce qui est plus facile que de devenir admin sur la forge.
    def _boom(url, tok):
        raise TimeoutError("forge muette")
    deck._get_json = _boom
    check(deck.forge_is_admin(_cfg, "tok") is False,
          "forge muette -> PAS admin : une panne ne promeut personne")

    # L'URL tapee est l'INTERNE, celle que le conteneur peut joindre. La publique est une adresse de
    # navigateur ; la confondre ici rend un appel qui echoue, donc — fail-closed oblige — un admin
    # silencieusement degrade en humain ordinaire.
    _seen = []
    deck._get_json = lambda url, tok: (_seen.append((url, tok)), {"is_admin": True})[1]
    deck.forge_is_admin(_cfg, "jeton")
    check(_seen == [("http://forge:3000/api/v1/user", "jeton")],
          "l'appel part sur l'URL INTERNE, avec le jeton du callback (vu: %s)" % _seen)
finally:
    deck._get_json = _get_json_real

# (9g-ter) L'ADMINITE DESCEND JUSQU'A LA PAGE, et par la session — pas par une seconde lecture de la
# forge a chaque tick. Sans ce champ dans `/api/state`, l'onglet ne peut pas se dessiner.
_humans_saved = deck.humans
deck.humans = lambda: []
try:
    check(deck.state(only="adm", admin=True)["admin"] is True,
          "/api/state porte l'adminite de la session")
    check(deck.state(only="zoe")["admin"] is False,
          "et son defaut est FAUX — un appelant qui ne la passe pas ne promeut pas son lecteur")
finally:
    deck.humans = _humans_saved

# (9h) UN LOGIN QUI N'EST PAS UN NOM SIMPLE NE FABRIQUE PAS DE CHEMIN. La session est deja la source
# du chemin apres `authorize` — donc la forme du login est la derniere chose entre nous et un `..`.
deck._sessions["s-bad"] = {"login": "../../etc", "groups": ["lcars:humans"],
                           "exp": time.time() + 600}
check(deck.socket_for(("console", "../../etc", "/ws")) is None,
      "un login non canonique ne produit AUCUN chemin de socket")
check(deck.authorize({"login": "zoe"}, ("console", "zoe", "/ws")) is True,
      "TEMOIN : authorize dit OUI quand les deux logins sont le meme")

# (9h-bis) LE RELAIS REFUSE CE QU'IL NE SAIT PAS TRANSPORTER, au lieu de le tronquer. Un GET
# ordinaire recopierait les en-tetes d'amont puis s'arreterait : le corps, delimite par
# `Content-Length` ou decoupe en morceaux, serait perdu SANS ERREUR. Le refus est ce qui obligera la
# premiere cible systeme en HTTP ordinaire a ecrire son transport.
code, body, _ = fetch(dport, "/console/zoe/ws", c_zoe)
check(code == 400 and "upgrade websocket" in body,
      "un GET ordinaire sur une cible de relais est REFUSE, pas tronque (vu: %d)" % code)
seen_headers.clear()
fetch(dport, "/console/zoe/ws", c_zoe)
check(("zoe", "console.sock") not in seen_headers,
      "et le refus a lieu AVANT de connecter l'amont")

# (9i) LE JS DE LA PAGE N'EST PARSE PAR RIEN, ET C'EST UN ANGLE MORT ENTIER. Il vit dans une chaine
# brute Python : `py_compile` la voit comme du texte, aucun test ne l'execute, et une parenthese
# manquante donne une page qui s'affiche et ne FAIT rien — sans une erreur cote serveur. Le client
# de terminal a fait passer ce bloc de ~230 a ~320 lignes ; l'angle mort a cesse d'etre acceptable.
#
# ⚠ MODE DEGRADE ASSUME ET DIT : node n'est pas garanti dans l'image (c'est meme un geste d'admin de
# l'y installer). Absent, on ne peut pas verifier — on l'ECRIT plutot que de compter un test vert
# qui n'a rien mesure.
import re as _re
import shutil as _shutil
import subprocess as _subprocess

_src = open(os.path.join(HERE, "..", "..", "services", "console-deck.py")).read()
_page = _re.search(r'PAGE = r"""(.*?)"""', _src, _re.S)
check(_page is not None, "la page du deck est trouvable dans le source")

# (9i-bis) ET ELLE DOIT SE RENDRE. Ce fichier connaissait deja la convention — il fait
# `.replace("%%", "%")` deux lignes plus bas pour parser le JS — mais personne ne FORMATAIT le
# gabarit. Or `PAGE` est rendu par un formatage pour-cent : un signe seul, dans le CSS ou dans un
# commentaire du bloc JS, y est lu comme le debut d'une conversion et la page meurt en TypeError.
#
# ⚠ ET LA MOITIE QUI MEURT EST CELLE QUE PERSONNE NE VOIT PASSER : la page no-auth se sert sans
# formatage, donc le banc monte vert, le bouton de login marche, le renvoi vers la forge marche —
# et c'est APRES un login reussi que le serveur rend 500. Mesure du 2026-08-19 : deux signes nus
# arrives avec l'onglet doc ont casse la page authentifiee du deck, sur un banc dont tous les
# verdicts etaient verts.
try:
    # LES MEMES CLES QUE LE SERVEUR, sinon ce cas mesure un gabarit qui n'existe pas. `csrf` est
    # arrive avec la boite de depot : la page authentifiee le porte pour CETTE session.
    _page.group(1) % {"host": "h", "who": "w", "csrf": "c"}
    _page_renders, _page_why = True, ""
except Exception as _e:  # noqa: BLE001 — on veut la CLASSE et le message, pas un relance
    _page_renders, _page_why = False, "%s: %s" % (type(_e).__name__, _e)
check(_page_renders,
      "la page AUTHENTIFIEE se rend — un pour-cent nu dans le gabarit ne tue QUE l'apres-login%s"
      % ("" if _page_renders else " (vu: " + _page_why + ")"))
_js = "\n".join(_re.findall(r"<script>(.*?)</script>", _page.group(1), _re.S)).replace("%%", "%")
check(len(_js.splitlines()) > 100,
      "le bloc JS extrait est bien le vrai (vu: %d lignes)" % len(_js.splitlines()))
check("termPane" in _js and "new Terminal(" in _js,
      "et il porte le client de terminal — sinon on validerait la syntaxe d'autre chose")
# L'EN-TETE NE PORTE QUE CE QUI SERT A CONDUIRE (lot deck-jauges, 2026-10-19) : la taille du cadre
# (un outil de mise au point) et le nom brut du pod (doublon de `ARCHITECT — cyclops`) en sortent.
check('id="size"' not in _page.group(1) and "showSize" not in _js,
      "l'en-tete n'affiche plus la taille du cadre")
check("hint: p.pod_id" not in _js,
      "l'onglet d'un pod ne pose plus son nom brut dans l'en-tete")
# LE TITRE DU RAIL NE DEFILE PAS (capitaine, 2026-10-31) : l'ascenseur est sur la liste `#rail`, pas
# sur `nav` dont le `h1` est le premier enfant. Controle de source : aucun navigateur dans la CI.
_css = "\n".join(_re.findall(r"<style>(.*?)</style>", _page.group(1), _re.S))
_nav = _re.search(r"^\s*nav\s*\{([^}]*)\}", _css, _re.M)
_rail = _re.search(r"^\s*#rail\s*\{([^}]*)\}", _css, _re.M)
_h1 = _re.search(r"^\s*nav h1\s*\{([^}]*)\}", _css, _re.M)
check(_nav is not None and "overflow" not in _nav.group(1)
      and "flex-direction:column" in _nav.group(1),
      "le rail `nav` est une colonne qui ne defile pas")
check(_rail is not None and "overflow-y:auto" in _rail.group(1) and "min-height:0" in _rail.group(1),
      "c'est la liste `#rail` qui porte l'ascenseur, sous le titre")
check(_h1 is not None and "sticky" not in _h1.group(1),
      "le titre n'est pas en position:sticky — sa marge basse transparente laisserait voir la liste")

if _shutil.which("node"):
    _dir = tempfile.mkdtemp()
    _p = os.path.join(_dir, "page.js")
    with open(_p, "w") as fh:
        fh.write(_js)
    _r = _subprocess.run(["node", "--check", _p], capture_output=True, text=True)
    check(_r.returncode == 0,
          "le JS de la page PARSE (node --check) : %s" % (_r.stderr.strip().splitlines() or [""])[0])

    # ─── (9j) LE CLIENT DE TERMINAL EST EXECUTE, PAS SEULEMENT PARSE ────────────────────────────
    # ⚠ CE BLOC EXISTE PARCE QUE `node --check` A LAISSE PASSER UN BUG FATAL. `stage` etait declare
    # en `const` DANS `show()`, et `termPane()` — defini au meme niveau — l'utilisait. JavaScript
    # resout les noms LEXICALEMENT, pas depuis l'appelant : `ReferenceError: stage is not defined`
    # au premier clic sur un terminal, c'est-a-dire sur la fonctionnalite entiere du lot. Une erreur
    # d'EXECUTION ne se voit pas a la syntaxe ; le seul remede est de faire tourner le code.
    #
    # Le harnais est volontairement pauvre : des doublures minces pour le DOM, xterm, le WebSocket
    # et l'observateur de taille. Il ne teste PAS le rendu (aucun navigateur ici) — il teste ce qui
    # se casse en silence : la resolution des noms, et les OCTETS qui partent sur le fil.
    _harness = r"""
const sent = []; let wsUrl = null, wsProto = null, onmsg = null, onopen = null;
const mkEl = () => ({ dataset: {}, style: {}, hidden: false, textContent: '', innerHTML: '',
  classList: { toggle() {}, add() {}, remove() {} },
  appendChild() {}, removeChild() {}, remove() {}, querySelectorAll: () => [],
  addEventListener() {}, focus() {} });
// `createTextNode` MANQUAIT, et son absence est un constat : `build()` n'avait jamais tourne ici —
// c'est la premiere chose qu'il appelle pour poser le libelle d'un onglet.
globalThis.document = { getElementById: () => mkEl(), createElement: () => mkEl(),
  createTextNode: (t) => ({ nodeValue: String(t) }),
  querySelectorAll: () => [], title: '' };
globalThis.location = { protocol: 'http:', host: 'container:20999' };
globalThis.CSS = { escape: (s) => s };
globalThis.ResizeObserver = class { observe() {} disconnect() {} };
globalThis.addEventListener = () => {};
globalThis.setInterval = () => 0;
globalThis.fetch = () => new Promise(() => {});   // `tick()` ne doit rien resoudre ici
globalThis.WebSocket = class {
  constructor(url, proto) { wsUrl = url; wsProto = proto; this.readyState = 1;
    WebSocket.OPEN = 1; setTimeout(() => {}, 0); }
  send(b) { sent.push(b); }
  close() {}
  set onopen(f) { onopen = f; } set onmessage(f) { onmsg = f; }
  set onclose(f) {} set onerror(f) {}
};
globalThis.WebSocket.OPEN = 1;
let dataCb = null, resizeCb = null; const written = [];
// `onSelectionChange` + `getSelection` : le rail du copier-auto. Le stub les porte parce que le
// client les APPELLE — un stub qui ignore une methode fait passer un client qui ne l'appelle plus.
let selCb = null, selText = '';
const copies = [];
globalThis.document.execCommand = (cmd) => { copies.push(cmd); return true; };
globalThis.Terminal = class {
  constructor() { this.cols = 80; this.rows = 24; }
  loadAddon() {} open() {} focus() {} dispose() {}
  write(b) { written.push(b); }
  onData(f) { dataCb = f; } onResize(f) { resizeCb = f; }
  onSelectionChange(f) { selCb = f; } getSelection() { return selText; }
};
globalThis.FitAddon = { FitAddon: class { activate() {} fit() {} dispose() {} } };

__PAGE__

// LE GESTE MESURE : ouvrir un onglet terminal, exactement comme un clic.
show({ key: 'console-zoe', crumb: 'X', term: '/console/zoe/ws' });
onopen();
const dec = new TextDecoder();
const out = { url: wsUrl, proto: wsProto, init: dec.decode(sent[0]) };
dataCb('ls');
out.input = dec.decode(sent[1]);
resizeCb();
out.resize = dec.decode(sent[2]);
onmsg({ data: new TextEncoder().encode('0bonjour').buffer });
out.written = dec.decode(written[0]);

// LE COPIER AUTOMATIQUE SUR SELECTION — regression du lot console, retrouvee le 2026-08-15.
// Le comportement venait du frontend applicatif de ttyd, pas de xterm.js : en remplacant l'iframe
// par ce client on a porte le protocole et pas le comportement. Les deux sens sont pris — une
// selection VIDE ne doit rien copier, sinon chaque clic ecraserait le presse-papier.
out.copy = {};
selText = ''; if (selCb) selCb(); out.copy.onEmpty = copies.length;
selText = 'du texte selectionne'; if (selCb) selCb(); out.copy.onText = copies.slice();
out.copy.wired = Boolean(selCb);

// LES DEUX AUTRES NATURES D'ONGLET, parce que le bug de portee trouve dans `termPane` etait du
// code de la MEME facture, ecrit dans la meme heure — et rien ne les avait executees non plus.
// Un onglet `render:` construit son panneau dans le DOM local : c'est le chemin de l'observation.
out.obs = {};
try {
  const h = { human: 'zoe', pods: [{ pod_id: 'p1' }],
              projection_status: 'deaf',
              projection: { total: 3, counts: { 'pod.failed': 2 }, stream: ['e1'],
                            workflow_runs: [], gatekeeper: [], coordination: [], diagnostics: [] } };
  show({ key: 'deck-zoe', crumb: 'D', render: () => observationPanel(h) });
  out.obs.ok = true;
  // La cicatrice qui doit survivre au demenagement : un flux FIGE ne se dit pas « calme ».
  out.obs.banner = projectionBanner(h);
  out.obs.live = projectionBanner({ projection_status: 'live' });
  out.obs.denied = projectionBanner({ projection_status: 'denied' });
  out.obs.label = fleetLabel({ fleet_status: 'denied', pods: [] });
} catch (e) { out.obs.ok = false; out.obs.err = String(e); }

// L'ONGLET ADMIN, ET ON LE CLIQUE. `build()` decide s'il existe, `adminPanel()` le remplit —
// et RIEN dans cette suite n'executait ni l'une ni l'autre. C'est exactement la facture du
// `ReferenceError` ci-dessus : du code neuf, parse, gate, jamais lance. Le rail enregistre donc ce
// qu'on lui pose, et on declenche le `onclick` que build a cable, au lieu d'appeler `adminPanel`
// en direct — appeler la fonction a la main sauterait la moitie qui la relie a la page.
out.adm = {};
try {
  const railKids = [];
  const rail = mkEl(); rail.appendChild = (c) => { railKids.push(c); };
  document.getElementById = (id) => (id === 'rail' ? rail : mkEl());

  build({ hostname: 'container', admin: true, humans: [] });
  const tab = railKids.find((k) => k.dataset && k.dataset.key === 'admin');
  out.adm.present = Boolean(tab);
  if (tab) { tab.onclick(); out.adm.clicked = true; }

  railKids.length = 0;
  build({ hostname: 'container', admin: false, humans: [] });
  out.adm.absent = !railKids.some((k) => k.dataset && k.dataset.key === 'admin');
  out.adm.ok = true;
} catch (e) { out.adm.ok = false; out.adm.err = String(e); }

// LES JAUGES DE L'EN-TETE (lot C du chantier deck-jauges ; deux lignes, 2026-11-12) : hebdo puis 5 h,
// chacune une barre a deux lignes — le quota, la part ecoulee — et la valeur. Le quota passe en
// `ahead` (rouge) quand il depasse la part ecoulee ; une fenetre absente n'a PAS de jauge. Un element
// qui ENREGISTRE ce qu'on lui pose, parce que la doublure commune jette les enfants.
out.gauges = {};
try {
  // `children` et `replaceChildren` : `renderGauges` relit la zone pour garder ses jauges en place.
  const mk = () => { const e = { dataset: {}, style: {}, kids: [], className: '', textContent: '', classes: [],
    classList: { add(c) { e.classes.push(c); }, toggle() {}, remove() {} },
    get children() { return e.kids; }, get childNodes() { return e.kids; },
    replaceChildren(...c) { e.kids = c; },
    appendChild(c) { e.kids.push(c); } }; return e; };
  const zone = mk(); const who = mk(); who.textContent = 'zoe';
  const realCreate = document.createElement;
  document.createElement = () => mk();
  document.getElementById = (id) => (id === 'gauges' ? zone : id === 'who' ? who : mk());
  const read = (g) => ({ cls: g.className, ahead: g.classes.includes('ahead'), lbl: g.kids[0].textContent,
    lines: g.kids[1].kids.map((k) => [k.className, k.style.width]), val: g.kids[2].textContent });
  const draw = (s) => { zone.kids.length = 0; renderGauges(s); return zone.kids.map(read); };
  out.gauges.full = draw({ humans: [{ human: 'autre', usage: { seven_day: { pct: 1, elapsed: 0.5 } } },
    { human: 'zoe', usage: { seven_day: { pct: 93, resets_at: 1, elapsed: 0.5 },
                             five_hour: { pct: 15, resets_at: 1, elapsed: 0.25 } } }] });
  out.gauges.even = draw({ humans: [{ human: 'zoe', usage: { seven_day: { pct: 50, elapsed: 0.5 }, five_hour: null } }] });
  out.gauges.onlyFive = draw({ humans: [{ human: 'zoe', usage: { seven_day: null, five_hour: { pct: 0, elapsed: 0.1 } } }] });
  out.gauges.noElapsed = draw({ humans: [{ human: 'zoe', usage: { seven_day: { pct: 10 }, five_hour: { pct: 0, elapsed: null } } }] });
  out.gauges.none = draw({ humans: [{ human: 'zoe', usage: null }] });
  out.gauges.empty = draw({ humans: [{ human: 'zoe', usage: { seven_day: null, five_hour: null } }] });
  document.createElement = realCreate;
  out.gauges.ok = true;
} catch (e) { out.gauges.ok = false; out.gauges.err = String(e); }

// L'INFOBULLE DES JAUGES (design du capitaine, 2026-11-25) : le calcul s'execute sur une horloge FIGEE,
// le mercredi 2026-11-25 a 12:00 UTC (le fuseau est pose par le lanceur, TZ=UTC), parce que la page
// lit `Date.now()` et formate l'heure dans le fuseau local. Chaque fenetre est COHERENTE : `elapsed`
// et `resets_at` disent le meme instant, comme le serveur les calcule (`_usage_window`). La doublure
// tient `className` a jour sous `classList.add`, comme un vrai DOM : le rafraichissement le recopie.
out.tips = {};
const realNow = Date.now;
try {
  const NOW = 1795608000, W = 7 * 86400, H = 5 * 3600;
  Date.now = () => NOW * 1000;
  const mk = () => { const e = { dataset: {}, style: {}, kids: [], className: '', textContent: '',
    classList: { add(c) { e.className = (e.className + ' ' + c).trim(); }, toggle() {}, remove() {} },
    get children() { return e.kids; }, get childNodes() { return e.kids; },
    set innerHTML(v) { e.kids = []; }, replaceChildren(...c) { e.kids = c; },
    appendChild(c) { e.kids.push(c); } }; return e; };
  const zone = mk(); const who = mk(); who.textContent = 'zoe';
  const realCreate = document.createElement;
  document.createElement = () => mk();
  document.getElementById = (id) => (id === 'gauges' ? zone : id === 'who' ? who : mk());
  // Une fenetre dont `ecoule` secondes sont passees, sur une duree `span`.
  const win = (span, ecoule, pct) => ({ pct, resets_at: NOW + span - ecoule, elapsed: ecoule / span });
  // L'infobulle lue comme on la voit : le titre, puis [cle, valeur, classe de la valeur] par ligne.
  const tipOf = (g) => {
    const t = g.kids.find((k) => k.className === 'tip');
    if (!t) return null;
    const [title, ...rest] = t.kids, lines = [];
    for (let i = 0; i < rest.length; i += 2) lines.push([rest[i].textContent, rest[i + 1].textContent, rest[i + 1].className]);
    return { title: [title.className, title.textContent], lines };
  };
  const tip = (label, w) => tipOf(gauge(label, w));
  out.tips.early = tip('hebdo', win(W, 12096, 3));          // 2 % de la semaine
  out.tips.atFive = tip('hebdo', win(W, 30240, 5));         // 5 % pile : l'estimation commence
  out.tips.zero = tip('5h', win(H, 9000, 0));               // mi-fenetre, rien consomme
  out.tips.ahead = tip('hebdo', win(W, 302400, 80));        // 80 % a mi-semaine : epuise demain
  out.tips.ahead5h = tip('5h', win(H, 9000, 80));           // 80 % a mi-fenetre : epuise aujourd'hui
  out.tips.behind = tip('5h', win(H, 10800, 30));           // 30 % a 60 % de la fenetre
  out.tips.exact = tip('hebdo', win(W, 302400, 50));        // le rythme exact
  out.tips.within = tip('5h', win(H, 7180, 40));            // epuise 50 s avant : dans la minute
  out.tips.beyond = tip('5h', win(H, 7172, 40));            // epuise 70 s avant : hors de la minute
  out.tips.noReset = tip('hebdo', { pct: 50, elapsed: 0.5 });
  out.tips.fracReset = tip('hebdo', { pct: 50, resets_at: NOW + 0.5, elapsed: 0.5 });
  out.tips.noResetDrawn = Boolean(gauge('hebdo', { pct: 50, elapsed: 0.5 }));

  // LE RAFRAICHISSEMENT GARDE LES JAUGES EN PLACE : un noeud recree perd le survol, l'infobulle clignote.
  const state = (hebdo, cinq) => ({ humans: [{ human: 'zoe', usage: { seven_day: hebdo, five_hour: cinq } }] });
  renderGauges(state(win(W, 302400, 50), win(H, 9000, 20)));
  const first = zone.kids.slice();
  renderGauges(state(win(W, 302400, 51), win(H, 9000, 60)));
  out.tips.inPlace = {
    same: zone.kids.length === 2 && zone.kids.every((g, i) => g === first[i]),
    cls: zone.kids.map((g) => g.className),
    vals: zone.kids.map((g) => g.kids[2].textContent),
    used: zone.kids.map((g) => (tipOf(g) || { lines: [] }).lines.find((l) => l[0] === 'consommé')),
  };
  renderGauges(state(win(W, 302400, 51), null));
  out.tips.reshaped = { n: zone.kids.length, fresh: zone.kids[0] !== first[0], lbl: zone.kids[0].kids[0].textContent };
  document.createElement = realCreate;
  out.tips.ok = true;
} catch (e) { out.tips.ok = false; out.tips.err = String(e); }
Date.now = realNow;

// L'HISTORIQUE SOUS LE DETAIL (ticket #445) : la bulle hebdo porte les 336 cases de 30 min puis les 300
// cases d'une minute, la bulle 5 h les 300 cases d'une minute ; chaque graphe dit le $ de sa periode et
// sa case la plus haute, et la bulle dit en une ligne que les barres ne comptent que les pods de la
// fleet. Sans historique lisible, la bulle est celle d'avant, a l'identique. La doublure enregistre les
// attributs SVG : le chemin des barres est lu tel que la page le pose.
out.hist = {};
try {
  const NOW = 1795608000, W = 7 * 86400, H = 5 * 3600;
  Date.now = () => NOW * 1000;
  const mk = () => { const e = { dataset: {}, style: {}, kids: [], className: '', textContent: '', attrs: {},
    classList: { add(c) { e.className = (e.className + ' ' + c).trim(); }, toggle() {}, remove() {} },
    get children() { return e.kids; }, get childNodes() { return e.kids; },
    set innerHTML(v) { e.kids = []; }, replaceChildren(...c) { e.kids = c; },
    setAttribute(k, v) { e.attrs[k] = String(v); },
    appendChild(c) { e.kids.push(c); } }; return e; };
  const zone = mk(); const who = mk(); who.textContent = 'zoe';
  const realCreate = document.createElement;
  document.createElement = () => mk();
  document.createElementNS = (ns, t) => { const e = mk(); e.ns = ns; e.tag = t; return e; };
  document.getElementById = (id) => (id === 'gauges' ? zone : id === 'who' ? who : mk());
  const win = (span, ecoule, pct) => ({ pct, resets_at: NOW + span - ecoule, elapsed: ecoule / span });
  // Un anneau de `size` cases vides, dont les dernieres portent `tail`.
  const ring = (step, size, tail) => {
    const pad = (xs) => Array(size - xs.length).fill(null).concat(xs);
    return { start: NOW - (size - 1) * step, step,
             usd: pad(tail.map((c) => c[0])), five_hour: pad(tail.map((c) => c[1])), seven_day: pad(tail.map((c) => c[2])) };
  };
  const minute = (last) => ring(60, 300, [[0, 14, 90], [0.5, 14, 90], [1.25, 15, 91], [0, 15, 91], [last, 16, 91]]);
  const hist = (last) => ({
    minute: minute(last),
    half_hour: ring(1800, 336, [[1.5, 3, 88], [null, null, null], [3, 9, 89], [0, 12, 90], [10.25, 14, 91], [0.25, 16, 93]]),
  });
  const parts = (g) => {
    const t = g.kids.find((k) => k.className === 'tip');
    if (!t) return null;
    const graphs = t.kids.filter((k) => k.className === 'hist').map((h) => ({
      head: h.kids[0].kids.map((k) => [k.className, k.textContent]),
      svg: [h.kids[1].ns, h.kids[1].tag, h.kids[1].attrs.width, h.kids[1].attrs.height],
      // Les chemins seuls : le groupe des zones de survol (ticket #460) n'a pas de `d`.
      paths: h.kids[1].kids.filter((p) => p.tag === 'path').map((p) => [p.attrs.class, (p.attrs.d.match(/M/g) || []).length]),
      d: h.kids[1].kids[1].attrs.d,
      foot: h.kids[2].textContent }));
    const rest = t.kids.filter((k) => k.className !== 'hist' && k.className !== 'hnote').map((k) => [k.className, k.textContent]);
    const notes = t.kids.filter((k) => k.className === 'hnote').map((k) => k.textContent);
    // Le detail d'avant vient en tete, et l'historique apres lui seulement.
    const first = t.kids.findIndex((k) => k.className === 'hist');
    return { graphs, rest, notes, after: first === -1 || first === rest.length };
  };
  const hebdo = win(W, 302400, 50), cinq = win(H, 9000, 20);
  out.hist.hebdo = parts(gauge('hebdo', hebdo, hist(2.25)));
  out.hist.cinq = parts(gauge('5h', cinq, hist(2.25)));
  out.hist.plainHebdo = parts(gauge('hebdo', hebdo));
  out.hist.plainCinq = parts(gauge('5h', cinq));
  out.hist.noHist = parts(gauge('hebdo', hebdo, null));
  out.hist.badHist = parts(gauge('hebdo', hebdo, { minute: null, half_hour: { usd: 'x' } }));
  // Trop tot pour estimer : la bulle s'arrete plus haut, l'historique vient quand meme.
  out.hist.early = parts(gauge('hebdo', win(W, 12096, 3), hist(2.25)));

  // EN % DU QUOTA HEBDO (ticket #460) : avec k (points du quota hebdo par $), chaque graphe -- celui des 5 h
  // compris -- dit ses barres, son total et sa case la plus haute en %, et le survol d'une case son % et son $.
  // Les zones de survol sont lues telles que la page les pose : une par case relevee, son titre.
  const svgOf = (g, cls) => {
    const t = g.kids.find((k) => k.className === 'tip');
    return t.kids.filter((k) => k.className === 'hist').map((h) => {
      const svg = h.kids[1], hits = svg.kids.find((k) => k.tag === 'g');
      const path = svg.kids.find((k) => k.tag === 'path' && k.attrs.class === cls);
      return { d: path ? path.attrs.d : null, hitsClass: hits && hits.attrs.class,
               hits: hits ? hits.kids.map((r) => [r.attrs.x, r.kids[0].tag, r.kids[0].textContent]) : null };
    });
  };
  const withK = (k) => Object.assign(hist(2.25), { k });
  const gk = gauge('hebdo', hebdo, withK(0.04));
  out.hist.k = parts(gk);
  out.hist.kHits = svgOf(gk, 'bars').map((x) => [x.hitsClass, x.hits]);
  out.hist.kCinq = parts(gauge('5h', cinq, withK(0.04)));
  out.hist.noKHits = svgOf(gauge('hebdo', hebdo, hist(2.25)), 'bars').map((x) => x.hits);
  out.hist.badK = [0, -0.04, NaN, Infinity, '0.04', null].map((k) => parts(gauge('hebdo', hebdo, withK(k))));
  out.hist.when = [fmtQuand(NOW - 1800, NOW), fmtQuand(NOW, NOW), fmtQuand(NOW - 60, NOW)];

  // UN PIC ISOLE N'ECRASE PAS L'ECHELLE (ticket #460) : une case de 413 $ au milieu de cases d'un dollar
  // (la mediane des autres : 1 $). `worst` met une case a 16 $ -- la plus haute que l'echelle garde a 16 fois
  // la mediane -- : la case mediane y a le moins de hauteur que la page puisse lui laisser. `near` une case a
  // 19 $ : une echelle qui la garderait laisserait a la case mediane moins de 5 % de la hauteur.
  const peakRing = (tail) => ({ minute: null, half_hour: ring(1800, 336, tail.map((v) => [v, 10, 90])) });
  const peak = (tail) => {
    const g = gauge('hebdo', hebdo, peakRing(tail));
    return Object.assign(parts(g).graphs[0], { bars: svgOf(g, 'bars')[0].d, cut: svgOf(g, 'cut')[0].d,
                                                hits: svgOf(g, 'bars')[0].hits });
  };
  out.hist.peak = peak([1, 0.5, 1.5, 1, 413, 0.75, 1.25]);
  out.hist.worst = peak([1, 1, 16, 1, 1000, 1, 1]);
  out.hist.near = peak([1, 1, 19, 1, 1000, 1, 1]);

  // LA JAUGE SURVOLEE RESTE EN PLACE, historique compris : memes noeuds, graphes de la nouvelle sonde.
  const state = (hh) => ({ humans: [{ human: 'zoe', usage: { seven_day: hebdo, five_hour: cinq }, usage_history: hh }] });
  renderGauges(state(hist(2.25)));
  const first = zone.kids.slice();
  renderGauges(state(hist(3.25)));
  out.hist.inPlace = {
    same: zone.kids.length === 2 && zone.kids.every((g, i) => g === first[i]),
    totals: zone.kids.map((g) => parts(g).graphs.map((x) => x.head[1][1])),
  };
  document.createElement = realCreate;
  delete document.createElementNS;
  out.hist.ok = true;
} catch (e) { out.hist.ok = false; out.hist.err = String(e) + ' ' + (e.stack || ''); }
Date.now = realNow;

// EN TOKENS PAR DEFAUT (ticket #494, capitaine) : quand le runtime dit `bars: 'tokens'`, chaque graphe dessine
// les tokens de ses cases -- la somme des quatre compteurs --, la part hors lecture de cache en bleu du bas, et
// le survol d'une case dit ses quatre compteurs. Sans `bars` (un runtime regle sur `quota`, ou d'avant), la
// bulle est celle d'avant A L'IDENTIQUE, tokens presents ou non : l'arbre entier de la bulle est compare.
out.tok = {};
try {
  const NOW = 1795608000, W = 7 * 86400, H = 5 * 3600;
  Date.now = () => NOW * 1000;
  const mk = () => { const e = { dataset: {}, style: {}, kids: [], className: '', textContent: '', attrs: {},
    classList: { add(c) { e.className = (e.className + ' ' + c).trim(); }, toggle() {}, remove() {} },
    get children() { return e.kids; }, get childNodes() { return e.kids; },
    set innerHTML(v) { e.kids = []; }, replaceChildren(...c) { e.kids = c; },
    setAttribute(k, v) { e.attrs[k] = String(v); },
    appendChild(c) { e.kids.push(c); } }; return e; };
  const zone = mk(); const who = mk(); who.textContent = 'zoe';
  const realCreate = document.createElement;
  document.createElement = () => mk();
  document.createElementNS = (ns, t) => { const e = mk(); e.ns = ns; e.tag = t; return e; };
  document.getElementById = (id) => (id === 'gauges' ? zone : id === 'who' ? who : mk());
  const win = (span, ecoule, pct) => ({ pct, resets_at: NOW + span - ecoule, elapsed: ecoule / span });
  // Un anneau de `size` cases vides, dont les dernieres portent `tail` : [$, quota 5 h, quota hebdo, tokens].
  const ring = (step, size, tail) => {
    const pad = (xs) => Array(size - xs.length).fill(null).concat(xs);
    return { start: NOW - (size - 1) * step, step, usd: pad(tail.map((c) => c[0])),
             five_hour: pad(tail.map((c) => c[1])), seven_day: pad(tail.map((c) => c[2])), tokens: pad(tail.map((c) => c[3])) };
  };
  // Minutes : 0, 53 000 et 100 050 tokens. 30 min : 3 026 000, une case vide, une case relevee AVANT que les
  // tokens ne soient comptes (du $, pas de tokens : vide en tokens), une case a zero.
  const hist = (extra) => Object.assign({
    minute: ring(60, 300, [[0, 14, 90, [0, 0, 0, 0]], [0.5, 14, 90, [100, 2000, 50000, 900]], [1.25, 15, 91, [10, 0, 100000, 40]]]),
    half_hour: ring(1800, 336, [[1.5, 3, 88, [1000, 20000, 3000000, 5000]], [null, null, null, null],
                                [3, 9, 89, null], [0.25, 16, 93, [0, 0, 0, 0]]]),
  }, extra || {});
  const noTok = (h) => { for (const k of ['minute', 'half_hour']) if (h[k]) delete h[k].tokens; return h; };
  const tipOf = (g) => g.kids.find((k) => k.className === 'tip');
  const ser = (e) => ({ c: e.className, t: e.textContent, a: e.attrs, tag: e.tag || null, k: (e.kids || []).map(ser) });
  const graphs = (g) => tipOf(g).kids.filter((k) => k.className === 'hist').map((h) => {
    const svg = h.kids[1], path = (cls) => (svg.kids.find((p) => p.tag === 'path' && p.attrs.class === cls) || { attrs: {} }).attrs.d;
    const hits = svg.kids.find((k) => k.tag === 'g');
    return { head: h.kids[0].kids.map((k) => [k.className, k.textContent]),
             paths: svg.kids.filter((p) => p.tag === 'path').map((p) => [p.attrs.class, (p.attrs.d.match(/M/g) || []).length]),
             bars: path('bars'), nc: path('nc'), cut: path('cut') || null,
             hits: hits.kids.map((r) => [r.attrs.x, r.kids[0].textContent]), foot: h.kids[2].textContent };
  });
  const notes = (g) => tipOf(g).kids.filter((k) => k.className === 'hnote').map((k) => k.textContent);
  const rest = (g) => tipOf(g).kids.filter((k) => k.className !== 'hist' && k.className !== 'hnote').map(ser);
  const hebdo = win(W, 302400, 50), cinq = win(H, 9000, 20);
  const th = gauge('hebdo', hebdo, hist({ bars: 'tokens' })), tc = gauge('5h', cinq, hist({ bars: 'tokens' }));
  out.tok.hebdo = graphs(th);
  out.tok.cinq = graphs(tc);
  out.tok.notes = [notes(th), notes(tc)];
  out.tok.rest = JSON.stringify(rest(th)) === JSON.stringify(rest(gauge('hebdo', hebdo)))
    && JSON.stringify(rest(tc)) === JSON.stringify(rest(gauge('5h', cinq)));
  out.tok.when = [fmtQuand(NOW - 60, NOW), fmtQuand(NOW, NOW), fmtQuand(NOW - 1800 * 3, NOW), fmtQuand(NOW - 120, NOW)];
  // L'ANCIEN RENDU, A L'IDENTIQUE : l'arbre de la bulle, octet pour octet, contre un historique sans tokens.
  const same = (label, w, a, b) => JSON.stringify(ser(gauge(label, w, a))) === JSON.stringify(ser(gauge(label, w, b)));
  out.tok.same = {
    noBars: same('hebdo', hebdo, hist(), noTok(hist())) && same('5h', cinq, hist(), noTok(hist())),
    quota: same('hebdo', hebdo, hist({ bars: 'quota' }), noTok(hist())),
    withK: same('hebdo', hebdo, hist({ k: 0.04 }), noTok(hist({ k: 0.04 }))),
    other: same('hebdo', hebdo, hist({ bars: 'TOKENS' }), noTok(hist())),
    tokensWithout: same('hebdo', hebdo, noTok(hist({ bars: 'tokens' })), noTok(hist())),
    differs: !same('hebdo', hebdo, hist({ bars: 'tokens' }), noTok(hist())),
  };
  // UN PIC ISOLE se coupe comme en $ : 50 000 tokens parmi des cases de 1 000.
  const peak = gauge('hebdo', hebdo, { bars: 'tokens', minute: null,
    half_hour: ring(1800, 336, [[1, 1, 90, [1000, 0, 0, 0]], [1, 1, 90, [1000, 0, 0, 0]], [9, 1, 90, [50000, 0, 0, 0]], [1, 1, 90, [1000, 0, 0, 0]]]) });
  out.tok.peak = graphs(peak);
  // LA JAUGE SURVOLEE RESTE EN PLACE en tokens aussi : memes noeuds, graphes de la nouvelle sonde.
  const state = (hh) => ({ humans: [{ human: 'zoe', usage: { seven_day: hebdo, five_hour: cinq }, usage_history: hh }] });
  renderGauges(state(hist({ bars: 'tokens' })));
  const first = zone.kids.slice();
  renderGauges(state(hist({ bars: 'tokens' })));
  out.tok.inPlace = zone.kids.length === 2 && zone.kids.every((g, i) => g === first[i])
    && zone.kids.map((g) => graphs(g).map((x) => x.head[0][1])).join('|') === '7 j · cases de 30 min · tokens,5 h · cases de 1 min · tokens|5 h · cases de 1 min · tokens';
  document.createElement = realCreate;
  delete document.createElementNS;
  out.tok.ok = true;
} catch (e) { out.tok.ok = false; out.tok.err = String(e) + ' ' + (e.stack || ''); }
Date.now = realNow;

// LE RAIL DES AGENTS (lot deck-jauges, 2026-10-19) : un groupe par projet qui se detache, et une ligne
// de pod qui ne repete ni le projet ni le nom brut. On fait tourner `build()` sur une fleet vivante :
// c'est lui qui choisit la classe du groupe, et rien d'autre ne l'executait avec des pods.
out.rail = {};
try {
  const railKids = [];
  const rail = mkEl(); rail.appendChild = (c) => { railKids.push(c); };
  document.getElementById = (id) => (id === 'rail' ? rail : mkEl());
  build({ hostname: 'c', admin: false, humans: [{ human: 'zoe', fleet_status: 'live', pods: [
    { pod_id: 'architect-cyclops', role: 'architect', phase: 'monitoring', project: 'cyclops', issue: null },
    { pod_id: 'fleet-cyclops-issue-177-engineer', role: 'engineer', phase: 'monitoring', project: 'cyclops', issue: 177 },
    { pod_id: 'permanent-starfleet', role: 'starfleet', phase: 'monitoring', project: null, issue: null }] }] });
  out.rail.groups = railKids.filter((k) => /\bgrp\b/.test(k.className || '')).map((k) => [k.className, k.textContent]);
  out.rail.keys = railKids.filter((k) => k.dataset && k.dataset.key).map((k) => k.dataset.key);
  out.rail.arch = podEntry({ role: 'architect', phase: 'monitoring', issue: null });
  out.rail.eng = podEntry({ role: 'engineer', phase: 'monitoring', issue: 177 });
  out.rail.sick = podEntry({ role: 'engineer', phase: 'launching (ne repond pas)', issue: 177 });
  out.rail.ok = true;
} catch (e) { out.rail.ok = false; out.rail.err = String(e); }

// LA SECTION DE LA FLEET PORTE SON PROJET : starfleet, puis l'arch LCARS, puis les pods de LCARS, dans
// l'ordre du rang que publie le runtime — et un projet ordinaire garde son groupe.
out.fleetRail = {};
try {
  const railKids = [];
  const rail = mkEl(); rail.appendChild = (c) => { railKids.push(c); };
  document.getElementById = (id) => (id === 'rail' ? rail : mkEl());
  build({ hostname: 'c', admin: false, humans: [{ human: 'zoe', fleet_status: 'live', pods: [
    { pod_id: 'architect-cyclops', role: 'architect', phase: 'monitoring', project: 'cyclops', issue: null, fleet_rank: null },
    { pod_id: 'architect-lcars-fleet', role: 'architect', phase: 'monitoring', project: 'lcars-fleet', issue: null, fleet_rank: 1 },
    { pod_id: 'fleet-lcars-fleet-issue-9-engineer', role: 'engineer', phase: 'monitoring', project: 'lcars-fleet', issue: 9, fleet_rank: 2 },
    { pod_id: 'permanent-starfleet', role: 'starfleet', phase: 'monitoring', project: null, issue: null, fleet_rank: 0 }] }] });
  out.fleetRail.groups = railKids.filter((k) => /\bgrp\b/.test(k.className || '')).map((k) => k.textContent);
  out.fleetRail.pods = railKids.filter((k) => k.dataset && /^pod-/.test(k.dataset.key || '')).map((k) => k.dataset.key);
  out.fleetRail.ok = true;
} catch (e) { out.fleetRail.ok = false; out.fleetRail.err = String(e); }

// LA FERMETURE : trois gestes, et en oublier un fuit en silence (une socket ouverte cote serveur
// pour un onglet qui n'existe plus). On rouvre un terminal puis on le laisse tomber.
show({ key: 'console-zoe', crumb: 'X', term: '/console/zoe/ws' });
out.closed = { before: terms.size };
dropPanes(new Set(['autre-chose']));
out.closed.after = terms.size;

console.log(JSON.stringify(out));
"""
    _drive = os.path.join(_dir, "drive.js")
    with open(_drive, "w") as fh:
        fh.write(_harness.replace("__PAGE__", _js))
    # TZ=UTC : l'infobulle des jauges ecrit des heures locales, et ses textes sont epingles.
    _r = _subprocess.run(["node", _drive], capture_output=True, text=True, env=dict(os.environ, TZ="UTC"))
    check(_r.returncode == 0,
          "le client de terminal S'EXECUTE (ouverture d'un onglet) : %s"
          % (_r.stderr.strip().splitlines() or [""])[-1:] or "")
    if _r.returncode == 0:
        _o = json.loads(_r.stdout.strip().splitlines()[-1])
        check(_o["url"] == "ws://container:20999/console/zoe/ws",
              "le WS vise la MEME origine, chemin relatif (vu: %s)" % _o["url"])
        check(_o["proto"] == ["tty"],
              "et annonce le sous-protocole que ttyd attend (vu: %s)" % _o["proto"])
        # La 1re trame est le JSON NON prefixe, encode en binaire — mesure sur le binaire pinne.
        check(json.loads(_o["init"]).get("columns") == 80,
              "la 1re trame est le JSON d'init de ttyd (vu: %s)" % _o["init"])
        check(_o["input"] == "0ls",
              "une saisie part prefixee '0' (vu: %r)" % _o["input"])
        check(_o["resize"].startswith("1{") and '"columns"' in _o["resize"],
              "un redimensionnement part prefixe '1' + JSON (vu: %r)" % _o["resize"])
        check(_o["written"] == "bonjour",
              "une sortie serveur '0' est ecrite SANS son prefixe (vu: %r)" % _o["written"])

        # ── LE COPIER AUTOMATIQUE SUR SELECTION (regression 2026-08-15) ─────────────────────────
        # Perdu en remplacant l'iframe ttyd par ce client : le handler etait du code APPLICATIF de
        # ttyd, pas de xterm.js. Le terminal selectionnait toujours, donc rien n'avait l'air casse —
        # sauf que la selection n'arrivait plus dans le presse-papier. Aucun temoin ne l'a vu partir.
        check(_o["copy"].get("wired") is True,
              "le client CABLE onSelectionChange (sans lui, shift+glisser selectionne sans copier)")
        check(_o["copy"].get("onText") == ["copy"],
              "une selection NON VIDE declenche la copie (vu: %r)" % (_o["copy"].get("onText"),))
        check(_o["copy"].get("onEmpty") == 0,
              "une selection VIDE ne copie RIEN — sinon un simple clic ecrase le presse-papier "
              "(vu: %r)" % (_o["copy"].get("onEmpty"),))

        # ── L'ONGLET ADMIN S'EXECUTE, ET SA BRANCHE SE PREND DANS LES DEUX SENS ─────────────────
        check(_o["adm"].get("ok") is True,
              "l'onglet admin S'EXECUTE (build + clic) : %s" % _o["adm"].get("err", ""))
        check(_o["adm"].get("present") is True,
              "un admin voit l'onglet — build a bien pose la branche (vu: %r)"
              % _o["adm"].get("present"))
        check(_o["adm"].get("clicked") is True,
              "et le CLIC rend le panneau : c'est le seul geste qui execute adminPanel()")
        # ⚠ LE TEMOIN NEGATIF, SANS LEQUEL LE PRECEDENT PASSERAIT SUR UN ONGLET TOUJOURS LA. Ce
        # qu'on mesure n'est pas « l'onglet existe » mais « il depend de `s.admin` ».
        check(_o["adm"].get("absent") is True,
              "et un NON-admin ne l'a pas — l'onglet suit s.admin, il n'est pas decoratif")

        # ── LES JAUGES DE L'EN-TETE (lot C du chantier deck-jauges) ──────────────────────────────
        check(_o["gauges"].get("ok") is True,
              "les jauges de l'en-tete S'EXECUTENT : %s" % _o["gauges"].get("err", ""))
        check(_o["gauges"].get("full") == [
                  {"cls": "gauge", "ahead": True, "lbl": "hebdo",
                   "lines": [["quota", "93%"], ["time", "50.00%"]], "val": "93 %"},
                  {"cls": "gauge", "ahead": False, "lbl": "5h",
                   "lines": [["quota", "15%"], ["time", "25.00%"]], "val": "15 %"}],
              "hebdo puis 5 h, de l'humain de la session : le quota en haut, la part ecoulee en bas ; "
              "en avance sur le temps -> `ahead`, sinon non (vu: %r)" % (_o["gauges"].get("full"),))
        check(_o["gauges"].get("even") == [
                  {"cls": "gauge", "ahead": False, "lbl": "hebdo",
                   "lines": [["quota", "50%"], ["time", "50.00%"]], "val": "50 %"}],
              "un quota EGAL a la part ecoulee suit le rythme : pas `ahead` ; et une fenetre "
              "absente n'a pas de jauge (vu: %r)" % (_o["gauges"].get("even"),))
        check([g["lbl"] for g in _o["gauges"].get("onlyFive") or []] == ["5h"],
              "sans hebdo en cours, seule la jauge 5 h (vu: %r)" % (_o["gauges"].get("onlyFive"),))
        check(_o["gauges"].get("noElapsed") == [],
              "une fenetre sans part ecoulee n'est pas dessinee (vu: %r)" % (_o["gauges"].get("noElapsed"),))
        check(_o["gauges"].get("none") == [] and _o["gauges"].get("empty") == [],
              "sans quota en cours, ou sans reponse du runtime : la zone est VIDE — ni libelle, ni "
              "barre, ni tiret (vu: %r / %r)" % (_o["gauges"].get("none"), _o["gauges"].get("empty")))
        # LES COULEURS ET LES DIMENSIONS SONT DU CAPITAINE (2026-11-12) : on lit le CSS de la page.
        def _rule(sel):
            _m = _re.search(r"^\s*" + _re.escape(sel) + r"\s*\{([^}]*)\}", _css, _re.M)
            return " ".join(_m.group(1).split()) if _m else None
        check(_rule(".gauge .bar") == "width:110px; height:11px; background:#0d0d0d; border:1px solid #3a3a3a; position:relative",
              "la barre : 110 px de large, 11 px de haut cadre compris (vu: %r)" % (_rule(".gauge .bar"),))
        check(_rule(".gauge .quota") == "position:absolute; left:0; top:0; height:4px; background:#87D787",
              "le quota : 4 px en haut, vert (vu: %r)" % (_rule(".gauge .quota"),))
        check(_rule(".gauge.ahead .quota") == "background:#FF005F",
              "le quota en avance sur le temps : rouge vif (vu: %r)" % (_rule(".gauge.ahead .quota"),))
        check(_rule(".gauge .bar::after") == 'content:""; position:absolute; left:0; right:0; top:4px; height:1px; background:#3a3a3a',
              "la separation : 1 px sous le quota, toute la largeur, couleur du cadre (vu: %r)"
              % (_rule(".gauge .bar::after"),))
        check(_rule(".gauge .time") == "position:absolute; left:0; bottom:0; height:4px; background:var(--or)",
              "le temps : 4 px en bas, orange du deck (vu: %r)" % (_rule(".gauge .time"),))
        # LE POURCENTAGE A LA COULEUR DU QUOTA, EN GRAS (capitaine, 2026-11-16) : il mesure la barre
        # du haut ; l'ambre le confondait avec la ligne du temps. Sa largeur et ses chiffres ne bougent pas.
        check(_rule(".gauge .val") == "color:#87D787; font-weight:bold; min-width:5ch; text-align:right; font-variant-numeric:tabular-nums",
              "le pourcentage : vert du quota, gras, 5ch, chiffres tabulaires (vu: %r)" % (_rule(".gauge .val"),))
        check(_rule(".gauge.ahead .val") == "color:#FF005F",
              "le pourcentage en avance sur le temps : rouge vif du quota (vu: %r)" % (_rule(".gauge.ahead .val"),))

        def _decl(sel, prop):
            _m = _re.search(r"(?:^|;)\s*" + _re.escape(prop) + r"\s*:\s*([^;]+)", _rule(sel) or "")
            return _m.group(1).strip().lower() if _m else None
        for _q, _v in ((".gauge .quota", ".gauge .val"), (".gauge.ahead .quota", ".gauge.ahead .val")):
            check(_decl(_q, "background") is not None and _decl(_q, "background") == _decl(_v, "color"),
                  "le pourcentage suit la couleur de la barre : %s = %s (vu: %r / %r)"
                  % (_v, _q, _decl(_v, "color"), _decl(_q, "background")))
        check(not _re.search(r"^\s*\.gauge[^{]*\.val\s*\{[^}]*var\(--am\)", _css, _re.M),
              "le pourcentage ne reprend plus l'ambre `var(--am)`")
        check(not _re.search(r"\.gauge\.hot\b", _css) and "#ff5f5f" not in _css.lower(),
              "plus de palier a 90 % : la regle `hot` a disparu")

        # ── L'INFOBULLE DES JAUGES (design du capitaine, 2026-11-25) ─────────────────────────────
        # Les textes sont epingles au caractere pres, sur l'horloge figee du harnais (mercredi
        # 2026-11-25 12:00 UTC) : un calcul qui derive change un nombre, et ce nombre est ici. Les
        # lignes, leur ordre, le seuil de 5 %, la tolerance d'une minute et les couleurs du ratio sont
        # du capitaine — ce bloc ne les choisit pas, il les tient.
        _tp = _o["tips"]
        check(_tp.get("ok") is True, "l'infobulle des jauges S'EXECUTE : %s" % _tp.get("err", ""))
        _HEBDO, _CINQ = ["t", "HEBDO — fenêtre de 7 j"], ["t", "5H — fenêtre de 5 h"]

        def _tip_is(case, title, lines, what):
            check(_tp.get(case) == {"title": title, "lines": [list(x) for x in lines]},
                  "%s (vu: %r)" % (what, _tp.get(case)))

        _tip_is("early", _HEBDO, [
            ("écoulé", "3 h 21  (2 %)", ""), ("restant", "6 j 20 h", ""),
            ("renouvelé", "mer. 02/12 08:38", ""), ("consommé", "3 %   reste 97 %", ""),
            ("estimation", "trop tôt pour estimer", "")],
            "sous 5 % de la fenetre : ni rythme, ni ratio, ni projection — « trop tôt pour estimer » ; "
            "un renouvellement qui n'est pas aujourd'hui porte son jour")
        check([l[0] for l in (_tp.get("atFive") or {}).get("lines", [])]
              == ["écoulé", "restant", "renouvelé", "consommé", "rythme", "ratio", "projection"],
              "a 5 %% pile de la fenetre, l'estimation commence (vu: %r)" % (_tp.get("atFive"),))
        _tip_is("zero", _CINQ, [
            ("écoulé", "2 h 30  (50 %)", ""), ("restant", "2 h 30", ""), ("renouvelé", "14:30", ""),
            ("consommé", "0 %   reste 100 %", ""), ("rythme", "0,0 %/h   soutenable 40,0 %/h", ""),
            ("ratio", "0,00 → 100 % de retard", "ok"), ("projection", "0 % au renouvellement", "")],
            "rien consomme : 0 % au renouvellement ; la 5 h compte en %/h, et un renouvellement "
            "d'aujourd'hui n'a que son heure")
        _tip_is("ahead", _HEBDO, [
            ("écoulé", "3 j 12 h  (50 %)", ""), ("restant", "3 j 12 h", ""),
            ("renouvelé", "dim. 29/11 00:00", ""), ("consommé", "80 %   reste 20 %", ""),
            ("rythme", "22,9 %/j   soutenable 5,7 %/j", ""), ("ratio", "1,60 → 60 % d’avance", "ko"),
            ("projection", "épuisé jeu. 26/11 09:00, 2 j 15 h avant le renouvellement", "ko")],
            "en avance a l'hebdo : le ratio en rouge, et l'epuisement date, avant le renouvellement")
        _tip_is("ahead5h", _CINQ, [
            ("écoulé", "2 h 30  (50 %)", ""), ("restant", "2 h 30", ""), ("renouvelé", "14:30", ""),
            ("consommé", "80 %   reste 20 %", ""), ("rythme", "32,0 %/h   soutenable 8,0 %/h", ""),
            ("ratio", "1,60 → 60 % d’avance", "ko"),
            ("projection", "épuisé 12:37, 1 h 52 avant le renouvellement", "ko")],
            "en avance sur 5 h : epuise aujourd'hui, a l'heure seule")
        _tip_is("behind", _CINQ, [
            ("écoulé", "3 h 00  (60 %)", ""), ("restant", "2 h 00", ""), ("renouvelé", "14:00", ""),
            ("consommé", "30 %   reste 70 %", ""), ("rythme", "10,0 %/h   soutenable 35,0 %/h", ""),
            ("ratio", "0,50 → 50 % de retard", "ok"), ("projection", "50 % au renouvellement", "")],
            "en retard : le ratio en vert, et la part projetee au renouvellement")
        _tip_is("exact", _HEBDO, [
            ("écoulé", "3 j 12 h  (50 %)", ""), ("restant", "3 j 12 h", ""),
            ("renouvelé", "dim. 29/11 00:00", ""), ("consommé", "50 %   reste 50 %", ""),
            ("rythme", "14,3 %/j   soutenable 14,3 %/j", ""), ("ratio", "1,00 → 0 % d’avance", "ok"),
            ("projection", "100 % au renouvellement", "")],
            "au rythme exact : 100 % au renouvellement, et un ratio qui n'est pas en avance reste vert")
        _tip_is("within", _CINQ, [
            ("écoulé", "1 h 59  (40 %)", ""), ("restant", "3 h 00", ""), ("renouvelé", "15:00", ""),
            ("consommé", "40 %   reste 60 %", ""), ("rythme", "20,1 %/h   soutenable 20,0 %/h", ""),
            ("ratio", "1,00 → 0 % d’avance", "ko"), ("projection", "100 % au renouvellement", "")],
            "epuise 50 s avant le renouvellement : dans la minute de tolerance, c'est 100 % au renouvellement")
        _tip_is("beyond", _CINQ, [
            ("écoulé", "1 h 59  (40 %)", ""), ("restant", "3 h 00", ""), ("renouvelé", "15:00", ""),
            ("consommé", "40 %   reste 60 %", ""), ("rythme", "20,1 %/h   soutenable 19,9 %/h", ""),
            ("ratio", "1,00 → 0 % d’avance", "ko"),
            ("projection", "épuisé 14:59, 1 min avant le renouvellement", "ko")],
            "epuise 70 s avant : hors de la tolerance, l'epuisement se dit")
        check(_tp.get("noReset") is None and _tp.get("fracReset") is None and _tp.get("noResetDrawn") is True,
              "une fenetre sans `resets_at` entier garde sa jauge, sans infobulle (vu: %r / %r / %r)"
              % (_tp.get("noReset"), _tp.get("fracReset"), _tp.get("noResetDrawn")))
        # LE RAFRAICHISSEMENT DE 10 S NE FAIT PAS CLIGNOTER L'INFOBULLE : le `:hover` tient au noeud
        # `.gauge`, il doit survivre au rendu suivant — et son contenu, lui, suivre la sonde.
        _ip = _tp.get("inPlace") or {}
        check(_ip.get("same") is True,
              "un second rendu de meme forme GARDE les memes noeuds `.gauge` (vu: %r)" % (_ip,))
        check(_ip.get("cls") == ["gauge ahead", "gauge ahead"] and _ip.get("vals") == ["51 %", "60 %"]
              and _ip.get("used") == [["consommé", "51 %   reste 49 %", ""], ["consommé", "60 %   reste 40 %", ""]],
              "et les met a jour : classe, valeur et infobulle de la nouvelle sonde (vu: %r)" % (_ip,))
        check(_tp.get("reshaped") == {"n": 1, "fresh": True, "lbl": "hebdo"},
              "une jauge qui disparait : la zone se redessine (vu: %r)" % (_tp.get("reshaped"),))
        check(_rule(".gauge .tip") is not None and "display:none" in _rule(".gauge .tip")
              and _rule(".gauge:hover .tip") == "display:grid",
              "l'infobulle est cachee, et s'affiche au survol de la jauge (vu: %r / %r)"
              % (_rule(".gauge .tip"), _rule(".gauge:hover .tip")))
        check(_rule(".gauge .tip .ko") == "color:#FF005F; font-weight:bold"
              and _rule(".gauge .tip .ok") == "color:#87D787; font-weight:bold",
              "l'avance en rouge, le retard en vert — les couleurs du quota (vu: %r / %r)"
              % (_rule(".gauge .tip .ko"), _rule(".gauge .tip .ok")))

        # ── L'HISTORIQUE SOUS LE DETAIL (ticket #445) ────────────────────────────────────────────
        # Les nombres sont ceux des anneaux du harnais : 30 min -> 1,5 + 3 + 0 + 10,25 + 0,25 = 15 $,
        # max 10,25 ; minutes -> 0,5 + 1,25 + 2,25 = 4 $, max 2,25. Le quota du repere est celui de la
        # bulle : hebdo dans la bulle hebdo, 5 h dans la bulle 5 h, premier et dernier lus.
        _hi = _o["hist"]
        check(_hi.get("ok") is True, "l'historique de la bulle S'EXECUTE : %s" % _hi.get("err", ""))
        _SVG = "http://www.w3.org/2000/svg"
        # Sans k, la bulle dit que les barres sont en $ et quand elles passeront en % ; avec ou sans, la
        # reserve sur ce qui n'est pas compte (tickets #445, #460).
        _RESERVE = ("barres : pods de la fleet de ce siège seuls — une consommation hors fleet "
                    "(claude.ai, app, mobile, claude à la main) n’y est pas et fausse l’étalonnage")
        _NOTE = ["barres en $ : en % du quota hebdo dès qu’il aura passé deux points (étalonnage)", _RESERVE]
        _g30 = {"head": [["k", "7 j · cases de 30 min"], ["hv", "15,00 $"]],
                "svg": [_SVG, "svg", "336", "36"], "paths": [["seen", 5], ["bars", 4]],
                "foot": "max 10,25 $ par case   quota 88 % → 93 %"}
        _g1 = {"head": [["k", "5 h · cases de 1 min"], ["hv", "4,00 $"]],
               "svg": [_SVG, "svg", "300", "36"], "paths": [["seen", 5], ["bars", 3]],
               "foot": "max 2,25 $ par case   quota 90 % → 91 %"}

        def _graphs(case):
            return [{k: v for k, v in g.items() if k != "d"} for g in (_hi.get(case) or {}).get("graphs", [])]
        check(_graphs("hebdo") == [_g30, _g1],
              "la bulle hebdo dessine les 336 cases de 30 min PUIS les 300 cases d'une minute, chacune "
              "avec le $ de sa periode, sa case la plus haute et le quota hebdo en repere (vu: %r)"
              % (_graphs("hebdo"),))
        check(_graphs("cinq") == [dict(_g1, foot="max 2,25 $ par case   quota 14 % → 16 %")],
              "la bulle 5 h dessine les 300 cases d'une minute, le quota 5 h en repere (vu: %r)"
              % (_graphs("cinq"),))
        check((_hi.get("hebdo") or {}).get("notes") == _NOTE and (_hi.get("cinq") or {}).get("notes") == _NOTE,
              "la bulle dit, en une ligne, que les barres ne comptent que les pods de la fleet de ce "
              "siege (vu: %r / %r)" % ((_hi.get("hebdo") or {}).get("notes"), (_hi.get("cinq") or {}).get("notes")))
        _d30 = ((_hi.get("hebdo") or {}).get("graphs") or [{}])[0].get("d", "")
        check("M334 35v-34.00h1v34.00z" in _d30 and "M335 35v-1.00h1v1.00z" in _d30 and "M333 " not in _d30,
              "la case la plus haute touche le haut du graphe, une petite garde un pixel, une case a 0 $ "
              "n'a pas de barre (vu: %r)" % (_d30,))
        for _case, _plain in (("hebdo", "plainHebdo"), ("cinq", "plainCinq")):
            _w, _p = _hi.get(_case) or {}, _hi.get(_plain) or {}
            check(_w.get("rest") == _p.get("rest") and _w.get("after") is True and _p.get("graphs") == [],
                  "le reste de la bulle %s ne change pas, et l'historique vient apres lui (vu: %r / %r)"
                  % (_case, _w.get("rest"), _p.get("rest")))
        for _case in ("noHist", "badHist"):
            check((_hi.get(_case) or {}).get("graphs") == [] and (_hi.get(_case) or {}).get("notes") == []
                  and (_hi.get(_case) or {}).get("rest") == (_hi.get("plainHebdo") or {}).get("rest"),
                  "sans historique lisible (%s), la bulle est celle d'avant : ni graphe, ni ligne (vu: %r)"
                  % (_case, _hi.get(_case)))
        check(_graphs("early") == [_g30, _g1] and (_hi.get("early") or {}).get("after") is True,
              "trop tot pour estimer : la bulle s'arrete plus haut, l'historique vient quand meme (vu: %r)"
              % (_hi.get("early"),))
        check((_hi.get("inPlace") or {}).get("same") is True
              and (_hi.get("inPlace") or {}).get("totals") == [["15,00 $", "5,00 $"], ["5,00 $"]],
              "le rafraichissement de 10 s garde les jauges en place, graphes de la nouvelle sonde "
              "compris (vu: %r)" % (_hi.get("inPlace"),))

        # ── EN % DU QUOTA HEBDO (ticket #460) ─────────────────────────────────────────────────────
        # k = 0,04 point par $ : 30 min -> 15 $ = 0,60 %, max 10,25 $ = 0,41 % ; minutes -> 4 $ = 0,16 %,
        # max 2,25 $ = 0,090 %. Les barres sont les memes : seule l'unite de ce qui est ecrit change.
        _PCT = " · % du quota hebdo"
        _k30 = dict(_g30, head=[["k", "7 j · cases de 30 min" + _PCT], ["hv", "0,60 %"]],
                    foot="max 0,41 % par case   quota 88 % → 93 %")
        _k1 = dict(_g1, head=[["k", "5 h · cases de 1 min" + _PCT], ["hv", "0,16 %"]],
                   foot="max 0,090 % par case   quota 90 % → 91 %")
        check(_graphs("k") == [_k30, _k1],
              "avec k, chaque graphe dit son total et sa case la plus haute en %% du quota hebdo, et son "
              "titre le dit (vu: %r)" % (_graphs("k"),))
        check(_graphs("kCinq") == [dict(_k1, foot="max 0,090 % par case   quota 14 % → 16 %")],
              "le graphe des 5 h est lui aussi en %% du quota HEBDO, et son titre le dit (vu: %r)"
              % (_graphs("kCinq"),))
        check(((_hi.get("k") or {}).get("graphs") or [{}])[0].get("d") == _d30,
              "avec k, les barres sont celles du $ : seule l'unite ecrite change (vu: %r)"
              % (((_hi.get("k") or {}).get("graphs") or [{}])[0].get("d"),))
        check((_hi.get("k") or {}).get("notes")
              == ["barres en % du quota hebdo : 1 % ≈ 25,00 $, étalonné sur ses passages de point", _RESERVE],
              "avec k, la bulle dit ce que vaut 1 %% en $, et la reserve sur ce qui fausse l'etalonnage (vu: %r)"
              % ((_hi.get("k") or {}).get("notes"),))
        _when = _hi.get("when") or ["?", "?", "?"]
        _kh = _hi.get("kHits") or [[None, []], [None, []]]
        check([c for c, _ in _kh] == ["hits", "hits"]
              and [x for x, _, _ in _kh[0][1]] == ["330", "332", "333", "334", "335"]
              and [x for x, _, _ in _kh[1][1]] == ["295", "296", "297", "298", "299"]
              and all(tag == "title" for _, tag, _ in _kh[0][1] + _kh[1][1]),
              "une zone de survol par case relevee, aucune pour une case vide (vu: %r)"
              % ([[x for x, _, _ in h] for _, h in _kh],))
        check([txt for _, _, txt in _kh[0][1][-2:]]
              == [_when[0] + " · 0,41 % · 10,25 $", _when[1] + " · 0,010 % · 0,25 $"]
              and _kh[1][1][-1][2] == _when[1] + " · 0,090 % · 2,25 $",
              "le survol d'une case dit quand, son %% du quota hebdo et son montant en $ (vu: %r)"
              % ([txt for _, _, txt in _kh[0][1][-2:] + _kh[1][1][-1:]],))
        _nk = _hi.get("noKHits") or [[]]
        check([txt for _, _, txt in _nk[0][-2:]] == [_when[0] + " · 10,25 $", _when[1] + " · 0,25 $"],
              "sans k, le survol d'une case dit son montant en $ (vu: %r)" % (_nk[0][-2:],))
        for _n, _bk in enumerate(_hi.get("badK") or [None] * 6):
            check((_bk or {}).get("graphs") and [g["head"] for g in _bk["graphs"]] == [_g30["head"], _g1["head"]]
                  and _bk.get("notes") == _NOTE,
                  "un k qui n'est pas un nombre fini positif (cas %d) : les barres restent en $, et la bulle "
                  "le dit (vu: %r)" % (_n, _bk))

        # ── UN PIC ISOLE N'ECRASE PAS L'ECHELLE (ticket #460) ──────────────────────────────────────
        # Les hauteurs se lisent dans le chemin des barres : `M<case> 35v-<hauteur>h1...`. Le graphe fait
        # 36 px : 5 % de sa hauteur, c'est 1,8 px.
        def _heights(d):
            return {int(i): float(h) for i, h in re.findall(r"M(\d+) 35v-([\d.]+)h1", d or "")}
        _pk, _wk, _nr = _hi.get("peak") or {}, _hi.get("worst") or {}, _hi.get("near") or {}
        _hp, _hw, _hn = _heights(_pk.get("bars")), _heights(_wk.get("bars")), _heights(_nr.get("bars"))
        check(_hp.get(329, 0) >= 0.05 * 36 and _hp.get(332, 0) >= 0.05 * 36 and 333 not in _hp,
              "un pic de 413 $ parmi des cases d'un dollar : la case qui vaut la mediane garde au moins 5 %% "
              "de la hauteur, le pic n'est pas une barre a l'echelle (vu: %r)" % (_hp,))
        check(_hw.get(329, 0) >= 0.05 * 36 and _hw.get(331) == 34.0 and 333 not in _hw,
              "au pire (une case a 16 fois la mediane tient l'echelle), la case mediane garde 5 %% de la "
              "hauteur (vu: %r)" % (_hw,))
        check(_hn.get(329, 0) >= 0.05 * 36 and 331 not in _hn and 333 not in _hn,
              "une case a 19 fois la mediane est coupee elle aussi : la garder a l'echelle laisserait moins "
              "de 5 %% a la case mediane (vu: %r)" % (_hn,))
        check(_pk.get("cut") == "M333 35v-29h1v29zM333 4v-3h1v3z" and _wk.get("cut") == "M333 35v-29h1v29zM333 4v-3h1v3z"
              and _pk.get("paths") == [["seen", 7], ["bars", 6], ["cut", 2]],
              "la case hors echelle se voit coupee : pleine hauteur, entaillee pres du haut (vu: %r / %r)"
              % (_pk.get("cut"), _pk.get("paths")))
        check(_pk.get("foot") == "max 413,00 $ par case, hors échelle (échelle 1,50 $)   quota 90 % → 90 %"
              and (_pk.get("hits") or [[None, None, ""]])[4][2].endswith(" · 413,00 $ (hors échelle)"),
              "la vraie valeur du pic reste lisible : au pied du graphe et au survol (vu: %r / %r)"
              % (_pk.get("foot"), (_pk.get("hits") or [None] * 5)[4]))
        # Sans pic, le dessin est celui de #445 : a l'echelle de la case la plus haute.
        _vals30 = {330: 1.5, 332: 3, 334: 10.25, 335: 0.25}
        _d445 = "".join("M%d 35v-%.2fh1v%.2fz" % (i, h, h) for i, h in
                        ((i, max(1, v / 10.25 * 34)) for i, v in sorted(_vals30.items())))
        check(_d30 == _d445 and ["cut", 1] not in [p[:1] + [1] for p in _g30["paths"]],
              "sans pic, les barres sont celles de #445, a l'echelle de la case la plus haute (vu: %r)" % (_d30,))

        # ── EN TOKENS PAR DEFAUT (ticket #494) ─────────────────────────────────────────────────────
        # 30 min : 3 026 000 tokens dont 26 000 hors lecture de cache (0,86 %) ; minutes : 0, 53 000 (3 000
        # hors cache) et 100 050 (50 hors cache), soit 153 050 dont 3 050 (1,99 %). La barre est le total des
        # quatre compteurs ; la part bleue (`nc`) monte du bas a sa proportion, un pixel au moins.
        _tk = _o.get("tok") or {}
        check(_tk.get("ok") is True, "le rendu en tokens S'EXECUTE : %s" % _tk.get("err", ""))
        _tw = _tk.get("when") or ["?"] * 4
        _Z = " · 0 tokens\nentrée 0 · cache écrit 0 · cache lu 0 · sortie 0"
        _T30 = {"head": [["k", "7 j · cases de 30 min · tokens"], ["hv", "3,0 M"]],
                "paths": [["seen", 2], ["bars", 1], ["nc", 1]],
                "bars": "M332 35v-34.00h1v34.00z", "nc": "M332 35v-1.00h1v1.00z", "cut": None,
                "hits": [["332", _tw[2] + " · 3,0 M tokens\nentrée 1 k · cache écrit 20 k · cache lu 3,0 M · sortie 5 k"],
                         ["335", _tw[1] + _Z]],
                "foot": "max 3,0 M par case   hors lecture de cache 26 k (0,9 %)   quota 88 % → 93 %"}
        _T1 = {"head": [["k", "5 h · cases de 1 min · tokens"], ["hv", "153 k"]],
               "paths": [["seen", 3], ["bars", 2], ["nc", 2]],
               "bars": "M298 35v-18.01h1v18.01zM299 35v-34.00h1v34.00z",
               "nc": "M298 35v-1.02h1v1.02zM299 35v-1.00h1v1.00z", "cut": None,
               "hits": [["297", _tw[3] + _Z],
                        ["298", _tw[0] + " · 53 k tokens\nentrée 100 · cache écrit 2 k · cache lu 50 k · sortie 900"],
                        ["299", _tw[1] + " · 100 k tokens\nentrée 10 · cache écrit 0 · cache lu 100 k · sortie 40"]],
               "foot": "max 100 k par case   hors lecture de cache 3 k (2,0 %)   quota 90 % → 91 %"}
        check(_tk.get("hebdo") == [_T30, _T1],
              "en tokens, la bulle hebdo dessine les cases de 30 min puis celles d'une minute : le total des "
              "quatre compteurs par barre, la part hors lecture de cache en bleu, le total, la case la plus "
              "haute et la part hors cache de la periode ; une case sans tokens (vide, ou relevee avant qu'ils "
              "ne soient comptes) n'a ni socle ni survol (vu: %r)" % (_tk.get("hebdo"),))
        check(_tk.get("cinq") == [dict(_T1, foot="max 100 k par case   hors lecture de cache 3 k (2,0 %)   quota 14 % → 15 %")],
              "en tokens, la bulle 5 h dessine les cases d'une minute, le quota 5 h en repere (vu: %r)"
              % (_tk.get("cinq"),))
        _TNOTES = ["barres en tokens : entrée + cache écrit + cache lu + sortie, lus dans les transcripts des "
                   "pods ; en bleu, la part hors lecture de cache — le détail d’une case est dans sa bulle",
                   "barres : pods de la fleet de ce siège seuls — une consommation hors fleet (claude.ai, app, "
                   "mobile, claude à la main) n’y est pas"]
        check(_tk.get("notes") == [_TNOTES, _TNOTES],
              "en tokens, la bulle dit ce que sont les barres et ce qu'elles ne comptent pas (vu: %r)"
              % (_tk.get("notes"),))
        check(_tk.get("rest") is True, "en tokens, le reste de la bulle ne change pas")
        _ts = _tk.get("same") or {}
        check(_ts == {"noBars": True, "quota": True, "withK": True, "other": True, "tokensWithout": True,
                      "differs": True},
              "sans `bars: tokens` (un runtime regle sur quota, ou d'avant, ou une valeur inconnue), et en "
              "tokens sans anneau qui en porte, la bulle est celle d'avant A L'IDENTIQUE, k compris (vu: %r)" % (_ts,))
        _tp = (_tk.get("peak") or [{}])[0]
        check(_tp.get("cut") == "M334 35v-29h1v29zM334 4v-3h1v3z"
              and _tp.get("foot") == "max 50 k par case, hors échelle (échelle 1 k)   hors lecture de cache 53 k "
                                     "(100,0 %)   quota 90 % → 90 %"
              and (_tp.get("hits") or [[None, ""]] * 3)[2][1].endswith(" · 50 k tokens (hors échelle)\nentrée 50 k · "
                                                                       "cache écrit 0 · cache lu 0 · sortie 0"),
              "en tokens, un pic isole se coupe comme en $, sa vraie valeur au pied et au survol (vu: %r)" % (_tp,))
        check(_tk.get("inPlace") is True,
              "en tokens, le rafraichissement garde les jauges en place, graphes compris")
        # AUCUN CONTROLE DANS LA PAGE (critere 3) : le reglage vient du runtime par les donnees ; la page ne
        # fait que lire `bars`, elle ne l'ecrit ni ne le propose nulle part.
        _bars_uses = _re.findall(r"\w*\.bars\b[^;)\n]*", _js)
        check(_bars_uses == ["hist.bars === 'tokens' && histTipTok(tip, label, hist, label === 'hebdo' ? 'seven_day' : 'five_hour'"],
              "la page LIT `bars` a un seul endroit, et ne l'ecrit nulle part (vu: %r)" % (_bars_uses,))
        check("USAGE_BARS" not in _re.sub(r"//[^\n]*", "", _js)
              and "bars" not in _re.sub(r"<(script|style)>.*?</\1>", "", _page.group(1), flags=_re.S),
              "aucun controle ni reglage du dessin dans la page : ni dans son code hors commentaires, ni dans son HTML")

        # ── LE RAIL DES AGENTS (lot deck-jauges, 2026-10-19) ─────────────────────────────────────
        check(_o["rail"].get("ok") is True,
              "le rail des agents S'EXECUTE avec des pods : %s" % _o["rail"].get("err", ""))
        check(_o["rail"].get("groups") == [["grp agents", "zoe"], ["grp agents", "Fleet"],
                                           ["grp agents", "cyclops"]],
              "l'humain (son nom seul) et les groupes d'agents se detachent ; plus de rubrique "
              "« conteneur » (vu: %r)" % (_o["rail"].get("groups"),))
        # Capitaine, 2026-10-19 : la boite de depot SOUS la console, le deck d'observation masque.
        check(_o["rail"].get("keys", [])[:4] == ["status", "doc", "console-zoe", "deposit"],
              "la boite de depot se range juste sous la console (vu: %r)" % (_o["rail"].get("keys"),))
        check(not any(k.startswith("deck-") for k in _o["rail"].get("keys", [])),
              "le deck d'observation n'a plus d'onglet (vu: %r)" % (_o["rail"].get("keys"),))
        check(_o["rail"].get("arch") == {"label": "architect", "tag": None, "meta": None},
              "un architecte en croisiere tient sur une ligne : ni phase, ni nom brut (vu: %r)"
              % (_o["rail"].get("arch"),))
        check(_o["rail"].get("eng") == {"label": "engineer", "tag": "#177", "meta": None},
              "un pod d'etape dit le ticket qu'il traite, et rien d'autre (vu: %r)"
              % (_o["rail"].get("eng"),))
        # Le temoin negatif du filtre de phase : sans lui, « ne jamais montrer la phase » passerait.
        check(_o["rail"].get("sick") == {"label": "engineer", "tag": "#177", "meta": "launching (ne repond pas)"},
              "une phase hors croisiere se montre encore — un pod muet ne disparait pas du rail "
              "(vu: %r)" % (_o["rail"].get("sick"),))

        # ── LA SECTION DE LA FLEET PORTE SON PROJET (capitaine, 2026-10-23) ─────────────────────
        check(_o["fleetRail"].get("ok") is True,
              "le rail avec le projet de la fleet S'EXECUTE : %s" % _o["fleetRail"].get("err", ""))
        check(_o["fleetRail"].get("groups") == ["zoe", "Fleet", "cyclops"],
              "LCARS n'a pas de groupe a lui : ses pods vivent dans « Fleet » (vu: %r)"
              % (_o["fleetRail"].get("groups"),))
        check(_o["fleetRail"].get("pods") == ["pod-permanent-starfleet", "pod-architect-lcars-fleet",
                                              "pod-fleet-lcars-fleet-issue-9-engineer",
                                              "pod-architect-cyclops"],
              "starfleet en n°1, l'arch LCARS en n°2, puis ses pods — le rang du runtime, pas "
              "l'ordre alphabetique (vu: %r)" % (_o["fleetRail"].get("pods"),))

        # ── L'ONGLET D'OBSERVATION S'EXECUTE LUI AUSSI ──────────────────────────────────────────
        check(_o["obs"].get("ok") is True,
              "le panneau d'observation S'EXECUTE : %s" % _o["obs"].get("err", ""))
        check(_o["obs"].get("live") is None,
              "une projection saine n'affiche AUCUN bandeau (vu: %r)" % _o["obs"].get("live"))
        check("FIG" in (_o["obs"].get("banner") or ""),
              "une projection SOURDE dit « flux FIGE », pas un tableau vide (vu: %r)"
              % _o["obs"].get("banner"))
        # Insensible a la casse ET distincte des autres : ce qui compte n'est pas un mot precis
        # mais qu'un refus d'acces ne se dise pas comme une fleet eteinte. La 1re version de cette
        # assertion cherchait « REFUS » en capitales et accusait le code pour une casse.
        check("refus" in (_o["obs"].get("denied") or "").lower()
              and _o["obs"].get("denied") != _o["obs"].get("banner"),
              "et l'acces refuse a sa propre phrase, distincte du flux fige (vu: %r)"
              % _o["obs"].get("denied"))
        check("REFUS" in (_o["obs"].get("label") or ""),
              "le libelle de fleet connait 'denied' — sinon il tombe dans « NON MESUREE » (vu: %r)"
              % _o["obs"].get("label"))

        # ── LA FERMETURE LIBERE VRAIMENT ────────────────────────────────────────────────────────
        check(_o["closed"]["before"] == 1 and _o["closed"]["after"] == 0,
              "dropPanes ferme le terminal et le retire du registre (avant %s, apres %s)"
              % (_o["closed"]["before"], _o["closed"]["after"]))
else:
    print("SKIP: node absent — le JS de la page N'A ete ni verifie ni EXECUTE")

deck.humans = _humans_real
for _s in (t_zoe, t_zoe_pod, t_max, t_adm):
    _s.close()

dsrv.shutdown()
forge_srv.shutdown()
# Le repertoire des configs OIDC part par `atexit` — y compris si ce script meurt avant d'arriver
# ici, ce qui etait tout le probleme de la version precedente.

# ── L'EQUIPE DES HUMAINS SUIT L'ORG, ELLE N'EST PLUS UN LITTERAL ────────────────────────────────
# Ce que ce temoin tient : le deck et `human-converger.sh` nomment la MEME equipe a partir des
# MEMES variables. Il y en avait deux jeux (`LCARS_DECK_TEAM` ici, une paire `LCARS_*` la-bas), personne n'en posait aucun, et les defauts portaient seuls l'accord.
# Le renommage de l'org le rompait dans un seul sens : la forge emet `<org>:humans`, le deck
# comparait a `lcars:humans` et refusait tout humain non-admin pendant que le convergeur creait
# leurs comptes.
#
# La forme negative est la moitie qui compte : sans elle, un `HUMANS_TEAM` reste fige a
# `lcars:humans` passerait le premier check par pure coincidence de defaut.
_env_saved = {k: os.environ.get(k) for k in ("LCARS_FORGE_ORG", "LCARS_HUMANS_TEAM")}
try:
    for _k in _env_saved:
        os.environ.pop(_k, None)
    check(load_deck().HUMANS_TEAM == "lcars:humans",
          "equipe: sans variable, le defaut vaut celui du convergeur (fleet + humans)")

    os.environ["LCARS_FORGE_ORG"] = "starfleet"
    check(load_deck().HUMANS_TEAM == "starfleet:humans",
          "equipe: renommer l'org DEPLACE l'equipe du deck — le litteral est mort")

    os.environ["LCARS_HUMANS_TEAM"] = "crew"
    check(load_deck().HUMANS_TEAM == "starfleet:crew",
          "equipe: les deux moities viennent des memes variables que le convergeur")
finally:
    for _k, _v in _env_saved.items():
        if _v is None:
            os.environ.pop(_k, None)
        else:
            os.environ[_k] = _v

# ─── LA DOC SERVIE PAR LE DECK ───────────────────────────────────────────────────────────────────
#
# La plaquette part dans l'image (Dockerfile, stage `site`) et le deck la sert sous `/doc/`. Deux
# choses seulement sont a tenir, et ce sont les deux qui coutent si elles lachent :
#
#   1. `..` NE SORT PAS DE LA RACINE. Le prefixe voisin porte les jetons du conteneur ; une
#      traversee servirait un fichier que ce serveur n'a aucun droit de lire a un navigateur.
#   2. LES TYPES SERVIS SONT UNE LISTE, pas une deduction : ce qui n'y est pas ne sort pas.
_deck = load_deck()
# LE BAC A SABLE EST CLOS, ET IL NE L'ETAIT PAS. `_doc_root` etait bien unique
# (`mkdtemp`), mais le fichier « hors doc » ci-dessous se pose chez son PARENT — c'est-a-dire
# `/tmp` lui-meme, a un chemin FIXE. Sur une machine partagee, le premier utilisateur qui joue ce
# test cree `/tmp/hors-doc.html` a son nom, et tout autre utilisateur echoue ensuite en
# PermissionError : gate rouge sur un test qui n'a rien a voir avec ce qu'on vient de changer.
# MESURE 2026-08-19 : c'est ce qui a fait rougir un build d'image entier.
# Meme classe que la collision d'egress corrigee le meme jour — un test qui ecrit a un chemin
# partage ne teste pas ce qu'il croit, il teste qui est passe avant.
_sandbox = tempfile.mkdtemp(prefix="lcars-deck-")
_doc_root = os.path.join(_sandbox, "doc")
os.makedirs(os.path.join(_doc_root, "manuel"), exist_ok=True)
with open(os.path.join(_doc_root, "index.html"), "w") as _fh:
    _fh.write("<!doctype html><title>doc</title>")
with open(os.path.join(_doc_root, "manuel", "index.html"), "w") as _fh:
    _fh.write("<!doctype html><title>manuel</title>")

# Voisin de la racine servie, DANS le bac a sable : la propriete testee est « `..` ne sort pas de
# la racine », et elle se teste aussi bien contre un voisin prive que contre un voisin partage.
_secret = os.path.join(_sandbox, "hors-doc.html")
with open(_secret, "w") as _fh:
    _fh.write("SECRET")

check(_deck.DOC_TYPES.get(".html") == "text/html; charset=utf-8",
      "doc: les types servis sont ENUMERES — ce qui n'est pas dans la table ne sort pas")
check(_deck.DOC_TYPES.get(".gitea_token") is None and _deck.DOC_TYPES.get("") is None,
      "doc: une extension inconnue n'a pas de type, donc pas de reponse")

# La resolution, telle que la route la fait : join + realpath + prefixe.
def _resolve(rel):
    full = os.path.realpath(os.path.join(_doc_root, rel))
    root = os.path.realpath(_doc_root)
    return full if (full == root or full.startswith(root + os.sep)) else None

check(_resolve("index.html") is not None and _resolve("manuel/index.html") is not None,
      "doc: une page de la doc se resout dans sa racine")
check(_resolve("../hors-doc.html") is None,
      "doc: `..` sort de la racine et est REFUSE — le prefixe voisin porte les jetons du conteneur")
check(_resolve("manuel/../../hors-doc.html") is None,
      "doc: une traversee cachee au milieu du chemin est refusee comme les autres")


# ─── LA BOITE DE DEPOT — LE DECK RELAIE, IL N'ECRIT QUE SON TRANSIT ─────────────────────────────
#
# CE QUI EST EPINGLE ICI :
#   · la porte d'abord : pas de session, pas de depot ; pas de jeton de page, pas de depot ;
#   · ce qui part sur le fil est le login de la SESSION et le projet de la REQUETE ;
#   · le fichier est ECRIT dans la zone de transit, et c'est son CHEMIN qui part sur la socket ;
#   · le transit est retire ensuite — depot accepte comme depot refuse ;
#   · l'empreinte est calculee ici, pour que les deux journaux soient independants ;
#   · « la porte est eteinte » et « la porte refuse » ne se disent pas de la meme facon.
_dep_dir = tempfile.mkdtemp(prefix="lcars-deck-depot-")
atexit.register(shutil.rmtree, _dep_dir, ignore_errors=True)
_dep_sock = os.path.join(_dep_dir, "deposit.sock")
_spool = os.path.join(_dep_dir, "spool")
os.makedirs(_spool, exist_ok=True)
RECU = []


def fake_depot(verdict="OK:cafe1234 reverse/samyang-reverse ready-room/firmware.bin"):
    """Une fausse porte : elle note la requete, LIT le fichier de transit, et rend le verdict."""
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    if os.path.exists(_dep_sock):
        os.unlink(_dep_sock)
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
                tete = (f.readline() or "").rstrip("\n")
                chemin = (f.readline() or "").rstrip("\n")
                try:
                    with open(chemin, "rb") as fh:
                        contenu = fh.read()
                except OSError as exc:
                    contenu = b"<illisible: %s>" % str(exc).encode()
                RECU.append({"tete": tete, "chemin": chemin, "contenu": contenu})
                f.write(verdict + "\n")
                f.flush()

    threading.Thread(target=boucle, daemon=True).start()
    return srv


def depose(port, cookie, csrf, projet="samyang-reverse", nom="firmware.bin", contenu=b"\x7fELF",
           longueur=None):
    """Un POST /deposit tel que la page le fait : le corps EST le fichier."""
    url = "http://127.0.0.1:%d/deposit?project=%s&name=%s" % (
        port, urllib.parse.quote(projet), urllib.parse.quote(nom))
    req = urllib.request.Request(url, data=contenu, method="POST")
    req.add_header("Content-Type", "application/octet-stream")
    if longueur is not None:
        req.add_header("Content-Length", str(longueur))
    if cookie:
        req.add_header("Cookie", cookie)
    if csrf is not None:
        req.add_header("X-Deck-Csrf", csrf)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            return r.getcode(), json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8"))
        except ValueError:
            return e.code, {}
    except (urllib.error.URLError, OSError):
        # ⚠ UNE COUPURE EST UNE REPONSE : un corps refuse AVANT d'etre lu n'est pas draine, donc
        # l'envoi se casse cote client. Ce qui compte est que RIEN n'ait ete relaye.
        return 0, {"why": "connexion coupee"}


deck.DEPOSIT_SOCKET = _dep_sock
deck.DEPOSIT_SPOOL = _spool
deck._sessions["s-dep"] = {"login": "zoe", "groups": ["fleet", "fleet:humans"],
                           "csrf": "jeton-de-page", "exp": time.time() + 600}
c_dep = deck.SESSION_COOKIE + "=s-dep"
_dep_port, _dep_srv_http = start_deck()

_porte = fake_depot()
RECU.clear()
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page")
check(_code == 200 and _rep.get("ok"), "depot: un humain identifie depose (%s %s)" % (_code, _rep))
check(len(RECU) == 1, "depot: la porte a recu UNE requete (%d)" % len(RECU))
if RECU:
    _champs = RECU[0]["tete"].split(" ")
    check(_champs[0] == "deposit" and _champs[1] == "zoe",
          "depot: le login qui part est celui de la SESSION (%s)" % RECU[0]["tete"][:40])
    check(_champs[2] == "samyang-reverse",
          "depot: le projet qui part est celui de la requete (%s)" % _champs[2])
    check(_champs[3] == hashlib.sha256(b"\x7fELF").hexdigest(),
          "depot: l'empreinte est calculee par le deck — les deux journaux sont independants")
    check(_champs[4] == "4" and _champs[5] == "firmware.bin",
          "depot: la taille et le nom voyagent avec (%s %s)" % (_champs[4], _champs[5]))
    # ⚠ LE FICHIER EST SUR LE DISQUE QUAND LA PORTE LIT, et PLUS APRES : le transit ne survit pas.
    check(RECU[0]["contenu"] == b"\x7fELF",
          "depot: la porte lit le fichier dans la zone de transit (%r)" % RECU[0]["contenu"][:12])
    check(RECU[0]["chemin"].startswith(_spool + os.sep),
          "depot: le chemin donne est DANS la zone de transit (%s)" % RECU[0]["chemin"])
    check(not os.path.exists(RECU[0]["chemin"]),
          "depot: le transit est retire apres le depot")

# ⚠ LE LOGIN DU NAVIGATEUR N'EXISTE PAS : il n'y a plus de corps JSON ou en glisser un. Ce qui part
# est la session, et le projet vient de la requete — deux sources, aucune du client.
RECU.clear()
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", projet="")
check(_code == 400 and not RECU, "depot: sans projet, 400 et rien ne part (%s)" % _code)
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", nom="")
check(_code == 400 and not RECU, "depot: sans nom de fichier, 400 (%s)" % _code)

# UN NOM EST UN CHEMIN RELATIF : celui d'un fichier dans le dossier choisi. Il part tel quel, ses
# espaces compris (dernier champ du fil), a la barre pres ; la porte en juge les segments.
RECU.clear()
depose(_dep_port, c_dep, "jeton-de-page", nom="lot\\sous dossier/note v2.md")
check(RECU and RECU[0]["tete"].split(" ", 5)[5] == "lot/sous dossier/note v2.md",
      "depot: un chemin relatif part entier, dans le sens de la forge (%s)"
      % (RECU[0]["tete"][-30:] if RECU else "-"))
# ⚠ SAUF UNE FIN DE LIGNE : decodee, elle ecrirait sur le fil la ligne qui designe le fichier a
# commiter. Le refus tombe avant le transit.
RECU.clear()
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", nom="a.bin\n/etc/shadow")
check(_code == 400 and not RECU and "nom refuse" in _rep.get("why", ""),
      "depot: une fin de ligne dans le nom est refusee avant le fil (%s %s)" % (_code, _rep))
check(not [f for f in os.listdir(_spool) if f.startswith("depot-")],
      "depot: et ce refus ne laisse aucun transit")
# Relecture hostile, 2026-10-03 : le PROJET est un champ du fil, lui aussi.
RECU.clear()
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", projet="web-demo x\n/tmp/autre")
check(_code == 400 and not RECU,
      "depot: un projet qui n'est pas un slug (fin de ligne comprise) est refuse avant le fil (%s %s)"
      % (_code, _rep))

# La porte d'abord : sans session, sans jeton de page, rien ne part et rien ne transite.
RECU.clear()
_code, _rep = depose(_dep_port, None, "jeton-de-page")
check(_code == 401 and not RECU, "depot: sans session, 401 et rien ne part (%s)" % _code)
_code, _rep = depose(_dep_port, c_dep, None)
check(_code == 403 and not RECU, "depot: sans jeton de page, 403 (%s)" % _code)
_code, _rep = depose(_dep_port, c_dep, "un-autre-jeton")
check(_code == 403 and not RECU, "depot: avec un mauvais jeton de page, 403 (%s)" % _code)
deck._sessions["s-vieille"] = {"login": "zoe", "groups": ["fleet:humans"], "exp": time.time() + 600}
_code, _rep = depose(_dep_port, deck.SESSION_COOKIE + "=s-vieille", "")
check(_code == 403 and not RECU,
      "depot: une session sans jeton de page refuse l'en-tete vide (%s)" % _code)
check(not os.listdir(_spool), "depot: un refus a la porte ne laisse aucun transit derriere lui")

# Les bornes : l'annonce est refusee avant lecture, et la lecture est bornee elle aussi.
_max_vrai = deck.DEPOSIT_MAX_BYTES
deck.DEPOSIT_MAX_BYTES = 64
RECU.clear()
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", contenu=b"x" * 65)
check(_code == 413 and not RECU, "depot: au-dela de la borne, refus et rien ne part (%s)" % _code)
# ⚠ ET LA BORNE NE CROIT PAS L'ANNONCE : un client qui ment sur `Content-Length` ne doit pas
# pouvoir remplir le disque parce qu'on l'a cru sur parole.
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page", contenu=b"y" * 200, longueur=10)
check(_code in (200, 413, 0),
      "depot: une annonce mensongere ne fait pas ecrire plus que la borne (%s)" % _code)
check(not [f for f in os.listdir(_spool) if f.startswith("depot-")],
      "depot: et aucun transit ne reste")
deck.DEPOSIT_MAX_BYTES = _max_vrai

# « LA PORTE REFUSE » ET « LA PORTE EST ETEINTE » NE SE DISENT PAS PAREIL : l'une se corrige, l'autre
# se rallume. La phrase vient de la table du deck, la cause du fil.
_porte.close()
os.unlink(_dep_sock)
_porte = fake_depot("FAIL:unknown_project")
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page")
check(_code == 422 and "catalogue" in _rep.get("why", ""),
      "depot: un refus de la porte devient une phrase, pas un jeton (%s %s)" % (_code, _rep))
check(not [f for f in os.listdir(_spool) if f.startswith("depot-")],
      "depot: un refus de la porte ne laisse pas le transit derriere")
_porte.close()
os.unlink(_dep_sock)
_code, _rep = depose(_dep_port, c_dep, "jeton-de-page")
check(_code == 502 and "eteint" in _rep.get("why", ""),
      "depot: porte eteinte = 502, et la phrase le dit (%s %s)" % (_code, _rep))

# L'onglet et le jeton vivent dans la page authentifiee.
_code, _page, _ = fetch(_dep_port, "/", c_dep)
check("Boite de depot" in _page, "depot: l'onglet est dans la page")
check("jeton-de-page" in _page, "depot: le jeton de page y est ecrit, pour CETTE session")
_dep_srv_http.shutdown()


# ─── LE DEPOT PAR JETON — UNE AUTRE FACON DE DIRE QUI, LE MEME DEPOT ────────────────────────────
#
# CE QUI EST EPINGLE ICI :
#   · sans cookie, un jeton personnel que la forge reconnait depose comme un navigateur, sous le
#     login que la FORGE nomme (pas un login que la requete affirmerait) ;
#   · la regle d'entree est celle de la connexion : les deux entrees rendent le meme verdict sur
#     les memes identites, et elles appellent la MEME fonction (`may_enter`) ;
#   · un jeton refuse ou une forge injoignable ne font rien partir ni rien transiter ;
#   · les gardes du depot s'appliquent au chemin du jeton, sans copie ;
#   · le jeton n'est nulle part apres la requete : ni session, ni transit, ni journal, ni reponse ;
#   · une session vivante decide seule, CSRF compris, `Authorization` ou pas.
#
# La forge est simulee, et elle sert LES DEUX entrees : l'echange OIDC (pour la connexion) et
# `/api/v1/user` + `/api/v1/user/teams` (pour le jeton), a partir des memes identites. C'est ce qui
# permet de comparer les deux portes sur le meme sujet.
import io

MARQUEUR = "MARQUEUR-%s" % os.urandom(8).hex()
JETONS = {}       # jeton -> identite {login, teams: [(org, equipe)], is_admin}
VU_PAR_FORGE = []  # (chemin, Authorization) de chaque appel recu
OIDC_QUI = {"id": None}  # l'identite que l'echange OIDC rendra


def gitea_groups(teams):
    """Le claim `groups` tel que Gitea l'emet : `<org>` puis `<org>:<equipe>` par equipe."""
    out = []
    for org, team in teams:
        if org not in out:
            out.append(org)
        out.append("%s:%s" % (org, team.lower()))
    return out


def token_forge():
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
            auth = self.headers.get("Authorization") or ""
            VU_PAR_FORGE.append((self.path, auth))
            qui = JETONS.get(auth.partition(" ")[2])
            if not qui:
                self._json(401, {"message": "user does not exist"})
                return
            chemin = self.path.partition("?")[0]
            if chemin == "/login/oauth/userinfo":
                self._json(200, {"sub": "1", "preferred_username": qui["login"],
                                 "groups": gitea_groups(qui["teams"])})
            elif chemin == "/api/v1/user":
                self._json(200, {"id": 1, "login": qui["login"], "is_admin": qui["is_admin"]})
            elif chemin == "/api/v1/user/teams":
                page = int((urllib.parse.parse_qs(self.path.partition("?")[2]).get("page")
                            or ["1"])[0])
                equipes = [{"id": i, "name": t, "organization": {"id": 9, "name": o,
                                                                  "username": o}}
                           for i, (o, t) in enumerate(qui["teams"])]
                self._json(200, equipes if page == 1 else [])
            else:
                self._json(404, {"message": "not found"})

        def log_message(self, *a):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv.server_address[1], srv


_tf_port, _tf_srv = token_forge()
_tf_url = "http://127.0.0.1:%d" % _tf_port
_tf_cfg = os.path.join(_cfg_dir, "client-jeton.json")
with open(_tf_cfg, "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": _tf_url, "internal_url": _tf_url}, fh)
deck.OIDC_CONFIG = _tf_cfg

_org, _equipe = deck.HUMANS_TEAM.split(":", 1)
JETONS[MARQUEUR + "-zoe"] = {"login": "zoe", "teams": [(_org, _equipe), ("autre", "x")],
                             "is_admin": False}
JETONS[MARQUEUR + "-guest"] = {"login": "guest", "teams": [("autre", "x")], "is_admin": False}
JETONS[MARQUEUR + "-adm"] = {"login": "adm", "teams": [], "is_admin": True}
T_ZOE, T_GUEST, T_ADM = MARQUEUR + "-zoe", MARQUEUR + "-guest", MARQUEUR + "-adm"

# Le journal du deck, capte : tout ce qu'il ecrit sur stderr (ses `print` et la ligne de requete
# de `http.server`) passe par `sys.stderr`, resolu a chaque appel.
_journal = io.StringIO()
_stderr_vrai = sys.stderr


class _Tee:
    def write(self, x):
        _journal.write(x)
        return _stderr_vrai.write(x)

    def flush(self):
        _stderr_vrai.flush()


sys.stderr = _Tee()
_tok_port, _tok_srv = start_deck()
_porte = fake_depot()
REPONSES = []  # tout ce que le deck a rendu, corps et en-tetes, pour la recherche du marqueur


def depose_jeton(auth, projet="samyang-reverse", nom="firmware.bin", contenu=b"\x7fELF",
                 longueur=None, cookie=None, csrf=None):
    """Un POST /deposit tel qu'un `curl` le fait depuis une machine du LAN."""
    url = "http://127.0.0.1:%d/deposit?project=%s&name=%s" % (
        _tok_port, urllib.parse.quote(projet), urllib.parse.quote(nom))
    req = urllib.request.Request(url, data=contenu, method="POST")
    req.add_header("Content-Type", "application/octet-stream")
    if longueur is not None:
        req.add_header("Content-Length", str(longueur))
    if auth is not None:
        req.add_header("Authorization", auth)
    if cookie:
        req.add_header("Cookie", cookie)
    if csrf is not None:
        req.add_header("X-Deck-Csrf", csrf)
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            corps = r.read().decode("utf-8")
            REPONSES.append(corps + repr(dict(r.headers)))
            return r.getcode(), json.loads(corps)
    except urllib.error.HTTPError as e:
        corps = e.read().decode("utf-8", "replace")
        REPONSES.append(corps + repr(dict(e.headers)))
        try:
            return e.code, json.loads(corps)
        except ValueError:
            return e.code, {}
    except (urllib.error.URLError, OSError):
        return 0, {"why": "connexion coupee"}


def transit_vide():
    return not [f for f in os.listdir(_spool) if f.startswith("depot-")]


# Critere 1 — un jeton reconnu, membre de l'equipe : le depot part, sous le login de la FORGE.
RECU.clear()
del VU_PAR_FORGE[:]
_code, _rep = depose_jeton("token " + T_ZOE)
check(_code == 200 and _rep.get("ok") and set(_rep) == {"ok", "sha", "repo", "path", "sha256"},
      "jeton: un humain de l'equipe depose sans navigateur, reponse d'un depot (%s %s)"
      % (_code, _rep))
check(_rep.get("sha") == "cafe1234" and _rep.get("repo") == "reverse/samyang-reverse"
      and _rep.get("path") == "ready-room/firmware.bin"
      and _rep.get("sha256") == hashlib.sha256(b"\x7fELF").hexdigest(),
      "jeton: sha, repo, path et sha256 sont ceux que rend la porte (%s)" % _rep)
check(len(RECU) == 1 and RECU[0]["tete"].split(" ")[:3] == ["deposit", "zoe", "samyang-reverse"],
      "jeton: le relais part vers la porte avec le login que la forge nomme (%s)"
      % (RECU[0]["tete"][:40] if RECU else "-"))
check(RECU and RECU[0]["contenu"] == b"\x7fELF" and RECU[0]["chemin"].startswith(_spool + os.sep),
      "jeton: le fichier passe par la meme zone de transit")
check(transit_vide(), "jeton: et le transit est retire apres le depot")
check([p for p, _ in VU_PAR_FORGE] == ["/api/v1/user", "/api/v1/user/teams?limit=50&page=1"],
      "jeton: la forge est interrogee sur l'utilisateur puis ses equipes (%s)"
      % [p for p, _ in VU_PAR_FORGE])
RECU.clear()
_code, _rep = depose_jeton("Bearer " + T_ZOE)
check(_code == 200 and len(RECU) == 1, "jeton: la forme `Bearer` est acceptee aussi (%s)" % _code)
RECU.clear()
_code, _rep = depose_jeton("Basic " + T_ZOE)
check(_code == 401 and not RECU and transit_vide(),
      "jeton: un autre schema d'en-tete est refuse, rien ne part (%s %s)" % (_code, _rep))

# Critere 2 — la regle d'entree est celle de la connexion. Les deux entrees, sur les MEMES
# identites, rendent le meme verdict : un compte hors equipe et non admin est refuse (403),
# l'admin hors equipe entre, le membre entre.
def entre_par_oidc(qui):
    OIDC_QUI["id"] = qui
    _c, _, _h = fetch(_tok_port, "/auth/login")
    st = urllib.parse.parse_qs(urllib.parse.urlparse(_h.get("Location", "")).query)["state"][0]
    _c, _, _h = fetch(_tok_port, "/auth/callback?state=%s&code=abc" % st)
    return {302: "entre", 403: "refuse"}.get(_c, "inattendu:%d" % _c)


def entre_par_jeton(jeton):
    _c, _ = depose_jeton("token " + jeton)
    return {200: "entre", 403: "refuse"}.get(_c, "inattendu:%d" % _c)


RECU.clear()
_code, _rep = depose_jeton("token " + T_GUEST)
check(_code == 403 and not RECU and transit_vide(),
      "jeton: hors de l'equipe et pas admin, 403 et rien ne part (%s %s)" % (_code, _rep))
_verdicts = {j: (entre_par_oidc(JETONS[j]), entre_par_jeton(j)) for j in (T_ZOE, T_GUEST, T_ADM)}
check(_verdicts[T_ZOE] == ("entre", "entre") and _verdicts[T_GUEST] == ("refuse", "refuse")
      and _verdicts[T_ADM] == ("entre", "entre"),
      "jeton: connexion et depot rendent le meme verdict sur les memes identites (%s)"
      % {JETONS[j]["login"]: v for j, v in _verdicts.items()})
# ⚠ ET C'EST LA MEME REGLE, PAS DEUX COPIES QUI S'ACCORDENT AUJOURD'HUI : on la remplace, et les
# deux entrees changent ensemble. Une entree qui recopierait la regle resterait sur l'ancienne.
_regle_vraie = deck.may_enter
deck.may_enter = lambda groups, admin: False
_ferme = (entre_par_oidc(JETONS[T_ZOE]), entre_par_jeton(T_ZOE))
deck.may_enter = lambda groups, admin: True
_ouvert = (entre_par_oidc(JETONS[T_GUEST]), entre_par_jeton(T_GUEST))
deck.may_enter = _regle_vraie
check(_ferme == ("refuse", "refuse") and _ouvert == ("entre", "entre"),
      "jeton: les deux entrees consultent la MEME regle `may_enter` (fermee %s, ouverte %s)"
      % (_ferme, _ouvert))
check(deck.may_enter([deck.HUMANS_TEAM], False) and deck.may_enter([], True)
      and not deck.may_enter([_org, "autre:x"], False) and not deck.may_enter(None, False),
      "jeton: la regle elle-meme — equipe des humains, ou admin de la forge")

# Critere 3 — jeton refuse, forge injoignable : un refus nomme, rien ne part, rien ne transite.
RECU.clear()
_code, _rep = depose_jeton("token pas-un-jeton-" + MARQUEUR)
check(_code == 401 and not RECU and transit_vide(),
      "jeton: un jeton que la forge rejette donne 401, rien ne part ni ne transite (%s %s)"
      % (_code, _rep))
with open(_tf_cfg + ".morte", "w") as fh:
    json.dump({"client_id": "cid", "client_secret": "csec",
               "public_url": "http://127.0.0.1:%d" % closed_port(),
               "internal_url": "http://127.0.0.1:%d" % closed_port()}, fh)
deck.OIDC_CONFIG = _tf_cfg + ".morte"
_code, _rep = depose_jeton("token " + T_ZOE)
check(_code == 502 and _rep.get("why") == deck.DEPOSIT_CAUSES["forge_unreachable"]
      and not RECU and transit_vide(),
      "jeton: forge injoignable -> la cause forge_unreachable, rien ne part (%s %s)"
      % (_code, _rep))
deck.OIDC_CONFIG = _tf_cfg

# Critere 4 — les gardes du depot, chacune sur le chemin du jeton.
RECU.clear()
_code, _ = depose_jeton("token " + T_ZOE, projet="Pas Un Slug")
check(_code == 400 and not RECU, "jeton: garde du projet — un projet hors slug, 400 (%s)" % _code)
_code, _ = depose_jeton("token " + T_ZOE, projet="")
check(_code == 400 and not RECU, "jeton: garde du projet — sans projet, 400 (%s)" % _code)
_code, _rep = depose_jeton("token " + T_ZOE, nom="a.bin\n/etc/shadow")
check(_code == 400 and not RECU and "nom refuse" in _rep.get("why", ""),
      "jeton: garde du nom — une fin de ligne, 400 avant le fil (%s)" % _code)
_code, _ = depose_jeton("token " + T_ZOE, nom="")
check(_code == 400 and not RECU, "jeton: garde du nom — sans nom, 400 (%s)" % _code)
_code, _rep = depose_jeton("token " + T_ZOE, contenu=b"")
check(_code == 400 and not RECU and "vide" in _rep.get("why", ""),
      "jeton: garde du fichier vide, 400 (%s %s)" % (_code, _rep))
deck.DEPOSIT_MAX_BYTES = 64
_code, _ = depose_jeton("token " + T_ZOE, contenu=b"x" * 65)
check(_code in (413, 0) and not RECU, "jeton: garde de la taille (DEPOSIT_MAX_BYTES), 413 (%s)" % _code)
_code, _ = depose_jeton("token " + T_ZOE, contenu=b"y" * 200, longueur=10)
check(transit_vide(), "jeton: garde de la taille au fil de la lecture, aucun transit ne reste")
deck.DEPOSIT_MAX_BYTES = _max_vrai
check(transit_vide(), "jeton: aucune garde ne laisse de transit")

# Critere 6 — la session du navigateur decide seule quand elle existe.
deck._sessions["s-tok"] = {"login": "zoe", "groups": [deck.HUMANS_TEAM],
                           "csrf": "jeton-de-page-2", "exp": time.time() + 600}
RECU.clear()
_code, _ = depose_jeton("token invalide", cookie=deck.SESSION_COOKIE + "=s-tok")
check(_code == 403 and not RECU,
      "jeton: cookie sans CSRF reste refuse (403), meme avec un Authorization a cote (%s)" % _code)
_code, _ = depose_jeton("token " + T_ADM, cookie=deck.SESSION_COOKIE + "=s-tok")
check(_code == 403 and not RECU,
      "jeton: cookie sans CSRF reste refuse (403), meme avec un jeton VALIDE a cote (%s)" % _code)
RECU.clear()
_code, _ = depose_jeton("token invalide", cookie=deck.SESSION_COOKIE + "=s-tok",
                        csrf="jeton-de-page-2")
check(_code == 200 and RECU and RECU[0]["tete"].split(" ")[1] == "zoe",
      "jeton: cookie et CSRF valides deposent comme avant, l'Authorization n'y change rien (%s)"
      % _code)
_code, _ = depose_jeton(None)
check(_code == 401, "jeton: ni session ni jeton, 401 comme avant (%s)" % _code)

# Critere 7 — aucune restriction de projet propre au jeton : la porte tranche, pour les deux voies.
_porte.close()
os.unlink(_dep_sock)


def porte_selon_projet():
    """Une porte qui accepte `ouvert-*` et refuse le reste comme un projet inconnu."""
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
                tete = (f.readline() or "").rstrip("\n")
                f.readline()
                projet = tete.split(" ")[2]
                f.write(("OK:beef %s ready-room/f" % projet) if projet.startswith("ouvert-")
                        else "FAIL:unknown_project")
                f.write("\n")
                f.flush()

    threading.Thread(target=boucle, daemon=True).start()
    return srv


_porte = porte_selon_projet()
_memes = {}
for _p in ("ouvert-a", "ouvert-b", "ferme-c", "ferme-d"):
    _nav = depose_jeton(None, projet=_p, cookie=deck.SESSION_COOKIE + "=s-tok",
                        csrf="jeton-de-page-2")
    _jet = depose_jeton("token " + T_ZOE, projet=_p)
    _memes[_p] = (_nav[0], _jet[0], _nav[1] == _jet[1])
check(all(n == j and same for n, j, same in _memes.values())
      and _memes["ouvert-a"][0] == 200 and _memes["ferme-c"][0] == 422,
      "jeton: chaque projet est accepte ou refuse a l'identique des deux voies (%s)" % _memes)
_porte.close()

# Critere 5 — le jeton n'est nulle part : ni session, ni transit, ni journal, ni reponse.
sys.stderr = _stderr_vrai
_tok_srv.shutdown()


def _partout(obj):
    try:
        return repr(obj)
    except Exception:
        return ""


_fichiers = []
for _racine in (_spool, _dep_dir, _cfg_dir):
    for _d, _, _fs in os.walk(_racine):
        for _f in _fs:
            try:
                with open(os.path.join(_d, _f), "rb") as fh:
                    _fichiers.append(fh.read())
            except OSError:
                pass
check(len(_journal.getvalue()) > 0 and "depot de zoe" in _journal.getvalue(),
      "jeton: le journal du deck a bien ete capte pendant ces depots")
check(MARQUEUR not in _journal.getvalue(), "jeton: le marqueur du jeton n'est dans aucun journal")
check(not any(MARQUEUR in r for r in REPONSES),
      "jeton: ni dans aucune reponse (corps et en-tetes, %d reponses)" % len(REPONSES))
check(MARQUEUR not in _partout(deck._sessions) and MARQUEUR not in _partout(deck._pending),
      "jeton: ni dans aucune session")
check(not any(MARQUEUR in _partout(v) for k, v in vars(deck).items()
              if not k.startswith("__") and not callable(v)),
      "jeton: ni dans aucun etat du module")
check(not any(MARQUEUR.encode() in b for b in _fichiers) and not any(
      MARQUEUR in r["tete"] or MARQUEUR.encode() in r["contenu"] for r in RECU),
      "jeton: ni dans aucun fichier du transit, ni sur le fil de la porte")
check(any(MARQUEUR in a for _, a in VU_PAR_FORGE),
      "jeton: (temoin) le marqueur a bien voyage — jusqu'a la forge, et seulement elle")

sys.exit(0 if ok else 1)
