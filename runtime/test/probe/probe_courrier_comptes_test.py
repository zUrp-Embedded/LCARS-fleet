#!/usr/bin/env python3
# Le courrier d'une probe Linux sous DEUX COMPTES REELS (probe/superviseur/superviseur.py : le veilleur
# `courrier`, et `_courrier` dans describe). Sur une probe posee, le superviseur tourne sous
# lcars-probe, l'agent sous lcars-agent, et la boite Syncthing appartient a l'agent : le superviseur ne
# la lit pas, et n'ecrit pas le turn.flag de l'agent. Le veilleur est donc un process de l'agent, et le
# superviseur ne lit que l'etat que l'agent ecrit. Le Syncthing de la probe tourne lui aussi sous le
# compte de l'agent (probe/bin/probe_syncthing.py) : il ecrit son appareil, le superviseur range les
# pairs que le deck lui donne, chacun dans un fichier que l'autre lit.
#
# LES COMPTES : ce temoin joue sous un compte sans privilege B (celui qui le lance : `ci` dans les
# portes), le compte de l'agent ; le superviseur est le compte A, `<B>-miroir`, sous lequel B agit par
# `sudo -n -u` (.gitea/ci/prepare.sh pose A et la regle sudo, pour probe_miroir_comptes_test.py). Sans
# eux, le temoin ECHOUE en le disant : il ne se saute pas.
#
# CE QUI EST EPINGLE :
#   · la boite de B (0700) ne se lit pas sous A, et son HOME (0700) ne s'ecrit pas sous A : le
#     superviseur ne saurait ni surveiller ni reveiller lui-meme ;
#   · sous B, un passage du veilleur reveille l'agent, sans declaration : la boite est a son chemin
#     fixe, ~/boite_a_agents du compte de l'agent ; le jeton dans son turn.flag, remis par le vrai
#     wake_hook.sh ;
#   · sous A, `describe` (ce que /info sert) dit la boite surveillee et l'etat du veilleur, lus dans
#     les fichiers que B a ecrits ;
#   · Syncthing : l'appareil et la sante que B ecrit (appareil.json, sante.json, 0644) se lisent sous
#     A, qui les met dans sa description ; les pairs que A range (pairs.json, 0644) se lisent sous B,
#     qui les applique.

import json
import os
import pwd
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
WAKE = os.path.join(REPO, "runtime", "priv", "spawner", "wake_hook.sh")

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, WAKE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)
if os.geteuid() == 0:
    print("FAIL: ce temoin se joue sous un compte sans privilege — root lit la boite de tout compte")
    sys.exit(1)

B = pwd.getpwuid(os.geteuid()).pw_name
A = os.environ.get("LCARS_TEST_COMPTE_MIROIR") or B + "-miroir"


def sous_a(*argv):
    """Une commande jouee sous le compte A — le superviseur."""
    return subprocess.run(["sudo", "-n", "-u", A, "--"] + list(argv), cwd="/", stdin=subprocess.DEVNULL,
                          capture_output=True, text=True, check=False)


try:
    _uid_a = pwd.getpwnam(A).pw_uid
    _p = sous_a("id", "-u")
    _joignable = _p.returncode == 0 and _p.stdout.strip() == str(_uid_a)
    _pourquoi = (_p.stdout + _p.stderr).strip()
except KeyError:
    _uid_a, _joignable, _pourquoi = None, False, "le compte n'existe pas"
except OSError as _exc:
    _uid_a, _joignable, _pourquoi = None, False, "sudo : %s" % (_exc.strerror or _exc)
if not _joignable:
    print("FAIL: le compte %s, celui du superviseur, n'est pas joignable par `sudo -n -u %s` depuis %s "
          "(%s) — .gitea/ci/prepare.sh le pose pour `ci` ; ailleurs, LCARS_TEST_COMPTE_MIROIR nomme un "
          "compte que ce compte joue par sudo" % (A, A, B, _pourquoi or "refus"))
    sys.exit(1)

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT", "LCARS_PROBE_NOM"):
    os.environ.pop(_k, None)

TMP = tempfile.mkdtemp(prefix="pcc-", dir="/tmp" if os.path.isdir("/tmp") else None)
os.chmod(TMP, 0o755)
# l'etat du superviseur : son repertoire du courrier, que la pose cree (2770 lcars-probe:lcars-agent) ;
# ici a B, que A traverse — ce que A lit, ce sont les fichiers que B y ecrit
R = os.path.join(TMP, "r")
ETAT = R + "/var/lib/lcars-probe/courrier"
os.makedirs(ETAT)
for _d in (R, R + "/var", R + "/var/lib", R + "/var/lib/lcars-probe", ETAT):
    os.chmod(_d, 0o755)
