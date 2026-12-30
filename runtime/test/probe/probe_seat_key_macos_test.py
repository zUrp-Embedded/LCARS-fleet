#!/usr/bin/env python3
# Le geste du terminal cote probe SUR UN MAC (`probe/bin/probe_seat_key.py --macos`) : la cle du siege
# posee dans l'`authorized_keys` du compte de l'humain, ou l'agent tourne, derriere une commande forcee
# qui n'attache que le tmux de l'agent — puis ESSAYEE contre un vrai sshd.
#
# CE QUI EST EPINGLE :
#   · la pose se joue sans root, au compte ; elle ecrit dans `<home du compte>/.ssh/authorized_keys`
#     (et nulle part ailleurs : ni sous l'ancien HOME de l'agent, ni sous LCARS_PROBE_AGENT_HOME, que
#     la branche Linux lit) UNE ligne marquee `lcars-seat-key`, aux options de l'entree Linux, dont la
#     commande forcee est `exec <tmux de brew> -u -S <home>/.lcars/run/tmux.sock attach-session -t
#     '=lcars-agent'` — la socket que le lanceur ouvre sous le HOME de l'agent, celui du compte ;
#     `~/.ssh` 0700, le fichier 0600 ;
#   · les lignes non marquees restent a l'octet ; rejouee, la pose ne change rien (memes octets, meme
#     inode, meme mtime) ; une autre cle du siege remplace la ligne marquee a sa place, et une entree
#     a la cible sans apostrophes y est remplacee de meme ;
#   · jouee par zsh, le shell d'un compte macOS, comme par bash et sh, la commande forcee passe a tmux
#     la cible litterale `=lcars-agent`. zsh developpe un mot nu `=nom` en chemin de commande (son
#     option EQUALS) : la ou il n'est pas installe, aucun mot de la commande ne commence par un `=` nu ;
#   · un home ou un tmux refuse (relatif, absent, non executable, un caractere qui fermerait l'option)
#     ne touche a rien ; l'usage est garde ;
#   · CONTRE UN VRAI sshd, avec la cle : `ssh … id` ne joue pas sa commande ; `ssh -tt` arrive sur le
#     pane de l'agent PAR LE tmux NOMME (une doublure de brew, hors du PATH de sshd, qui note son argv
#     puis passe la main au vrai), `Ctrl-b d` detache, et la session de l'agent vit encore.
#
# Ce qu'un vrai Mac fait de plus (sa Session a distance, son sshd, le tmux de brew) est la preuve de
# l'architecte sur un banc, § 18 de probe/protocole.md. Le sshd tourne sans privilege, sous le compte du
# test, sur la loopback ; `.gitea/ci/prepare.sh` pose `openssh-server`. Sans lui ce temoin ECHOUE.

import fcntl
import json
import os
import pty
import re
import select
import shlex
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time

HERE = os.path.dirname(os.path.abspath(__file__))
GESTE = os.path.join(HERE, "..", "..", "..", "probe", "bin", "probe_seat_key.py")
SSHD = "/usr/sbin/sshd"

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(GESTE):
    print("FAIL: %s introuvable — sujet manquant" % GESTE)
    sys.exit(1)
VRAI_TMUX = shutil.which("tmux")
if not VRAI_TMUX:
    print("FAIL: tmux absent — l'attache n'est PAS essayee")
    sys.exit(1)

