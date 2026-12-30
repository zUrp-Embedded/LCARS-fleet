#!/usr/bin/env python3
# PROTO-V2 — the root side of `lcars catalogue install`: it holds the authority, the caller proves nothing
#         + `roles.sock` (un jeton de role), `probe-token.sock` (le jeton forge d'une probe),
#         `deposit.sock` (la boite de depot du deck), `entrance.sock` (une entree privee du deck a
#         enregistrer sur son client OAuth2) et `ready-room.sock` (l'envoi d'un projet vers la ready
#         room d'un autre)
#
# ─── WHY THIS PROCESS EXISTS ────────────────────────────────────────────────────────────────────
#
# IF THE CALLER'S SHELL HELD THE TOKEN, HOLDING IT WOULD BE THE PROOF -- so the token's mode would
# become the gate, so a unix group would have to carry `is_admin`, so a converger would have to
# project it, so a poll would have to refresh it, so a drift repair would have to fix consoles born
# before the projection. Split proving from executing and the whole chain is unnecessary: the
# caller holds nothing and proves nothing.
#
# NO SEAT IS PRIVILEGED -- not a name, not a uid, not a group. A path that skipped the question
# "because it is the seat" would be a second gate, therefore a second truth, therefore the drift
# again.
#
# WHY PYTHON, AND IT IS A DECISION: bash can neither listen on a unix socket nor call
# `getsockopt(SO_PEERCRED)`, and `socat` does not propagate the peer's credentials. Stdlib only, so
# this costs no new dependency.

import base64
import contextlib
import grp
import hashlib
import ipaddress
import json
import os
import pwd
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

# ⚠ LE MODULE VOISIN, PAS UN PAQUET : `lcars_socket.py` est POSE a cote de ce fichier par les deux
# rails, et c'est ce qui rend l'import valide sans installation.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lcars_facts  # noqa: E402 -- meme condition : le module voisin, pose par les deux rails
import lcars_socket  # noqa: E402 -- apres le sys.path, c'est la condition de l'import

# ⚠ SOUS `/run/lcars/authority/`, PAS `/run/lcars/` : ce service n'est pas root et ne peut rien
# creer dans un `0755 root:root`. Le repertoire est declare au manifeste ET au `tmpfiles.d` — `/run`
# est un tmpfs, ce qui n'y est pas declare ne se refait pas au reboot.
SOCKET_PATH = os.environ.get("LCARS_CATALOGUE_SOCKET", "/run/lcars/authority/catalogue.sock")
# THE SOCKET'S ACL CARRIES NO AUTHORIZATION -- it only bounds who may KNOCK. Opening it to the world
# would grant nobody anything, but it would offer this process to every account on the container for no gain.
SOCKET_GROUP = lcars_facts.get("LCARS_FLEET_GROUP")
SOCKET_MODE = 0o660
# ⚠ UNE SOCKET PAR VERBE, ET LE VERBE EST LE CANAL : le service sait quel code lancer par la socket
# d'ARRIVEE, jamais par un mot lu sur le fil.
ROLES_SOCKET_PATH = os.environ.get(
    "LCARS_ROLES_SOCKET", os.path.join(os.path.dirname(SOCKET_PATH), "roles.sock"))
# ⚠ `FORGE_ROLE_TOKENS_DIR`, LE NOM DU CONTRAT COTE CONSOMMATEURS, ET PAS UN NOM A NOUS : en
# multi-forge, un operateur qui le pose pour un profil secondaire alignerait le runtime tout en
# laissant CE service lire le repertoire de la forge primaire — des gestes vises sur la seconde
# forge presentant les jetons de la premiere.
ROLE_TOKENS_DIR = os.environ.get("FORGE_ROLE_TOKENS_DIR", "/opt/lcars/var/tokens")
FORGE_ORG = lcars_facts.get("LCARS_FORGE_ORG")
HUMANS_TEAM = lcars_facts.get("LCARS_HUMANS_TEAM")

# Un nom de compte de role est un nom de compte forge, et il devient un CHEMIN juste en dessous.
ROLE_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
MASTER_TOKEN_FILE = os.environ.get("LCARS_MASTER_TOKEN_FILE", "/opt/lcars/var/tokens/forge-master.token")
GESTURES = os.environ.get("LCARS_FORGE_GESTURES", "/opt/lcars/forge-gestures.sh")
FORGE_BASE_URL = os.environ.get("FORGE_BASE_URL", "")
HTTP_TIMEOUT = int(os.environ.get("LCARS_CATALOGUE_HTTP_TIMEOUT", "15"))
# Le temps accorde a un pair pour FORMULER sa demande, pas pour que le geste s'accomplisse.
REQUEST_TIMEOUT = int(os.environ.get("LCARS_CATALOGUE_REQUEST_TIMEOUT", "30"))

# ─── LA BOITE DE DEPOT ──────────────────────────────────────────────────────────────────────────
#
# ⚠ CETTE PORTE N'EST PAS LES DEUX AUTRES, ET LA DIFFERENCE EST L'IDENTITE. `catalogue.sock` et
# `roles.sock` ne croient QUE le noyau : `SO_PEERCRED` nomme l'appelant et rien de ce qui arrive sur
# le fil ne peut le contredire. Ici l'appelant est le DECK — un service, pas une personne — et
# l'humain est celui que la forge a nomme a la porte OIDC. Le login arrive donc SUR LE FIL, affirme
# par un pair que le noyau, lui, nomme.
#
# ⚠ ET CE SERVICE NE REJUGE PAS L'IDENTITE, C'EST UN ARBITRAGE (user, 2026-09-18). Le deck REFUSE
# d'ouvrir une session sans la forge : l'appartenance a l'equipe est deja etablie quand la requete
# arrive ici. La redemander ne fermerait aucun scenario reel — la liste des projets proposes vient
# des pods de la fleet de cette personne, donc d'un projet sur lequel elle travaille — et un deck
# compromis affirmerait de toute facon un login legitime. La fraicheur d'une session et un poste
# non verrouille sont la securite du DECK ; ce service en est le client, il reste a sa place.
#
# CE QUE CE SERVICE GARDE, parce que c'est SA responsabilite et pas celle du voisin :
#   · le pair DOIT etre le compte du deck, pas n'importe quel membre du groupe ;
#   · le nom DOIT etre un nom de fichier, jamais un chemin — il devient un chemin dans le depot ;
#   · la taille DOIT tenir dans la borne, mesuree sur le fichier et pas sur ce qu'on annonce ;
#   · le contenu DOIT correspondre a l'empreinte annoncee — deux recits qui se contredisent valent
#     mieux qu'un seul qu'on croit ;
#   · le depot du projet DOIT exister : on ne cree pas un depot de projet.
#
# Et le depot est ecrit AU NOM de cet humain (auteur du commit) par le compte systeme (committer).
DEPOSIT_SOCKET_PATH = lcars_facts.get("LCARS_DEPOSIT_SOCKET")
# ⚠ LE GROUPE DE CE SERVICE, ET LE DECK LE RECOIT A L'EXEC. Trois groupes etaient possibles et deux
# sont refuses : `fleet` donnerait au deck les jetons de role, et `lcars-console` ne s'accorde par
# ADHESION a personne (MUR 5 ter : il se donne par `setpriv --groups`, jamais par `usermod -aG`).
# Reste le groupe de ce service : il ne porte que ses propres portes — ses secrets sont fermes au
# proprietaire (`/opt/lcars/var/tofu` en 0700) ou ouverts a `fleet` (`var/tokens` en 0710) — et
# `console-landing.sh` le passe au deck au lancement, comme il lui passe deja `lcars-console`.
# D'ou le repertoire A PART : `lcars_socket.bind` donne au PARENT le groupe qu'on lui passe, donc
# poser cette socket dans `/run/lcars/authority` retirerait `fleet` des deux autres portes.
# LE GROUPE SE DERIVE DU COMPTE, il ne se declare pas une seconde fois (MUR 13).
DEPOSIT_SOCKET_GROUP = lcars_facts.get("LCARS_AUTHORITY_USER")
DEPOSIT_PEER = lcars_facts.get("LCARS_SYSTEM_USER")
# LA DESTINATION EST LE DEPOT DU PROJET, ET SA FACE WORKSHOP. Un projet a UN depot sur la forge et
# trois faces qui sont trois BRANCHES de ce depot (`lib/fleet/layout.ex`) ; la ready room est un
# repertoire de la face workshop. Le chemin ne porte ni login ni horodatage : le commit porte deja
# l'auteur et la date, les repeter dans le chemin serait une seconde verite qui derive.
# ⚠ LE NOM DE LA BRANCHE EST FIGE, ET IL NE SE LIT PAS DANS L'ENVIRONNEMENT. L'autorite est
# `Fleet.Layout.workshop_branch/0` ; cette copie est un miroir, tenu par le mur
# `layout.workshop_branch_single_source` — meme regle que la branche d'outillage, pour la meme
# raison : un nom que la moitie du rail peut retuner est un rail qui se fend en silence.
WORKSHOP_BRANCH = "workshop"
# La ready room est un repertoire de cette face, et ce service en est le seul ecrivain : le nom vit
# ICI, une fois. Le deck ne le recopie pas — il lit le chemin que ce service lui rend.
READY_ROOM_DIR = "ready-room"
# ⚠ L'ORG D'UN PROJET EST LE NOM DU CATALOGUE QUI LE DECLARE, et elle est fixee a vie. Le pod ne
# rend que le slug : c'est ici qu'on retrouve l'org, en demandant a la forge lequel des catalogues
# INSTALLES porte ce depot. Deviner l'org serait une table de correspondance, donc une seconde
# verite ; demander a la forge ne peut pas deriver.
CATALOGUES_DIR = lcars_facts.get("LCARS_CATALOGUES_DIR")
# ⚠ LE CATALOGUE LIVRE PORTE DES PROJETS, ET IL N'EST DANS AUCUN REPERTOIRE D'INSTALLATION. Il vit
# dans la release (`priv/catalogue`), fermee a ce service ; le produit le met EN TETE de sa liste
# (`Fleet.Catalogue.installed_roots/0` : `[root() | installed_dirs()]`). Sans lui, tout projet du
# catalogue par defaut repondait `unknown_project` (mesure sur un banc le 2026-09-23). Le nom est un
# miroir de `@bundled_name`, tenu par le mur `layout.deposit_names_single_source`.
BUNDLED_CATALOGUE = "fleet"
# LA ZONE DE TRANSIT : le deck y ecrit le fichier, ce service l'y lit, et RIEN d'autre n'en sort.
# Sur disque et jamais sous `/run` — c'est un tmpfs, donc 50 Mo de transit y seraient 50 Mo de RAM.
DEPOSIT_SPOOL = lcars_facts.get("LCARS_DEPOSIT_SPOOL")
# Le temps d'un depot n'est pas le temps d'une question : 50 Mo ne traversent pas en 15 secondes.
DEPOSIT_HTTP_TIMEOUT = int(os.environ.get("LCARS_DEPOSIT_HTTP_TIMEOUT", "300"))
# Le compte qui POUSSE. L'humain est l'auteur, ce compte est le committer : c'est exactement la
# distinction que git porte depuis toujours — quelqu'un a fait le travail, quelqu'un d'autre l'a
# applique — et elle dit la verite des deux cotes sans inventer de jeton personnel.
SYSTEM_ACCOUNT = lcars_facts.get("LCARS_SYSTEM_ACCOUNT")
SYSTEM_TOKEN_FILE = os.environ.get(
    "LCARS_SYSTEM_TOKEN_FILE", os.path.join(ROLE_TOKENS_DIR, f"{SYSTEM_ACCOUNT}.gitea_token"))
