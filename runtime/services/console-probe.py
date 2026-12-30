#!/usr/bin/env python3
"""
Le terminal D'UNE probe, cible d'un ttyd `--url-arg` (UN serveur pour toutes les probes de l'humain) :
la GARDE entre l'argument d'URL et le `ssh` du siege vers l'agent de la probe (D21).

    console-probe.py <nom>      lance par ttyd, sous l'humain ; `<nom>` vient de `?arg=` de l'onglet

CE QU'ELLE FAIT, ET RIEN D'AUTRE
  - Elle valide la FORME du nom ([a-z0-9-]{1,32}), puis le cherche dans la liste des probes de la
    fleet de CET humain, lue sur son propre deck d'observation (`<racine>/<login>/deck.sock`,
    `GET /api/probes`) : l'argument d'URL vient du client, et une probe que la fleet ne liste pas —
    celle d'une autre fleet, une probe expiree — n'est pas jointe.
  - Elle lit dans la description que la probe pousse (`ssh` : `adresse`, `port`, `cle_hote`, posee
    par son superviseur a chaque appel) ou la joindre, et la cle d'hote qu'elle doit presenter. Rien
    ne vient d'une resolution mDNS : depuis WSL, l'annonce `_lcars-probe._tcp` n'est pas garantie.
  - Elle remplace son processus par `ssh` (`os.execv`) : le compte de l'agent sur la probe, la cle
    du siege de cet humain, aucune commande distante — c'est la commande forcee de l'entree
    `authorized_keys` qui attache le tmux de l'agent. Aucun shell n'interprete aucune chaine : l'argv
    est une liste, l'adresse est une adresse IP verifiee et le compte un nom qui passe `LOGIN_RX`,
    jamais une chaine qui pourrait passer pour une option.

LE COMPTE : `lcars-agent`, un nom du siege, pour toute probe — sauf une probe macOS (`ssh.systeme`
vaut `Darwin`), dont l'agent vit sous le compte de l'humain du Mac : son compte est celui que la
description declare (`ssh.compte`), garde par `LOGIN_RX` ; absent ou refuse, rien n'est ouvert. Ce
n'est pas une garde de droits : la cle du siege n'est acceptee que la ou la pose de la probe l'a
deposee, derriere la commande forcee ; un autre compte declare fait echouer l'authentification.

LA CLE PRIVEE NE PASSE PAR AUCUN ARGV : `-i` porte son CHEMIN, `~/.lcars/probe-ssh/id_ed25519`, que
`console.sh` a fait creer par l'humain, mode 0600, hors de tout pod.

UN REFUS TIENT L'ECRAN : il s'imprime, puis le processus attend (`sleep infinity`), comme
`console-pod.sh` — sortir fermerait l'onglet sur un ecran vide et escamoterait la cause.

ENV   LCARS_CONSOLE_SOCK_ROOT   la racine des repertoires de socket (defaut /run/lcars/console)
      LCARS_PROBE_SSH_BIN       le client ssh (defaut /usr/bin/ssh)
"""

import http.client
import ipaddress
import json
import os
import pwd
import re
import socket
import sys
import tempfile
import time

NAME_RX = re.compile(r"[a-z0-9-]{1,32}")
LOGIN_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
HOST_KEY_RX = re.compile(r"(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) [A-Za-z0-9+/]+={0,3}")
# Le compte de l'agent sur la probe : un nom du siege, jamais lu dans la description — sauf pour une
# probe macOS (MACOS), dont l'agent vit sous le compte de l'humain : la description le declare, et il
# n'est pris que s'il passe LOGIN_RX (voir l'en-tete, « LE COMPTE »).
AGENT_ACCOUNT = "lcars-agent"
MACOS = "Darwin"
SOCK_ROOT = os.environ.get("LCARS_CONSOLE_SOCK_ROOT", "/run/lcars/console")
SSH_BIN = os.environ.get("LCARS_PROBE_SSH_BIN", "/usr/bin/ssh")
# Sous le home de l'humain, cree par `console.sh` : la paire du siege et les cles d'hote des probes.
KEY_DIR = os.path.join(".lcars", "probe-ssh")
KEY_NAME = "id_ed25519"
LIST_TIMEOUT_S = 5


def die(why):
    sys.stdout.write("\n  %s\n\n  (fermer cet onglet)\n" % why)
    sys.stdout.flush()
    os.execvp("sleep", ["sleep", "infinity"])


class _UnixHTTPConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._path)
        self.sock = s


def fleet_probes(login):
    """La liste des probes de la fleet de `login`, ou une phrase qui dit pourquoi elle n'est pas lue."""
    conn = _UnixHTTPConnection(os.path.join(SOCK_ROOT, login, "deck.sock"), LIST_TIMEOUT_S)
    try:
        conn.request("GET", "/api/probes", headers={"Host": "lcars"})
        r = conn.getresponse()
        code, raw = r.status, r.read()
    except (FileNotFoundError, ConnectionRefusedError):
        return None, "ta fleet est eteinte — aucune probe n'est jointe"
    except (OSError, http.client.HTTPException) as exc:
        return None, "la liste des probes de ta fleet n'a pas ete lue (%s)" % type(exc).__name__
    finally:
        conn.close()
    try:
        said = json.loads(raw)
    except ValueError:
        said = None
    probes = said.get("probes") if code == 200 and isinstance(said, dict) else None
    if not isinstance(probes, list):
        return None, "ta fleet a repondu quelque chose d'inattendu sur ses probes (HTTP %d)" % code
    return probes, None


