#!/usr/bin/env python3
# actif — le banc de `probe-token.sock` : le service d'autorite forge le jeton `probe-<nom>` d'une probe
#
# CE QUI EST EPINGLE. Le geste est joue contre une VRAIE socket unix et une forge de banc qui tient
# ses jetons comme Gitea : un nom unique par compte, la basic auth du compte cible pour en creer ou
# en supprimer un, et des portees qui bornent ce que le jeton peut faire. La forge de banc n'est pas
# la vraie : ce qui ne se prouve que sur une vraie forge (le refus d'une ecriture par Gitea, le
# compte pose par tofu) est dans le protocole du commit qui a pose ce geste.
#
# ⚠ LE SECRET NE PASSE NI PAR UN argv NI PAR UN JOURNAL. Le service ne lance AUCUN sous-processus
# pour ce geste : les fonctions qui en lanceraient un sont piegees pendant tout le banc, et le
# journal du service est capture puis fouille pour le seed et pour chaque jeton rendu.

import base64
import grp
import importlib.util
import json
import os
import pwd
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ok = True


def check(cond, label):
    global ok
    print(("PASS: " if cond else "FAIL: ") + label)
    if not cond:
        ok = False


HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "..", "services", "catalogue-executor.py")
RECIPE = os.path.join(HERE, "..", "..", "services", "forge-recipe", "instance", "accounts.tf")

if not os.path.isfile(SRC):
    print("FAIL: catalogue-executor.py introuvable (%s) — sujet manquant" % SRC)
    sys.exit(1)

WORK = tempfile.mkdtemp(prefix="lcars-probe-")
MASTER = "banc-master-token"
SEED = "banc-seed-Qx7\"pw\\"
with open(os.path.join(WORK, "master.token"), "w") as fh:
    fh.write(MASTER + "\n")
SEED_FILE = os.path.join(WORK, "forge-seed.pass")
with open(SEED_FILE, "w") as fh:
    fh.write(SEED + "\n")

# ── LA FORGE DE BANC ────────────────────────────────────────────────────────────────────────────
# le mot de passe que la forge connait au compte `probe` : le seed, sauf quand un cas le change
FORGE = {"probe_password": SEED, "delete_delay": 0.0}
# nom -> {"sha1", "scopes"} : les jetons du compte `probe`, uniques par nom comme sur Gitea
TOKENS = {}
REQUESTS = []  # (methode, chemin, Authorization, en-tetes)
REQ_LOCK = threading.Lock()


def basic_ok(header):
    want = "Basic " + base64.b64encode(("probe:" + FORGE["probe_password"]).encode()).decode()
    return header == want


def token_of(header):
    if not (header or "").startswith("token "):
        return None
    sha = header[len("token "):]
    return next((t for t in TOKENS.values() if t["sha1"] == sha), None)


class Forge(BaseHTTPRequestHandler):
    def _rendre(self, code, charge=None):
        corps = json.dumps(charge).encode() if charge is not None else b""
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(corps)))
        self.end_headers()
        if corps:
            self.wfile.write(corps)

    def _note(self):
        auth = self.headers.get("Authorization") or ""
        with REQ_LOCK:
            REQUESTS.append((self.command, self.path, auth, dict(self.headers)))
        return auth

    def do_GET(self):
        auth = self._note()
        p = self.path
        if p == "/api/v1/users/probe/tokens":
            if not basic_ok(auth):
                return self._rendre(401)
            return self._rendre(200, [{"name": n, "scopes": t["scopes"]} for n, t in TOKENS.items()])
        tok = token_of(auth)
        if p == "/api/v1/user":
            if tok is None:
                return self._rendre(401)
            if "read:user" not in tok["scopes"]:
                return self._rendre(403)
            return self._rendre(200, {"login": "probe"})
        if p == "/api/v1/repos/fleet/lcars-fleet":
            if tok is None:
                return self._rendre(401)
            if "read:repository" not in tok["scopes"]:
                return self._rendre(403)
            return self._rendre(200, {"full_name": "fleet/lcars-fleet", "private": False})
        return self._rendre(404)

    def do_DELETE(self):
        auth = self._note()
        m = re.fullmatch(r"/api/v1/users/probe/tokens/([^/]+)", self.path)
        if not m:
            return self._rendre(404)
        if not basic_ok(auth):
            return self._rendre(401)
        time.sleep(FORGE["delete_delay"])
        if TOKENS.pop(m.group(1), None) is None:
            return self._rendre(404, {"message": "token not found"})
        return self._rendre(204)

    def do_POST(self):
        auth = self._note()
        corps = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        if self.path == "/api/v1/users/probe/tokens":
            if not basic_ok(auth):
                return self._rendre(401)
            if corps["name"] in TOKENS:
                return self._rendre(422, {"message": "access token name has been used already"})
            sha = secrets.token_hex(20)
            TOKENS[corps["name"]] = {"sha1": sha, "scopes": list(corps["scopes"])}
            return self._rendre(201, {"id": len(TOKENS), "name": corps["name"], "sha1": sha,
                                      "scopes": corps["scopes"]})
        if self.path == "/api/v1/repos/fleet/lcars-fleet/issues":
            tok = token_of(auth)
            if tok is None:
                return self._rendre(401)
            if "write:issue" not in tok["scopes"]:
                return self._rendre(403, {"message": "token does not have required scope"})
            return self._rendre(201, {})
        return self._rendre(404)

    def log_message(self, *a):
        pass


