#!/usr/bin/env python3
# L'environnement de référence d'un projet sur une probe (probe/superviseur/superviseur.py : l'outil
# `environnement`, son pont, l'empreinte de `describe` et de `/info`) contre une forge factice (des dépôts
# nus) dont un projet déclare son environnement et un autre non — le serveur en process, le pont lancé
# par la commande de probe/agent/mcp-fleet.json, une doublure du deck pour la requête longue.
#
# CE QUI EST ÉPINGLÉ :
#   · la déclaration : lue au sha demandé ; un projet qui ne la donne pas est refusé avec sa cause, rien
#     n'est créé, et `describe` ne porte rien pour lui ; une déclaration invalide est refusée ;
#   · construire : la commande du projet, jouée dans une copie du dépôt au sha, sous le compte du pont,
#     sans réseau (le projet factice construit un faux virtualenv) ; la référence enregistrée ;
#   · réaligner : un paquet changé à la main, puis l'outil rejoué au même sha — l'environnement rendu
#     identique à la référence (même empreinte, même condensé), et ce qui a été défait nommé ;
#   · l'essai A/B : un environnement nommé, à un autre sha, modifié puis supprimé — l'environnement par
#     défaut n'a pas bougé (ses fichiers, son empreinte) ;
#   · l'empreinte et l'écart dans `describe`, dans `/info` et dans la description poussée au deck : un
#     paquet changé à la main est un écart qui le nomme ;
#   · le poids : des cycles sans changement ne relisent pas l'empreinte (un compteur) et n'écrivent
#     rien ; un changement la fait relire une fois ; `/info` la relit à son propre rythme ;
#   · le lecteur `commande` d'une empreinte (la forme de `pip freeze`).

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
MCP_CONF = os.path.join(REPO, "probe", "agent", "mcp-fleet.json")
PROFIL = os.path.join(REPO, "probe", "agent", "cap-profile.json")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "no_proxy", "NO_PROXY", "LCARS_PROBE_ROOT"):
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

# Sous /tmp, court : le chemin d'une socket AF_UNIX tient en 108 octets, et la racine factice le précède.
TMP = tempfile.mkdtemp(prefix="pe-", dir="/tmp" if os.path.isdir("/tmp") else None)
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


def photo(*racines):
    vu = {}
    for r in racines:
        for d, _, fichiers in os.walk(r):
            for f in fichiers + [""]:
                p = os.path.join(d, f)
                st = os.lstat(p)
                vu[p] = (st.st_mtime_ns, st.st_size)
    return vu


# ─── la forge factice : un projet qui déclare son environnement, un qui ne le déclare pas ─────────

FORGE = os.path.join(TMP, "forge")
git("init", "-q", "--bare", os.path.join(FORGE, "fleet", "lcars-fleet.git"))
ENVD = os.path.join(FORGE, "bench", "env.git")
SANS = os.path.join(FORGE, "bench", "sans.git")
git("init", "-q", "--bare", ENVD)
git("init", "-q", "--bare", SANS)

# La commande du projet factice : la forme de `uv pip sync` sur un virtualenv, sans réseau — elle pose
# sous $BANC_WORK_DIR/venv un pyvenv.cfg et un répertoire de métadonnées par paquet exigé, et retire
# ceux qui ne le sont pas. L'emplacement lui vient d'une variable, comme ALS_CI_WORK_DIR à als-app.
CONSTRUIRE = r"""#!/bin/sh
set -eu
venv="${BANC_WORK_DIR:?}/venv"
sp="$venv/lib/python3.11/site-packages"
mkdir -p "$sp"
printf 'home = /usr/bin\nimplementation = CPython\nversion_info = %s\n' "$(cat interpreteur.txt)" > "$venv/pyvenv.cfg"
for d in "$sp"/*.dist-info; do
  [ -e "$d" ] || continue
  b="$(basename "$d" .dist-info)"
  grep -qxF "$(printf '%s' "$b" | sed 's/-/==/')" exigences.txt || rm -rf "$d"
done
while IFS= read -r l; do
  [ -n "$l" ] || continue
  n="${l%%==*}"; v="${l#*==}"; d="$sp/$n-$v.dist-info"
  [ -d "$d" ] || { mkdir -p "$d"; printf 'Metadata-Version: 2.1\nName: %s\nVersion: %s\n' "$n" "$v" > "$d/METADATA"; }
done < exigences.txt
echo "construit : $(ls "$sp" | tr '\n' ' ')"
"""
DECL = {"schema": 1, "commande": ["sh", "construire.sh"], "variables": {"BANC_WORK_DIR": "{racine}"},
        "environnement": "{racine}/venv", "empreinte": {"lecteur": "python"}}