def account_of(ssh):
    """Le compte sous lequel le siege joint l'agent, ou `(None, phrase)` : `lcars-agent`, sauf pour
    une probe macOS, dont le compte declare passe LOGIN_RX ou n'est pas pris."""
    if ssh.get("systeme") != MACOS:
        return AGENT_ACCOUNT, None
    account = ssh.get("compte")
    if not isinstance(account, str):
        why = account.get("absent") if isinstance(account, dict) else None
        return None, ("cette probe macOS ne declare pas le compte de son agent%s : le siege ne devine "
                      "pas sous quel compte se connecter"
                      % (" (%s)" % why[:200] if isinstance(why, str) and why.isprintable() else ""))
    if not LOGIN_RX.fullmatch(account):
        return None, ("le compte que cette probe macOS declare n'est pas un nom de compte "
                      "([A-Za-z0-9][A-Za-z0-9._-]*) : il n'est pas passe a ssh")
    return account, None


def target_of(probe, now_ms):
    """`(adresse, port, cle d'hote, compte)` d'une probe listee, ou `(None, None, phrase, None)`."""
    def refused(why):
        return None, None, why, None

    exp = probe.get("expires_at_ms")
    if isinstance(exp, int) and not isinstance(exp, bool) and exp <= now_ms:
        return refused("cette probe est muette depuis plus de 150 s — elle a quitte la liste")
    desc = probe.get("description")
    ssh = desc.get("ssh") if isinstance(desc, dict) else None
    if not isinstance(ssh, dict):
        return refused("cette probe ne dit pas ou la joindre (description sans `ssh`) : son "
                       "superviseur est d'avant le terminal")
    try:
        if not isinstance(ssh.get("adresse"), str):
            raise ValueError("pas une chaine")
        addr = ipaddress.ip_address(ssh["adresse"])
    except ValueError:
        return refused("l'adresse que la probe declare n'est pas une adresse IP")
    if addr.is_multicast or addr.is_unspecified or (addr.version == 6 and addr.scope_id):
        return refused("l'adresse que la probe declare n'est pas une adresse joignable")
    port = ssh.get("port")
    if isinstance(port, bool) or not isinstance(port, int) or not 0 < port < 65536:
        return refused("le port ssh que la probe declare est illisible")
    key = ssh.get("cle_hote")
    if not isinstance(key, str) or not HOST_KEY_RX.fullmatch(key):
        hint = ("la Session a distance (Remote Login) du Mac est-elle ouverte ?"
                if ssh.get("systeme") == MACOS else "openssh-server absent ?")
        return refused("la probe ne declare pas de cle d'hote ssh (%s) : le siege ne se connecte pas "
                       "a une machine qu'il ne peut pas reconnaitre" % hint)
    account, why = account_of(ssh)
    if account is None:
        return refused(why)
    return str(addr), port, key, account


def known_hosts(key_dir, alias, host_key):
    """Le fichier `known_hosts` de CETTE probe, recrit d'un coup : une ligne, son alias, sa cle."""
    d = os.path.join(key_dir, "known_hosts.d")
    os.makedirs(d, mode=0o700, exist_ok=True)
    path = os.path.join(d, alias)
    fd, tmp = tempfile.mkstemp(prefix=".kh-", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="ascii") as fh:
            fh.write("%s %s\n" % (alias, host_key))
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return path


def ssh_argv(key, kh, alias, addr, port, account):
    """L'argv du `ssh` du siege : rien de distant, rien d'herite, rien de transfere."""
    return [SSH_BIN, "-F", "/dev/null", "-t",
            "-i", key, "-l", account, "-p", str(port),
            "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
            "-o", "BatchMode=yes", "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=" + kh,
            "-o", "GlobalKnownHostsFile=/dev/null", "-o", "HostKeyAlias=" + alias,
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ClearAllForwardings=yes",
            "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30",
            "--", addr]


def main(argv):
    if len(argv) != 1:
        die("console-probe: un seul argument attendu (le nom de la probe), recu %d." % len(argv))
    name = argv[0]
    if not NAME_RX.fullmatch(name):
        die("console-probe: nom de probe invalide.")
    me = pwd.getpwuid(os.getuid())
    if not LOGIN_RX.fullmatch(me.pw_name):
        die("console-probe: login illisible.")
    # HOME, que ttyd recoit de `console.sh` (le home de passwd) : la meme source que la console.
    key_dir = os.path.join(os.environ.get("HOME") or me.pw_dir, KEY_DIR)
    key = os.path.join(key_dir, KEY_NAME)
    if not os.path.isfile(key):
        die("console-probe: la cle du siege pour tes probes est absente (%s) — console.sh la cree "
            "au lancement de tes consoles." % key)

    probes, why = fleet_probes(me.pw_name)
    if probes is None:
        die("console-probe: %s." % why)
    probe = next((p for p in probes if isinstance(p, dict) and p.get("name") == name), None)
    if probe is None:
        die("console-probe: ta fleet ne liste pas de probe « %s » — inconnue, ou muette depuis "
            "plus de 150 s." % name)
    addr, port, host_key, account = target_of(probe, int(time.time() * 1000))
    if addr is None:
        die("console-probe: %s." % host_key)

    alias = "lcars-probe-" + name
    try:
        kh = known_hosts(key_dir, alias, host_key)
    except OSError as exc:
        die("console-probe: la cle d'hote de la probe n'a pas pu etre rangee (%s)."
            % (exc.strerror or type(exc).__name__))
    os.execv(SSH_BIN, ssh_argv(key, kh, alias, addr, port, account))


if __name__ == "__main__":
    main(sys.argv[1:])