TMP = tempfile.mkdtemp(prefix="probe-seat-key-macos-", dir="/tmp")
HUMAIN = os.path.join(TMP, "Users", "humain")
# le HOME de l'agent est celui du compte (décision du capitaine, 2026-11-29) : la socket du lanceur est
# sous lui ; l'ancien HOME, d'avant la reprise, ne doit rien recevoir
AGENT = HUMAIN
ANCIEN = os.path.join(HUMAIN, ".lcars-agent")
os.makedirs(os.path.join(AGENT, ".lcars", "run"))
os.makedirs(ANCIEN)
SOCK = os.path.join(AGENT, ".lcars", "run", "tmux.sock")
AK = os.path.join(HUMAIN, ".ssh", "authorized_keys")
LEURRE = os.path.join(TMP, "leurre-agent-home")
os.makedirs(LEURRE)
ENROLL = os.path.join(TMP, "enrollment.json")
# le tmux de brew : une doublure hors de tout PATH, qui note son argv puis passe la main au vrai
BREW_TMUX = os.path.join(TMP, "brew", "bin", "tmux")
TMUX_LOG = os.path.join(TMP, "tmux-brew.log")
os.makedirs(os.path.dirname(BREW_TMUX))
with open(BREW_TMUX, "w") as fh:
    fh.write('#!/bin/sh\necho "$@" >> %s\nexec %s "$@"\n' % (TMUX_LOG, VRAI_TMUX))
os.chmod(BREW_TMUX, 0o755)
# une doublure de tmux qui note l'argv recu, un mot par ligne, et n'attache rien
TMUX_ARGV = os.path.join(TMP, "argv", "tmux")
ARGV_LOG = os.path.join(TMP, "argv.log")
os.makedirs(os.path.dirname(TMUX_ARGV))
with open(TMUX_ARGV, "w") as fh:
    fh.write('#!/bin/sh\nprintf "%%s\\n" "$@" > %s\n' % ARGV_LOG)
os.chmod(TMUX_ARGV, 0o755)


def keygen(name):
    path = os.path.join(TMP, name)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "lcars-seat:zoe@siege",
                    "-f", path], check=True, stdin=subprocess.DEVNULL)
    with open(path + ".pub") as fh:
        return path, fh.read().strip()


def enrollment(seat):
    record = {"deck": "http://siege:20999", "fleet": "zoe", "name": "macbench", "token": "t"}
    if seat is not None:
        record["seat_key"] = seat
    with open(ENROLL, "w") as fh:
        json.dump(record, fh)


def geste(home=HUMAIN, tmux=BREW_TMUX, argv=None):
    # LCARS_PROBE_AGENT_HOME, que la branche Linux lit, est pose sur un leurre : --macos ne le lit pas
    env = dict(os.environ, LCARS_PROBE_AGENT_HOME=LEURRE)
    argv = ["--macos", home, tmux, "--enrollment", ENROLL] if argv is None else argv
    p = subprocess.run([sys.executable, GESTE] + argv, capture_output=True, text=True, env=env,
                       timeout=30)
    return p.returncode, p.stdout + p.stderr


def lire(path):
    with open(path, "rb") as fh:
        return fh.read()


def commande_forcee(ligne):
    """La commande que sshd tire de l'option `command="…"` : `\\"` y vaut un guillemet."""
    m = re.search(r'(?:^|,)command="((?:[^"\\]|\\.)*)"', ligne)
    return m.group(1).replace('\\"', '"') if m else ""


def argv_recu(shell, commande):
    """L'argv que tmux recoit quand `shell -c` joue la commande, comme sshd la passe au shell du compte ;
    None s'il n'est pas lance. `tmux` est la doublure TMUX_ARGV, qui note son argv, un mot par ligne."""
    if os.path.exists(ARGV_LOG):
        os.unlink(ARGV_LOG)
    # ZDOTDIR vide : le .zshenv de qui joue le test ne change pas les options de zsh
    env = dict(os.environ, ZDOTDIR=os.path.dirname(TMUX_ARGV))
    env["PATH"] = os.path.dirname(TMUX_ARGV) + ":" + env.get("PATH", "/usr/bin:/bin")
    p = subprocess.run([shell, "-c", commande], capture_output=True, text=True, env=env, timeout=30,
                       stdin=subprocess.DEVNULL)
    if not os.path.exists(ARGV_LOG):
        return None, p.stderr
    with open(ARGV_LOG) as fh:
        return fh.read().splitlines(), p.stderr


