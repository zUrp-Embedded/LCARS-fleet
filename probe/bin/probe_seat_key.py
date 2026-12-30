#!/usr/bin/env python3
"""
Pose la clé du siège dans l'`authorized_keys` du compte de l'agent, derrière une commande forcée qui
n'ouvre que l'attache de son tmux (D21) : le terminal de la probe dans le deck du siège arrive là, et
nulle part ailleurs.

USAGE  sudo probe_seat_key.py [--enrollment <fichier>]                          Linux
       probe_seat_key.py --macos <home du compte> <tmux> [--enrollment <fichier>]   macOS
         --enrollment   l'enregistrement de la probe (défaut : /etc/lcars-probe/enrollment.json),
                        dont le champ `seat_key` est la clé publique du siège pour sa fleet
         --macos        la pose d'un Mac, jouée sans root par probe.sh sous le compte de l'humain, où
                        l'agent tourne : l'entrée va dans l'`authorized_keys` de CE compte
                        (<home du compte>/.ssh), et attache le tmux de l'agent par le chemin complet
                        du tmux de brew (<tmux>) — sshd ne lance la commande forcée qu'avec le PATH
                        du système, où brew n'est pas — sur sa socket, sous le HOME de l'agent,
                        celui du compte (<home du compte>/.lcars/run/tmux.sock)

L'ENTRÉE POSÉE, une ligne, marquée par son commentaire `lcars-seat-key` :

    restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty,
    command="exec tmux -S <home>/.lcars/run/tmux.sock attach-session -t '=lcars-agent'" <clé> lcars-seat-key

Sur un Mac, la commande forcée est `exec <tmux> -u -S <home du compte>/.lcars/run/tmux.sock
attach-session -t '=lcars-agent'` : `-u` parce qu'une session ssh n'y reçoit pas de LANG en UTF-8, sans
quoi tmux dessine l'interface du vendor en `_`. La clé du siège y est sous le compte de l'humain, et la
même borne y tient : elle n'ouvre que cette attache. L'agent y tourne sous le HOME du compte ; une
entrée posée quand il avait un HOME à part (<home>/.lcars-agent) est remplacée par celle-ci à la pose
suivante, que probe/bin/probe_pose.sh rejoue quand il la trouve (sa reprise).

La cible est entre apostrophes parce que sshd passe la commande forcée au shell de connexion du
compte : zsh, celui d'un Mac, développe un mot nu `=lcars-agent` en chemin de la commande de ce nom,
n'en trouve pas, et ferme la connexion. Le `=` reste : il impose à tmux le nom exact de la session.

`restrict` coupe tout ce qu'OpenSSH sait couper, aujourd'hui et demain (redirections, agent, X11,
`~/.ssh/rc`, PTY) ; les quatre `no-*` le redisent pour qui lit la ligne ; `pty` rend le seul droit
qu'il faut à une attache. La commande forcée remplace toute commande que le client demande
(`ssh … id`, `ssh … sh -c …`) : sans terminal, `tmux attach` refuse et rien d'autre ne tourne.

REJOUÉE, ELLE NE CHANGE RIEN : une entrée identique laisse le fichier tel quel, octet pour octet. Une
autre clé du siège (la probe a rejoint une autre fleet) remplace la ligne marquée, à sa place. Les
autres lignes du fichier ne sont ni lues pour autre chose que leur marque, ni réécrites autrement
qu'à l'identique. Le fichier est écrit d'un coup (fichier temporaire du même répertoire, puis
`rename`), mode 0600, au compte de l'agent ; `~/.ssh` est créé 0700 s'il manque.

Elle est jouée en root (le script d'installation K l'appelle, après `probe_enroll.py`), et n'installe
pas `openssh-server` (K). Sur un Mac, elle est jouée sans root, au compte de l'humain : rien n'y est
chowné, et elle n'ouvre pas la Session à distance (Remote Login) de macOS — un geste de l'humain.

ENV   LCARS_PROBE_AGENT_HOME   le home de l'agent à la place de celui de `lcars-agent` dans passwd —
                               un témoin y pose un home factice ; rien n'est alors chowné (Linux ; sous
                               --macos, le home est celui de l'argument)
EXIT  0 posée ou déjà là · 2 usage · 3 enregistrement illisible ou sans clé du siège valide
      · 4 compte de l'agent absent (macOS : le home du compte, ou le tmux, refusé) · 5 fichier non écrit
"""

import json
import os
import pwd
import re
import sys
import tempfile

DEFAULT_ENROLLMENT = "/etc/lcars-probe/enrollment.json"
AGENT = "lcars-agent"
SESSION = "lcars-agent"
MARK = "lcars-seat-key"
SEAT_KEY_RX = re.compile(r"(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) ([A-Za-z0-9+/]+={0,3})"
                         r"( [!-~]{1,128})?")
# Le home (et, sur un Mac, le tmux) entre dans une option entre guillemets : rien qui puisse la
# fermer ou l'étendre.
HOME_RX = re.compile(r"/[A-Za-z0-9._/-]+")
USAGE = "usage: probe_seat_key.py [--macos <home du compte> <tmux>] [--enrollment <fichier>]"
OPTIONS = "restrict,no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-user-rc,pty"


def fail(code, why):
    print("probe_seat_key: %s" % why, file=sys.stderr)
    sys.exit(code)


