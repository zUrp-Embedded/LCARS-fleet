#!/usr/bin/env python3
# Le geste du terminal cote probe (`probe/bin/probe_seat_key.py`) : la cle du siege posee dans
# l'`authorized_keys` de l'agent derriere une commande forcee, puis ESSAYEE contre un vrai sshd.
#
# CE QUI EST EPINGLE :
#   · la pose lit `seat_key` dans l'enregistrement, ajoute UNE ligne marquee `lcars-seat-key` dont les
#     options interdisent redirections, agent, X11, `~/.ssh/rc`, et dont la commande forcee est
#     l'attache du tmux de l'agent (sa socket, sa session) ; `~/.ssh` 0700, le fichier 0600 ;
#   · les autres lignes du fichier restent a l'octet ; rejouee, la pose ne change rien (memes octets,
#     meme inode, meme mtime) ; une autre cle du siege remplace la ligne marquee a sa place, et
#     une entree a la cible sans apostrophes y est remplacee de meme ;
#   · jouee par bash et par sh, la commande forcee passe a tmux la cible litterale `=lcars-agent` ;
#   · un enregistrement sans cle valide (absente, une cle privee) est refuse et ne touche a rien ;
#   · CONTRE UN VRAI sshd, avec la cle : `ssh … id` et `ssh … sh -c …` ne jouent pas leur commande ;
#     `ssh -tt` arrive sur le pane de l'agent, ce qu'on tape y arrive, `Ctrl-b d` detache, et la
#     session de l'agent vit encore ; une redirection de port est refusee.
#
# Le sshd tourne sans privilege, sous le compte du test, sur la loopback, avec sa propre cle d'hote ;
# `.gitea/ci/prepare.sh` pose `openssh-server`. Sans lui ce temoin ECHOUE : un saut laisserait le
# critere central — la commande forcee tient — sans preuve.

import fcntl
import json
import os
import pty
import re
import select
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

TMP = tempfile.mkdtemp(prefix="probe-seat-key-", dir="/tmp")
HOME = os.path.join(TMP, "agent")
os.makedirs(os.path.join(HOME, ".lcars", "run"))
ENROLL = os.path.join(TMP, "enrollment.json")
AK = os.path.join(HOME, ".ssh", "authorized_keys")
SOCK = os.path.join(HOME, ".lcars", "run", "tmux.sock")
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
    record = {"deck": "http://siege:20999", "fleet": "zoe", "name": "pi-bench", "token": "t"}
    if seat is not None:
        record["seat_key"] = seat
    with open(ENROLL, "w") as fh:
        json.dump(record, fh)


def geste(*args):
    env = dict(os.environ, LCARS_PROBE_AGENT_HOME=HOME)
    p = subprocess.run([sys.executable, GESTE] + list(args) + ["--enrollment", ENROLL],
                       capture_output=True, text=True, env=env, timeout=30)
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


KEY, PUB = keygen("siege")
KEY2, PUB2 = keygen("siege2")

# ─── LA POSE ────────────────────────────────────────────────────────────────────────────────────
os.makedirs(os.path.dirname(AK), mode=0o700)
AUTRES = (b"# une ligne de l'humain de la machine\n"
          b"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherOtherOtherOtherOtherOtherOtherOth autre@poste\n"
          b'command="/usr/bin/true",no-pty ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBackupBackupBackup sauvegarde')
with open(AK, "wb") as fh:
    fh.write(AUTRES)
enrollment(PUB)
rc, out = geste()
check(rc == 0 and "posée" in out, "pose: sortie 0, la cle est posee (%s %r)" % (rc, out))
contenu = lire(AK)
lignes = contenu.decode().splitlines()
nos = [x for x in lignes if x.split()[-1:] == ["lcars-seat-key"]]
check(len(nos) == 1, "pose: une seule ligne marquee lcars-seat-key (%d)" % len(nos))
ligne = nos[0] if nos else ""
opts = ligne.split(" ")[0]
check(all(o in opts.split(",") for o in ("restrict", "no-port-forwarding", "no-agent-forwarding",
                                         "no-X11-forwarding", "no-user-rc", "pty")),
      "pose: les options interdisent redirections, agent, X11, rc, et rendent le seul pty (%s)" % opts)