def arbre(d):
    return sorted(os.path.relpath(os.path.join(r, f), d) for r, _ds, fs in os.walk(d) for f in fs)


KEY, PUB = keygen("siege")
KEY2, PUB2 = keygen("siege2")
COMMANDE = 'command="exec %s -u -S %s attach-session -t \'=lcars-agent\'"' % (BREW_TMUX, SOCK)

# ─── LA POSE, SANS ROOT, DANS L'authorized_keys DU COMPTE ─────────────────────────────────────────
os.makedirs(os.path.dirname(AK), mode=0o700)
AUTRES = (b"# les cles de l'humain du Mac\n"
          b"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherOtherOtherOtherOtherOtherOtherOth humain@portable\n"
          b'from="10.0.0.0/8" ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQ   humain@vieux  \n'
          b'command="/usr/bin/true",no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBackupBackupBackup sauvegarde')
with open(AK, "wb") as fh:
    fh.write(AUTRES)
enrollment(PUB)
rc, out = geste()
check(rc == 0 and "posée" in out, "pose: sortie 0 sans root, la cle est posee (%s %r)" % (rc, out))
contenu = lire(AK)
lignes = contenu.decode().splitlines()
nos = [x for x in lignes if x.split()[-1:] == ["lcars-seat-key"]]
check(len(nos) == 1, "pose: une seule ligne marquee lcars-seat-key (%d)" % len(nos))
ligne = nos[0] if nos else ""
opts = ligne.split(" ")[0]
check(all(o in opts.split(",") for o in ("restrict", "no-port-forwarding", "no-agent-forwarding",
                                         "no-X11-forwarding", "no-user-rc", "pty")),
      "pose: les options de l'entree Linux — redirections, agent, X11, rc interdits, le seul pty (%s)"
      % opts)
check(COMMANDE in ligne,
      "pose: la commande forcee attache la session lcars-agent par le tmux de brew, chemin complet, sur "
      "la socket sous le HOME de l'agent (%r)" % ligne)
check(PUB.split()[1] in ligne and "lcars-seat:zoe@siege" not in ligne,
      "pose: la cle est celle du siege, sous la marque et pas sous son commentaire")
check(contenu.startswith(AUTRES + b"\n") and contenu.count(b"\n") == AUTRES.count(b"\n") + 2,
      "pose: les lignes de l'humain restent a l'octet (blancs compris), la ligne nouvelle vient apres")
check(stat.S_IMODE(os.stat(AK).st_mode) == 0o600, "pose: le fichier est en 0600")
check(arbre(LEURRE) == [] and arbre(ANCIEN) == [],
      "pose: rien sous LCARS_PROBE_AGENT_HOME ni sous l'ancien HOME de l'agent — le compte seul "
      "(%r)" % arbre(LEURRE))

# ~/.ssh absent : cree 0700.
shutil.rmtree(os.path.dirname(AK))
rc, out = geste()
check(rc == 0 and stat.S_IMODE(os.stat(os.path.dirname(AK)).st_mode) == 0o700,
      "pose: ~/.ssh absent est cree en 0700 (%s)" % rc)

# ─── REJOUEE, ELLE NE CHANGE RIEN ─────────────────────────────────────────────────────────────────
with open(AK, "wb") as fh:
    fh.write(AUTRES + b"\n" + ligne.encode() + b"\n")
avant, st = lire(AK), os.stat(AK)
time.sleep(0.05)
rc, out = geste()
st2 = os.stat(AK)
check(rc == 0 and "déjà posée" in out, "seconde pose: sortie 0, « deja posee » (%s %r)" % (rc, out))
check(lire(AK) == avant and st2.st_ino == st.st_ino and st2.st_mtime_ns == st.st_mtime_ns,
      "seconde pose: memes octets, meme inode, meme mtime — rien n'est reecrit")