SEME = os.path.join(TMP, "seme")
git("init", "-q", SEME)


def commit(fichiers, message, depot=ENVD, seme=SEME):
    for nom, texte in fichiers.items():
        if texte is None:
            os.unlink(os.path.join(seme, nom))
        else:
            ecrire(os.path.join(seme, nom), texte)
    git("add", "-A", cwd=seme)
    git("commit", "-q", "-m", message, cwd=seme)
    git("push", "-q", depot, "HEAD:refs/heads/main", cwd=seme)
    return git("rev-parse", "HEAD", cwd=seme)


E1 = commit({"construire.sh": CONSTRUIRE, "interpreteur.txt": "3.11.9\n",
             "exigences.txt": "numpy==2.0.2\npytest==8.3.3\n",
             sv.DECLARATION: json.dumps(DECL, indent=1) + "\n"}, "la reference : numpy 2.0.2")
E2 = commit({"exigences.txt": "numpy==1.26.4\npytest==8.3.3\n"}, "un autre numpy")
E_ECHEC = commit({"construire.sh": "#!/bin/sh\necho 'uv : le registre ne repond pas' >&2\nexit 3\n"},
                 "une commande qui echoue")
E_INVALIDE = commit({sv.DECLARATION: json.dumps(dict(DECL, environement="{racine}/venv")) + "\n"},
                    "une cle mal ecrite")
E_DEHORS = commit({sv.DECLARATION: json.dumps(dict(DECL, environnement="/srv/venv")) + "\n"},
                  "un environnement hors de la probe")

SEME2 = os.path.join(TMP, "seme2")
git("init", "-q", SEME2)
S1 = commit({"LISEZ": "rien a construire\n"}, "sans declaration", depot=SANS, seme=SEME2)

# ─── la racine, le home de l'agent ─────────────────────────────────────────────────────────────────


def racine(nom):
    root = os.path.join(TMP, nom)
    for d in (sv.MESURE_DIR, sv.OUTILS_DIR, sv.MIROIRS_DIR, sv.ENVS_DIR):
        os.makedirs(root + d)
    return root


def configurer(root, deck_url):
    ecrire(root + sv.CONF, json.dumps({"deck": deck_url, "fleet": "capitaine"}) + "\n")
    ecrire(root + sv.TOKEN, JETON + "\n")


R = racine("r")
HOME = os.path.join(TMP, "home", "lcars-agent")
WORK = os.path.join(HOME, "work")
os.makedirs(os.path.join(HOME, ".lcars"))
os.makedirs(WORK)
os.symlink(SUT, os.path.join(HOME, ".lcars", "superviseur.py"))
J = []


def machine(root, **kw):
    opts = dict(root=root, sudo=[], systemctl="/bin/true", vcgencmd="", uname="x86_64",
                forge_url="file://%s/fleet/lcars-fleet.git" % FORGE, log=J.append)
    opts.update(kw)
    return sv.Machine("essai", **opts)


# ─── la doublure du deck : `POST /probe` rend une liste d'ordres vide, et garde chaque corps ─────

class Deck:
    def __init__(self):
        self.corps = []
        deck = self

        class Hd(BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                deck.corps.append(json.loads(self.rfile.read(n).decode("utf-8")))
                out = json.dumps({"ok": True, "orders": []}).encode("utf-8")
                self.send_response(200)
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


DECK = Deck()
configurer(R, DECK.url)
M = machine(R)
OUTILS = sv.Outils(M)
SRV = sv.ServeurOutils(OUTILS, R + sv.OUTILS_SOCK)
threading.Thread(target=SRV.servir, daemon=True).start()

with open(MCP_CONF, encoding="utf-8") as _fh:
    ENTREE = json.load(_fh)["mcpServers"][sv.OUTILS_SERVEUR]


class Client:
    """Le côté claude du pont : une ligne JSON-RPC écrite, une ligne lue."""

    def __init__(self, env):
        self.p = subprocess.Popen([ENTREE["command"]] + ENTREE["args"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, text=True,
                                  cwd=WORK, bufsize=1)
        self.n = 0

    def rpc(self, methode, params=None):
        self.n += 1
        msg = {"jsonrpc": "2.0", "method": methode, "id": self.n}
        if params is not None:
            msg["params"] = params
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()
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


CL = Client({"HOME": HOME, "PATH": os.environ.get("PATH", ""), "LCARS_PROBE_ROOT": R, "LANG": "C.UTF-8"})
CL.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {}})