# Le courriel decide de ce que la forge AFFICHE : un commit dont l'adresse d'auteur est celle du
# compte est rattache a la personne, avec son profil. Une adresse inventee rendrait un auteur
# orphelin, et la trace visible — celle qu'un humain lit sans requete — serait perdue.
HUMAN_EMAIL_DOMAIN = os.environ.get("LCARS_HUMAN_EMAIL_DOMAIN", "lcars.local")
# 50 Mo, la meme borne des deux cotes. Elle vit dans le code des deux processus et se surcharge par
# l'environnement : une borne que le deck croit plus haute que la porte ne fait que deplacer le
# refus, elle ne laisse rien passer.
# ⚠ LE PLAFOND EST UN REGLAGE, PAS UNE RECOMPILATION : le fait porte le defaut, l'installeur le
# transporte quand l'operateur le change, et l'environnement gagne sur le fait.
DEPOSIT_MAX_BYTES = int(lcars_facts.get("LCARS_DEPOSIT_MAX_BYTES"))
# Une ready room que personne ne purge finit par etre longue : on la parcourt page par page, mais
# pas indefiniment — au-dela, le remplacement se dit impossible plutot que de boucler.
DEPOSIT_LISTING_MAX = int(os.environ.get("LCARS_DEPOSIT_LISTING_MAX", "5000"))
# UN CHEMIN RELATIF SOUS LA READY ROOM : un dossier depose garde sa forme. Il devient des segments
# d'URL et un chemin dans le depot, donc chaque segment est juge seul (`deposit_path`) : ni vide, ni
# cache (`.` en tete, ce qui couvre `..` et `.git`), ni caractere de controle ou de format, ni ce
# que Windows refuse dans un nom — le depot se clone aussi chez un humain sous Windows. Le reste de
# l'Unicode passe : un `é` ou un `_` est un nom, pas une menace.
# ⚠ EN OCTETS, PAS EN CARACTERES : un nom de fichier vaut 255 octets au plus sur Linux, et 128 `é`
# en font 256. Le commit passe par l'API, mais la face ne se clone plus nulle part (« File name too
# long »). 240 laisse la place au suffixe du renommage de harnais.
DEPOSIT_SEGMENT_MAX_BYTES = 240
DEPOSIT_DEPTH_MAX = 8
DEPOSIT_FORBIDDEN = frozenset('\\:*?"<>|')
# Les noms que Windows reserve, quelle que soit l'extension : un seul dans la face, et aucun clone
# Windows ne s'en extrait plus (« invalid path »).
DEPOSIT_WINDOWS_RESERVED = frozenset(
    ["con", "prn", "aux", "nul"] + ["com%d" % i for i in range(1, 10)] + ["lpt%d" % i for i in range(1, 10)])