# ─── LA CIBLE QUE tmux RECOIT, PAR LE SHELL DU COMPTE ─────────────────────────────────────────────
# la meme pose, dans un autre home, avec la doublure qui note son argv pour tmux de brew
HUMAIN2 = os.path.join(TMP, "Users", "humain2")
os.makedirs(HUMAIN2)
rc, out = geste(HUMAIN2, TMUX_ARGV)
check(rc == 0, "pose de la commande jouee par les shells (%s %r)" % (rc, out))
commande = commande_forcee(lire(os.path.join(HUMAIN2, ".ssh", "authorized_keys")).decode())
ZSH = shutil.which("zsh")
for shell in ("bash", "sh") + ((ZSH,) if ZSH else ()):
    argv, err = argv_recu(shell, commande)
    check(argv == ["-u", "-S", os.path.join(HUMAIN2, ".lcars", "run", "tmux.sock"), "attach-session",
                   "-t", "=lcars-agent"],
          "%s -c : tmux recoit la cible litterale =lcars-agent (%r %r)" % (shell, argv, err))
if not ZSH:
    # shlex, posix=False : les mots avec leurs apostrophes, tels que le shell les lit avant de les oter
    bruts = shlex.split(commande, posix=False)
    check("=lcars-agent" in shlex.split(commande) and not [m for m in bruts if m.startswith("=")],
          "zsh absent : la cible est protegee de son developpement =mot, aucun mot ne commence par un "
          "= nu (%r)" % bruts)

# ─── UNE ENTREE DE L'ANCIEN SCRIPT (LA CIBLE SANS APOSTROPHES) EST REMPLACEE A SA PLACE ───────────
TETE = AUTRES + b"\n"
QUEUE = b"# apres la notre\nssh-ed25519 AAAAqueue   queue@poste  \n"
ANCIENNE = ('restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty,'
            'command="exec %s -u -S %s attach-session -t =lcars-agent" ssh-ed25519 %s lcars-seat-key\n'
            % (BREW_TMUX, SOCK, PUB.split()[1])).encode()
NOUVELLE = ANCIENNE.replace(b" -t =lcars-agent\"", b" -t '=lcars-agent'\"")
with open(AK, "wb") as fh:
    fh.write(TETE + ANCIENNE + QUEUE)
rc, out = geste()
apres = lire(AK)
check(rc == 0 and NOUVELLE != ANCIENNE and apres == TETE + NOUVELLE + QUEUE,
      "ancienne entree: remplacee a sa place, seule la cible change (restrictions et cle les memes), les "
      "autres lignes a l'octet (%s %r)" % (rc, apres))
st = os.stat(AK)
rc, out = geste()
st2 = os.stat(AK)
check(rc == 0 and lire(AK) == apres and (st2.st_ino, st2.st_mtime_ns) == (st.st_ino, st.st_mtime_ns),
      "ancienne entree: remplacee, la pose rejouee laisse le fichier tel quel (%s %r)" % (rc, out))

# ─── UNE AUTRE CLE DU SIEGE REMPLACE LA LIGNE MARQUEE, A SA PLACE ─────────────────────────────────
with open(AK, "wb") as fh:
    fh.write(b"# tete\n" + ligne.encode() + b"\n" + b"ssh-ed25519 AAAAqueue queue@poste\n")
enrollment(PUB2)
rc, out = geste()
apres = lire(AK).decode().splitlines()
check(rc == 0 and len(apres) == 3 and apres[0] == "# tete" and apres[2] == "ssh-ed25519 AAAAqueue queue@poste"
      and PUB2.split()[1] in apres[1] and COMMANDE in apres[1] and PUB.split()[1] not in "\n".join(apres),
      "nouvelle cle: la ligne marquee est remplacee a sa place, les autres intactes (%r)" % apres)

# ─── UN HOME OU UN TMUX REFUSE NE TOUCHE A RIEN ───────────────────────────────────────────────────
fige = lire(AK)
PAS_X = os.path.join(TMP, "brew", "bin", "tmux-pas-executable")
with open(PAS_X, "w") as fh:
    fh.write("#!/bin/sh\n")