check(('command="exec tmux -S %s attach-session -t \'=lcars-agent\'"' % SOCK) in ligne,
      "pose: la commande forcee attache la session lcars-agent de la socket de l'agent (%r)" % ligne)
check(PUB.split()[1] in ligne and "lcars-seat:zoe@siege" not in ligne,
      "pose: la cle est celle du siege, sous la marque et pas sous son commentaire")
check(contenu.startswith(AUTRES + b"\n"),
      "pose: les lignes deja la restent a l'octet, et la ligne nouvelle vient apres")
check(stat.S_IMODE(os.stat(AK).st_mode) == 0o600, "pose: le fichier est en 0600")

# ~/.ssh absent : cree 0700.
shutil.rmtree(os.path.dirname(AK))
rc, out = geste()
check(rc == 0 and stat.S_IMODE(os.stat(os.path.dirname(AK)).st_mode) == 0o700,
      "pose: ~/.ssh absent est cree en 0700 (%s)" % rc)
with open(AK, "wb") as fh:
    fh.write(AUTRES + b"\n" + nos[0].encode() + b"\n")

# ─── REJOUEE, ELLE NE CHANGE RIEN ───────────────────────────────────────────────────────────────
avant, st = lire(AK), os.stat(AK)
time.sleep(0.05)
rc, out = geste()
st2 = os.stat(AK)
check(rc == 0 and "déjà posée" in out, "seconde pose: sortie 0, « deja posee » (%s %r)" % (rc, out))
check(lire(AK) == avant and st2.st_ino == st.st_ino and st2.st_mtime_ns == st.st_mtime_ns,
      "seconde pose: memes octets, meme inode, meme mtime — rien n'est reecrit")

# ─── LA CIBLE QUE tmux RECOIT, PAR LE SHELL DU COMPTE ───────────────────────────────────────────
for shell in ("bash", "sh"):
    argv, err = argv_recu(shell, commande_forcee(ligne))
    check(argv == ["-S", SOCK, "attach-session", "-t", "=lcars-agent"],
          "%s -c : tmux recoit la cible litterale =lcars-agent (%r %r)" % (shell, argv, err))

# ─── UNE ENTREE DE L'ANCIEN SCRIPT (LA CIBLE SANS APOSTROPHES) EST REMPLACEE A SA PLACE ───────────
TETE = AUTRES + b"\n"
QUEUE = b"# apres la notre\nssh-ed25519 AAAAqueue   queue@poste  \n"
ANCIENNE = ('restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty,'
            'command="exec tmux -S %s attach-session -t =lcars-agent" ssh-ed25519 %s lcars-seat-key\n'
            % (SOCK, PUB.split()[1])).encode()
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

# ─── UNE AUTRE CLE DU SIEGE REMPLACE LA LIGNE MARQUEE, A SA PLACE ───────────────────────────────
with open(AK, "wb") as fh:
    fh.write(b"# tete\n" + nos[0].encode() + b"\n" + b"ssh-ed25519 AAAAqueue queue@poste\n")
enrollment(PUB2)
rc, out = geste()
apres = lire(AK).decode().splitlines()
check(rc == 0 and len(apres) == 3 and apres[0] == "# tete" and apres[2] == "ssh-ed25519 AAAAqueue queue@poste"
      and PUB2.split()[1] in apres[1] and PUB.split()[1] not in "\n".join(apres),
      "nouvelle cle: la ligne marquee est remplacee a sa place, les autres intactes (%r)" % apres)

# ─── UN ENREGISTREMENT SANS CLE VALIDE NE TOUCHE A RIEN ─────────────────────────────────────────
fige = lire(AK)
with open(KEY) as fh:
    PRIVEE = fh.read()
for seat, quoi in ((None, "sans seat_key"), (PRIVEE, "une cle privee"),
                   ("ssh-ed25519 AAAA\nssh-ed25519 BBBB", "deux lignes"),
                   ('no-pty ssh-ed25519 AAAAC3Nz x', "des options en tete")):
    enrollment(seat)
    rc, out = geste()
    check(rc == 3 and lire(AK) == fige and PRIVEE.splitlines()[1] not in out,
          "refus: %s -> sortie 3, rien n'est touche (%s %r)" % (quoi, rc, out[-120:]))