# ⚠ UN NOM QUE LE HARNAIS D'UN AGENT CHARGE DE LUI-MEME NE SE DEPOSE PAS TEL QUEL. Claude Code lit un
# `CLAUDE.md` des qu'il travaille dans son repertoire, Codex un `AGENTS.md` : l'un d'eux dans la ready
# room, ce sont des consignes donnees a l'architect sans qu'il les ait demandees. On ne refuse pas —
# l'humain a voulu deposer ce fichier — on le RENOMME, et le chemin rendu au deck le dit. Liste
# courte, comparee sans la casse : c'est un garde-fou sur le nom, pas un filtre de contenu.
# Au moins la liste de la garde de livraison (`@harness_files`, `Fleet.Workflow.DeliverableGate`),
# qui refuse ces noms a la sortie : le mur `layout.deposit_names_single_source` le tient. `AGENTS.md`
# en plus, par prudence : le harnais de la fleet ne le charge pas, un autre le ferait.
HARNESS_NAMES = ("CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "AGENTS.override.md", "GEMINI.md")
HARNESS_SUFFIX = ".safety"
# Le login affirme devient lui aussi un segment de chemin : meme forme que partout ailleurs.
LOGIN_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
# ─── L'ENVOI ENTRE PROJETS ──────────────────────────────────────────────────────────────────────
#
# Un projet envoie un fichier dans la ready room d'un autre : l'architect de A le demande par son
# outil (`ready_room_send`), et c'est le RUNTIME de son humain qui frappe ici — hors du pod, qui ne
# voit ni cette socket ni la forge. La ready room a UN ecrivain, cette porte : l'envoi passe par les
# memes regles que la boite de depot (nom, harnais, borne, empreinte, projet, remplacement, auteur).
#
# ⚠ L'IDENTITE NE VOYAGE PAS SUR LE FIL, ET C'EST CE QUI SEPARE CETTE PORTE DE `deposit.sock`. La,
# le deck affirme un login que sa porte OIDC a etabli ; ici, le login est celui que le NOYAU nomme
# (`SO_PEERCRED`), et il doit etre du groupe de la fleet, que le convergeur tient depuis l'equipe
# `humans` (`in_fleet_group`) — la meme question que `roles.sock`, sans appel a la forge. Ce que
# cette porte permet, cet humain le peut deja par le deck.
#
# ⚠ LE PROJET SOURCE, LUI, EST AFFIRME — par le runtime de cet humain. Il ne decide RIEN : il est
# ecrit dans la remorque `Deposit-Via`, a cote de `Deposited-by`, que personne ne peut contrefaire.
#
# Meme repertoire et meme groupe que `catalogue.sock` et `roles.sock` (`fleet`, les humains du
# conteneur) : une socket par verbe, et le verbe est le canal.
READY_ROOM_SOCKET_PATH = os.environ.get(
    "LCARS_READY_ROOM_SOCKET", os.path.join(os.path.dirname(SOCKET_PATH), "ready-room.sock"))
# ⚠ LE CONTENU ARRIVE PAR LA SOCKET, PAS PAR UNE ZONE DE TRANSIT PARTAGEE. Le runtime tourne sous
# l'humain, cette porte sous le compte d'autorite : un repertoire ecrit par l'un et lu par l'autre
# demanderait un groupe commun et une garde de frontiere de plus. La porte ecrit ce qu'elle lit dans
# un fichier ANONYME (`TemporaryFile`, sans nom sur le disque) : personne ne peut le designer, le
# remplacer ni le laisser trainer — il disparait a la fermeture, echec et mort du process compris.
# Sur disque et pas sous `/run` (tmpfs), pour la meme raison que la zone du deck.
SEND_TMP_DIR = os.environ.get("LCARS_READY_ROOM_TMP", "/var/tmp")
# `<org>/<slug>` : l'org est un nom de catalogue, le slug un nom de projet (`NAME_RX`).
SOURCE_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*/[a-z0-9][a-z0-9-]*")
# Une ligne d'en-tete, pas un flux : au-dela, ce n'est pas une requete de cette porte.
SEND_HEADER_MAX = 4096
# ⚠ UNE BORNE QUI NE COMPTE PAS LES ENVOIS EN COURS N'EN EST PAS UNE : N connexions annoncant chacune
# 50 Mo poseraient N x 50 Mo de fichiers anonymes, invisibles a tout nettoyage. Quelques envois a la
# fois, et le suivant se refuse (`busy`) au lieu d'attendre.
SEND_CONCURRENT_MAX = int(os.environ.get("LCARS_READY_ROOM_CONCURRENT", "4"))
_send_slots = threading.BoundedSemaphore(SEND_CONCURRENT_MAX)
# Le delai de `_guarded` vaut PAR LECTURE : un client qui enverrait un octet toutes les 29 s tiendrait
# son thread et sa place indefiniment. L'echeance porte sur le contenu ENTIER.
SEND_READ_DEADLINE = int(os.environ.get("LCARS_READY_ROOM_READ_DEADLINE", "300"))

# A CITED COPY of the Elixir authority, not a second one: this executor cannot share the literal.
#
# ⚠ AND THE TRANSCRIPTION IS NOT MECHANICAL. In Python `^...$` is NOT `\A...\z`: `$` also matches
# before a trailing newline, so `web-demo\n` -- exactly what arrives from a line-oriented socket --
# would pass. `fullmatch` on an already-stripped value is the form that means what it says.
NAME_RX = re.compile(r"[a-z0-9][a-z0-9-]*")
# Le prefixe des comptes systeme (`system_<role>`, `@system_tier` de `Fleet.CapProfile`) : jamais un
# nom de catalogue.
RESERVED_CATALOGUE = "system"

# ⚠ THE VALIDATION IS THIS PROCESS'S OWN RESPONSIBILITY, and it is not defence in depth: the name
# becomes a PATH under which this process runs `mkdir -p`, `cp -r` and `tofu apply`. The upstream
# check that also refuses the form is INCIDENTAL -- its job is a catalogue's coherence, not a path's
# safety, and it may legitimately change without anyone thinking about this process.

# ONE GESTURE AT A TIME, AND WE REFUSE RATHER THAN QUEUE. Same choice as `with_apply_lock`'s
# `flock -n` below us: a caller made to wait would get its verdict when the other one finished, on a
# forge that moved under it. Refusing gives it a sentence it can act on.
_gesture_lock = threading.Lock()


def log(msg):
    print(f"[lcars-catalogue] {msg}", file=sys.stderr, flush=True)


def peer_of(conn):
    """
    The connected peer's (pid, uid, gid), as stated by the kernel.

    This is the whole identity story. Nothing here parses anything the caller sent.
    """
    raw = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
    return struct.unpack("3i", raw)


def login_of(uid):
    """
    The unix login for a uid, or None.

    THE UNIX NAME **IS** THE FORGE LOGIN. The converger creates accounts with
    `useradd -- "$login"`, verbatim from the forge -- so no mapping table exists, and none is wanted:
    a table is a second truth that drifts from the first.
    """
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return None


class NoAuthority(Exception):
    """
    This container has no usable site-admin credential -- or no fleet group for `in_fleet_group`
    to read: both are a lack of the CONTAINER, re-posed by an admin, never the caller's fault.

    ⚠ IT IS A CAUSE OF ITS OWN, NEVER MERGED INTO `OSError`. A bare `open()` whose caller catches
    `OSError` -- which `FileNotFoundError` and `PermissionError` both inherit from -- turns an
    absent, unreadable, empty or REVOKED token into `forge_unreachable`, and tells the operator
    "the forge is perhaps restarting, retry" about a forge in perfect health (measured 2026-08-24,
    all four cases).

    The two remedies are OPPOSITE, which is what makes the merge expensive: a mute forge is retried,
    a missing authority is RE-POSED by an admin. Nothing the operator can do fixes the first, and
    retrying forever fixes neither.
    """


def master_token():
    """
    The site-admin credential, read fresh at each request.

    Read at each request and not cached at startup, so a rotated token is picked up without a
    restart. Raises NoAuthority when this container cannot produce one -- never a bare OSError, which the
    caller would read as "the forge did not answer".
    """
    try:
        with open(MASTER_TOKEN_FILE, "r", encoding="utf-8") as fh:
            token = fh.read().strip()
    except OSError as exc:
        raise NoAuthority(f"{MASTER_TOKEN_FILE} illisible ({exc.strerror})") from exc
    # ⚠ VIDE N'EST PAS ABSENT, ET C'EST LE MEME MANQUE. Un fichier vide part sur le fil comme un
    # en-tete sans jeton, la forge rend 401, et sans ce garde la cause devient « forge muette ».
    # `forge-gestures.sh cmd_install` fait le meme controle de son cote.
    if not token:
        raise NoAuthority(f"{MASTER_TOKEN_FILE} est VIDE")
    return token


def forge_is_admin(login):
    """
    Does the forge say this login is a site admin?

    Raises on any non-answer -- the caller turns that into a refusal that says "I could not ask",
    never "you are not admin". FAIL-CLOSED, and the two causes stay distinct: a refusal naming the
    wrong cause sends the operator to fix something that is not broken.

    ⚠ THIS READ REQUIRES A SITE-ADMIN READER, and that is the constraint the whole design turns on.
    Measured on Gitea 1.26.1: for an anonymous reader and for the system token, `is_admin` on
    `/api/v1/users/<login>` is PRESENT and FALSE for an account that really is admin. The field is
    not masked -- it is lied about. Only a site-admin reader gets the truth, which is why the token
    lives in this process and cannot live in the caller's.
    """
    url = f"{FORGE_BASE_URL.rstrip('/')}/api/v1/users/{urllib.parse.quote(login, safe='')}"
    req = urllib.request.Request(url, headers={"Authorization": f"token {master_token()}"})
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            return bool(json.load(resp).get("is_admin"))
    except urllib.error.HTTPError as exc:
        # ⚠ 401/403 EST UNE REPONSE, ET ELLE PARLE DE NOUS. La forge a repondu, clairement : le
        # jeton qu'on lui presente ne vaut rien -- revoque, expire, ou jamais valide. Le ranger dans
        # « pas de reponse » ferait reessayer l'operateur sur une forge qui vient de refuser, et
        # `HTTPError` DERIVE de `URLError` : un `except URLError` seul l'y rangerait.
        if exc.code in (401, 403):
            raise NoAuthority(f"la forge REFUSE le jeton de ce conteneur (HTTP {exc.code})") from exc
        raise


def in_fleet_group(login):
    """
    Ce login est-il membre du groupe unix de la fleet (`SOCKET_GROUP`, le fait `LCARS_FLEET_GROUP`) ?

    C'est la question des trois portes que frappe le runtime d'un humain — `roles.sock`,
    `probe-token.sock`, `ready-room.sock` — et elle ne part PAS vers la forge (le capitaine, le
    2026-11-30 : « la verif forge, c'est pour les tools admin »). La forge reste juge de l'ADMINITE,
    sur `catalogue.sock` (`forge_is_admin`) ; l'appartenance, le systeme la sait deja : le convergeur
    (`human-converger.sh`) tient ce groupe depuis l'equipe `humans` de la forge, et c'est le groupe
    meme qui borne qui peut frapper a ces sockets. Membre par le groupe PRINCIPAL ou comme membre
    SECONDAIRE : les deux font la meme adhesion pour le noyau.

    Le login vient du noyau (`SO_PEERCRED`, `login_of`), jamais du fil. Le groupe est relu dans la base
    a chaque demande, pas dans les groupes du process appelant : un `gpasswd -d` du convergeur mord a
    la requete suivante, meme sur un process qui porte encore le groupe.

    ⚠ LE RISQUE ASSUME, ET IL EST VOULU. Un humain retire de l'equipe sur la forge garde l'acces aux
    trois portes jusqu'au tour suivant du convergeur (`LCARS_CONVERGER_INTERVAL`, 30 s par defaut), et
    non plus jusqu'a la requete suivante. Et le convergeur ne revoque jamais certains membres du
    groupe — un compte qui ouvre un shell root par sudo, l'uid du siege, l'humain de bootstrap : ceux-la
    gardent ces portes meme hors de l'equipe. Les deux premiers tiennent deja la machine, l'acces n'en
    grandit pas ; le troisieme y a ete pose par l'installation, pas par l'equipe.
    En echange, plus aucune demande de jeton n'attend la forge — deux appels HTTP par demande, jusqu'a
    15 s chacun, quand elle se figeait.

    Leve `NoAuthority` si le groupe n'existe pas sur ce conteneur : c'est un manque du CONTENEUR, que
    l'operateur repose, jamais un « tu n'es pas de la fleet » dit a l'appelant.
    """
    try:
        groupe = grp.getgrnam(SOCKET_GROUP)
    except KeyError as exc:
        raise NoAuthority(f"le groupe de la fleet « {SOCKET_GROUP} » n'existe pas sur ce conteneur") from exc
    try:
        compte = pwd.getpwnam(login)
    except KeyError:
        return False
    return compte.pw_gid == groupe.gr_gid or login in groupe.gr_mem


def serve_role_token(conn):
    """
    One request, one role token — or one named cause.

        -> <role account>
        <- the token, one line
        <- "FAIL:<cause>"

    ⚠ CE QU'ON REND EST UN CREDENTIAL, ET C'EST UN RECUL ASSUME PAR RAPPORT A `catalogue.sock`.
    La, le service AGIT et rien ne sort ; ici il DONNE. Ce qui le rend defendable est le point de
    depart, pas une propriete absolue : aujourd'hui le fichier est lisible par tout humain du
    conteneur. Une socket qui sait QUI a demande est strictement meilleure — mais le jeton s'exerce
    encore hors du chemin audite, et pretendre l'inverse serait une survente.

    Qui peut demander : un compte unix membre du groupe de la fleet (`in_fleet_group`), le groupe que
    le convergeur tient depuis l'equipe `humans`. La forge n'est pas interrogee : une demande de jeton
    ne l'attend plus, et un retrait de l'equipe mord au tour suivant du convergeur.
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")

    def done(status):
        try:
            wire.write(f"{status}\n")
            wire.flush()
        except OSError:
            log(f"reponse non remise, client parti : {status.split(':')[0]}")

    pid, uid, _gid = peer_of(conn)
    login = login_of(uid)
    if login is None:
        log(f"refus roles: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")

    role = wire.readline().rstrip("\r\n")
    conn.settimeout(None)
    if not ROLE_RX.fullmatch(role):
        log(f"refus roles: {login} a demande « {role} » — pas un nom de compte")
        return done("FAIL:bad_role")

    try:
        membre = in_fleet_group(login)
    except NoAuthority as exc:
        log(f"refus roles: ce conteneur n'a pas d'autorite utilisable — {exc}")
        return done("FAIL:no_authority")
    if not membre:
        log(f"refus roles: {login} n'est pas du groupe {SOCKET_GROUP} (tenu par le convergeur depuis "
            f"l'equipe {HUMANS_TEAM} de {FORGE_ORG})")
        return done("FAIL:not_a_worker")

    # ⚠ LE NOM EST VALIDE AVANT DE DEVENIR UN CHEMIN, et c'est la meme responsabilite qu'au verbe
    # catalogue : ce process ouvre le fichier, personne ne le fait a sa place.
    path = os.path.join(ROLE_TOKENS_DIR, f"{role}.gitea_token")
    try:
        with open(path, "r", encoding="utf-8") as fh:
            token = fh.read().strip()
    except OSError as exc:
        log(f"refus roles: {path} illisible pour {login} ({exc.strerror})")
        return done("FAIL:no_role_token")
    if not token:
        log(f"refus roles: {path} est VIDE")
        return done("FAIL:no_role_token")

    log(f"{login} obtient le jeton du role « {role} »")
    return done(token)


# ─── LE JETON D'UNE PROBE ───────────────────────────────────────────────────────────────────────
#
# Une probe est une machine du LAN qui lit la forge et appelle le deck avec un jeton A ELLE. Gitea ne
# cree un jeton qu'en basic auth du compte cible (ou d'un site-admin avec `Sudo`, voie refusee : cf.
# `provision-role-tokens.sh`). D'ou un compte unique `probe`, pose par la recette d'instance avec le
# seed pour mot de passe, et un jeton par machine, nomme `probe-<nom>`.
#
# ⚠ CE SERVICE MINTE, ET C'EST CE QUI GARDE LE MOT DE PASSE ICI. `roles.sock` LIT un jeton deja
# pose par le minteur (root, au boot) ; un jeton de probe se forge a la demande, au moment ou une
# machine s'enregistre. Le seul secret qui ouvre le compte est le seed, que ce service detient deja
# (`forge-seed.pass`, 0600 a lui) : le runtime demande, il ne lit rien.
#
# ⚠ AUCUN SOUS-PROCESSUS : le seed et le jeton ne passent que par la memoire de ce process et le fil
# HTTP. Un `curl -u` les mettrait dans `/proc/<pid>/cmdline`, lisible par tout compte du conteneur.
PROBE_TOKEN_SOCKET_PATH = os.environ.get(
    "LCARS_PROBE_TOKEN_SOCKET", os.path.join(os.path.dirname(SOCKET_PATH), "probe-token.sock"))
# Le compte que la recette pose (`forge-recipe/instance/accounts.tf`, `var.probe_account`) : un
# miroir, tenu egal par `catalogue-executor_probe_test.py`. Ce n'est pas un role du catalogue — ni
# cap-profile, ni pod, hors du roster verrouille.
PROBE_ACCOUNT = "probe"
# Lire un depot et dire qui il est (`GET /user`, ce que la porte du deck demande) : rien d'autre.
PROBE_SCOPES = ("read:repository", "read:user")
PROBE_TOKEN_PREFIX = "probe-"
# Le nom de la machine devient un nom de jeton et un segment d'URL : borne et ferme.
PROBE_NAME_RX = re.compile(r"[a-z0-9-]{1,32}")
# ⚠ LE SEED, PAS UN MOT DE PASSE A PART : la recette pose `probe` avec `var.seed_password`, comme
# tous les comptes de l'instance. `forge-role-passwords.json` est ferme a ce service (0600 root).
SEED_FILE = os.environ.get(
    "LCARS_FORGE_SEED_FILE", os.path.join(lcars_facts.get("LCARS_PRIVATE_DIR"), "forge-seed.pass"))
# Supprimer puis creer n'est pas atomique : deux demandes du meme nom entrelacees laisseraient la
# seconde sur un 422 (« nom deja pris »). Le geste dure quelques requetes, on l'attend.
_probe_lock = threading.Lock()


class ProbeRefused(Exception):
    """Le mint d'un jeton de probe n'a pas abouti ; `args[0]` est la cause du fil."""


def probe_seed():
    """Le seed, relu a chaque demande (une rotation ne demande pas de redemarrage), ou None."""
    try:
        with open(SEED_FILE, "r", encoding="utf-8") as fh:
            seed = fh.read().rstrip("\r\n")
    except OSError as exc:
        log(f"refus probe: {SEED_FILE} illisible ({exc.strerror})")
        return None
    return seed or None


def _probe_call(method, path, auth, body=None):
    """(code HTTP, corps JSON ou None). Une absence de reponse LEVE : c'est `forge_unreachable`."""
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Authorization": auth}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(f"{FORGE_BASE_URL.rstrip('/')}{path}", data=data,
                                 headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as exc:
        return exc.code, None


def mint_probe_token(name, seed):
    """
    Supprime le jeton `probe-<name>` du compte s'il existe, en cree un neuf, le verifie, le rend.

    ⚠ L'ANCIEN EST SUPPRIME, PAS GARDE : une reinstallation remplace la machine, et un jeton du meme
    nom ne peut pas coexister (les noms sont uniques par compte). Le jeton precedent cesse donc de
    valoir des que celui-ci est rendu. Le corps des reponses n'est jamais journalise : celui du POST
    porte le jeton.
    """
    auth = "Basic " + base64.b64encode(f"{PROBE_ACCOUNT}:{seed}".encode("utf-8")).decode("ascii")
    token_name = PROBE_TOKEN_PREFIX + name
    base = f"/api/v1/users/{PROBE_ACCOUNT}/tokens"

    code, _ = _probe_call("DELETE", f"{base}/{token_name}", auth)
    if code in (401, 403):
        raise ProbeRefused("probe_refused", f"DELETE {code}")
    if code not in (204, 404):
        raise ProbeRefused("probe_mint_failed", f"DELETE {code}")

    code, created = _probe_call("POST", base, auth, {"name": token_name, "scopes": list(PROBE_SCOPES)})
    if code in (401, 403):
        raise ProbeRefused("probe_refused", f"POST {code}")
    token = created.get("sha1") if code == 201 and isinstance(created, dict) else None
    if not token:
        raise ProbeRefused("probe_mint_failed", f"POST {code}")

    # Le jeton rendu doit ETRE celui du compte : `GET /user` est ce que la porte du deck lui demandera.
    code, who = _probe_call("GET", "/api/v1/user", f"token {token}")
    if code != 200 or not isinstance(who, dict) or str(who.get("login", "")).lower() != PROBE_ACCOUNT:
        raise ProbeRefused("probe_token_invalid", f"GET /user {code}")
    return token


def serve_probe_token(conn):
    """
    One request, one probe token — or one named cause.

        -> <machine name>             [a-z0-9-]{1,32}
        <- the token of `probe-<name>`, one line
        <- "FAIL:<cause>"

    Qui peut demander : un compte unix membre du groupe de la fleet (`in_fleet_group`), tenu par le
    convergeur depuis l'equipe `humans` — la meme regle que `roles.sock`, donc le runtime d'un humain
    de la fleet. L'appartenance ne demande rien a la forge ; le mint, lui, l'interroge (c'est le geste).
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")

    def done(status):
        try:
            wire.write(f"{status}\n")
            wire.flush()
        except OSError:
            # le statut n'est pas recopie : en cas de succes, c'est le jeton
            log("reponse de probe non remise, client parti")

    pid, uid, _gid = peer_of(conn)
    login = login_of(uid)
    if login is None:
        log(f"refus probe: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")

    # ⚠ LE NOM EST JUGE AVANT TOUTE QUESTION A LA FORGE, appartenance comprise. Seul le terminateur
    # de ligne est retire : `essai\t` n'est pas `essai`.
    name = wire.readline(256).rstrip("\r\n")
    conn.settimeout(None)
    if not PROBE_NAME_RX.fullmatch(name):
        log(f"refus probe: {login} a demande un nom invalide ({len(name)} caracteres)")
        return done("FAIL:bad_name")

    try:
        membre = in_fleet_group(login)
    except NoAuthority as exc:
        log(f"refus probe: ce conteneur n'a pas d'autorite utilisable — {exc}")
        return done("FAIL:no_authority")
    if not membre:
        log(f"refus probe: {login} n'est pas du groupe {SOCKET_GROUP} (tenu par le convergeur depuis "
            f"l'equipe {HUMANS_TEAM} de {FORGE_ORG})")
        return done("FAIL:not_a_worker")

    seed = probe_seed()
    if seed is None:
        return done("FAIL:no_seed")

    try:
        with _probe_lock:
            token = mint_probe_token(name, seed)
    except ProbeRefused as exc:
        cause, detail = exc.args
        log(f"refus probe: « {PROBE_TOKEN_PREFIX}{name} » pour {login} — {cause} ({detail})")
        return done(f"FAIL:{cause}")
    except (urllib.error.URLError, TimeoutError, socket.timeout, ValueError, OSError) as exc:
        log(f"refus probe: la forge n'a pas repondu au mint de « {PROBE_TOKEN_PREFIX}{name} » ({type(exc).__name__})")
        return done("FAIL:forge_unreachable")

    log(f"{login} obtient le jeton « {PROBE_TOKEN_PREFIX}{name} » du compte {PROBE_ACCOUNT}")
    return done(token)


def system_token():
    """
    Le jeton du compte SYSTEME — celui qui pousse, jamais celui qui signe un contenu.

    Lu a chaque requete comme le jeton master, et pour la meme raison : une rotation ne doit pas
    demander un redemarrage. `NoAuthority` et jamais un `OSError` nu — un depot refuse parce que le
    jeton manque et un depot refuse par la forge appellent des gestes opposes.
    """
    try:
        with open(SYSTEM_TOKEN_FILE, "r", encoding="utf-8") as fh:
            token = fh.read().strip()
    except OSError as exc:
        raise NoAuthority(f"{SYSTEM_TOKEN_FILE} illisible ({exc.strerror})") from exc
    if not token:
        raise NoAuthority(f"{SYSTEM_TOKEN_FILE} est VIDE")
    return token


def deposit_message(login, name, digest, via="deck"):
    """
    Le message du commit, et la SECONDE trace.

    L'auteur du commit porte deja l'attribution ; la remorque la reecrit en clair, avec l'empreinte
    du contenu. Elle survit a un rebase, elle se lit sans interroger la forge, et elle se recoupe
    avec le journal de ce service. Deux recits independants : s'ils divergent un jour, on saura
    lequel a menti.

    `via` dit par ou le fichier est arrive : `deck` (la boite de depot), ou le projet `<org>/<slug>`
    qui l'a envoye (`ready-room.sock`).
    """
    return (f"depot({login}): {name}\n"
            f"\n"
            f"Deposited-by: {login}\n"
            f"Deposit-Sha256: {digest}\n"
            f"Deposit-Via: {via}\n")


def deposit_path(name):
    """
    Le chemin, relatif a la ready room, sous lequel ce nom entre — ou None s'il est refuse.

    ⚠ UN ESPACE N'EST PAS UN REFUS : il devient `_`, et le chemin rendu au deck le dit. L'humain
    depose des fichiers nommes par des humains ; les refuser pour un espace le renvoie renommer a la
    main ce que la porte sait renommer seule. Les bords d'un segment sont rognes avant.
    """
    segments = name.split("/")
    if len(segments) > DEPOSIT_DEPTH_MAX:
        return None
    propres = []
    for segment in segments:
        # Le controle se juge AVANT la substitution : `\t` et `\n` sont des blancs, ils deviendraient
        # des `_` au lieu d'etre refuses.
        if any(unicodedata.category(c) in ("Cc", "Cf") or c in DEPOSIT_FORBIDDEN for c in segment):
            return None
        segment = re.sub(r"\s", "_", segment.strip())
        if (not segment or segment.startswith(".") or segment.endswith(".")
                or len(segment.encode("utf-8")) > DEPOSIT_SEGMENT_MAX_BYTES
                or segment.split(".")[0].casefold() in DEPOSIT_WINDOWS_RESERVED):
            return None
        propres.append(segment)
    return "/".join(propres)


def harness_safe(path):
    """
    Le chemin sous lequel le fichier entre dans la ready room : tel quel, ou suffixe s'il est charge
    seul. Le harnais charge aussi ces noms dans un SOUS-dossier, des que l'agent y travaille : c'est
    le dernier segment qui se juge, a toute profondeur.
    """
    dossier, _, nom = path.rpartition("/")
    if nom.casefold() in (n.casefold() for n in HARNESS_NAMES):
        nom += HARNESS_SUFFIX
    return f"{dossier}/{nom}" if dossier else nom


def installed_orgs():
    """
    Les catalogues de cette machine, donc les orgs possibles d'un projet : le LIVRE d'abord, puis
    les installes.

    ⚠ LA MEME LISTE QUE LE PRODUIT, DANS LE MEME ORDRE. `Fleet.Catalogue.installed_roots/0` rend
    `[root() | installed_dirs()]` : le catalogue livre en tete, puis un repertoire par catalogue
    installe. Le livre est dans la release, que ce service ne lit pas ; son nom est donc un miroir
    (`BUNDLED_CATALOGUE`). Pour les installes, le nom se lit dans le manifeste et le repertoire est un
    repli — pas de YAML ici, une seule scalaire est lue par motif.
    """
    noms = [BUNDLED_CATALOGUE]
    try:
        entrees = sorted(os.listdir(CATALOGUES_DIR))
    except OSError as exc:
        log(f"catalogues illisibles ({CATALOGUES_DIR}: {exc.strerror})")
        return noms
    for entree in entrees:
        manifeste = os.path.join(CATALOGUES_DIR, entree, "catalogue.yaml")
        nom = entree
        try:
            with open(manifeste, "r", encoding="utf-8") as fh:
                for ligne in fh:
                    trouve = re.match(r"name:\s*\"?([A-Za-z0-9][A-Za-z0-9-]*)\"?\s*$", ligne)
                    if trouve:
                        nom = trouve.group(1)
                        break
        except OSError:
            continue
        if nom not in noms:
            noms.append(nom)
    return noms


def resolve_project(slug):
    """
    `<org>/<slug>` — l'org est celle du catalogue qui porte ce depot sur la forge.

    Rend le nom complet, ou leve `LookupError` avec une cause : `unknown_project` quand aucun
    catalogue installe ne porte ce depot, `ambiguous_project` quand plusieurs le portent. On ne
    CHOISIT pas a la place de l'humain : l'org d'un projet est fixee a vie, en deviner une reviendrait
    a deposer dans un autre projet que celui qu'il a nomme.
    """
    trouves = []
    for org in installed_orgs():
        url = (f"{FORGE_BASE_URL.rstrip('/')}/api/v1/repos/"
               f"{urllib.parse.quote(org, safe='')}/{urllib.parse.quote(slug, safe='')}")
        req = urllib.request.Request(url, headers={"Authorization": f"token {system_token()}"})
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT):
                trouves.append(f"{org}/{slug}")
        except urllib.error.HTTPError as exc:
            if exc.code in (401, 403):
                raise NoAuthority(f"la forge REFUSE le jeton systeme (HTTP {exc.code})") from exc
            if exc.code != 404:
                raise
    if not trouves:
        raise LookupError("unknown_project")
    if len(trouves) > 1:
        log(f"depot: « {slug} » existe dans {len(trouves)} catalogues : {', '.join(trouves)}")
        raise LookupError("ambiguous_project")
    return trouves[0]


def blob_sha(repo, branch, dossier, nom):
    """
    Le sha du blob DEJA en place dans `dossier`, ou None.

    ⚠ LE LISTAGE DU REPERTOIRE, NI L'ARBRE NI LE CONTENU. Trois formes existaient, deux sont des
    pieges : `GET /contents/<fichier>` rendrait le fichier ENCODE — demander si un fichier de 50 Mo
    existe en le telechargeant ne se voit qu'en production ; `git/trees/<branche>?recursive` compte
    TOUTE la face et se tronque au-dela d'une page, donc rendrait « absent » pour un fichier bien la.
    Le listage d'un repertoire ne parle que de la ready room.

    ⚠ ET IL SE PAGINE QUAND MEME. Une ready room que personne ne purge finit par depasser une page ;
    une reponse tronquee lue comme complete rendrait « absent », et le remplacement deviendrait un
    refus de la forge. On suit donc `Link: rel="next"` jusqu'au bout, comme le client de forge du
    produit le fait de son cote.

    Un dossier absent (404) rend None : c'est un premier depot, pas une panne.
    """
    owner, _, name = repo.partition("/")
    url = (f"{FORGE_BASE_URL.rstrip('/')}/api/v1/repos/"
           f"{urllib.parse.quote(owner, safe='')}/{urllib.parse.quote(name, safe='')}/contents/"
           f"{urllib.parse.quote(dossier)}?ref={urllib.parse.quote(branch, safe='')}")
    vues = 0
    while url:
        req = urllib.request.Request(url, headers={"Authorization": f"token {system_token()}"})
        try:
            with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
                entrees = json.load(resp)
                suivante = _lien_suivant(resp.headers.get("Link"))
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            raise
        # ⚠ UNE LISTE, PAS UN OBJET : la meme route rend un OBJET quand le chemin est un FICHIER. Si
        # la ready room etait un fichier, on ne saurait pas quoi remplacer — et on ne le devine pas.
        if not isinstance(entrees, list):
            return None
        for entree in entrees:
            if entree.get("name") == nom and entree.get("type") == "file":
                return entree.get("sha")
        vues += len(entrees)
        # Une pagination qui ne s'arrete pas est une boucle : on la borne et on le dit.
        if vues > DEPOSIT_LISTING_MAX:
            log(f"depot: {repo} {dossier} depasse {DEPOSIT_LISTING_MAX} entrees — listage abandonne")
            raise LookupError("listing_too_long")
        url = suivante
    return None


def _lien_suivant(entete):
    """L'URL de la page suivante d'un `Link:` RFC 8288, ou None. Rien d'autre n'est interprete."""
    for morceau in (entete or "").split(","):
        cible, _, params = morceau.partition(">")
        if 'rel="next"' in params and "<" in cible:
            return cible[cible.index("<") + 1:].strip()
    return None


def _ouvert(contenu):
    """
    Le contenu a lire : un chemin de la zone de transit (le deck), ou le fichier anonyme que la porte
    a rempli elle-meme (l'envoi). Le second n'a pas de nom a rouvrir — on le relit depuis le debut.
    """
    if isinstance(contenu, str):
        return open(contenu, "rb")
    contenu.seek(0)
    return contextlib.nullcontext(contenu)


def _b64_body(prefix, spool, suffix, chunk=3 * 65536):
    """Le corps JSON, par morceaux : l'entete, le contenu encode au fil du fichier, la fermeture."""
    yield prefix
    # ⚠ RELU DEPUIS LE DEBUT A CHAQUE CORPS : un remplacement envoie le contenu une seconde fois
    # (POST refuse, puis PUT), et un fichier deja lu se serait envoye vide.
    with _ouvert(spool) as fh:
        while True:
            brut = fh.read(chunk)
            if not brut:
                break
            yield base64.b64encode(brut)
    yield suffix


def human_author(login):
    """
    The author a human's deposit is committed under: their forge account's name and address, as
    the SYSTEM token reads them -- the same read and the same rule as `70-human`, which poses their
    git identity. That reader is not a site-admin, so the address is the one the human agrees to
    show. For an account that ticked `keep_email_private`, Gitea 1.26 shows it the placeholder
    `<id>+<login>@noreply.<domain>`: it maps a commit by numeric id only (a rebuilt forge gives that
    id to someone else) and the publication rail would take it for a public identity, so the
    provisioning address stands in for it.

    The name is the account's full name, free text a human sets: the `Deposited-by: <login>` line
    of the message (`deposit_message`) remains the unforgeable record of who deposited.

    This read is a convenience, never a gate: ANY failure (no token, no answer, a truncated or
    malformed body) falls back to the provisioning address `<login>@<domain>` that every forge
    account receives, and the deposit goes on.
    """
    name, email = login, f"{login}@{HUMAN_EMAIL_DOMAIN}"
    url = f"{FORGE_BASE_URL.rstrip('/')}/api/v1/users/{urllib.parse.quote(login, safe='')}"
    try:
        req = urllib.request.Request(url, headers={"Authorization": f"token {system_token()}"})
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            account = json.load(resp)
    except Exception:  # a convenience read, never a gate: see above
        return {"name": name, "email": email}
    if isinstance(account, dict):
        if isinstance(account.get("full_name"), str) and account["full_name"].strip():
            name = account["full_name"]
        shown = account.get("email")
        if (isinstance(shown, str) and "@" in shown
                and not _gitea_placeholder(shown, login, account.get("id"))):
            email = shown.strip()
    return {"name": name, "email": email}


def _gitea_placeholder(address, login, account_id):
    """
    Is `address` Gitea's `<id>+<login>@<no-reply domain>` stand-in for a masked address? Recognised
    by the account's OWN id and login, whatever `NO_REPLY_ADDRESS` the forge was given; the same
    rule as `70-human`.
    """
    local = address.strip().lower().partition("@")[0]
    return account_id is not None and local == f"{account_id}+{login.lower()}"


def forge_put_file(repo, path, spool, taille, message, author, sha=None):
    """
    Ecrit un fichier dans un depot par l'API de contenu, sous l'auteur `author` (`human_author`),
    SANS le charger.

    ⚠ LE CORPS EST STREAME, ET C'EST CE QUI REND 50 Mo TENABLES. L'API veut du base64 dans du JSON ;
    la longueur d'un base64 se calcule (`4×⌈n/3⌉`), donc on annonce la bonne `Content-Length` et on
    encode le fichier par morceaux. Sans ca, un depot de 50 Mo existerait trois fois en memoire.

    POST cree, PUT remplace : un `sha` fourni est celui du blob en place, et le remplacement est un
    NOUVEAU commit — l'ancien contenu reste dans l'historique, c'est le travail de git.

    L'AUTEUR EST L'HUMAIN, LE COMMITTER EST LE COMPTE SYSTEME : la forge affiche l'humain sur le
    commit et journalise le compte systeme sur la poussee.
    """
    owner, _, name = repo.partition("/")
    url = (f"{FORGE_BASE_URL.rstrip('/')}/api/v1/repos/"
           f"{urllib.parse.quote(owner, safe='')}/{urllib.parse.quote(name, safe='')}/contents/"
           f"{urllib.parse.quote(path)}")
    tete = {
        "message": message,
        "branch": WORKSHOP_BRANCH,
        "author": author,
        "committer": {"name": SYSTEM_ACCOUNT, "email": f"{SYSTEM_ACCOUNT}@{HUMAN_EMAIL_DOMAIN}"},
    }
    if sha:
        tete["sha"] = sha
    # Le prefixe est le JSON sans le contenu, ouvert sur la chaine ; `content` FERME l'objet.
    prefix = json.dumps(tete)[:-1].encode("utf-8") + b', "content": "'
    suffix = b'"}'
    longueur = len(prefix) + 4 * ((taille + 2) // 3) + len(suffix)
    req = urllib.request.Request(
        url, data=_b64_body(prefix, spool, suffix), method=("PUT" if sha else "POST"),
        headers={"Authorization": f"token {system_token()}",
                 "Content-Type": "application/json",
                 "Content-Length": str(longueur)})
    try:
        with urllib.request.urlopen(req, timeout=DEPOSIT_HTTP_TIMEOUT) as resp:
            answer = json.load(resp)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            raise NoAuthority(f"la forge REFUSE le jeton systeme (HTTP {exc.code})") from exc
        raise
    # ⚠ UN 2xx N'EST PAS UNE PREUVE DE FORME. On rend le sha que la forge nomme, ou on le dit : un
    # `OK` sans sha laisserait l'appelant annoncer un depot qu'il ne peut pas retrouver.
    commit = (answer.get("commit") or {}).get("sha")
    if not isinstance(commit, str) or not commit:
        raise ValueError("la forge a accepte sans nommer de commit")
    return commit


def spool_bounded(chemin):
    """
    Le fichier de transit, ou None si ce chemin n'est pas dans la zone de transit.

    ⚠ LE CHEMIN VIENT D'UN AUTRE PROCESSUS, ET C'EST LA GARDE LA PLUS IMPORTANTE DE CE VERBE. Ce
    service tourne avec l'autorite du conteneur : un chemin qu'il ouvrirait sans le borner pourrait
    designer `/opt/lcars/var/tokens/...` — et le contenu partirait en commit, dans un depot, pour
    toujours. La zone de transit est declaree a la table ; tout ce qui est ailleurs est refuse, et
    un lien symbolique aussi (`realpath` decide, pas la chaine recue).
    """
    zone = os.path.realpath(DEPOSIT_SPOOL)
    vrai = os.path.realpath(chemin)
    if vrai != zone and not vrai.startswith(zone + os.sep):
        return None
    if not os.path.isfile(vrai) or os.path.islink(chemin):
        return None
    return vrai


def file_sha256(chemin, chunk=1024 * 1024):
    """L'empreinte du fichier, lue par morceaux : on ne charge pas 50 Mo pour les resumer."""
    h = hashlib.sha256()
    with open(chemin, "rb") as fh:
        while True:
            morceau = fh.read(chunk)
            if not morceau:
                break
            h.update(morceau)
    return h.hexdigest()


def serve_deposit(conn):
    """
    Un depot, un verdict.

        -> deposit <login> <slug> <sha256> <taille> <chemin relatif a la ready room>
        -> <chemin du fichier de transit>
        <- "OK:<sha du commit> <org/slug> <chemin dans le depot>"
        <- "FAIL:<cause>"

    Le fichier ne passe PAS par ce fil : le deck l'a ecrit dans la zone de transit et en donne le
    chemin. La cause d'un refus est un JETON, pas une phrase — le deck possede les mots de
    l'operateur, parce que c'est lui que l'operateur regarde.

    Le chemin relatif est le DERNIER champ : il peut porter des espaces, que `deposit_path`
    remplace. Un dossier se depose fichier par fichier, une requete et un commit chacun.
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")

    def done(status):
        try:
            wire.write(f"{status}\n")
            wire.flush()
        except OSError:
            log(f"verdict de depot non remis, client parti : {status.split(':')[0]}")

    pid, uid, _gid = peer_of(conn)
    peer = login_of(uid)
    if peer is None:
        log(f"refus depot: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")
    # ⚠ L'ACL DE LA SOCKET BORNE QUI FRAPPE, ELLE N'AUTORISE RIEN. Le groupe porte aussi les autres
    # portes de ce service ; seul le compte du deck relaie une identite, et on le nomme.
    if peer != DEPOSIT_PEER:
        log(f"refus depot: le pair est « {peer} », pas le deck ({DEPOSIT_PEER})")
        return done("FAIL:not_the_deck")

    request = wire.readline().rstrip("\r\n")
    champs = request.split(" ", 5)
    if len(champs) != 6 or champs[0] != "deposit":
        log(f"refus depot: requete « {request[:80]} » — forme inattendue")
        return done("FAIL:bad_request")
    _verbe, login, slug, digest, taille_dite, name = champs
    if not LOGIN_RX.fullmatch(login):
        log(f"refus depot: login « {login[:40]} » refuse")
        return done("FAIL:bad_login")
    if not NAME_RX.fullmatch(slug):
        log(f"refus depot: projet « {slug[:40]} » — pas un slug")
        return done("FAIL:bad_project")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        log(f"refus depot: {login} a annonce une empreinte qui n'en est pas une")
        return done("FAIL:bad_digest")
    relatif = deposit_path(name)
    if relatif is None:
        log(f"refus depot: {login} a nomme « {name[:80]!r} » — pas un chemin de depot")
        return done("FAIL:bad_name")
    try:
        taille = int(taille_dite)
    except ValueError:
        log(f"refus depot: taille « {taille_dite[:20]} » illisible")
        return done("FAIL:bad_request")

    spool = spool_bounded(wire.readline().rstrip("\r\n"))
    conn.settimeout(None)
    if spool is None:
        log(f"refus depot: {login} designe un fichier hors de la zone de transit ({DEPOSIT_SPOOL})")
        return done("FAIL:bad_spool")
    # LA TAILLE SE MESURE SUR LE FICHIER, l'annonce ne fait que se recouper avec lui.
    reelle = os.path.getsize(spool)
    if reelle == 0:
        log(f"refus depot: {login} depose un fichier vide")
        return done("FAIL:empty")
    if reelle > DEPOSIT_MAX_BYTES or reelle != taille:
        log(f"refus depot: {login} annonce {taille} octets, le fichier en fait {reelle} "
            f"(borne {DEPOSIT_MAX_BYTES})")
        return done("FAIL:too_big" if reelle > DEPOSIT_MAX_BYTES else "FAIL:size_mismatch")
    # LES DEUX RECITS SE RECOUPENT ICI : le deck a calcule l'empreinte de ce qu'il a lu du
    # navigateur, ce service calcule celle de ce qu'il trouve sur le disque. Un transit altere se
    # denonce, et les deux journaux restent independants.
    got = file_sha256(spool)
    if got != digest:
        log(f"refus depot: {login} annonce {digest[:12]}… et le fichier vaut {got[:12]}…")
        return done("FAIL:hash_mismatch")

    statut, repo = resoudre(slug, login)
    if statut:
        return done(statut)
    return done(ecrire_depot(repo, login, name, relatif, spool, reelle, got, "deck"))


def resoudre(slug, login):
    """
    `(None, <org/slug>)`, ou `("FAIL:<cause>", None)` — la resolution du projet, et ses causes.
    """
    try:
        return None, resolve_project(slug)
    except LookupError as exc:
        log(f"refus depot: projet « {slug} » — {exc.args[0]}")
        return f"FAIL:{exc.args[0]}", None
    except NoAuthority as exc:
        log(f"refus depot: {exc}")
        return "FAIL:no_authority", None
    except (urllib.error.URLError, TimeoutError, socket.timeout, ValueError, OSError) as exc:
        log(f"refus depot: projet « {slug} » non resolu pour {login} ({exc})")
        return "FAIL:forge_unreachable", None


def ecrire_depot(repo, login, name, relatif, contenu, reelle, got, via):
    """
    Le fichier dans la ready room de `repo`, et le verdict : `OK:<commit> <repo> <chemin>` ou
    `FAIL:<cause>`.

    LE GESTE COMMUN DES DEUX PORTES. Ce qui a ete juge avant — le pair, le nom, la taille,
    l'empreinte, le projet — est l'affaire de chaque porte ; ce qui suit est la ready room elle-meme,
    ecrit une fois : le renommage de harnais, le message et sa remorque, l'auteur, le remplacement.
    `contenu` est un chemin de la zone de transit (le deck) ou le fichier anonyme de l'envoi.
    """
    if relatif != name:
        log(f"depot: « {name} » entre sous « {relatif} »")
    depose = harness_safe(relatif)
    if depose != relatif:
        log(f"depot: « {relatif} » est un nom que le harnais d'un agent charge seul — depose sous « {depose} »")
    name = depose
    path = f"{READY_ROOM_DIR}/{name}"
    dossier, _, fichier = path.rpartition("/")
    message = deposit_message(login, name, got, via)
    author = human_author(login)
    try:
        try:
            commit = forge_put_file(repo, path, contenu, reelle, message, author)
        except urllib.error.HTTPError as exc:
            # DEJA LA = ON REMPLACE, et c'est le contrat : l'ancien contenu reste dans l'historique,
            # le commit dit qui a remplace quoi. Le sha du blob en place est ce que l'API exige pour
            # distinguer un remplacement d'un ecrasement aveugle.
            if exc.code not in (409, 422):
                raise
            try:
                sha = blob_sha(repo, WORKSHOP_BRANCH, dossier, fichier)
            except LookupError as trop:
                # La ready room est trop longue pour qu'on affirme quoi que ce soit : on le DIT, au
                # lieu de rendre « la forge refuse » sur une question qu'on n'a pas pu poser.
                log(f"refus depot: {repo} — {trop.args[0]}")
                return f"FAIL:{trop.args[0]}"
            if not sha:
                raise
            log(f"depot: {path} existe deja dans {repo} — {login} le remplace")
            commit = forge_put_file(repo, path, contenu, reelle, message, author, sha=sha)
    except NoAuthority as exc:
        log(f"refus depot: {exc}")
        return "FAIL:no_authority"
    except urllib.error.HTTPError as exc:
        # ⚠ LE DEPOT EXISTE — `resolve_project` vient de le prouver. Un 404 ICI parle donc de la
        # BRANCHE : la face workshop n'a jamais ete poussee. La cause se nomme, sinon l'operateur
        # lit « la forge refuse » et cherche du cote du fichier.
        if exc.code == 404:
            log(f"refus depot: {repo} n'a pas de branche {WORKSHOP_BRANCH}")
            return "FAIL:no_workshop_branch"
        log(f"refus depot: la forge refuse {repo}/{path} (HTTP {exc.code})")
        return f"FAIL:forge_refused:{exc.code}"
    except (urllib.error.URLError, TimeoutError, socket.timeout, ValueError, OSError) as exc:
        log(f"refus depot: depot de {login} non ecrit ({exc})")
        return "FAIL:forge_unreachable"

    log(f"depot: {login} a depose « {name} » ({reelle} o, sha256 {got[:12]}…) "
        f"dans {repo} ({WORKSHOP_BRANCH}) {path} via {via} — commit {commit[:12]}")
    return f"OK:{commit} {repo} {path}"


def serve_send(conn):
    """
    Un envoi d'un projet vers la ready room d'un autre, un verdict.

        -> send <slug destinataire> <org/slug source> <sha256> <taille> <chemin relatif a la ready room>
        <- "GO"            la demande tient : le contenu peut venir
        <- "FAIL:<cause>"  elle ne tient pas, et rien d'autre ne sera lu
        -> <taille> octets, le contenu
        <- "OK:<sha du commit> <org/slug> <chemin dans le depot>"
        <- "FAIL:<cause>"

    Le login n'est PAS sur le fil : c'est celui du pair, et il doit etre du groupe de la fleet
    (`in_fleet_group`). La forge n'est interrogee que pour le geste : trouver le projet, ecrire.

    ⚠ LE FICHIER ENTRE SOUS LE DOSSIER DE SON PROJET SOURCE : `ready-room/<org>/<projet>/<nom>`.
    C'est cette porte qui le pose, pas l'appelant : l'architect qui le lit sait d'ou il vient sans
    lire une remorque, et deux projets qui envoient chacun `notes.md` ne s'ecrasent pas. Un envoi
    est une DONNEE d'un autre projet, jamais un depot de l'humain de la ready room.

    ⚠ DEUX TEMPS, ET C'EST UNE MESURE. En un seul, un refus rendu avant la lecture du contenu (nom,
    borne, projet) fermait la socket sous un client encore en train d'ecrire : son envoi butait, et
    le runtime BEAM perdait le verdict avec la socket (temoin ExUnit, 2026-10-18). Le `GO` dit au
    client que tout ce qui se juge sans le contenu est juge — et 50 Mo ne traversent plus pour etre
    refuses.
    """
    def done(status):
        try:
            conn.sendall(f"{status}\n".encode("utf-8"))
        except OSError:
            log(f"verdict d'envoi non remis, client parti : {status.split(':')[0]}")

    pid, uid, _gid = peer_of(conn)
    login = login_of(uid)
    if login is None:
        log(f"refus envoi: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")
    if not LOGIN_RX.fullmatch(login):
        log(f"refus envoi: le compte « {login[:40]} » n'a pas la forme d'un login")
        return done("FAIL:bad_login")

    rfile = conn.makefile("rb")
    brut = rfile.readline(SEND_HEADER_MAX)
    try:
        request = brut.decode("utf-8")
    except UnicodeDecodeError:
        request = ""
    if not request.endswith("\n"):
        log(f"refus envoi: {login} — en-tete illisible ou trop long")
        return done("FAIL:bad_request")
    champs = request.rstrip("\r\n").split(" ", 5)
    if len(champs) != 6 or champs[0] != "send":
        log(f"refus envoi: requete « {request[:80]!r} » — forme inattendue")
        return done("FAIL:bad_request")
    _verbe, slug, source, digest, taille_dite, name = champs
    if not NAME_RX.fullmatch(slug):
        log(f"refus envoi: projet « {slug[:40]} » — pas un slug")
        return done("FAIL:bad_project")
    if not SOURCE_RX.fullmatch(source):
        log(f"refus envoi: source « {source[:60]} » — pas un <org>/<projet>")
        return done("FAIL:bad_source")
    if not re.fullmatch(r"[0-9a-f]{64}", digest):
        log(f"refus envoi: {login} a annonce une empreinte qui n'en est pas une")
        return done("FAIL:bad_digest")
    relatif = deposit_path(name)
    if relatif is None:
        log(f"refus envoi: {login} a nomme « {name[:80]!r} » — pas un chemin de depot")
        return done("FAIL:bad_name")
    if not re.fullmatch(r"[0-9]{1,12}", taille_dite):
        log(f"refus envoi: taille « {taille_dite[:20]} » illisible")
        return done("FAIL:bad_request")
    taille = int(taille_dite)
    # La borne se juge AVANT de lire : 50 Mo de trop ne traversent pas pour etre refuses ensuite.
    if taille == 0:
        log(f"refus envoi: {login} envoie un fichier vide")
        return done("FAIL:empty")
    if taille > DEPOSIT_MAX_BYTES:
        log(f"refus envoi: {login} annonce {taille} octets (borne {DEPOSIT_MAX_BYTES})")
        return done("FAIL:too_big")

    try:
        membre = in_fleet_group(login)
    except NoAuthority as exc:
        log(f"refus envoi: ce conteneur n'a pas d'autorite utilisable — {exc}")
        return done("FAIL:no_authority")
    if not membre:
        log(f"refus envoi: {login} n'est pas du groupe {SOCKET_GROUP} (tenu par le convergeur depuis "
            f"l'equipe {HUMANS_TEAM} de {FORGE_ORG})")
        return done("FAIL:not_a_worker")

    statut, repo = resoudre(slug, login)
    if statut:
        return done(statut)
    # S'envoyer a soi-meme n'est pas un envoi : c'est un commit dans son propre atelier, que
    # l'architect fait et publie lui-meme.
    if repo == source:
        log(f"refus envoi: {login} envoie de {source} vers {repo} — le meme projet")
        return done("FAIL:same_project")
    sous_source = deposit_path(f"{source}/{relatif}")
    if sous_source is None:
        log(f"refus envoi: « {source}/{relatif} » depasse la profondeur ou la forme d'un depot")
        return done("FAIL:bad_name")

    if not _send_slots.acquire(blocking=False):
        log(f"refus envoi: {login} — {SEND_CONCURRENT_MAX} envois deja en cours")
        return done("FAIL:busy")
    try:
        return _recevoir(conn, rfile, done, login, repo, source, sous_source, taille, digest)
    finally:
        _send_slots.release()


def _recevoir(conn, rfile, done, login, repo, source, relatif, taille, digest):
    """Le contenu apres `GO`, dans le fichier anonyme, puis le geste commun."""
    # ⚠ LE FICHIER S'OUVRE AVANT LE `GO` : un `/var/tmp` plein ou ferme se dit en refus, au lieu
    # d'une exception qui laisserait le client sans verdict apres lui avoir dit d'envoyer.
    try:
        fh = tempfile.TemporaryFile(dir=SEND_TMP_DIR)
    except OSError as exc:
        log(f"refus envoi: pas de fichier de transit dans {SEND_TMP_DIR} ({exc.strerror})")
        return done("FAIL:no_spool")
    with fh:
        done("GO")
        # LA TAILLE ET L'EMPREINTE SE MESURENT SUR CE QUI ARRIVE, l'annonce ne fait que s'y recouper.
        echeance = time.monotonic() + SEND_READ_DEADLINE
        h = hashlib.sha256()
        reste = taille
        while reste:
            if time.monotonic() > echeance:
                log(f"refus envoi: {login} n'a pas fini d'envoyer en {SEND_READ_DEADLINE} s")
                return done("FAIL:too_slow")
            morceau = rfile.read1(min(reste, 1024 * 1024))
            if not morceau:
                break
            h.update(morceau)
            fh.write(morceau)
            reste -= len(morceau)
        if reste:
            log(f"refus envoi: {login} annonce {taille} octets et en envoie {taille - reste}")
            return done("FAIL:size_mismatch")
        got = h.hexdigest()
        if got != digest:
            log(f"refus envoi: {login} annonce {digest[:12]}… et le contenu vaut {got[:12]}…")
            return done("FAIL:hash_mismatch")
        fh.flush()
        conn.settimeout(None)
        return done(ecrire_depot(repo, login, relatif, relatif, fh, taille, got, source))


# ─── LES ENTREES DU DECK ────────────────────────────────────────────────────────────────────────
#
# UN HUMAIN DU LAN ENTRE PAR UNE ADRESSE QUE PERSONNE N'A DECLAREE — celle de la machine, un relais
# Windows devant un WSL, le port publie d'un conteneur, une redirection de routeur. Le deck la LIT
# dans l'en-tete `Host` de la requete ; la forge, elle, ne renvoie un navigateur que vers les
# `redirect_uris` enregistres de l'application OAuth2 du deck, compares a la chaine exacte. Cette
# porte enregistre l'entree : le deck n'a aucun jeton forge, ce service detient le jeton systeme.
#
# ⚖ LA BORNE EST LA DECISION (capitaine, 2026-11-28 : le LAN est repute de confiance). Le `Host` n'est
# pas authentifie, et c'est accepte : seuls des LITTERAUX d'adresse privee s'apprennent, jamais un nom,
# et au plus ENTRANCES_MAX entrees — au-dela, la plus ancienne sort. Le pire qu'un tiers obtienne est
# l'enregistrement d'une adresse privee, vers laquelle la forge ne renverra qu'un navigateur qui s'y
# trouve deja.
#
# ⚠ CE SERVICE REJUGE LA BORNE, IL NE CROIT PAS LE DECK SUR PAROLE : l'adresse devient une ecriture
# sur la forge, et c'est ici que le jeton vit. `entrance_learnable` est une COPIE CITEE de
# `entrance_learnable` du deck (`console-deck.py`) — deux processus, deux fichiers, pas de module
# commun a poser ; le banc des entrees (`deck-entrance_test.py`) joue la meme table sur les deux.
#
# ⚠ LE SECRET SUIT, ET C'EST CE QUI REND L'ECRITURE POSSIBLE. Sur Gitea 1.26.1 (`UpdateOauth2Application`,
# `routers/api/v1/user/app.go`), un `PATCH` de l'application REGENERE le `client_secret` et le rend
# dans la reponse. Le fichier du deck (`deck-oidc.json`, 0640 root) n'est pas ecrivable ici : le
# secret neuf va dans le fichier de CE service (`ENTRANCES_FILE`), lie au `client_id` qu'il sert, et
# le deck le prefere a l'ancien tant que ce `client_id` est le sien. Un client repose par
# `deck-oidc.sh` (autre `client_id`) rend ce secret caduc sans que personne n'ait a l'effacer.
#
# ⚠ LES ENTREES APPRISES SONT CELLES DE CE FICHIER, PAS « LES PRIVEES ENREGISTREES ». Les deduire de
# la forge ferait d'une adresse retiree de `LCARS_DECK_ORIGINS` une apprise, qui ne sortirait plus.
# `deck-oidc.sh` lit ce fichier pour les garder au provisioning et au boot.
ENTRANCE_SOCKET_PATH = lcars_facts.get("LCARS_DECK_ENTRANCE_SOCKET")
ENTRANCES_FILE = lcars_facts.get("LCARS_DECK_ENTRANCES_FILE")
ENTRANCES_MAX = 32
# Le nom de l'application, miroir de `APP_NAME` dans `forge.d/deck-oidc.sh` : un `client_id` qui
# designerait une application d'un autre nom n'est pas celle du deck, et on ne la touche pas.
DECK_APP_NAME = "lcars-deck"
# Les plages qui s'apprennent (RFC 1918, RFC 3927, RFC 4193), ecrites par leurs octets et leur
# longueur de prefixe : ce sont des PLAGES, pas des adresses de machine — celles-ci, le mur MUR 15
# (`deploy/tests/variable_walls.bats`) les refuse en code, a juste titre, sous leur forme pointee.
ENTRANCE_NETS = tuple(ipaddress.ip_network((bytes(octets), prefixe)) for octets, prefixe in (
    ((10, 0, 0, 0), 8), ((172, 16, 0, 0), 12), ((192, 168, 0, 0), 16), ((169, 254, 0, 0), 16),
    ((0xfc,) + (0,) * 15, 7)))
# `<ipv4>[:port]` ou `[<ipv6>][:port]`, un port sans zero en tete : ce qui n'a pas cette forme est un
# nom, et un nom ne s'apprend pas.
ENTRANCE_HOST_RX = re.compile(r"(?:\[([0-9a-f:]+)\]|([0-9.]+))(?::([1-9][0-9]{0,4}))?")
# Un `client_id` Gitea est un UUID ; la forme bornee suffit, il ne devient qu'un critere de recherche.
CLIENT_ID_RX = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]{0,127}")
# Les applications du compte systeme se lisent page par page : la forge est partagee par les decks de
# plusieurs conteneurs, et la page par defaut n'en rend qu'une partie.
OAUTH2_PAGE = 50
OAUTH2_MAX_PAGES = 20
# UNE ENTREE A LA FOIS : lire la liste, la completer et la reecrire est un aller-retour, et deux
# demandes entrelacees perdraient l'entree de l'une et le secret de l'autre.
_entrance_lock = threading.Lock()


def entrance_learnable(host):
    """
    Vrai si `host` (la valeur d'un en-tete `Host`) est un litteral d'adresse privee qui s'apprend :
    IPv4 de 10/8, 172.16/12, 192.168/16 ou 169.254/16, IPv6 de fc00::/7, avec ou sans port.

    ⚠ L'ECRITURE CANONIQUE EST EXIGEE, parce qu'OAuth2 compare des chaines : `[FD00::1]` et
    `[fd00::1]` seraient deux entrees pour une adresse. Un navigateur envoie la forme canonique.
    """
    m = ENTRANCE_HOST_RX.fullmatch(host or "")
    if not m:
        return False
    if m.group(3) is not None and int(m.group(3)) > 65535:
        return False
    litteral = m.group(1) or m.group(2)
    try:
        ip = ipaddress.ip_address(litteral)
    except ValueError:
        return False
    if (ip.version == 6) != (m.group(1) is not None) or str(ip) != litteral:
        return False
    return any(ip in net for net in ENTRANCE_NETS)


def entrance_uri(host):
    """Le retour que le deck derive de cet hote (`_callback_uri`) — la meme chaine, a l'octet."""
    return f"http://{host}/auth/callback"


def entrances_load():
    """
    L'etat tenu : `{"client_id", "client_secret", "entrances": [...]}`, les entrees de la plus
    ancienne a la plus recente. Absent : un etat vide. Illisible : un etat vide AUSSI, et ca se dit —
    les entrees qu'il portait sont encore sur la forge, et le prochain enregistrement repose un secret.
    """
    try:
        with open(ENTRANCES_FILE, "r", encoding="utf-8") as fh:
            etat = json.load(fh)
    except FileNotFoundError:
        return {"entrances": []}
    except (OSError, ValueError) as exc:
        log(f"entrees: {ENTRANCES_FILE} illisible ({exc}) — repris comme vide")
        return {"entrances": []}
    if not isinstance(etat, dict):
        return {"entrances": []}
    entrees = etat.get("entrances")
    etat["entrances"] = [u for u in entrees if isinstance(u, str)] if isinstance(entrees, list) else []
    return etat


def entrances_reserve():
    """
    Le fichier temporaire du prochain etat, ouvert AVANT d'ecrire sur la forge. Rend `(fd, chemin)`.

    ⚠ L'ORDRE PROTEGE LE SECRET. Le `PATCH` regenere le secret et ne le rend qu'une fois : un
    repertoire qu'on decouvrirait non ecrivable APRES lui laisserait le deck avec un secret mort.
    """
    fd, chemin = tempfile.mkstemp(prefix=".entrances-", dir=os.path.dirname(ENTRANCES_FILE))
    os.fchmod(fd, 0o640)
    return fd, chemin


def entrances_commit(fd, chemin, etat):
    """Ecrit `etat` dans le fichier reserve et le met en place d'un seul `rename`."""
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(etat, fh)
        fh.write("\n")
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(chemin, ENTRANCES_FILE)


def _forge_system(method, path, body=None):
    """Un appel a la forge sous le jeton SYSTEME — celui qui possede l'application du deck."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(f"{FORGE_BASE_URL.rstrip('/')}/api/v1{path}", data=data,
                                 method=method,
                                 headers={"Authorization": f"token {system_token()}"})
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=HTTP_TIMEOUT) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            raise NoAuthority(f"la forge REFUSE le jeton systeme (HTTP {exc.code})") from exc
        raise


def deck_application(client_id):
    """
    L'application OAuth2 que ce `client_id` designe, parmi celles du compte systeme — ou None.

    ⚠ LE `client_id` EST LA SEULE DESIGNATION, LE NOM N'EN EST QUE LE GARDE. Gitea accepte deux
    applications du meme nom sous un meme compte, et ce compte est partage par tous les conteneurs
    qui parlent a la meme forge : les homonymes sont les decks des autres, et rien ici ne les touche.
    """
    for page in range(1, OAUTH2_MAX_PAGES + 1):
        apps = _forge_system("GET", f"/user/applications/oauth2?page={page}&limit={OAUTH2_PAGE}")
        if not isinstance(apps, list):
            raise ValueError("liste des applications OAuth2 illisible")
        for app in apps:
            if isinstance(app, dict) and app.get("client_id") == client_id:
                return app if app.get("name") == DECK_APP_NAME else None
        if len(apps) < OAUTH2_PAGE:
            return None
    raise ValueError(f"plus de {OAUTH2_PAGE * OAUTH2_MAX_PAGES} applications OAuth2 : liste non lue en entier")


def learn_entrance(client_id, host):
    """
    Enregistre `http://<host>/auth/callback` sur l'application du deck. Rend le verdict du fil.

    `OK:known` : l'entree est deja enregistree, la forge n'est pas reecrite. `OK:learned` : elle
    l'est maintenant, et le secret neuf est dans `ENTRANCES_FILE`. Le secret ne passe jamais par le
    fil ni par le journal.
    """
    uri = entrance_uri(host)
    with _entrance_lock:
        etat = entrances_load()
        app = deck_application(client_id)
        if app is None:
            log(f"entree {uri} refusee : aucune application « {DECK_APP_NAME} » ne porte le "
                f"client_id que le deck a nomme")
            return "FAIL:unknown_client"
        actuels = [u for u in (app.get("redirect_uris") or []) if isinstance(u, str)]
        apprises = [u for u in etat["entrances"] if u != uri]

        if uri in actuels:
            # DEJA ENREGISTREE (une reponse perdue, un etat repris) : rien a ecrire sur la forge,
            # le secret en place reste le bon. Seul le fichier apprend qu'elle est des notres.
            if uri not in etat["entrances"]:
                etat["entrances"] = (apprises + [uri])[-ENTRANCES_MAX:]
                try:
                    fd, chemin = entrances_reserve()
                    entrances_commit(fd, chemin, etat)
                except OSError as exc:
                    # L'entree marche deja : un etat non ecrit ne la ferme pas, il la laisse
                    # seulement hors du compte des apprises.
                    log(f"entree {uri} deja enregistree, etat non ecrit ({exc})")
            return "OK:known"

        apprises.append(uri)
        sortantes = apprises[:-ENTRANCES_MAX] if len(apprises) > ENTRANCES_MAX else []
        apprises = apprises[-ENTRANCES_MAX:]
        voulus = [u for u in actuels if u not in sortantes] + [uri]
        try:
            fd, chemin = entrances_reserve()
        except OSError as exc:
            log(f"entree {uri} NON enregistree : {os.path.dirname(ENTRANCES_FILE)} non ecrivable "
                f"({exc.strerror}) — la forge n'est pas touchee")
            return "FAIL:store_unwritable"
        try:
            # LE CORPS REPREND LES OPTIONS DE CREATION : un `confidential_client` absent y vaut
            # `false`, et le client deviendrait public sans un mot.
            rendu = _forge_system("PATCH", f"/user/applications/oauth2/{app['id']}", {
                "name": DECK_APP_NAME,
                "redirect_uris": voulus,
                "confidential_client": True,
                "skip_secondary_authorization": bool(app.get("skip_secondary_authorization")),
            })
            secret = rendu.get("client_secret") if isinstance(rendu, dict) else None
            if not secret or rendu.get("client_id") != client_id:
                raise ValueError("la forge n'a pas rendu le secret de l'application")
            entrances_commit(fd, chemin, {"client_id": client_id, "client_secret": secret,
                                          "entrances": apprises})
        except BaseException:
            with contextlib.suppress(OSError):
                os.unlink(chemin)
            raise
    log(f"entree du deck apprise : {uri}"
        + (f" (sortie{'s' if len(sortantes) > 1 else ''} : {', '.join(sortantes)})" if sortantes else ""))
    return "OK:learned"


def serve_entrance(conn):
    """
    Une entree a enregistrer, un verdict.

        -> entrance <client_id> <host>
        <- "OK:known" | "OK:learned" | "FAIL:<cause>"

    Le pair DOIT etre le compte du deck, comme a la boite de depot. La cause d'un refus est un
    JETON : le deck possede les phrases.
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")

    def done(status):
        try:
            wire.write(f"{status}\n")
            wire.flush()
        except OSError:
            log(f"verdict d'entree non remis, client parti : {status.split(':')[0]}")

    # ⚠ LA LIGNE EST LUE AVANT LE REFUS, et c'est mesure (essai du 2026-11-28) : une porte qui
    # repond puis ferme avant que le client ait ecrit lui rend un EPIPE a l'ecriture, et le deck
    # nommerait « porte fermee » un refus qui a une cause. La ligne est bornee par le delai de
    # `_guarded` ; le pair est juge ensuite, avant que rien d'elle ne serve.
    request = wire.readline(512).rstrip("\r\n")
    pid, uid, _gid = peer_of(conn)
    peer = login_of(uid)
    if peer is None:
        log(f"refus entree: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")
    if peer != DEPOSIT_PEER:
        log(f"refus entree: le pair est « {peer} », pas le deck ({DEPOSIT_PEER})")
        return done("FAIL:not_the_deck")
    champs = request.split(" ")
    if len(champs) != 3 or champs[0] != "entrance" or not CLIENT_ID_RX.fullmatch(champs[1]):
        log(f"refus entree: requete « {request[:80]} » — forme inattendue")
        return done("FAIL:bad_request")
    _verbe, client_id, host = champs
    if not entrance_learnable(host):
        log(f"refus entree: « {host[:80]} » n'est pas une adresse privee qui s'apprend")
        return done("FAIL:not_private")
    try:
        return done(learn_entrance(client_id, host))
    except NoAuthority as exc:
        log(f"refus entree: {exc}")
        return done("FAIL:no_authority")
    except urllib.error.HTTPError as exc:
        log(f"refus entree: la forge rend HTTP {exc.code} pour {entrance_uri(host)}")
        return done("FAIL:forge_refused")
    except (urllib.error.URLError, TimeoutError, socket.timeout) as exc:
        log(f"refus entree: forge injoignable ({type(exc).__name__})")
        return done("FAIL:forge_unreachable")
    except ValueError as exc:
        log(f"refus entree: {exc}")
        return done("FAIL:forge_refused")
    except OSError as exc:
        log(f"entree {entrance_uri(host)} : etat NON ecrit ({exc}) — la forge porte un secret que "
            f"le deck n'a pas ; le prochain enregistrement en reposera un")
        return done("FAIL:store_unwritable")


def run_gesture(name, emit):
    """
    Play `forge-gestures install <name>` and relay its output line by line. Returns its exit code.

    ⚠ THE OUTPUT IS RELAYED, NOT SWALLOWED. This gesture clones, verifies, and applies a recipe; it
    talks while it works, and an operator who sees `OK` several minutes after silence has been given
    a worse tool than the one this replaces. The relay is also what carries the gesture's OWN refusal
    sentences, which are more precise than anything this process could restate.
    """
    env = dict(os.environ)
    env["FORGE_BASE_URL"] = FORGE_BASE_URL
    proc = subprocess.Popen(
        [GESTURES, "install", name],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        env=env,
        text=True,
    )
    for line in proc.stdout:
        emit(line.rstrip("\n"))
    return proc.wait()


def serve_one(conn):
    """
    One request, one verdict. The wire format is deliberately dumb so that bash can read it.

        -> install <name>
        <- "> <line>"   relayed gesture output, in order
        <- "OK"          the gesture succeeded
        <- "FAIL:<cause>" refused or failed, cause is a stable token

    The cause is a TOKEN and not a sentence: `bin/lcars` owns the operator's wording, because it is
    the thing the operator is talking to. SEVEN causes exist and they are never merged -- a refusal
    that names the wrong one costs more than a mute one.
    """
    wire = conn.makefile("rw", encoding="utf-8", newline="\n")
    gone = []

    # ⚠ ON ABSORBE LA COUPURE ET ON CONTINUE A DRAINER : laisser l'EPIPE remonter relacherait le
    # verrou pendant que le geste continue EN ORPHELIN, et le prochain appelant lirait « le geste a
    # echoue » la ou il fallait lire « un autre geste est en cours ».
    def emit(line):
        if not gone:
            try:
                wire.write(f"> {line}\n")
                wire.flush()
                return
            except OSError:
                gone.append(True)
                log("le client est parti — le geste CONTINUE, sa sortie passe au journal")
        log(f"| {line}")

    def done(status):
        if not gone:
            try:
                wire.write(f"{status}\n")
                wire.flush()
                return
            except OSError:
                gone.append(True)
        log(f"verdict non remis, client parti : {status}")

    pid, uid, gid = peer_of(conn)
    login = login_of(uid)
    if login is None:
        log(f"refus: uid {uid} (pid {pid}) n'a pas de compte unix")
        return done("FAIL:unknown_peer")

    # ⚠ ONLY THE LINE TERMINATOR IS STRIPPED: a `.strip()` here NORMALISES, so `install web-demo\t`
    # would be accepted and the wire format would quietly disagree with the form it claims to
    # enforce. At a privilege boundary, the tolerant reading is the wrong one.
    request = wire.readline().rstrip("\r\n")
    # Le delai de LECTURE a fait son travail : le geste qui suit dure des minutes, et une socket qui
    # expirerait pendant lui laisserait l'appelant sans verdict sur un travail REELLEMENT fait.
    conn.settimeout(None)
    verb, sep, name = request.partition(" ")

    if verb != "install" or not sep or not NAME_RX.fullmatch(name):
        log(f"refus: {login} a demande « {request} » — verbe ou nom invalide")
        return done("FAIL:bad_name")
    # ⚠ LE NOM DU TIER SYSTEME N'EST PAS UN NOM DE CATALOGUE. Les comptes de role s'appellent
    # `<catalogue>_<role>` et ceux du systeme `system_<role>` : un catalogue `system` fabriquerait
    # des comptes dans l'espace du systeme, et le runtime lirait ses roles comme des roles systeme
    # (admis dans le jury de TOUS les projets). Refuse avant toute question a la forge.
    if name == RESERVED_CATALOGUE:
        log(f"refus: {login} a demande « {name} » — nom reserve au tier systeme")
        return done("FAIL:reserved_name")

    try:
        admin = forge_is_admin(login)
    except NoAuthority as exc:
        # ⚠ AVANT le filet large ci-dessous : c'est l'ORDRE des `except` qui rend la distinction
        # reelle, pas l'existence d'une classe a part.
        log(f"refus: ce conteneur n'a pas d'autorite utilisable — {exc}")
        return done("FAIL:no_authority")
    except (urllib.error.URLError, TimeoutError, socket.timeout, ValueError, OSError) as exc:
        log(f"refus: adminite de {login} non lue ({exc})")
        return done("FAIL:forge_unreachable")

    if not admin:
        log(f"refus: la forge dit que {login} n'est pas admin")
        return done("FAIL:not_admin")

    # ⚠ NON-BLOCKING, so a second caller gets a sentence instead of a hang. The gesture below takes
    # minutes; a queued caller would sit mute through someone else's install.
    if not _gesture_lock.acquire(blocking=False):
        log(f"refus: {login} demande « {name} » pendant un autre geste")
        return done("FAIL:busy")
    try:
        log(f"{login} installe « {name} »")
        rc = run_gesture(name, emit)
    finally:
        _gesture_lock.release()

    # ⚠ UN CODE NEGATIF N'EST PAS UN CODE DE SORTIE : `wait()` rend `-N` quand l'enfant a ete TUE par
    # le signal N, et le relayer tel quel donne un `exit -15` que bash rend en 241 — un nombre qui ne
    # designe rien. Les deux natures se nomment separement parce que les gestes different : un geste
    # qui ECHOUE se diagnostique, un geste INTERROMPU se rejoue.
    if rc < 0:
        log(f"interrompu: « {name} » pour {login} — signal {-rc}")
        return done(f"FAIL:gesture_signalled:{-rc}")
    if rc != 0:
        log(f"echec: « {name} » pour {login} (rc={rc})")
        return done(f"FAIL:gesture_failed:{rc}")
    log(f"fait: « {name} » pour {login}")
    return done("OK")


def bind(path=None, group=None):
    """
    The listening socket — the lifecycle lives in `lcars_socket`, written once.

    ⚠ CINQ GESTES ET UN PIEGE (une socket residuelle -> EADDRINUSE, muet), ecrits UNE fois : six
    sockets dans ce process, une sixieme dans `lcars-privileged`, et le cycle de vie se partage par
    un MODULE, jamais en recopiant. Ce qui ne se partage PAS est le process — un seul process pour
    tout retomberait sur une seule classe de confiance.
    """
    return lcars_socket.bind(path or SOCKET_PATH, group or SOCKET_GROUP, SOCKET_MODE,
                            prefix="lcars-catalogue")


def serve_forever(srv, handler=None):
    handler = handler or serve_one
    while True:
        conn, _ = srv.accept()
        # ⚠ ONE THREAD PER CONNECTION, so that a refusal is instant even while a gesture runs. The
        # SERIALISATION lives on `_gesture_lock`, not on the accept loop: accepting one at a time
        # would make "busy" indistinguishable from "hung".
        threading.Thread(target=_guarded, args=(conn, handler), daemon=True).start()


def main():
    # ⚠ LE GARDE NOMME L'EXIGENCE, PAS LE MECANISME : elle est « je peux OUVRIR le jeton », jamais
    # « je suis root » — root n'est que le moyen le moins cher d'y arriver. Enonce ainsi, le garde
    # refuse tot et juste sous n'importe quel uid, et ne devient pas faux le jour ou le service
    # descend de root.
    try:
        with open(MASTER_TOKEN_FILE, "r", encoding="utf-8"):
            pass
    except OSError as exc:
        log(f"je ne peux pas ouvrir {MASTER_TOKEN_FILE} ({exc.strerror}) — "
            f"ce service EST le detenteur de l'autorite de ce conteneur, il ne demarre pas sans elle")
        return 1
    if not FORGE_BASE_URL:
        log("aucun FORGE_BASE_URL — un jeton sans forge ne veut rien dire")
        return 2

    # ⚠ LE JETON SYSTEME N'EST PAS UNE CONDITION DE DEMARRAGE, contrairement a l'autorite : trois
    # portes sur six n'en ont aucun usage. Son absence se dit ici et redevient une cause nommee au
    # moment du depot — refuser de demarrer fermerait le catalogue pour un manque qui ne le concerne
    # pas.
    try:
        with open(SYSTEM_TOKEN_FILE, "r", encoding="utf-8"):
            pass
    except OSError as exc:
        log(f"{SYSTEM_TOKEN_FILE} illisible ({exc.strerror}) — la boite de depot, l'envoi et les "
            f"entrees du deck refuseront, les trois autres portes n'en dependent pas")

    # SIX SOCKETS, UN THREAD D'ACCEPT CHACUNE. La serialisation des GESTES vit sur
    # `_gesture_lock`, pas sur la boucle d'accept : accepter un a la fois rendrait « occupe »
    # indiscernable de « pendu », et ni un jeton de role ni un depot n'ont a attendre un
    # `tofu apply`.
    # ⚠ LES PORTES DU DECK ONT LEUR GROUPE ET LEUR REPERTOIRE. Les quatre premieres s'ouvrent a
    # `fleet`, donc aux humains du conteneur ; les deux dernieres (l'entree et le depot) au DECK,
    # qui n'est pas de `fleet` et ne doit pas y entrer. Comme `lcars_socket.bind` donne au PARENT le groupe qu'on lui passe, les poser
    # dans un meme repertoire retirerait `fleet` des quatre premieres — c'est une mesure du cycle de
    # vie partage, pas une precaution de principe. L'envoi entre projets et le jeton d'une probe sont
    # avec les deux premieres : c'est le runtime d'un humain qui frappe, et la porte juge qu'il est
    # du groupe de la fleet (`in_fleet_group`), sans demander a la forge.
    portes = [(bind(SOCKET_PATH), serve_one, SOCKET_PATH, SOCKET_GROUP),
              (bind(ROLES_SOCKET_PATH), serve_role_token, ROLES_SOCKET_PATH, SOCKET_GROUP),
              (bind(PROBE_TOKEN_SOCKET_PATH), serve_probe_token, PROBE_TOKEN_SOCKET_PATH,
               SOCKET_GROUP),
              (bind(READY_ROOM_SOCKET_PATH), serve_send, READY_ROOM_SOCKET_PATH, SOCKET_GROUP),
              (bind(ENTRANCE_SOCKET_PATH, DEPOSIT_SOCKET_GROUP), serve_entrance,
               ENTRANCE_SOCKET_PATH, DEPOSIT_SOCKET_GROUP),
              (bind(DEPOSIT_SOCKET_PATH, DEPOSIT_SOCKET_GROUP), serve_deposit,
               DEPOSIT_SOCKET_PATH, DEPOSIT_SOCKET_GROUP)]
    for _srv, _handler, _path, _group in portes:
        log(f"a l'ecoute sur {_path} (0{SOCKET_MODE:o} {os.geteuid()}:{_group})")
    for _srv, _handler, _path, _group in portes[:-1]:
        threading.Thread(target=serve_forever, args=(_srv, _handler), daemon=True).start()
    serve_forever(portes[-1][0], portes[-1][1])


def _guarded(conn, handler=None):
    handler = handler or serve_one
    try:
        # ⚠ UN PAIR QUI SE TAIT NE DOIT PAS RETENIR UN THREAD. Sans delai, une connexion ouverte et
        # muette bloque sur `readline` pour toujours : un membre du groupe pourrait en ouvrir autant
        # qu'il veut et epuiser ce service sans jamais formuler une demande. Le delai porte sur la
        # LECTURE de la requete ; il est retire juste apres, car le geste lui-meme dure des minutes.
        conn.settimeout(REQUEST_TIMEOUT)
        handler(conn)
    except Exception as exc:  # noqa: BLE001 -- one bad request must never take the door down
        log(f"requete abandonnee: {exc}")
    finally:
        try:
            conn.close()
        except OSError:
            pass


if __name__ == "__main__":
    sys.exit(main())
