#!/usr/bin/env python3
# Le miroir du superviseur lu par les outils de l'agent sous DEUX COMPTES REELS (probe/superviseur/
# superviseur.py : Pont.extraire, le geste de lire_depot cote agent, et Pont.source_env, la copie de
# l'environnement de reference). Sur une probe, le miroir appartient a lcars-probe et le pont tourne
# sous lcars-agent : git refuse un depot d'un autre compte (« dubious ownership »), et par un
# transport local c'est upload-pack qui ouvre le miroir, sans la config donnee au git parent.
#
# LES COMPTES : ce temoin joue sous un compte sans privilege B (celui qui le lance : `ci` dans les
# portes) ; le miroir appartient au compte A, `<B>-miroir`, sous lequel B agit par `sudo -n -u`.
# .gitea/ci/prepare.sh pose A et la regle sudo. Sans eux, le temoin ECHOUE en le disant : il ne se
# saute pas, un vert qui n'aurait rien joue cacherait le defaut qu'il garde.
#
# CE QUI EST EPINGLE :
#   · lire_depot rend le depot au sha demande, tete detachee sur ce sha, depuis un miroir de A : un
#     sha qui n'est que sous refs/probe/ (ce que le superviseur pose), une branche, une mise a jour ;
#   · un sha que le miroir porte sans aucune ref est lu, ou refuse par une cause nommee — jamais un
#     clone vide rendu comme un succes ;
#   · source_env fait de meme ;
#   · chaque fichier du clone appartient a B, aucun n'est un lien dur (le clone reste --no-local) ;
#   · le controle de propriete reste entier pour les depots de ~/work : un clone de A sous ~/work est
#     refuse (« dubious ownership »), par lire_depot comme par source_env ;
#   · aucune config git globale ni systeme n'est lue ni ecrite pour cela.
#
# La ligne INFO dit si le git joue refuse lui-meme un miroir d'un autre compte par upload-pack
# (git 2.39.5 de Debian 12 : oui ; des versions plus recentes ne controlent plus l'upload-pack) : la
# morsure sur la base n'est la meme qu'avec un git qui le refuse.

import importlib.util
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

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(SUT):
    print("FAIL: %s introuvable — sujet manquant" % SUT)
    sys.exit(1)
if os.geteuid() == 0:
    print("FAIL: ce temoin se joue sous un compte sans privilege — root lit le depot de tout compte")
    sys.exit(1)

B = pwd.getpwuid(os.geteuid()).pw_name
A = os.environ.get("LCARS_TEST_COMPTE_MIROIR") or B + "-miroir"


def sous_a(*argv):
    """Une commande jouee sous le compte A — le proprietaire du miroir."""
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
    print("FAIL: le compte %s, proprietaire du miroir, n'est pas joignable par `sudo -n -u %s` depuis %s "
          "(%s) — .gitea/ci/prepare.sh le pose pour `ci` ; ailleurs, LCARS_TEST_COMPTE_MIROIR nomme un "
          "compte que ce compte joue par sudo" % (A, A, B, _pourquoi or "refus"))
    sys.exit(1)

# git sans config globale ni systeme qui ouvrirait le controle de propriete : celle du compte est un
# HOME vierge, que la fin relit (rien n'y est ecrit)
TMP = tempfile.mkdtemp(prefix="pmc-", dir="/tmp" if os.path.isdir("/tmp") else None)
os.chmod(TMP, 0o755)
HOME = os.path.join(TMP, "home")
WORK = os.path.join(HOME, "work")
os.makedirs(WORK)
os.chmod(HOME, 0o755)
os.chmod(WORK, 0o755)
for _k in ("GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
           "GIT_DIR", "GIT_WORK_TREE", "GIT_TEST_ASSUME_DIFFERENT_OWNER"):
    os.environ.pop(_k, None)
os.environ.update(HOME=HOME, XDG_CONFIG_HOME=os.path.join(HOME, ".config"), GIT_CONFIG_NOSYSTEM="1")

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)


def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=temoin", "-c", "user.email=temoin@lcars.local",
                           "-c", "init.defaultBranch=main"] + list(args), cwd=cwd, check=True,
                          capture_output=True, text=True).stdout.strip()


