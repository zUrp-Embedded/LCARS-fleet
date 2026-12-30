#!/usr/bin/env python3
# Les outils de l'agent d'une probe (probe/superviseur/superviseur.py : Outils, ServeurOutils, Pont) contre
# une forge factice (des depots nus), une doublure du deck (`POST /probe`) et une fausse racine — le
# serveur en process, le pont lance par la commande de probe/agent/mcp-fleet.json.
#
# CE QUI EST EPINGLE :
#   · la configuration MCP de l'agent : un seul serveur, celui que le profil autorise, outil par outil ;
#   · le catalogue : lire_depot, forge_joignable, mesure, environnement, et eux seuls ;
#   · un appel de bout en bout : claude -> le pont (stdio) -> la socket du serveur -> la reponse ;
#   · lire un depot : clone, mise a jour, sha precis, branche, depot / branche / sha inconnus refuses
#     avec leur cause ; le serveur n'ecrit rien dans ~/work, le clone ne partage aucun fichier avec le
#     miroir ; la forge n'est que lue ;
#   · la forge joignable, et depuis quand c'est mesure ;
#   · la mesure par l'outil : le geste de `superviseur.py mesure`, stop/restart/update refuses ;
#   · le poids : des cycles sans changement n'ecrivent rien, le fil des outils dort dans `accept`.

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
MCP_CONF = os.path.join(REPO, "probe", "agent", "mcp-fleet.json")
PROFIL = os.path.join(REPO, "probe", "agent", "cap-profile.json")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, MCP_CONF, PROFIL):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

# Sous /tmp, court : le chemin d'une socket AF_UNIX tient en 108 octets, et la racine factice le precede.
TMP = tempfile.mkdtemp(prefix="po-", dir="/tmp" if os.path.isdir("/tmp") else None)
JETON = "5ec2e7f00d0123456789abcdef0123456789abcd"


def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=temoin", "-c", "user.email=temoin@lcars.local",
                           "-c", "init.defaultBranch=main", "-c", "protocol.file.allow=always"]
                          + list(args), cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


def ecrire(chemin, texte):
    os.makedirs(os.path.dirname(chemin), exist_ok=True)
    with open(chemin, "w", encoding="utf-8") as fh:
        fh.write(texte)


def photo(*racines, sauf=()):
    vu = {}
    for r in racines:
        for d, _, fichiers in os.walk(r):
            for f in fichiers + [""]:
                p = os.path.join(d, f)
                if p in sauf:
                    continue
                st = os.lstat(p)
                vu[p] = (st.st_mtime_ns, st.st_size)
    return vu


# ─── le faux systemctl (la mesure protege l'agent) ─────────────────────────────────────────────────

FAUX = os.path.join(TMP, "bin")
os.makedirs(FAUX)
APPELS = os.path.join(TMP, "systemctl.appels")
with open(os.path.join(FAUX, "systemctl"), "w") as _fh:
    _fh.write('#!/bin/sh\n[ "$1" = show ] && { printf "ActiveState=active\\nSubState=running\\n"; exit 0; }\n'
              'echo "$*" >> "%s"\n' % APPELS)
os.chmod(os.path.join(FAUX, "systemctl"), 0o755)


def appels():
    try:
        with open(APPELS) as fh:
            return fh.read().split("\n")[:-1]
    except FileNotFoundError:
        return []


# ─── la racine, le home de l'agent, la forge factice ───────────────────────────────────────────────

def racine(nom):
    root = os.path.join(TMP, nom)
    for d in (sv.MESURE_DIR, sv.OUTILS_DIR, sv.MIROIRS_DIR):
        os.makedirs(root + d)
    return root


def configurer(root, deck_url):
    ecrire(root + sv.CONF, json.dumps({"deck": deck_url, "fleet": "capitaine"}) + "\n")
    ecrire(root + sv.TOKEN, JETON + "\n")


FORGE = os.path.join(TMP, "forge")
SEME = os.path.join(TMP, "seme")
git("init", "-q", "--bare", os.path.join(FORGE, "fleet", "lcars-fleet.git"))
APP = os.path.join(FORGE, "bench", "app.git")
git("init", "-q", "--bare", APP)
git("init", "-q", SEME)