BASE = R + sv.ENVS_DIR
REF = os.path.join(BASE, "bench", "env", "reference")
VENV = os.path.join(REF, "racine", "venv")
SITE = os.path.join(VENV, "lib", "python3.11", "site-packages")


def env_de(d=None):
    return (d if d is not None else sv.describe(M)).get("environnements")


# ═══ le catalogue ═════════════════════════════════════════════════════════════════════════════════

with open(PROFIL, encoding="utf-8") as _fh:
    _autorises = json.load(_fh)["spec"]["scope"]["allowedTools"]
_outil = [o for o in sv.OUTILS if o["name"] == "environnement"]
check(_outil and _outil[0]["inputSchema"]["required"] == ["depot"]
      and "mcp__probe__environnement" in _autorises
      and "environnement" in [t["name"] for t in CL.rpc("tools/list", {})["result"]["tools"]],
      "catalogue: l'outil environnement est servi par le pont, et le profil l'autorise")

# ═══ CRITÈRE 1 — la déclaration ═══════════════════════════════════════════════════════════════════

ok_c, d = CL.outil("environnement", depot="bench/sans", sha=S1)
check(not ok_c and d.get("cause") == "sans_declaration" and sv.DECLARATION in d.get("pourquoi", "")
      and d.get("sha") == S1,
      "sans declaration: refuse, la cause nommee et le fichier attendu dit (%s — %s)"
      % (d.get("cause"), d.get("pourquoi")))
check(os.listdir(BASE) == [] and env_de() == {},
      "sans declaration: rien n'est cree sous les environnements, describe ne porte rien pour ce projet")
ok_c, d = CL.outil("environnement", depot="bench/sans", action="etat")
check(ok_c and d.get("environnements") == {} and d.get("note"),
      "sans declaration: etat dit qu'aucun environnement n'est construit (%s)" % d.get("note"))
ok_c, d = CL.outil("environnement", depot="bench/env", sha=E_INVALIDE)
check(not ok_c and d.get("cause") == "declaration_invalide" and "environement" in d.get("pourquoi", ""),
      "declaration invalide: une cle inconnue est nommee (%s)" % d.get("pourquoi"))
ok_c, d = CL.outil("environnement", depot="bench/env", sha=E_DEHORS)
check(not ok_c and d.get("cause") == "declaration_invalide" and "{racine}" in d.get("pourquoi", ""),
      "declaration invalide: un environnement hors de {racine} ou {source} est refuse (%s)" % d.get("pourquoi"))
check(os.listdir(BASE) == [], "declaration invalide: rien n'est cree")
for args, cause in (({"depot": "bench/env"}, "ref_manquante"),
                    ({"depot": "bench/env", "sha": E1, "nom": "A/B"}, "nom_invalide"),
                    ({"depot": "../x", "sha": E1}, "depot_invalide"),
                    ({"depot": "bench/env", "action": "reconstruire"}, "action_invalide"),
                    ({"depot": "bench/env", "action": "supprimer"}, "reference_protegee"),
                    ({"depot": "bench/env", "action": "supprimer", "nom": "absent"}, "environnement_inconnu")):
    ok_c, d = CL.outil("environnement", **args)
    check(not ok_c and d.get("cause") == cause, "refus %s: cause nommee (%s)" % (cause, d.get("cause")))

# ═══ CRITÈRE 2 — construire, puis réaligner ═══════════════════════════════════════════════════════

ok_c, c1 = CL.outil("environnement", depot="bench/env", sha=E1)
emp1 = c1.get("empreinte") or {}
check(ok_c and c1.get("geste") == "construit" and c1.get("sha") == E1 and c1.get("environnement") == VENV
      and c1.get("variables") == {"BANC_WORK_DIR": os.path.join(REF, "racine")}
      and emp1.get("paquets_lus") == {"numpy": "2.0.2", "pytest": "8.3.3"}
      and emp1.get("interpreteur") == "3.11.9" and emp1.get("condense"),
      "construire: la commande du projet a construit la reference au sha, son empreinte rendue (%s)"
      % {k: c1.get(k) for k in ("cause", "pourquoi", "geste", "environnement")})