def git_rc(*args):
    p = subprocess.run(["git"] + list(args), capture_output=True, text=True, check=False)
    return p.returncode, (p.stdout + p.stderr).strip()


# ─── le miroir : fait par B, puis copie par A — chaque fichier est a A ──────────────────────────────

SEME = os.path.join(TMP, "seme")
git("init", "-q", SEME)
git("commit", "-q", "--allow-empty", "-m", "un", cwd=SEME)
C1 = git("rev-parse", "HEAD", cwd=SEME)
git("commit", "-q", "--allow-empty", "-m", "deux", cwd=SEME)
C2 = git("rev-parse", "HEAD", cwd=SEME)
git("commit", "-q", "--allow-empty", "-m", "trois", cwd=SEME)
C3 = git("rev-parse", "HEAD", cwd=SEME)
git("commit", "-q", "--allow-empty", "-m", "quatre", cwd=SEME)
C4 = git("rev-parse", "HEAD", cwd=SEME)

FAIT = os.path.join(TMP, "fait.git")
git("init", "-q", "--bare", FAIT)
# ce que le superviseur pose : une branche sous refs/heads/, un sha lu sous refs/probe/<sha>, et un
# sha que le miroir porte sans aucune ref (le raccourci `cat-file -e` du serveur n'en pose pas)
git("-C", FAIT, "fetch", "-q", SEME, "%s:refs/heads/main" % C1, "%s:refs/probe/%s" % (C3, C3),
    "%s:refs/temoin/c4" % C4)
git("-C", FAIT, "update-ref", "-d", "refs/temoin/c4")
git("-C", FAIT, "cat-file", "-e", C4)
for _d, _sous, _fichiers in os.walk(FAIT):
    for _n in _sous:
        os.chmod(os.path.join(_d, _n), 0o755)
    for _n in _fichiers:
        os.chmod(os.path.join(_d, _n), 0o644)

MIROIRS = os.path.join(TMP, "miroirs")
os.makedirs(MIROIRS)
os.chmod(MIROIRS, 0o777)
MIROIR_APP = os.path.join(MIROIRS, "app.git")
_p = sous_a("cp", "-R", FAIT, MIROIR_APP)
check(_p.returncode == 0 and os.stat(MIROIR_APP).st_uid == _uid_a,
      "decor: le miroir appartient a %s, le temoin tourne sous %s (%s)" % (A, B, _p.stderr.strip()))
_rc, _out = git_rc("ls-remote", MIROIR_APP)
print("INFO: git %s, un miroir de %s lu sous %s sans exception : %s"
      % (git_rc("version")[1].split()[-1], A, B,
         "refuse (dubious ownership)" if "dubious ownership" in _out else "rc=%d" % _rc))

PONT = sv.Pont(root=os.path.join(TMP, "racine"), home=HOME, attente_s=0)


def lire(dossier, sha, branche=None):
    """Pont.extraire, comme le pont le joue apres la reponse du serveur → (ok, quoi)."""
    pont = {"nom": "app", "miroir": MIROIR_APP, "sha": sha}
    if branche:
        pont.update(branche=branche)
    r = PONT.extraire({"dossier": dossier}, pont, {"depot": "bench/app"})
    return not r["isError"], json.loads(r["content"][0]["text"])


def tete(dest):
    rc_sym, _ = git_rc("-C", dest, "symbolic-ref", "-q", "HEAD")
    return git_rc("-C", dest, "rev-parse", "HEAD")[1], rc_sym != 0


def a_b_sans_lien(dest):
    """Chaque fichier appartient a B, et aucun n'a d'autre nom (un lien dur vers le miroir)."""
    mauvais = []
    for d, sous, fichiers in os.walk(dest):
        for n in sous + fichiers:
            st = os.lstat(os.path.join(d, n))
            if st.st_uid != os.geteuid() or (n in fichiers and st.st_nlink != 1):
                mauvais.append(os.path.join(d, n))
    return mauvais


# ─── lire_depot ──────────────────────────────────────────────────────────────────────────────────

ok_l, d = lire("app", C3)
t, detachee = tete(os.path.join(WORK, "app"))
check(ok_l and d.get("geste") == "clone" and d.get("sha") == C3 and t == C3 and detachee,
      "lire_depot: un sha sous refs/probe/ d'un miroir de %s, clone sous %s, tete detachee sur ce sha (%s)"
      % (A, B, d))