def commit(texte, branche="main"):
    ecrire(os.path.join(SEME, "LISEZ"), texte)
    git("add", "-A", cwd=SEME)
    git("commit", "-q", "-m", texte, cwd=SEME)
    git("push", "-q", APP, "HEAD:refs/heads/%s" % branche, cwd=SEME)
    return git("rev-parse", "HEAD", cwd=SEME)


C1 = commit("un")
C2 = commit("deux")
git("checkout", "-q", "-b", "exp", cwd=SEME)
C3 = commit("trois", "exp")
git("checkout", "-q", "main", cwd=SEME)


class Horloge:
    def __init__(self):
        self.decalage = 0.0

    def now(self):
        return time.time() + self.decalage


H = Horloge()
J = []
R = racine("r")
HOME = os.path.join(TMP, "home", "lcars-agent")
WORK = os.path.join(HOME, "work")
os.makedirs(os.path.join(HOME, ".lcars"))
os.makedirs(WORK)
# le lien que probe_launch.sh pose (son temoin : runtime/test/probe/probe_launch.bats)
os.symlink(SUT, os.path.join(HOME, ".lcars", "superviseur.py"))


def machine(root, **kw):
    opts = dict(root=root, sudo=[], systemctl=os.path.join(FAUX, "systemctl"), vcgencmd="",
                uname="x86_64", forge_url="file://%s/fleet/lcars-fleet.git" % FORGE, now=H.now,
                log=J.append)
    opts.update(kw)
    return sv.Machine("essai", **opts)


# ─── la doublure du deck ───────────────────────────────────────────────────────────────────────────

class Deck:
    """`POST /probe` rend une liste d'ordres vide ; toute autre route, 404."""

    def __init__(self):
        self.fil = []
        deck = self

        class Hd(BaseHTTPRequestHandler):
            def do_POST(self):
                chemin = self.path.partition("?")[0]
                self.rfile.read(int(self.headers.get("Content-Length", "0")))
                deck.fil.append(chemin)
                code, corps = ((200, {"ok": True, "orders": []}) if chemin == "/probe"
                               else (404, {"ok": False}))
                out = json.dumps(corps).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), Hd)
        self.srv.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def raz(self):
        self.fil = []


DECK = Deck()

configurer(R, DECK.url)
M = machine(R)
OUTILS = sv.Outils(M)
SRV = sv.ServeurOutils(OUTILS, R + sv.OUTILS_SOCK)
threading.Thread(target=SRV.servir, daemon=True).start()


# ─── le pont, lance comme claude le lance ─────────────────────────────────────────────────────────

with open(MCP_CONF, encoding="utf-8") as _fh:
    CONF_MCP = json.load(_fh)
ENTREE = (CONF_MCP.get("mcpServers") or {}).get(sv.OUTILS_SERVEUR) or {}


class Client:
    """Le cote claude du pont : une ligne JSON-RPC ecrite, une ligne lue."""

    def __init__(self, env):
        self.p = subprocess.Popen([ENTREE["command"]] + ENTREE["args"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True,
                                  cwd=WORK, bufsize=1)
        self.n = 0

    def rpc(self, methode, params=None, notif=False):
        msg = {"jsonrpc": "2.0", "method": methode}
        if params is not None:
            msg["params"] = params
        if not notif:
            self.n += 1
            msg["id"] = self.n
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()
        if notif:
            return None
        return json.loads(self.p.stdout.readline())

    def outil(self, _outil, **args):
        rep = self.rpc("tools/call", {"name": _outil, "arguments": args})
        res = rep.get("result") or {}
        try:
            data = json.loads(res["content"][0]["text"])
        except (KeyError, IndexError, ValueError):
            data = {"_rep": rep}
        return not res.get("isError", True), data

    def fermer(self):
        self.p.stdin.close()
        self.p.wait(timeout=10)


ENV_AGENT = {"HOME": HOME, "PATH": os.environ.get("PATH", ""), "LCARS_PROBE_ROOT": R, "LANG": "C.UTF-8"}
CL = Client(ENV_AGENT)

# ═══ CRITERE 1 — les outils sont servis a l'agent ═════════════════════════════════════════════════

check(list(CONF_MCP.get("mcpServers", {})) == [sv.OUTILS_SERVEUR] and ENTREE.get("alwaysLoad") is True,
      "config: un seul serveur MCP, « %s », alwaysLoad (%s)" % (sv.OUTILS_SERVEUR, list(CONF_MCP.get("mcpServers", {}))))
check('"$HOME/.lcars/superviseur.py" outils' in " ".join(ENTREE.get("args", [])),
      "config: la commande lance le pont, ~/.lcars/superviseur.py outils, sous le compte qui lance claude")
with open(PROFIL, encoding="utf-8") as _fh:
    _autorises = json.load(_fh)["spec"]["scope"]["allowedTools"]
NOMS = [o["name"] for o in sv.OUTILS]
check(_autorises == ["mcp__%s__%s" % (sv.OUTILS_SERVEUR, n) for n in NOMS]
      and not any(t.startswith("mcp__fleet__") for t in _autorises),
      "profil: allowedTools autorise chaque outil servi, et aucun mcp__fleet__ (%s)" % _autorises)
check(NOMS == ["lire_depot", "forge_joignable", "mesure", "environnement"]
      and all(o["inputSchema"]["type"] == "object" and o["description"] for o in sv.OUTILS),
      "catalogue: les quatre outils, chacun decrit, chacun un schema d'objet (%s)" % NOMS)

init = CL.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}})
CL.rpc("notifications/initialized", notif=True)
liste = CL.rpc("tools/list", {})
check(init.get("result", {}).get("capabilities", {}).get("tools") == {}
      and init["result"]["protocolVersion"] == "2024-11-05",
      "bout en bout: initialize repond (%s)" % init.get("result", {}).get("serverInfo"))