check(git("rev-parse", "HEAD", cwd=os.path.join(REF, "source")) == E1
      and "construit :" in c1.get("journal_fin", "") and os.path.isfile(c1.get("journal", "")),
      "construire: la commande est jouee dans une copie du depot a ce sha ; son journal est garde")
etat1 = sv.lire_etat_env(REF)
check(etat1 and etat1["sha"] == E1 and etat1["empreinte"]["paquets"]["numpy"] == "2.0.2"
      and etat1["condense"] == emp1.get("condense") and not os.listdir(WORK),
      "construire: la reference enregistree (sha, empreinte) ; rien dans ~/work")
check(all(os.stat(p).st_mode & 0o005 == 0o005 for p in (os.path.join(BASE, "bench"), REF, VENV, SITE)),
      "construire: l'environnement se lit et se traverse sous le compte des autres (le superviseur)")
d = env_de()
e = (d or {}).get("bench/env", {})
check(e.get("reference", {}).get("sha") == E1 and e.get("ecart", {}).get("aucun") is True
      and e.get("defaut", {}).get("condense") == emp1.get("condense"),
      "describe: la reference construite, l'empreinte de l'environnement par defaut, aucun ecart (%s)" % e)

# un paquet changé à la main : l'écart le nomme
os.rename(os.path.join(SITE, "numpy-2.0.2.dist-info"), os.path.join(SITE, "numpy-1.26.4.dist-info"))
ecrire(os.path.join(SITE, "numpy-1.26.4.dist-info", "METADATA"),
       "Metadata-Version: 2.1\nName: numpy\nVersion: 1.26.4\n")
e = env_de().get("bench/env", {})
check(e.get("ecart", {}).get("aucun") is False and e["ecart"].get("n") == 1
      and e["ecart"].get("paquets") == {"numpy": {"reference": "2.0.2", "lu": "1.26.4"}}
      and e.get("defaut", {}).get("condense") != emp1.get("condense"),
      "ecart: numpy change a la main est un ecart qui nomme le paquet (%s)" % e.get("ecart"))

ok_c, c2 = CL.outil("environnement", depot="bench/env", sha=E1)
check(ok_c and c2.get("geste") == "realigne"
      and c2.get("ecart_avant", {}).get("paquets") == {"numpy": {"reference": "2.0.2", "lu": "1.26.4"}}
      and c2.get("empreinte", {}).get("condense") == emp1.get("condense"),
      "realigner: l'outil rejoue au meme sha, ce qu'il a defait est nomme (%s)" % c2.get("ecart_avant"))
e = env_de().get("bench/env", {})
check(sv.empreinte_python(VENV) == {"interpreteur": "3.11.9", "paquets": {"numpy": "2.0.2", "pytest": "8.3.3"}}
      and e.get("ecart", {}).get("aucun") is True and os.path.isdir(os.path.join(SITE, "numpy-2.0.2.dist-info"))
      and not os.path.exists(os.path.join(SITE, "numpy-1.26.4.dist-info")),
      "realigner: l'environnement est identique a la reference du sha, plus d'ecart (%s)" % e.get("ecart"))

# une commande qui échoue : la référence enregistrée ne change pas
ok_c, d = CL.outil("environnement", depot="bench/env", sha=E_ECHEC)
check(not ok_c and d.get("cause") == "construction_echec" and d.get("code") == 3
      and "le registre ne repond pas" in d.get("journal_fin", "") and sv.lire_etat_env(REF)["sha"] == E1,
      "construire en echec: la cause, le code et la fin du journal ; la reference enregistree reste (%s)"
      % d.get("cause"))
ok_c, c3 = CL.outil("environnement", depot="bench/env", sha=E1)
check(ok_c and c3.get("empreinte", {}).get("condense") == emp1.get("condense"),
      "construire apres un echec: la reference du sha se reconstruit")

# ═══ CRITÈRE 3 — l'essai A/B dans un environnement nommé ══════════════════════════════════════════