forge = ThreadingHTTPServer(("127.0.0.1", 0), Forge)
threading.Thread(target=forge.serve_forever, daemon=True).start()
FORGE_URL = "http://127.0.0.1:%d" % forge.server_port

os.environ.update(
    # la forge de banc est locale : un proxy de l'environnement ne doit pas s'interposer
    no_proxy="127.0.0.1,localhost",
    NO_PROXY="127.0.0.1,localhost",
    LCARS_CATALOGUE_SOCKET=os.path.join(WORK, "catalogue.sock"),
    LCARS_PROBE_TOKEN_SOCKET=os.path.join(WORK, "probe-token.sock"),
    LCARS_MASTER_TOKEN_FILE=os.path.join(WORK, "master.token"),
    LCARS_FORGE_SEED_FILE=SEED_FILE,
    FORGE_BASE_URL=FORGE_URL,
    LCARS_FORGE_ORG="lcars",
    LCARS_HUMANS_TEAM="humans",
    LCARS_FLEET_GROUP="lcars-banc-groupe-absent",
    LCARS_DEPOSIT_SOCKET=os.path.join(WORK, "deposit.sock"),
)

spec = importlib.util.spec_from_file_location("catexec_probe", SRC)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


# ── LE JOURNAL DU SERVICE, CAPTURE ──────────────────────────────────────────────────────────────
class Capture:
    def __init__(self):
        self.parts = []
        self.lock = threading.Lock()

    def write(self, s):
        with self.lock:
            self.parts.append(s)
        return len(s)

    def flush(self):
        pass

    def text(self):
        with self.lock:
            return "".join(self.parts)


JOURNAL = Capture()
_vrai_stderr = sys.stderr
sys.stderr = JOURNAL

# ── AUCUN SOUS-PROCESSUS : tout lanceur est piege pendant le banc ───────────────────────────────
LANCES = []


def _piege(nom):
    def f(*a, **k):
        LANCES.append((nom, a))
        raise RuntimeError("le geste de probe ne lance aucun sous-processus (%s)" % nom)
    return f


for _nom in ("Popen", "run", "call", "check_call", "check_output"):
    setattr(subprocess, _nom, _piege("subprocess." + _nom))
for _nom in ("system", "posix_spawn", "posix_spawnp", "execv", "execve", "execvp", "execvpe", "fork"):
    if hasattr(os, _nom):
        setattr(os, _nom, _piege("os." + _nom))

srv = mod.bind(mod.PROBE_TOKEN_SOCKET_PATH)
threading.Thread(target=mod.serve_forever, args=(srv, mod.serve_probe_token), daemon=True).start()
MOI = mod.login_of(os.getuid())
RENDUS = []

# ── LE GROUPE DE LA FLEET DU BANC ───────────────────────────────────────────────────────────────
# La porte juge l'appelant sur le groupe unix de la fleet (`mod.SOCKET_GROUP`), sans la forge. Le
# banc n'est pas root : il pointe la porte vers un groupe dont son compte est membre (secondaire si
# la base en porte un, sinon principal), ou vers un groupe dont il ne l'est pas.
_mon_pw = pwd.getpwnam(MOI)
GROUPE_MEMBRE = next((g.gr_name for g in grp.getgrall() if MOI in g.gr_mem),
                     grp.getgrgid(_mon_pw.pw_gid).gr_name)
GROUPE_ETRANGER = next((g.gr_name for g in grp.getgrall()
                        if MOI not in g.gr_mem and g.gr_gid != _mon_pw.pw_gid), None)
check(GROUPE_ETRANGER is not None, "fleet: un groupe dont le compte du banc n'est PAS membre existe")


def questions_d_equipe(depuis):
    """Les requetes recues par la forge depuis `depuis` qui demandent l'equipe ou ses membres."""
    return [r[1] for r in REQUESTS[depuis:]
            if re.search(r"/orgs/[^/]+/teams|/teams/[^/]+/members/", r[1])]


