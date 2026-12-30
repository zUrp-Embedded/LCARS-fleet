#!/usr/bin/env python3
# PROTO-V2 — l'UNIQUE process root de cette machine, et il ne detient RIEN
#
# PAS DE `%fleet ALL=(root) NOPASSWD:` : un chemin `groupe -> root` direct, sur un groupe que
# `human-converger` remplit depuis la forge toutes les trente secondes, donne au droit d'executer du
# code en root la peremption d'un cache, et le retirer demande un `pkill`.
#
# Ce service ouvre ZERO fichier de secret, et `MUR P1` le tient.
#
# ⚠ COMMENT UN PROCESS SANS SECRET LIT-IL LA FORGE ? EN ANONYME, ET C'EST MESURE : le depot d'ops
# est public par construction — c'est celui que tout le monde doit pouvoir lire pour savoir ce que
# le conteneur declare. Une forge qui exigerait une session se configure par `FORGE_TOKEN` sur l'unite,
# entree EXPLICITE et jamais un repli : sans elle la lecture part en anonyme et echoue bruyamment.
#
# ─── L'APPELANT N'ECRIT RIEN, ET C'EST TOUT LE GARDE ────────────────────────────────────────────
#
# ⚠ LE VERBE NE PREND AUCUN ARGUMENT : LE SERVICE RESOUT LA TETE LUI-MEME. L'appelant ne dit pas
# QUOI appliquer, il dit « converge » — ni le geste (c'est la socket qui le dit), ni la cible (c'est
# la forge) ne viennent de lui.
#
# ⚠ LA BORNE EN AVAL RESTE, ET CE N'EST PAS UNE REDONDANCE : un process privilegie ne s'appuie pas
# sur un controle voisin pour une frontiere de privilege. La retirer parce que « l'appelant ne passe
# plus rien » rendrait le rail dependant d'une propriete de son appelant.

import json
import os
import pwd
import re
import socket
import struct
import subprocess
import sys
import threading
import urllib.error
import urllib.request

# ⚠ LE MODULE VOISIN, PAS UN PAQUET : `lcars_socket.py` est POSE a cote de ce fichier par les deux
# rails, et c'est ce qui rend l'import valide sans installation.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lcars_socket  # noqa: E402 -- apres le sys.path, c'est la condition de l'import
import lcars_facts  # noqa: E402 -- meme raison : le lecteur des faits est pose a cote

SOCKET_PATH = os.environ.get(
    "LCARS_TOOLCHAIN_SOCKET", "/run/lcars/privileged/toolchain.sock"
)
# ⚠ CETTE ACL BORNE QUI PEUT FRAPPER, ELLE N'AUTORISE RIEN : un membre du groupe ne gagne pas a
# frapper ce qu'il n'obtiendrait en attendant le tick suivant du reconciliateur.
SOCKET_GROUP = lcars_facts.get("LCARS_FLEET_GROUP")
SOCKET_MODE = 0o660

CONVERGE_BIN = os.environ.get(
    "LCARS_TOOLCHAIN_CONVERGE_BIN", "/usr/local/bin/lcars-toolchain-converge"
)
# Le depot du systeme vit dans l'org systeme : une DERIVATION du fait, la meme des deux cotes du
# rail — une org que l'installeur a renommee emmene son depot, sans qu'on la reecrive ici.
OPS_REPO = os.environ.get(
    "LCARS_OPS_REPO", "%s/_ops" % lcars_facts.get("LCARS_FORGE_ORG")
)
# ⚠ Nom GELE, autorite `Fleet.Toolchain.branch/0`, recopie tenue par le contrat
# `toolchain.branch_single_source` : reglable ici seulement, il ferait converger le conteneur sur une
# branche pendant que les demandes atterrissent dans une autre.
BRANCH = "tool_request"
FORGE_BASE_URL = os.environ.get("FORGE_BASE_URL", "")
# ⚠ VIDE PAR DEFAUT, ET JAMAIS CHERCHE : un service qui saurait OU trouver un secret aurait le droit
# de le lire, et c'est exactement le droit qu'on lui retire. S'il en faut un, l'unite le nomme.
FORGE_TOKEN = os.environ.get("FORGE_TOKEN", "")
HTTP_TIMEOUT = int(os.environ.get("LCARS_TOOLCHAIN_HTTP_TIMEOUT", "15"))
REQUEST_TIMEOUT = int(os.environ.get("LCARS_TOOLCHAIN_REQUEST_TIMEOUT", "30"))