check(ok_l and a_b_sans_lien(os.path.join(WORK, "app")) == [],
      "lire_depot: chaque fichier du clone est a %s, aucun lien dur vers le miroir" % B)

ok_l, d = lire("app", C2)
t, detachee = tete(os.path.join(WORK, "app"))
check(ok_l and d.get("geste") == "mise_a_jour" and d.get("sha") == C2 and t == C2 and detachee,
      "lire_depot: la mise a jour du clone vers un autre sha du miroir de %s (%s)" % (A, d))

ok_l, d = lire("app-main", C1, branche="main")
t, detachee = tete(os.path.join(WORK, "app-main"))
check(ok_l and d.get("sha") == C1 and t == C1 and detachee
      and git_rc("-C", os.path.join(WORK, "app-main"), "rev-parse", "origin/main")[1] == C1,
      "lire_depot: une branche du miroir de %s, origin/main et la tete sur son sha (%s)" % (A, d))

ok_l, d = lire("app-c4", C4)
t, detachee = tete(os.path.join(WORK, "app-c4"))
check((ok_l and d.get("sha") == C4 and t == C4 and detachee)
      or (not ok_l and d.get("cause") in ("clone_echec", "fetch_echec", "checkout_refuse", "sha_divergent")),
      "lire_depot: un sha sous aucune ref du miroir est lu, ou refuse par sa cause — jamais un clone "
      "vide rendu comme un succes (%s)" % d)
print("INFO: un sha sous aucune ref du miroir : %s" % ("lu" if ok_l else "refuse (%s)" % d.get("cause")))

# ─── l'environnement de reference ──────────────────────────────────────────────────────────────────

ENV = os.path.join(TMP, "envs", "bench", "app", "ref")
os.makedirs(os.path.dirname(ENV))
r_env = PONT.source_env(MIROIR_APP, ENV, C3, None)
t, detachee = tete(ENV)
check(r_env == (None, None) and t == C3 and detachee and a_b_sans_lien(ENV) == [],
      "source_env: un sha du miroir de %s, la copie a %s, tete detachee sur ce sha (%s)" % (A, B, r_env))
r_env = PONT.source_env(MIROIR_APP, ENV, C1, "main")
t, detachee = tete(ENV)
check(r_env == (None, None) and t == C1 and detachee,
      "source_env: une branche du miroir de %s, dans la copie existante (%s)" % (A, r_env))

# ─── le controle de propriete reste entier pour ~/work ─────────────────────────────────────────────

AUTRUI = os.path.join(WORK, "autrui")
os.makedirs(AUTRUI)
os.chmod(AUTRUI, 0o777)
_p = sous_a("cp", "-R", os.path.join(WORK, "app-main"), os.path.join(AUTRUI, "app"))
check(_p.returncode == 0 and os.stat(os.path.join(AUTRUI, "app")).st_uid == _uid_a,
      "decor: un clone de %s sous ~/work (%s)" % (A, _p.stderr.strip()))
ok_l, d = lire("autrui/app", C2)
ETRANGER = os.path.realpath(os.path.join(AUTRUI, "app"))
check(not ok_l and d.get("cause") == "fetch_echec" and "dubious ownership" in d.get("pourquoi", "")
      and ETRANGER in d.get("pourquoi", ""),
      "lire_depot: un clone de %s sous ~/work est refuse par git (dubious ownership) — l'exception ne "
      "vaut que pour le miroir (%s)" % (A, d))
r_env = PONT.source_env(MIROIR_APP, os.path.join(AUTRUI, "app"), C2, None)
check(r_env[0] == "fetch_echec" and "dubious ownership" in (r_env[1] or "") and ETRANGER in (r_env[1] or ""),
      "source_env: une copie de %s est refusee par git (dubious ownership) (%s)" % (A, r_env))

check(not os.path.exists(os.path.join(HOME, ".gitconfig"))
      and not os.path.exists(os.path.join(HOME, ".config", "git")),
      "config: ni ~/.gitconfig ni ~/.config/git — rien n'est pose dans la config globale de %s" % B)

sous_a("rm", "-rf", MIROIR_APP, os.path.join(AUTRUI, "app"))
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