AB = os.path.join(BASE, "bench", "env", "ab-numpy1")
avant_photo = photo(REF)
avant_emp = sv.empreinte_python(VENV)
ok_c, a1 = CL.outil("environnement", depot="bench/env", sha=E2, nom="ab-numpy1")
check(ok_c and a1.get("geste") == "construit" and a1.get("environnement") == os.path.join(AB, "racine", "venv")
      and a1.get("variables") == {"BANC_WORK_DIR": os.path.join(AB, "racine")}
      and a1.get("empreinte", {}).get("paquets_lus", {}).get("numpy") == "1.26.4"
      and a1.get("ecart_a_la_reference", {}).get("paquets") == {"numpy": {"reference": "2.0.2", "lu": "1.26.4"}},
      "A/B: un environnement nomme, a part, a un autre sha ; son ecart a la reference le dit (%s)"
      % a1.get("ecart_a_la_reference"))
e = env_de().get("bench/env", {})
check(e.get("nommes", {}).get("ab-numpy1", {}).get("sha") == E2 and e.get("ecart", {}).get("aucun") is True,
      "A/B: describe nomme l'environnement nomme ; la reference n'a toujours aucun ecart")
ab_sp = os.path.join(AB, "racine", "venv", "lib", "python3.11", "site-packages")
ecrire(os.path.join(ab_sp, "scipy-1.14.1.dist-info", "METADATA"), "Name: scipy\nVersion: 1.14.1\n")
ok_c, d = CL.outil("environnement", depot="bench/env", action="etat", nom="ab-numpy1")
ab = d.get("environnements", {}).get("ab-numpy1", {})
check(ok_c and ab.get("ecart_a_sa_construction", {}).get("paquets") == {"scipy": {"reference": None, "lu": "1.14.1"}}
      and ab.get("ecart_a_la_reference", {}).get("n") == 2,
      "A/B: modifie a la main, etat relit son empreinte et dit ses ecarts (%s)" % ab.get("ecart_a_sa_construction"))
ok_c, d = CL.outil("environnement", depot="bench/env", action="supprimer", nom="ab-numpy1")
check(ok_c and d.get("supprime") == AB and not os.path.exists(AB)
      and "ab-numpy1" not in env_de().get("bench/env", {}).get("nommes", {}),
      "A/B: supprime, il n'existe plus et describe ne le nomme plus")
check(photo(REF) == avant_photo and sv.empreinte_python(VENV) == avant_emp,
      "A/B: le construire, le modifier et le supprimer n'ont touche ni les fichiers ni l'empreinte de la reference")

# ═══ CRITÈRE 4 — l'empreinte et l'écart dans /info et dans la description poussée au deck ═════════