# ⚠ DEUX VERROUS POUR DEUX POPULATIONS D'APPELANTS, et les deux servent : celui-ci arrete un second
# appelant de cette porte, le `flock` du convergeur tient contre une invocation qui l'evite.
_gesture_lock = threading.Lock()


def log(msg):
    print(f"[lcars-privileged] {msg}", file=sys.stderr, flush=True)


def peer_of(conn):
    """
    The connected peer's (pid, uid, gid), as stated by the kernel.

    This is the whole identity story. Nothing here parses anything the caller sent.
    """
    raw = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    return struct.unpack("3i", raw)


def login_of(uid):
    """The unix login for a uid, or None. Attribution only — never a decision."""
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return None


def head_of_branch():
    """
    The head commit of the protected branch, read from the forge.

    ⚠ AUCUN REPLI. Une forge muette rend une exception, jamais une valeur par defaut : converger
    sur « la derniere tete connue » ferait appliquer en root un etat que personne ne vient de
    confirmer, et l'operateur lirait un succes.
    """
    url = f"{FORGE_BASE_URL.rstrip('/')}/api/v1/repos/{OPS_REPO}/branches/{BRANCH}"
    req = urllib.request.Request(url)
    if FORGE_TOKEN:
        req.add_header("Authorization", f"token {FORGE_TOKEN}")
    with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
        body = json.loads(resp.read().decode("utf-8"))
    sha = (body.get("commit") or {}).get("id") or ""
    if not sha:
        raise ValueError(f"la forge ne rend pas de tete pour {BRANCH}")
    return sha


# ─── CE QU'UNE CONVERGENCE REFUSEE LAISSE AU JOURNAL ─────────────────────────────────────────────
#
# ⚠ PAS « LA DERNIERE LIGNE ». Le convergeur ecrit ses hotes d'egress sur stdout APRES la boucle,
# meme en rc 3 : la derniere ligne d'une passe en echec est presque toujours un succes, et la cause
# (l'`error:` d'un installeur, le `A ECHOUE` du convergeur) part sur stderr, plus haut. Garder la
# derniere ligne de stdout a oblige a rejouer le convergeur en root pour lire pourquoi (24/11).
#
# Ce qui est retenu, par flux : les lignes qui disent un echec (FAILURE_LINE), et les dernieres
# lignes du flux, dans leur ordre. ⚠ BORNE, ET C'EST LE BUT : un installeur qui compile (cargo)
# ecrit des Mo ; le journal recoit au plus EXCERPT_STDERR_LINES + EXCERPT_STDOUT_LINES lignes de
# EXCERPT_LINE_MAX caracteres par convergence, les plus recentes quand il y en a plus.
EXCERPT_STDERR_LINES = 30
EXCERPT_STDOUT_LINES = 10
EXCERPT_TAIL = 5
EXCERPT_LINE_MAX = 400
FAILURE_LINE = re.compile(r"error|erreur|fatal|panic|failed|ECHOU|REFUSE", re.IGNORECASE)