os.chmod(PAS_X, 0o644)
GUILLEMET = os.path.join(TMP, 'brew"x')
os.makedirs(GUILLEMET)
for home, tmux, quoi in ((HUMAIN, "tmux", "un tmux sans chemin (celui du PATH)"),
                         (HUMAIN, os.path.join(TMP, "brew", "bin", "absent"), "un tmux absent"),
                         (HUMAIN, PAS_X, "un tmux non executable"),
                         (HUMAIN, BREW_TMUX + '" -c "id', "un tmux qui fermerait l'option"),
                         (HUMAIN, os.path.join(TMP, "brew", "bin", "tm ux"), "un tmux avec un blanc"),
                         (os.path.join(TMP, "Users", "absent"), BREW_TMUX, "un home absent"),
                         ("Users/humain", BREW_TMUX, "un home relatif"),
                         (GUILLEMET, BREW_TMUX, "un home qui fermerait l'option")):
    rc, out = geste(home, tmux)
    check(rc == 4 and lire(AK) == fige and not os.path.exists(os.path.join(GUILLEMET, ".ssh")),
          "refus: %s -> sortie 4, rien n'est touche (%s %r)" % (quoi, rc, out[-140:]))
enrollment(None)
rc, out = geste()
check(rc == 3 and lire(AK) == fige, "refus: un enregistrement sans seat_key -> sortie 3, rien n'est "
                                     "touche (%s)" % rc)
enrollment(PUB2)
for argv, quoi in ((["--macos", HUMAIN], "--macos sans tmux"),
                   (["--macos", HUMAIN, BREW_TMUX, "--macos", HUMAIN, BREW_TMUX], "--macos deux fois"),
                   (["--macos", HUMAIN, BREW_TMUX, "--enrollment"], "--enrollment sans chemin"),
                   (["--macos", HUMAIN, BREW_TMUX, "en-trop"], "un argument de trop")):
    rc, out = geste(argv=argv)
    check(rc == 2 and lire(AK) == fige, "usage: %s -> 2, rien n'est touche (%s)" % (quoi, rc))
if os.geteuid() != 0:
    p = subprocess.run([sys.executable, GESTE, "--enrollment", ENROLL], capture_output=True, text=True,
                       env={k: v for k, v in os.environ.items() if k != "LCARS_PROBE_AGENT_HOME"})
    check(p.returncode == 2 and "root" in p.stderr,
          "temoin: la meme pose sans --macos, sans root, est refusee — c'est --macos qui s'en passe (%s)"
          % p.returncode)

# ─── CONTRE UN VRAI sshd ──────────────────────────────────────────────────────────────────────────
enrollment(PUB)
rc, _ = geste()
check(rc == 0, "pose de la cle essayee (%s)" % rc)

if not os.access(SSHD, os.X_OK):
    check(False, "%s absent — .gitea/ci/prepare.sh pose openssh-server : la commande forcee n'est PAS "
                 "essayee" % SSHD)
    shutil.rmtree(TMP, ignore_errors=True)
    sys.exit(1)


def port_libre():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


HOSTKEY = os.path.join(TMP, "hostkey")
subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", HOSTKEY], check=True)
PORT = port_libre()
CFG = os.path.join(TMP, "sshd_config")
with open(CFG, "w") as fh:
    fh.write("\n".join([
        "Port %d" % PORT, "ListenAddress 127.0.0.1", "HostKey " + HOSTKEY,
        "AuthorizedKeysFile " + AK, "StrictModes no", "UsePAM no", "PidFile " + os.path.join(TMP, "sshd.pid"),
        "PasswordAuthentication no", "KbdInteractiveAuthentication no", "AllowTcpForwarding yes", ""]))