INFO = sv.serveur_info(M, hote="127.0.0.1")
INFO.server_address = INFO.socket.getsockname()
threading.Thread(target=INFO.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
URL_INFO = "http://127.0.0.1:%d/info" % INFO.server_address[1]


def info():
    with urllib.request.urlopen(URL_INFO, timeout=10) as r:
        return json.loads(r.read().decode("utf-8"))


i = info()
check(i.get("environnements", {}).get("bench/env", {}).get("ecart", {}).get("aucun") is True
      and i["environnements"]["bench/env"]["reference"]["condense"] == emp1.get("condense"),
      "/info: l'empreinte de la reference et son ecart (aucun)")
shutil.rmtree(os.path.join(SITE, "pytest-8.3.3.dist-info"))
ecrire(os.path.join(SITE, "pytest-7.4.0.dist-info", "METADATA"), "Name: pytest\nVersion: 7.4.0\n")
time.sleep(sv.INFO_CACHE_S + 0.2)
i = info()
check(i.get("environnements", {}).get("bench/env", {}).get("ecart", {}).get("paquets")
      == {"pytest": {"reference": "8.3.3", "lu": "7.4.0"}},
      "/info: un paquet change a la main est un ecart qui le nomme (%s)"
      % i.get("environnements", {}).get("bench/env", {}).get("ecart"))
DECK.corps = []
sv.Superviseur(M).cycle()
pousse = (DECK.corps[0]["description"] if DECK.corps else {}).get("environnements", {})
check(pousse.get("bench/env", {}).get("ecart", {}).get("paquets") == {"pytest": {"reference": "8.3.3", "lu": "7.4.0"}},
      "deck: la description poussee porte l'empreinte et l'ecart")
INFO.shutdown()

# ═══ CRITÈRE 5 — le poids ═════════════════════════════════════════════════════════════════════════

M5 = machine(R)
s5 = sv.Superviseur(M5)
s5.cycle()
lus = M5.empreintes_lues
avant = photo(R, os.path.dirname(SUT), FORGE)
DECK.corps = []
for _ in range(6):
    s5.cycle()
check(lus == 1 and M5.empreintes_lues == lus and len(DECK.corps) == 6
      and photo(R, os.path.dirname(SUT), FORGE) == avant,
      "leger: 6 cycles sans changement ne relisent pas l'empreinte (%d lecture) et n'ecrivent aucun fichier"
      % M5.empreintes_lues)
check(all(c["description"]["environnements"]["bench/env"]["ecart"]["n"] == 1 for c in DECK.corps),
      "leger: chaque cycle porte la derniere empreinte lue")
shutil.rmtree(os.path.join(SITE, "pytest-7.4.0.dist-info"))
ecrire(os.path.join(SITE, "pytest-8.3.3.dist-info", "METADATA"), "Name: pytest\nVersion: 8.3.3\n")
DECK.corps = []
for _ in range(3):
    s5.cycle()
check(M5.empreintes_lues == lus + 1 and DECK.corps[0]["description"]["environnements"]["bench/env"]["ecart"]["aucun"] is True,
      "leger: l'environnement change, l'empreinte est relue une fois, au cycle suivant (%d)" % M5.empreintes_lues)
sv.describe(M5, fraiche=True)
check(M5.empreintes_lues == lus + 2, "leger: /info (fraiche, a son propre rythme) relit l'empreinte")

# ═══ le lecteur `commande` ════════════════════════════════════════════════════════════════════════

decl, pourquoi = sv.valider_declaration(json.dumps({
    "schema": 1, "commande": ["true"], "environnement": "{source}/.venv",
    "empreinte": {"commande": ["sh", "-c", "printf 'NumPy==2.0.2\\n# commentaire\\n\\nmon_paquet @ file:///x\\n'"],
                  "interpreteur": ["sh", "-c", "echo 'Python 3.11.9'"]}}))
lecture = sv.resoudre(decl, sv.env_chemins(os.path.join(TMP, "envs"), "o", "d", "reference"))["lecture"] if decl else {}
os.makedirs(lecture.get("environnement", os.path.join(TMP, "x")), exist_ok=True)
emp = sv.lire_empreinte(lecture) if decl else {}
check(decl and lecture["lecteur"] == "commande"
      and lecture["environnement"] == os.path.join(TMP, "envs", "o", "d", "reference", "source", ".venv")
      and emp == {"interpreteur": "Python 3.11.9", "paquets": {"numpy": "2.0.2", "mon-paquet": "file:///x"}},
      "lecteur commande: les lignes « nom==version » d'une commande du projet, les noms sous leur forme normale (%s %s)"
      % (pourquoi, emp))
for mauvaise in ({"schema": 1, "commande": "make env", "environnement": "{racine}"},
                 {"schema": 1, "commande": ["x"], "environnement": "{racine}/../dehors"},
                 {"schema": 1, "commande": ["x"], "environnement": "{racine}", "empreinte": {"lecteur": "npm"}},
                 {"schema": 2, "commande": ["x"], "environnement": "{racine}"}):
    check(sv.valider_declaration(json.dumps(mauvaise))[0] is None,
          "declaration invalide: refusee — %s" % sv.valider_declaration(json.dumps(mauvaise))[1])

# ═══ sur un Mac (N3) : les environnements sous le home du compte, pour le superviseur et le pont ═══

MAC_HOME = os.path.join(TMP, "Users", "humain")
_mm = sv.Machine("essai", root="", systeme="Darwin", home=MAC_HOME)
_mp = sv.Pont(root="", home=MAC_HOME, systeme="Darwin", home_compte=MAC_HOME)
_menv = os.path.join(MAC_HOME, ".lcars-probe", "environnements")
check(_mm.path(sv.ENVS_DIR) == _menv and os.path.normpath(_mp.chemins.path(sv.ENVS_DIR)) == _menv
      and _mp.dans_envs(os.path.join(_menv, "bench", "env", "reference"))
      and not _mp.dans_envs(os.path.join(R + sv.ENVS_DIR, "bench", "env", "reference")),
      "mac: le superviseur et le pont placent les environnements sous le home du compte (%s)"
      % _mm.path(sv.ENVS_DIR))

CL.fermer()
SRV.fermer()
DECK.srv.shutdown()
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