# ⚠ UN JETON PEUT ARRIVER DANS LA SORTIE, ET IL NE PASSE PAS AU JOURNAL. Ce service n'OUVRE aucun
# secret, mais l'unite peut lui poser `FORGE_TOKEN`, et `subprocess.run` sans `env=` le transmet au
# convergeur et aux installeurs qu'il lance : un installeur bavard peut l'imprimer, dans une URL ou
# tel quel. Avant d'etre tronquee puis journalisee, chaque ligne retenue perd donc la valeur exacte
# de `FORGE_TOKEN`, l'identite d'une URL (`scheme://user:secret@`), la valeur des parametres qui
# portent un secret (`token=`, `password=`, ...) et celle d'un en-tete `Authorization:`.
# Masquer AVANT de tronquer : une coupe au milieu d'un jeton laisserait sa moitie que le motif ne
# reconnait plus.
#
# ⚠ LES MOTIFS NE VOIENT QU'UNE FENETRE, ET LEURS QUANTIFICATEURS SONT BORNES. Une ligne de 3 Mo sans
# `://` faisait d'un schema en `*` un balayage quadratique : l'executeur ne repondait plus (plus de
# deux minutes mesurees avant interruption). La valeur exacte de `FORGE_TOKEN` est retiree de la
# ligne ENTIERE (un `replace`, lineaire) ; les motifs ne lisent que les REDACT_WINDOW premiers
# caracteres, dont le journal ne garde que EXCERPT_LINE_MAX — un secret qui commence dans la
# partie gardee y est reconnu tant qu'il fait moins de REDACT_WINDOW - EXCERPT_LINE_MAX caracteres.
REDACT_WINDOW = EXCERPT_LINE_MAX + 1024
_REDACTIONS = (
    (re.compile(r"\b([a-z][a-z0-9+.-]{0,31}://)[^/\s@]{1,1024}@", re.IGNORECASE), r"\1***@"),
    (re.compile(r"\b((?:access_|private_|auth_)?token|password|passwd|secret|api[_-]?key|"
                r"signature|sig)=[^&\s\"']+", re.IGNORECASE), r"\1=***"),
    (re.compile(r"(authorization:\s*(?:(?:token|bearer|basic)\s+)?)\S+", re.IGNORECASE), r"\1***"),
)


def redact(line):
    """
    The first REDACT_WINDOW characters of a line of converger output, every secret this module
    can name masked.
    """
    if FORGE_TOKEN:
        line = line.replace(FORGE_TOKEN, "***")
    cut = len(line) > REDACT_WINDOW
    line = line[:REDACT_WINDOW]
    for pattern, repl in _REDACTIONS:
        line = pattern.sub(repl, line)
    return line, cut


def _pick(text, cap):
    """The failure lines and the last EXCERPT_TAIL lines of one stream, in order, at most `cap`."""
    lines = [ln for ln in (text or "").splitlines() if ln.strip()]
    tail_from = len(lines) - EXCERPT_TAIL
    picked = [ln for i, ln in enumerate(lines) if i >= tail_from or FAILURE_LINE.search(ln)]
    return picked[-cap:], len(lines)


def failure_excerpt(stdout, stderr):
    """
    What a refused convergence leaves in the journal: (lines, kept, total).

    Each line is tagged with its stream, redacted, then cut to EXCERPT_LINE_MAX characters.
    """
    err, n_err = _pick(stderr, EXCERPT_STDERR_LINES)
    out, n_out = _pick(stdout, EXCERPT_STDOUT_LINES)
    lines = []
    for stream, picked in (("stderr", err), ("stdout", out)):
        for ln in picked:
            ln, cut = redact(ln.rstrip())
            if cut or len(ln) > EXCERPT_LINE_MAX:
                ln = ln[:EXCERPT_LINE_MAX] + " [... ligne tronquee]"
            lines.append(f"{stream}| {ln}")
    return lines, len(lines), n_err + n_out