def demande(nom, timeout=20):
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.settimeout(timeout)
    c.connect(mod.PROBE_TOKEN_SOCKET_PATH)
    f = c.makefile("rw", encoding="utf-8", newline="\n")
    f.write(nom + "\n")
    f.flush()
    lignes = [l.rstrip("\n") for l in f]
    c.close()
    rep = lignes[-1] if lignes else ""
    if rep and not rep.startswith("FAIL:"):
        RENDUS.append(rep)
    return rep


def http(methode, chemin, auth, corps=None):
    data = json.dumps(corps).encode() if corps is not None else None
    req = urllib.request.Request(FORGE_URL + chemin, data=data, method=methode,
                                 headers={"Authorization": auth, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=10) as r:
            brut = r.read()
            return r.status, (json.loads(brut) if brut else None)
    except urllib.error.HTTPError as e:
        return e.code, None


BASIC = "Basic " + base64.b64encode(("probe:" + SEED).encode()).decode()


def routes_jeton(depuis):
    return [r for r in REQUESTS[depuis:] if "/users/probe/tokens" in r[1]]


# ─── 0. LE NOM DU COMPTE EST CELUI QUE LA RECETTE POSE ─────────────────────────────────────────
with open(RECIPE, encoding="utf-8") as fh:
    recette = fh.read()
m = re.search(r'variable\s+"probe_account"\s*\{[^}]*?default\s*=\s*"([^"]+)"', recette, re.S)
check(m is not None and m.group(1) == mod.PROBE_ACCOUNT,
      "miroir: le compte que l'executeur minte (%r) est celui que la recette pose (%r)"
      % (mod.PROBE_ACCOUNT, m.group(1) if m else None))

# ─── 1. LE CHEMIN NOMINAL : UN JETON `probe-<nom>`, DEUX PORTEES ET PAS UNE DE PLUS ────────────
mod.SOCKET_GROUP = GROUPE_MEMBRE
avant = len(REQUESTS)
t1 = demande("essai")
check(re.fullmatch(r"[0-9a-f]{40}", t1 or "") is not None,
      "nominal: un membre du groupe de la fleet recoit un jeton")
check(not questions_d_equipe(avant),
      "nominal: aucune question d'appartenance a la forge (%r)" % questions_d_equipe(avant))
check(set(TOKENS) == {"probe-essai"}, "nominal: le jeton est nomme probe-essai (vu: %s)" % sorted(TOKENS))
code, liste = http("GET", "/api/v1/users/probe/tokens", BASIC)
portees = next((t["scopes"] for t in (liste or []) if t["name"] == "probe-essai"), None)
check(code == 200 and sorted(portees or []) == ["read:repository", "read:user"],
      "nominal: les portees lues sur la forge sont read:repository et read:user, rien d'autre (vu: %s)"
      % portees)
check(TOKENS.get("probe-essai", {}).get("sha1") == t1, "nominal: le jeton rendu est celui que la forge a cree")
mint = routes_jeton(avant)
check(mint and all(r[2] == BASIC for r in mint),
      "nominal: chaque route de jeton est jouee en basic auth du compte probe, avec le seed")
check(not any("Sudo" in r[3] or r[2] == "token " + MASTER for r in mint),
      "nominal: ni Sudo ni jeton master sur les routes de jeton — aucune voie site-admin")

# ─── 2. DEUX APPELS, UN SEUL JETON VALIDE ──────────────────────────────────────────────────────
t2 = demande("essai")
check(re.fullmatch(r"[0-9a-f]{40}", t2 or "") is not None and t2 != t1,
      "rejeu: le second appel rend un jeton neuf")
code, liste = http("GET", "/api/v1/users/probe/tokens", BASIC)
check([t["name"] for t in (liste or [])].count("probe-essai") == 1,
      "rejeu: un seul jeton probe-essai sur le compte")
check(http("GET", "/api/v1/user", "token " + t1)[0] == 401, "rejeu: le premier jeton ne vaut plus")
code, qui = http("GET", "/api/v1/user", "token " + t2)
check(code == 200 and (qui or {}).get("login") == "probe", "rejeu: le second vaut, et GET /user rend probe")

# ─── 3. LE JETON LIT ET N'ECRIT PAS (ce que la doublure permet ; le reste au protocole reel) ───
check(http("GET", "/api/v1/repos/fleet/lcars-fleet", "token " + t2)[0] == 200,
      "portees: la lecture d'un depot public passe")
check(http("POST", "/api/v1/repos/fleet/lcars-fleet/issues", "token " + t2, {"title": "x"})[0] == 403,
      "portees: creer une issue est refuse (403, portee absente)")

# ─── 4. UN NOM INVALIDE EST REFUSE AVANT TOUT APPEL A LA FORGE ─────────────────────────────────
avant = len(REQUESTS)
for mauvais, pourquoi in [
    ("", "un nom vide"),
    ("a" * 33, "33 caracteres"),
    ("Essai", "une majuscule"),
    ("essai_1", "un souligne"),
    ("../x", "une traversee"),
    ("essai.local", "un point"),
    ("essai\t", "une tabulation en queue"),
    ("essai ", "une espace en queue"),
    ("été", "une lettre accentuee"),
]:
    check(demande(mauvais) == "FAIL:bad_name", "nom refuse: %s -> FAIL:bad_name" % pourquoi)
check(len(REQUESTS) == avant, "nom refuse: AUCUNE requete a la forge, appartenance comprise")
check(re.fullmatch(r"[0-9a-f]{40}", demande("a" * 32) or "") is not None,
      "nom: 32 caracteres, la borne, est accepte")

# ─── 5. HORS DU GROUPE DE LA FLEET : AUCUN JETON ───────────────────────────────────────────────
mod.SOCKET_GROUP = GROUPE_ETRANGER
avant = len(REQUESTS)
check(demande("intrus") == "FAIL:not_a_worker",
      "porte: hors du groupe de la fleet (ni principal ni secondaire) -> FAIL:not_a_worker")
check(not routes_jeton(avant) and "probe-intrus" not in TOKENS, "porte: aucune route de jeton touchee")
check(len(REQUESTS) == avant, "porte: la forge n'est pas meme interrogee pour le refuser")
mod.SOCKET_GROUP = GROUPE_MEMBRE

# ─── 6. LE SEED : ABSENT, VIDE, OU QUI N'OUVRE PLUS LE COMPTE ──────────────────────────────────
os.rename(SEED_FILE, SEED_FILE + ".parti")
avant = len(REQUESTS)
check(demande("sansseed") == "FAIL:no_seed", "seed absent -> FAIL:no_seed")
check(not routes_jeton(avant), "seed absent: aucune route de jeton touchee")
os.rename(SEED_FILE + ".parti", SEED_FILE)
_garde = open(SEED_FILE).read()
open(SEED_FILE, "w").write("\n")
check(demande("sansseed") == "FAIL:no_seed", "seed vide -> FAIL:no_seed, jamais une basic auth vide")
open(SEED_FILE, "w").write(_garde)

FORGE["probe_password"] = "change-a-la-main"
check(demande("refus") == "FAIL:probe_refused",
      "seed qui n'ouvre plus le compte (401) -> FAIL:probe_refused")
FORGE["probe_password"] = SEED

# ─── 7. LA FORGE MUETTE ────────────────────────────────────────────────────────────────────────
mod.FORGE_BASE_URL = "http://127.0.0.1:1"
check(demande("muette") == "FAIL:forge_unreachable", "forge muette -> FAIL:forge_unreachable")
mod.FORGE_BASE_URL = FORGE_URL

# ─── 8. DEUX DEMANDES DU MEME NOM EN MEME TEMPS ────────────────────────────────────────────────
# Supprimer puis creer n'est pas atomique : sans serialisation, les deux suppressions passent
# avant les deux creations, et la seconde creation prend un 422.
FORGE["delete_delay"] = 0.3
res = []
fils = [threading.Thread(target=lambda: res.append(demande("course"))) for _ in range(2)]
for f in fils:
    f.start()
for f in fils:
    f.join()
FORGE["delete_delay"] = 0.0
check(len(res) == 2 and all(re.fullmatch(r"[0-9a-f]{40}", r or "") for r in res),
      "concurrence: deux demandes du meme nom aboutissent toutes deux (vu: %s)"
      % [r if r.startswith("FAIL:") else "jeton" for r in res])
check(list(TOKENS).count("probe-course") == 1 and TOKENS["probe-course"]["sha1"] in res,
      "concurrence: un seul jeton probe-course reste, et c'est un des deux rendus")

# ─── 9. AUCUN SECRET EN argv NI DANS LE JOURNAL ────────────────────────────────────────────────
journal = JOURNAL.text()
check(not LANCES, "argv: le geste n'a lance AUCUN sous-processus (vu: %s)" % [l[0] for l in LANCES])
with open("/proc/self/cmdline", "rb") as fh:
    cmdline = fh.read().decode("utf-8", "replace")
check(SEED not in cmdline and not any(t in cmdline for t in RENDUS),
      "argv: ni le seed ni un jeton dans la ligne de commande du service")
check(len(RENDUS) >= 4, "journal: le banc a bien rendu des jetons a chercher (%d)" % len(RENDUS))
check(SEED not in journal and base64.b64encode(("probe:" + SEED).encode()).decode() not in journal,
      "journal: le seed n'apparait pas, ni en clair ni en basic auth")
check(not any(t in journal for t in RENDUS), "journal: aucun jeton rendu n'apparait")
check("probe-essai" in journal and MOI in journal, "journal: il dit qui a obtenu quel nom de jeton")

sys.stderr = _vrai_stderr
forge.shutdown()
print("ALL PASS" if ok else "SOME FAILED")
sys.exit(0 if ok else 1)