# l'echange avec Syncthing (2770 lcars-probe:lcars-agent sur une probe) : ici ouvert aux deux comptes,
# que le temoin ne peut pas mettre dans un meme groupe — ce qui est epingle, ce sont les modes des
# fichiers que chacun y ecrit
ECHANGE = R + "/var/lib/lcars-probe/syncthing"
os.makedirs(ECHANGE)
os.chmod(ECHANGE, 0o777)
# le home de l'agent, et sa boite a son chemin fixe : au seul compte de B, comme un home et ce que
# Syncthing y tient
os.makedirs(R + "/home")
os.chmod(R + "/home", 0o755)
HOME = R + "/home/lcars-agent"
os.makedirs(HOME)
os.chmod(HOME, 0o700)
BOITE = os.path.join(HOME, "boite_a_agents")
DOSSIER = os.path.join(BOITE, "courrier", "essai")
os.makedirs(DOSSIER)
FLAG = os.path.join(HOME, "turn.flag")
# le superviseur sous A : une copie du programme, lisible de A (le checkout du temoin ne l'est pas
# forcement)
SV_A = os.path.join(TMP, "sv", "probe", "superviseur", "superviseur.py")
os.makedirs(os.path.dirname(SV_A))
shutil.copy(SUT, SV_A)
for _d in (os.path.join(TMP, "sv"), os.path.join(TMP, "sv", "probe"), os.path.dirname(SV_A)):
    os.chmod(_d, 0o755)
os.chmod(SV_A, 0o644)

ENV_B = dict(os.environ, LCARS_PROBE_ROOT=R, LCARS_PROBE_NOM="essai", LANG="C.UTF-8")


def sous_b(*args):
    return subprocess.run([sys.executable, "-I", "-B", SUT, "courrier"] + list(args), env=ENV_B,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)


def describe_a():
    p = sous_a("env", "LANG=C.UTF-8", "LCARS_PROBE_ROOT=" + R, "python3", "-I", "-B", SV_A, "describe", "essai")
    try:
        return json.loads(p.stdout).get("courrier"), p.stderr
    except ValueError:
        return None, p.stdout + p.stderr