def serve_converge(conn):
    """
    Un geste, aucun argument.

        -> (la connexion suffit ; rien n'est lu sur le fil)
        <- "OK:<sha applique>"
        <- "FAIL:<cause>"                    (refus du service : no_forge, forge_unreachable, busy,
                                              converger_absent)
        <- "FAIL:converger_failed:<code>"   (code de sortie du convergeur ; 2 = manifeste refuse,
                                              que le reconciliateur gele jusqu'au merge suivant)

    ⚠ LA FORME DE LA LIGNE EST UN CONTRAT : `Fleet.Admiral.ToolchainReconciler` lit le code apres
    `converger_failed:`, et son temoin rejoue la ligne ecrite ici.

    ⚠ RIEN N'EST LU SUR LE FIL, ET C'EST DELIBERE. La socket dit le verbe, la forge dit le contenu.
    Un `readline` ici rouvrirait la seule surface par laquelle un appelant pourrait influer sur ce
    que root execute.
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")

    def done(status):
        try:
            wire.write(f"{status}\n")
            wire.flush()
        except OSError:
            log(f"reponse non remise, client parti : {status.split(':')[0]}")

    pid, uid, _gid = peer_of(conn)
    login = login_of(uid) or f"uid:{uid}"

    if not FORGE_BASE_URL:
        log("aucun FORGE_BASE_URL — impossible de savoir ce que le conteneur declare")
        return done("FAIL:no_forge")

    try:
        sha = head_of_branch()
    except (urllib.error.URLError, TimeoutError, socket.timeout, ValueError, OSError) as exc:
        log(f"tete de {BRANCH} illisible pour {login} ({exc})")
        return done("FAIL:forge_unreachable")

    # ⚠ NON BLOQUANT, ET LA DISTINCTION COMPTE. Une convergence deja en vol n'est pas un echec :
    # elle applique le MEME etat declare. Faire attendre l'appelant rendrait « occupe »
    # indiscernable de « pendu » — et le reconciliateur reessaie de toute facon a la passe suivante.
    if not _gesture_lock.acquire(blocking=False):
        log(f"{login} (pid {pid}) demande une convergence — une autre est deja en vol")
        return done("FAIL:busy")

    try:
        log(f"{login} (pid {pid}) demande la convergence d'outillage — tete {BRANCH} = {sha}")
        proc = subprocess.run(  # noqa: S603 -- argv fixe, le seul argument vient de la forge
            [CONVERGE_BIN, sha],
            capture_output=True,
            text=True,
            # ⚠ LA SORTIE N'EST PAS GARANTIE UTF-8 : un installeur, un `sh` qui lit un binaire. En
            # strict, le decodage levait et la requete partait sans verdict — le reconciliateur
            # redemandait au tick suivant, a l'infini (beta : 718 convergences par jour).
            errors="replace",
            timeout=None,
            check=False,
        )
    except OSError as exc:
        log(f"{CONVERGE_BIN} injoignable ({exc})")
        return done("FAIL:converger_absent")
    finally:
        _gesture_lock.release()

    if proc.returncode != 0:
        excerpt, kept, total = failure_excerpt(proc.stdout, proc.stderr)
        log(f"convergence REFUSEE pour {login} (code {proc.returncode}) — "
            f"{kept} ligne(s) de sortie retenue(s) sur {total} :")
        for line in excerpt or ["(aucune sortie)"]:
            log(f"  {line}")
        return done(f"FAIL:converger_failed:{proc.returncode}")

    log(f"convergence appliquee pour {login} — {sha}")
    return done(f"OK:{sha}")


def serve_forever(srv):
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=_guarded, args=(conn,), daemon=True).start()


def _guarded(conn):
    try:
        conn.settimeout(REQUEST_TIMEOUT)
        serve_converge(conn)
    except Exception as exc:  # noqa: BLE001 -- one bad request must never take the door down
        log(f"requete abandonnee: {exc}")
    finally:
        try:
            conn.close()
        except OSError:
            pass


def main():
    # ⚠ ICI L'EXIGENCE EST LE PRIVILEGE LUI-MEME, pas un acces : sans root ce service n'a rien a
    # offrir, et sa socket serait un decor qui refuse tout.
    if os.geteuid() != 0:
        log("je ne tourne pas en root — ce service EXISTE pour porter le seul geste privilegie "
            "de cette machine, il n'a rien a offrir sans lui")
        return 1
    if not FORGE_BASE_URL:
        log("aucun FORGE_BASE_URL — ce service ne saurait pas ce que le conteneur declare")
        return 2

    srv = lcars_socket.bind(SOCKET_PATH, SOCKET_GROUP, SOCKET_MODE, prefix="lcars-privileged")
    log(f"a l'ecoute sur {SOCKET_PATH} (0{SOCKET_MODE:o} root:{SOCKET_GROUP})")
    serve_forever(srv)
    return 0


if __name__ == "__main__":
    sys.exit(main())