def parse(argv):
    """`(enregistrement, (home du compte, tmux) ou None)`."""
    path, macos = DEFAULT_ENROLLMENT, None
    seen = set()
    while argv:
        if argv[0] in seen:
            fail(2, USAGE)
        if argv[0] == "--enrollment" and len(argv) >= 2 and argv[1]:
            path, argv = argv[1], argv[2:]
            seen.add("--enrollment")
        elif argv[0] == "--macos" and len(argv) >= 3 and argv[1] and argv[2]:
            macos, argv = (argv[1], argv[2]), argv[3:]
            seen.add("--macos")
        else:
            fail(2, USAGE)
    return path, macos


def seat_key(path):
    """`(type, base64)` de la clé du siège rangée par `probe_enroll.py`."""
    try:
        with open(path, encoding="utf-8") as fh:
            record = json.load(fh)
    except (OSError, ValueError) as exc:
        fail(3, "%s illisible (%s) — l'enregistrement par code le range" % (path, type(exc).__name__))
    key = record.get("seat_key") if isinstance(record, dict) else None
    m = SEAT_KEY_RX.fullmatch(key.strip()) if isinstance(key, str) else None
    if not m:
        fail(3, "%s ne porte pas de clé du siège (`seat_key`) — un deck d'avant le terminal ? "
                "réenregistrer la probe" % path)
    return m.group(1), m.group(3)


def entry(home, ktype, blob, tmux=None):
    """La ligne posée : `home` est celui de l'agent — sur un Mac, le home du compte de l'humain, qui est
    son HOME ; `tmux` celui du PATH sous Linux, le chemin complet de celui de brew sur un Mac."""
    # les apostrophes protègent la cible du développement `=mot` de zsh, sans fermer l'option
    command = ("exec tmux -S %s/.lcars/run/tmux.sock attach-session -t '=%s'" % (home, SESSION)
               if tmux is None else
               "exec %s -u -S %s/.lcars/run/tmux.sock attach-session -t '=%s'" % (tmux, home, SESSION))
    return '%s,command="%s" %s %s %s\n' % (OPTIONS, command, ktype, blob, MARK)


def is_ours(line):
    parts = line.split()
    return bool(parts) and not line.lstrip().startswith("#") and parts[-1] == MARK


def merged(old, line):
    """Le contenu nouveau : la ligne marquée remplacée à sa place, ou ajoutée à la fin."""
    lines = old.splitlines(keepends=True)
    if lines and not lines[-1].endswith("\n"):
        lines[-1] += "\n"
    out, placed = [], False
    for x in lines:
        if is_ours(x):
            if not placed:
                out.append(line)
                placed = True
            continue
        out.append(x)
    if not placed:
        out.append(line)
    return "".join(out)


def write(path, text, owner):
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".authorized_keys-", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            os.fchmod(fh.fileno(), 0o600)
            if owner:
                os.fchown(fh.fileno(), *owner)
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def macos_target(home, tmux):
    """Le home du compte d'un Mac — celui de l'humain, qui est aussi le HOME de l'agent —, ou l'échec :
    ce home et le tmux de brew, l'un et l'autre un chemin absolu sans caractère refusé."""
    home = home.rstrip("/")
    if not HOME_RX.fullmatch(home) or not os.path.isdir(home):
        fail(4, "le home du compte (%s) n'existe pas ou porte un caractère refusé" % home)
    if not HOME_RX.fullmatch(tmux) or not os.path.isfile(tmux) or not os.access(tmux, os.X_OK):
        fail(4, "le tmux de l'agent (%s) n'est pas un exécutable nommé par un chemin absolu sans "
                "caractère refusé — brew le pose" % tmux)
    return home


def main(argv):
    path, macos = parse(argv)
    owner, tmux = None, None
    if macos:
        if os.geteuid() == 0:
            fail(2, "sur un Mac, la pose se joue au compte de l'humain, sans sudo : root y poserait un "
                    "authorized_keys que sshd refuse")
        home = agent_home = macos_target(*macos)
        tmux = macos[1]
    else:
        home = os.environ.get("LCARS_PROBE_AGENT_HOME", "")
        if not home:
            if os.geteuid() != 0:
                fail(2, "la pose écrit dans le home de %s : elle se joue en root (sudo)" % AGENT)
            try:
                pw = pwd.getpwnam(AGENT)
            except KeyError:
                fail(4, "compte %s absent — probe_pose.sh le crée" % AGENT)
            home, owner = pw.pw_dir, (pw.pw_uid, pw.pw_gid)
        home = home.rstrip("/")
        if not HOME_RX.fullmatch(home) or not os.path.isdir(home):
            fail(4, "le home de %s (%s) n'existe pas ou porte un caractère refusé" % (AGENT, home))
        agent_home = home
    ktype, blob = seat_key(path)
    line = entry(agent_home, ktype, blob, tmux)

    ssh_dir = os.path.join(home, ".ssh")
    target = os.path.join(ssh_dir, "authorized_keys")
    try:
        if not os.path.isdir(ssh_dir):
            os.mkdir(ssh_dir, 0o700)
            if owner:
                os.chown(ssh_dir, *owner)
        try:
            with open(target, encoding="utf-8") as fh:
                old = fh.read()
        except FileNotFoundError:
            old = ""
        new = merged(old, line)
        if new == old:
            print("probe_seat_key: clé du siège déjà posée dans %s" % target)
            return 0
        write(target, new, owner)
    except (OSError, UnicodeDecodeError) as exc:
        fail(5, "%s non écrit (%s)" % (target, getattr(exc, "strerror", None) or type(exc).__name__))
    print("probe_seat_key: clé du siège posée dans %s (attache du tmux de l'agent seulement)"
          % target)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