try:
    # ce que le superviseur ne peut pas faire lui-meme
    p = sous_a("ls", BOITE)
    check(p.returncode != 0, "comptes: la boite de l'agent ne se lit pas sous le compte du superviseur (%s)"
          % p.stderr.strip())
    p = sous_a("touch", FLAG)
    check(p.returncode != 0 and not os.path.exists(FLAG),
          "comptes: le turn.flag de l'agent ne s'ecrit pas sous le compte du superviseur")

    # le veilleur, sous le compte de l'agent, lit la boite a son chemin fixe : sans declaration
    with open(os.path.join(DOSSIER, "20261201T080000Z-als-app.md"), "w") as fh:
        fh.write("# deja la\n")
    p = sous_b("passe", "essai", FLAG)
    check(json.loads(p.stdout or "{}").get("passe") == "base",
          "comptes: le veilleur lit la boite fixe sous le compte de l'agent, sans declaration (%s)"
          % (p.stdout.strip() or p.stderr.strip()))
    with open(os.path.join(DOSSIER, "20261209T101500Z-als-app.md"), "w") as fh:
        fh.write("# un courrier\n")
    p = sous_b("passe", "essai", FLAG)
    check(json.loads(p.stdout or "{}").get("passe") == "reveil",
          "comptes: le veilleur, sous le compte de l'agent, lit la boite et ecrit le jeton (%s)" % p.stderr)
    w = subprocess.run(["bash", WAKE, "file-changed", FLAG], stdin=subprocess.DEVNULL, capture_output=True,
                       text=True, check=False)
    check(w.returncode == 2 and ": info : courrier" in w.stderr and "20261209T101500Z-als-app.md" in w.stderr
          and "20261201T080000Z-als-app.md" not in w.stderr,
          "comptes: le reveil atteint l'agent par le vrai wake_hook.sh, pour le seul courrier arrive (%r)"
          % w.stderr)
    sous_b("passe", "essai", FLAG)
    modes = {n: oct(os.stat(os.path.join(ETAT, n)).st_mode & 0o777) for n in ("etat.json",)}
    check(all(v == "0o644" for v in modes.values()),
          "comptes: l'etat, ecrit par l'agent, est lisible d'un autre compte (%s)" % modes)
    c, err = describe_a()
    check(c is not None and c["surveille"] is True and c["boite"] == BOITE[len(R):]
          and c["dossier"] == DOSSIER[len(R):] and c.get("signales") == 2 and c.get("en_attente") == 0,
          "comptes: sous le compte du superviseur, describe dit la boite surveillee et l'etat du veilleur (%s)"
          % (c or err))

    # Syncthing : l'appareil ecrit sous B, lu sous A ; les pairs ranges sous A, lus sous B
    ST = os.path.join(REPO, "probe", "bin", "probe_syncthing.py")
    MOI = "DYSOMAJ-DWUW2BY-DZML4BY-AUDPBVS-XR7Q3TY-CUC6JHZ-WXCWL6V-7S2JSA3"
    PAIR = "MFZWI3D-BONSGYC-YLTMRWG-C43ENR5-QXGZDMM-FZWI3DP-BONSGYY-LTMRWAD"
    subprocess.run([sys.executable, "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); "
                    "import probe_syncthing as s; s.ecrire_json(sys.argv[2], {'appareil': sys.argv[3], "
                    "'boite': sys.argv[4], 'dossier': None, 'pairs': [], 'version': 'v2.1.7'})",
                    os.path.dirname(ST), ECHANGE + "/appareil.json", MOI, BOITE], check=True)
    # la sante, ecrite par le `tenir` sous B (`noter`, le chemin de chaque mesure)
    subprocess.run([sys.executable, "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); "
                    "import probe_syncthing as s; t = s.Teneur('essai', sys.argv[3], sys.argv[3], sys.argv[2]); "
                    "t.noter('sain', None, {'pairs': {'connectes': 1, 'configures': 1}}, 1)",
                    os.path.dirname(ST), ECHANGE, TMP], check=True)
    p = sous_a("env", "LANG=C.UTF-8", "LCARS_PROBE_ROOT=" + R, "python3", "-I", "-B", SV_A, "describe", "essai")
    d = json.loads(p.stdout or "{}").get("syncthing") if p.returncode == 0 else None
    check(isinstance(d, dict) and d.get("appareil") == MOI,
          "comptes: l'appareil que le Syncthing de l'agent ecrit se lit sous le compte du superviseur (%s)"
          % (d or p.stderr.strip()))
    check(oct(os.stat(ECHANGE + "/sante.json").st_mode & 0o777) == "0o644" and isinstance(d, dict)
          and (d.get("sante") or {}).get("etat") == "sain"
          and d["sante"].get("pairs") == {"connectes": 1, "configures": 1},
          "comptes: la sante que le `tenir` ecrit (0644) se lit sous le compte du superviseur, dans sa "
          "description (%s)" % ((d or {}).get("sante") or p.stderr.strip()))
    p = sous_a("env", "LCARS_PROBE_ROOT=" + R, "python3", "-I", "-B", "-c",
               "import importlib.util, sys; sp = importlib.util.spec_from_file_location('sv', sys.argv[1]); "
               "sv = importlib.util.module_from_spec(sp); sp.loader.exec_module(sv); "
               "print(sv.syncthing_recu(sv.Machine('essai'), {'dossier': 'dossier-de-la-fleet', "
               "'pairs': [{'nom': 'probe-b', 'appareil': sys.argv[2]}]}))", SV_A, PAIR)
    mode = oct(os.stat(ECHANGE + "/pairs.json").st_mode & 0o777) if os.path.exists(ECHANGE + "/pairs.json") else None
    lu = subprocess.run([sys.executable, "-I", "-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); "
                         "import probe_syncthing as s; print(s.lire_pairs(sys.argv[2]))",
                         os.path.dirname(ST), ECHANGE + "/pairs.json"], capture_output=True, text=True)
    check(p.stdout.strip().splitlines()[-1:] == ["change"] and mode == "0o644"
          and lu.stdout.strip() == str(("dossier-de-la-fleet", {"probe-b": PAIR})),
          "comptes: les pairs que le superviseur range (0644) se lisent sous le compte de l'agent (%s %s %s)"
          % (p.stdout.strip() or p.stderr.strip(), mode, lu.stdout.strip() or lu.stderr.strip()))
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("OK" if ok else "ECHEC")
sys.exit(0 if ok else 1)