check([t["name"] for t in liste.get("result", {}).get("tools", [])] == NOMS,
      "bout en bout: tools/list rend le catalogue du serveur, par le pont (%s)"
      % [t["name"] for t in liste.get("result", {}).get("tools", [])])
_sans = sv.Pont(root=os.path.join(TMP, "sans-serveur"), home=HOME, attente_s=0.3)
_rep = _sans.traiter({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
check("error" in _rep, "bout en bout: le pont ne porte aucun catalogue — sans serveur, tools/list echoue (%s)"
      % _rep.get("error"))
ok_c, d = CL.outil("mesure", action="etat")
check(ok_c and d == {"en_cours": False}, "bout en bout: un appel d'outil traverse le pont et revient (%s)" % d)
check(any("outil mesure : fait" in x for x in J),
      "bout en bout: l'appel est servi par le serveur (son journal le dit)")

# ═══ CRITERE 2 — lire un depot ════════════════════════════════════════════════════════════════════

_ok, _d, _pont = OUTILS.lire_depot({"depot": "bench/app", "branche": "main"})
check(_ok and _d["sha"] == C2 and _pont["miroir"].startswith(R + sv.MIROIRS_DIR)
      and os.listdir(WORK) == [],
      "lire: le serveur lit la forge dans son miroir, et n'ecrit rien dans ~/work (%s)" % _d.get("sha"))

ok_c, d = CL.outil("lire_depot", depot="bench/app", branche="main")
CLONE = os.path.join(WORK, "app")
check(ok_c and d.get("sha") == C2 and d.get("geste") == "clone" and d.get("dossier") == CLONE
      and git("rev-parse", "HEAD", cwd=CLONE) == C2,
      "lire branche: clone dans ~/work/app, a la tete de main, le sha extrait rendu (%s)" % d)
with open(os.path.join(CLONE, "LISEZ")) as _fh:
    check(_fh.read() == "deux", "lire branche: les fichiers de ce commit sont la")
_inodes_miroir = {(os.lstat(os.path.join(dp, f)).st_dev, os.lstat(os.path.join(dp, f)).st_ino)
                  for dp, _, fs in os.walk(_pont["miroir"]) for f in fs}
_inodes_clone = {(os.lstat(os.path.join(dp, f)).st_dev, os.lstat(os.path.join(dp, f)).st_ino)
                 for dp, _, fs in os.walk(CLONE) for f in fs}
check(_inodes_clone and not (_inodes_clone & _inodes_miroir)
      and all(os.lstat(os.path.join(dp, f)).st_uid == os.getuid()
              for dp, _, fs in os.walk(CLONE) for f in fs),
      "lire: aucun fichier du clone n'est un lien dur vers le miroir — tous crees par le compte du pont")
check(git("remote", "get-url", "origin", cwd=CLONE) == _pont["miroir"],
      "lire: l'origin du clone est le miroir local, pas la forge")

ecrire(os.path.join(CLONE, "notes.txt"), "mesures de l'agent\n")
C4 = commit("quatre")
FORGE_LU = photo(FORGE)
ok_c, d = CL.outil("lire_depot", depot="bench/app", branche="main")
check(ok_c and d.get("geste") == "mise_a_jour" and d.get("sha") == C4
      and git("rev-parse", "HEAD", cwd=CLONE) == C4 and os.path.isfile(os.path.join(CLONE, "notes.txt")),
      "lire mise a jour: la branche avancee a la forge, la tete suit ; un fichier de l'agent reste (%s)" % d.get("sha"))
ok_c, d = CL.outil("lire_depot", depot="bench/app", sha=C1)
check(ok_c and d.get("sha") == C1 and git("rev-parse", "HEAD", cwd=CLONE) == C1,
      "lire sha: la tete sur un sha precis, ancien (%s)" % d.get("sha"))
ok_c, d = CL.outil("lire_depot", depot="bench/app", sha=C3.upper())
check(ok_c and d.get("sha") == C3 and git("rev-parse", "HEAD", cwd=CLONE) == C3,
      "lire sha: un commit qu'aucune branche lue n'a encore apporte est tire par son sha (%s)" % d.get("sha"))
ok_c, d = CL.outil("lire_depot", depot="bench/app", branche="exp", dossier="sous/app-exp")
check(ok_c and d.get("sha") == C3 and git("rev-parse", "origin/exp", cwd=os.path.join(WORK, "sous", "app-exp")) == C3,
      "lire branche: une autre branche, dans un dossier choisi sous ~/work (%s)" % d.get("dossier"))

for args, cause in (({"depot": "bench/inconnu", "branche": "main"}, "depot_inconnu"),
                    ({"depot": "bench/app", "branche": "nulle-part"}, "branche_inconnue"),
                    ({"depot": "bench/app", "sha": "0123456789abcdef0123456789abcdef01234567"}, "sha_inconnu"),
                    ({"depot": "bench/app", "sha": C1[:12]}, "sha_invalide"),
                    ({"depot": "bench/app", "sha": C1, "branche": "main"}, "ref_manquante"),
                    ({"depot": "bench/app"}, "ref_manquante"),
                    ({"depot": "../etc", "branche": "main"}, "depot_invalide"),
                    ({"depot": "bench/app", "branche": "main", "dossier": "../dehors"}, "hors_espace")):
    ok_c, d = CL.outil("lire_depot", **args)
    check(not ok_c and d.get("cause") == cause and d.get("pourquoi"),
          "lire refus %s: refuse, cause nommee (%s — %s)" % (cause, d.get("cause"), d.get("pourquoi")))
check(not os.path.exists(os.path.join(R + sv.MIROIRS_DIR, "bench", "inconnu.git"))
      and not os.path.exists(os.path.join(WORK, "inconnu")) and not os.path.exists(os.path.join(HOME, "dehors")),
      "lire refus: un depot inconnu ne laisse ni miroir ni dossier ; hors de ~/work, rien n'est cree")
os.makedirs(os.path.join(WORK, "occupe"))
ecrire(os.path.join(WORK, "occupe", "x"), "x")
ok_c, d = CL.outil("lire_depot", depot="bench/app", branche="main", dossier="occupe")
check(not ok_c and d.get("cause") == "dossier_occupe", "lire refus: un dossier occupe qui n'est pas un clone")
check(photo(FORGE) == FORGE_LU,
      "lire: la forge n'est que lue — aucun de ses fichiers n'a bouge depuis le dernier push du temoin")
check(git("for-each-ref", "--format=%(refname)", cwd=APP).split() == ["refs/heads/exp", "refs/heads/main"]
      and git("rev-parse", "main", cwd=APP) == C4,
      "lire: aucune ref ecrite a la forge par l'outil")

# ═══ CRITERE 3 — la forge joignable ═══════════════════════════════════════════════════════════════

_ecoute = socket.socket()
_ecoute.bind(("127.0.0.1", 0))
_ecoute.listen(4)
MF = machine(R, forge_url="http://127.0.0.1:%d/fleet/lcars-fleet.git" % _ecoute.getsockname()[1])
OF = sv.Outils(MF)
ok1, f1, _ = OF.appeler("forge_joignable", {})
_ecoute.close()
H.decalage += 30
ok2, f2, _ = OF.appeler("forge_joignable", {})
ok3, f3, _ = OF.appeler("forge_joignable", {"remesurer": True})
check(ok1 and f1["joignable"] is True and abs(f1["mesure_a"] - H.now() + 30) < 5 and f1["mesure_il_y_a_s"] <= 1
      and f1["mesure_a_iso"],
      "joignable: la forge repond, mesuree a l'instant (%s)" % f1)
check(ok2 and f2["joignable"] is True and f2["mesure_a"] == f1["mesure_a"] and f2["mesure_il_y_a_s"] >= 29,
      "joignable: la mesure gardee dit depuis quand elle date (%s s)" % f2.get("mesure_il_y_a_s"))
check(ok3 and f3["joignable"] is False and f3["mesure_a"] > f1["mesure_a"] and f3.get("detail"),
      "joignable: remesurer refait la connexion — la forge ne repond plus (%s)" % f3.get("detail"))
ok_c, d = CL.outil("forge_joignable")
check(not ok_c and d.get("cause") == "forge_inconnue",
      "joignable: une forge sans URL reseau (ici un chemin file://) se dit inconnue, avec sa raison")

# ═══ CRITERE 5 — la mesure par l'outil ════════════════════════════════════════════════════════════

ok_c, d = CL.outil("mesure", action="pose", raison="bench als")
check(ok_c and d.get("en_cours") is True and d.get("raison") == "bench als"
      and os.path.isfile(R + sv.MESURE) and sv.lire_mesure(M)["en_cours"] is True,
      "mesure pose: le fichier d'etat de superviseur.py mesure (%s)" % d)
for verbe in ("stop", "restart", "update"):
    if os.path.exists(APPELS):
        os.unlink(APPELS)
    okv, sortie = sv.executer(M, {"id": "1", "verb": verbe})
    check(not okv and "mesure_en_cours" in sortie and appels() == [],
          "mesure posee par l'outil: %s refuse, rien n'agit sur l'agent" % verbe)
_cli = subprocess.run([sys.executable, "-B", SUT, "mesure", "etat"], capture_output=True, text=True,
                      env=dict(os.environ, LCARS_PROBE_ROOT=R))
check(json.loads(_cli.stdout).get("raison") == "bench als",
      "mesure: le geste en ligne de commande lit l'etat pose par l'outil")
ok_c, d = CL.outil("mesure", action="leve")
okv, _ = sv.executer(M, {"id": "1", "verb": "stop"})
check(ok_c and d == {"en_cours": False} and okv and appels() == ["stop lcars-agent.service"],
      "mesure leve: levee par l'outil, stop agit de nouveau")
ok_c, d = CL.outil("mesure", action="reboot")
check(not ok_c and d.get("cause") == "action_invalide", "mesure: une action inconnue est refusee")
CL.fermer()

# ═══ CRITERE 9 — le poids ═════════════════════════════════════════════════════════════════════════

R9 = racine("r9")
configurer(R9, DECK.url)
J9 = []
M9 = machine(R9, log=J9.append)
S9 = sv.ServeurOutils(sv.Outils(M9), R9 + sv.OUTILS_SOCK)
threading.Thread(target=S9.servir, daemon=True).start()
time.sleep(0.2)
avant = photo(R9, os.path.dirname(SUT))
DECK.raz()
s9 = sv.Superviseur(M9)
for _ in range(6):
    s9.cycle()
check(DECK.fil == ["/probe"] * 6 and photo(R9, os.path.dirname(SUT)) == avant,
      "leger: 6 cycles avec le serveur des outils n'ecrivent rien")
check(len(J9) == 1 and "inscrite" in J9[0], "leger: une ligne de journal pour 6 cycles (%s)" % J9)


def commutations(tid):
    with open("/proc/self/task/%d/status" % tid) as fh:
        return [int(x.split()[1]) for x in fh if "ctxt_switches" in x]


if os.path.isdir("/proc/self/task") and S9.tid:
    c0 = commutations(S9.tid)
    time.sleep(1.2)
    check(commutations(S9.tid) == c0,
          "leger: le fil des outils dort dans accept — aucun reveil en 1,2 s sans appel (%s)" % c0)
else:
    check(False, "leger: /proc/self/task illisible, le fil des outils n'est pas observe")
S9.fermer()
SRV.fermer()

DECK.srv.shutdown()
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