rc, out = subprocess.run([sys.executable, GESTE, "--enrollment"], capture_output=True, text=True).returncode, ""
check(rc == 2, "usage: --enrollment sans chemin -> 2 (%s)" % rc)

# ─── CONTRE UN VRAI sshd ────────────────────────────────────────────────────────────────────────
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

# La session de l'agent : un pane qui dit son nom, puis recopie ce qu'on y tape.
TMUX_ENV = {k: v for k, v in os.environ.items() if k not in ("TMUX", "TMUX_PANE")}
subprocess.run(["tmux", "-S", SOCK, "new-session", "-d", "-s", "lcars-agent", "-x", "80", "-y", "24",
                "sh", "-c", "echo PANE-DE-L-AGENT; exec cat"], check=True, env=TMUX_ENV)

SSH = ["ssh", "-F", "/dev/null", "-i", KEY, "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
       "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
       "-o", "LogLevel=ERROR", "-p", str(PORT)]

try:
    for distant, quoi in ((["id"], "ssh … id"), (["sh", "-c", "echo LIBRE-$((6*7))"], "ssh … sh -c …")):
        p = subprocess.run(SSH + ["127.0.0.1"] + distant, capture_output=True, text=True, timeout=30,
                           stdin=subprocess.DEVNULL, env=TMUX_ENV)
        sortie = p.stdout + p.stderr
        check(p.returncode != 0 and "uid=" not in sortie and "LIBRE-42" not in sortie,
              "%s : la commande demandee n'est PAS jouee (%s %r)" % (quoi, p.returncode, sortie[-160:]))
        check("not a terminal" in sortie,
              "%s : c'est la commande forcee qui a tourne, et sans terminal elle refuse (%r)"
              % (quoi, sortie[-160:]))

    # ssh -tt : l'attache, la frappe, le detachement.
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
    os.write(maitre, b"tape-depuis-le-siege\r")
    check(attendre(b"tape-depuis-le-siege", 10) and vu.count(b"tape-depuis-le-siege") >= 1,
          "ce qu'on tape arrive dans le pane de l'agent")
    time.sleep(0.3)
    cap = subprocess.run(["tmux", "-S", SOCK, "capture-pane", "-p", "-t", "=lcars-agent:"],
                         capture_output=True, text=True, env=TMUX_ENV).stdout
    check("tape-depuis-le-siege" in cap, "et le pane de l'agent le porte (capture : %r)" % cap[-120:])
    os.write(maitre, b"\x02d")
    check(attendre(b"detached", 10), "Ctrl-b d detache (%r)" % vu[-160:])
    try:
        rc = p.wait(timeout=10)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        rc = None
    check(rc == 0, "et ssh rend la main, sortie 0 (%r)" % rc)
    os.close(maitre)
    vivante = subprocess.run(["tmux", "-S", SOCK, "has-session", "-t", "=lcars-agent"],
                             env=TMUX_ENV).returncode
    check(vivante == 0, "apres le detachement, la session de l'agent vit encore")

    # Une redirection de port : vers le sshd lui-meme, dont la banniere prouverait qu'elle passe.
    lport = port_libre()
    fwd = subprocess.Popen(SSH + ["-N", "-L", "%d:127.0.0.1:%d" % (lport, PORT), "127.0.0.1"],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           env=TMUX_ENV)
    recu = None
    for _ in range(100):
        try:
            c = socket.create_connection(("127.0.0.1", lport), timeout=0.2)
        except OSError:
            time.sleep(0.05)
            continue
        c.settimeout(5)
        try:
            recu = c.recv(64)
        except OSError:
            recu = b""
        c.close()
        break
    fwd.terminate()
    try:
        fwd_out = fwd.communicate(timeout=10)[0].decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        fwd.kill()
        fwd_out = ""
    check(recu is not None and not (recu or b"").startswith(b"SSH-"),
          "une redirection de port est refusee : rien ne passe au travers (%r, %r)"
          % (recu, fwd_out[-160:]))
finally:
    subprocess.run(["tmux", "-S", SOCK, "kill-server"], env=TMUX_ENV, stderr=subprocess.DEVNULL)
    sshd.terminate()
    try:
        sshd.wait(timeout=10)
    except subprocess.TimeoutExpired:
        sshd.kill()
    SSHD_LOG.close()

shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