SSHD_LOG = open(os.path.join(TMP, "sshd.log"), "w")
sshd = subprocess.Popen([SSHD, "-D", "-e", "-f", CFG], stdout=SSHD_LOG, stderr=subprocess.STDOUT)
for _ in range(100):
    try:
        socket.create_connection(("127.0.0.1", PORT), timeout=0.2).close()
        break
    except OSError:
        time.sleep(0.05)

# La session de l'agent, sur sa socket : un pane qui dit son nom, puis recopie ce qu'on y tape. Le
# client ne recoit ni LANG ni LC_* : une session ssh sur un Mac n'en a pas.
TMUX_ENV = {k: v for k, v in os.environ.items()
            if k not in ("TMUX", "TMUX_PANE", "LANG", "LANGUAGE") and not k.startswith("LC_")}
subprocess.run([VRAI_TMUX, "-S", SOCK, "new-session", "-d", "-s", "lcars-agent", "-x", "80", "-y", "24",
                "sh", "-c", "echo PANE-DE-L-AGENT; exec cat"], check=True, env=TMUX_ENV)

SSH = ["ssh", "-F", "/dev/null", "-i", KEY, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
       "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
       "-o", "LogLevel=ERROR", "-p", str(PORT)]

try:
    p = subprocess.run(SSH + ["127.0.0.1", "id"], capture_output=True, text=True, timeout=30,
                       stdin=subprocess.DEVNULL, env=TMUX_ENV)
    sortie = p.stdout + p.stderr
    check(p.returncode != 0 and "uid=" not in sortie and "not a terminal" in sortie,
          "ssh … id : la commande demandee n'est PAS jouee, la commande forcee refuse sans terminal "
          "(%s %r)" % (p.returncode, sortie[-160:]))

    maitre, esclave = pty.openpty()
    fcntl.ioctl(esclave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    p = subprocess.Popen(SSH + ["-tt", "127.0.0.1", "id"], stdin=esclave, stdout=esclave,
                         stderr=esclave, env=dict(TMUX_ENV, TERM="xterm-256color"),
                         start_new_session=True)
    os.close(esclave)
    vu = b""

    def attendre(motif, delai=15):
        global vu
        fin = time.time() + delai
        while motif not in vu and time.time() < fin:
            r, _, _ = select.select([maitre], [], [], 0.2)
            if r:
                try:
                    vu += os.read(maitre, 65536)
                except OSError:
                    break
        return motif in vu

    check(attendre(b"PANE-DE-L-AGENT"), "ssh -tt : on arrive sur le pane de l'agent (%r)" % vu[-200:])
    check(b"uid=" not in vu, "ssh -tt … id : la commande demandee n'est pas jouee non plus")
    try:
        appels = open(TMUX_LOG).read().splitlines()
    except OSError:
        appels = []
    check("-u -S %s attach-session -t =lcars-agent" % SOCK in appels,
          "ssh -tt : l'attache passe par le tmux nomme par son chemin, hors du PATH de sshd (%r)" % appels)
    os.write(maitre, b"tape-depuis-le-siege\r")
    check(attendre(b"tape-depuis-le-siege", 10), "ce qu'on tape arrive dans le pane de l'agent")
    os.write(maitre, b"\x02d")
    check(attendre(b"detached", 10), "Ctrl-b d detache (%r)" % vu[-160:])
    try:
        rc = p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        rc = None
    check(rc == 0, "et ssh rend la main, sortie 0 (%r)" % rc)
    os.close(maitre)
    vivante = subprocess.run([VRAI_TMUX, "-S", SOCK, "has-session", "-t", "=lcars-agent"],
                             env=TMUX_ENV).returncode
    check(vivante == 0, "apres le detachement, la session de l'agent vit encore")
finally:
    subprocess.run([VRAI_TMUX, "-S", SOCK, "kill-server"], env=TMUX_ENV, stderr=subprocess.DEVNULL)
    sshd.terminate()
    try:
        sshd.wait(timeout=10)
    except subprocess.TimeoutExpired:
        sshd.kill()
    SSHD_LOG.close()

shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
