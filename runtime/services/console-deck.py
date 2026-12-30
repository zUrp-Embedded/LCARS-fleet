#!/usr/bin/env python3
# PROTO-V2 — le deck du conteneur : UNE page, des onglets verticaux, l'etat sonde en continu
#
# La coquille RESTE et le contenu change dans un cadre : une page generee une fois au demarrage
# affiche l'etat du boot, et chaque lien qui quitte la page fait perdre la vue d'ensemble.
#
# STDLIB SEULE (http.server) : l'image n'embarque pas de framework web et n'a pas a en embarquer un
# pour une page.
#
# CE QUE LE SERVEUR NE FAIT PAS : il ne PILOTE rien — aucun POST, aucune action. Il lit et il
# montre ; toute la conduite passe par les consoles ou par l'API de la fleet.
#
# ⚠ LA VUE AGENTS EST ICI, ET NULLE PART AILLEURS : ne la reimplemente pas dans une page a cote.

import html
import http.client
import hashlib
import datetime
import ipaddress
import json
import os
import re
import secrets
import select
import socket
import subprocess
import tempfile
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

# ⚠ LE MODULE VOISIN, PAS UN PAQUET : `lcars_facts.py` est POSE a cote de ce fichier par les deux
# rails, et c'est ce qui rend l'import valide sans installation. Meme forme que `lcars_socket` chez
# l'executeur de catalogue.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lcars_facts  # noqa: E402 -- apres le sys.path, c'est la condition de l'import

PORT = int(lcars_facts.get("LCARS_LANDING_PORT"))
# ⚠ `console-humans.sh` EST la regle, ce fichier la LIT — il ne refait pas le filtre a cote, avec des
# bornes qui divergeraient.
HUMANS_SH = os.environ.get("LCARS_CONSOLE_HUMANS", "/opt/lcars/console-humans.sh")

# ── THE DOOR ────────────────────────────────────────────────────────────────────────────────────
# WHAT THE AUTH IS FOR, AND IT IS NOT MAINLY SECURITY: the fleet is already partitioned per-human,
# so authenticating does not create the partition — it makes the INDEX personal. And since the forge
# is the master of humans, `preferred_username` falls straight onto /etc/passwd (same login on both
# sides by contract): routing and authorisation come out of ONE round trip.
#
# ⚠ WE READ THE CLAIMS FROM `userinfo`, NOT FROM THE id_token. Both carry the same `groups`, but
# validating an RS256 signature needs a crypto library this image does not carry, and an UNVERIFIED
# id_token is an attacker-supplied blob. `userinfo` is a direct server-to-forge call authenticated
# by the access token we just obtained: nothing to verify, because nothing untrusted carried it.
# ONE name for the file, the one the gesture that writes it uses (forge.d/deck-oidc.sh):
# the container points it under its state volume, the workstation keeps the protocol default.
OIDC_CONFIG = lcars_facts.get("LCARS_DECK_OIDC_FILE")
# Membership of THIS team is what separates a human of the fleet from a mere forge account. Free
# registration is deliberate — an account is inert on its own, and the single admin gesture that
# enrolls somebody is adding them here. A member gets `["<org>", "<org>:humans"]`; a self-registered
# guest gets NO `groups` claim at all.
#
# ⚠ UNE SEULE PAIRE DE VARIABLES NOMME CETTE EQUIPE, ET LES DEUX PORTES EN DERIVENT. Un literal ici
# et une paire chez le convergeur, c'est un renommage d'org qui casse en SILENCE et dans UN SEUL
# sens : la forge emet `<org>:humans`, cette page compare a `lcars:humans` et REFUSE tout humain non
# admin, pendant que le convergeur continue de creer leurs comptes.
FORGE_ORG = lcars_facts.get("LCARS_FORGE_ORG")
HUMANS_TEAM = "%s:%s" % (FORGE_ORG, lcars_facts.get("LCARS_HUMANS_TEAM"))
SESSION_COOKIE = "lcars_deck"
SESSION_TTL = 12 * 3600
PENDING_TTL = 600
# ⚠ LE LIRE EST CE QUI EMPECHE CETTE PAGE DE MENTIR : la forge accepte des logins qui ne peuvent PAS
# devenir un compte Unix, donc une personne peut etre enrolee dans l'equipe et ne jamais converger.
# Sans ce fichier, la page lui dirait « ca converge tout seul » pour une convergence qui n'arrivera
# jamais.
REFUSED_FILE = os.environ.get("LCARS_CONVERGER_REFUSED", "/run/lcars-converger.refused")

# ─── LA TABLE DE MONTAGE ────────────────────────────────────────────────────────────────────────
# LE RELAIS EST GENERIQUE : pas de route « console » ni de route « pod », des CIBLES de deux natures.
#
#   par-humain : /console/<login>/…  /pod/<login>/…  /probe-term/<login>/…  -> la socket de CET humain
#   systeme    : /admin/…                             -> un backend unique, sans <login>
#
# ⚠ Ce relais ne parle JAMAIS de terminal : apres le `101` il ne comprend plus rien de ce qu'il
# transporte, et c'est delibere.
CONSOLE_SOCK_ROOT = os.environ.get("LCARS_CONSOLE_SOCK_ROOT", "/run/lcars/console")
# ⚠ LA LISTE EST BLANCHE ET FERMEE : ce repertoire n'est pas « servi », ce sont des fichiers NOMMES
# qui le sont. Un serveur de statique generique dans un processus qui relaie des shells est une
# surface sans raison d'etre ouverte — et un `..` dans un nom n'est meme pas une question qui se pose.
DECK_STATIC = os.environ.get("LCARS_DECK_STATIC", "/opt/lcars/deck-static")
# LA DOC DE CETTE VERSION, BATIE PAR LE MEME COMMIT : le conteneur sert SA propre doc, pas la derniere
# en ligne ni une copie a resynchroniser.
#
# ⚠ HORS DU PREFIXE DE RELEASE, ET CE PROCESS EST LA RAISON : il largue ses privileges vers son
# compte de service, qui ne peut ni traverser ni ouvrir le prefixe RO. Sous le prefixe, chaque
# `open()` leverait et `/doc/` rendrait 404 sur des fichiers parfaitement presents.
DECK_DOC = os.environ.get("LCARS_DECK_DOC", "/opt/lcars/share/doc")
# ⚠ L'onglet du navigateur prend l'icone du document du HAUT, jamais celle de l'iframe : sans cette
# declaration, onglet muet meme quand la doc, elle, en a un.
DECK_FAVICON = os.environ.get("LCARS_DECK_FAVICON", "/opt/lcars/share/favicon")
# Les types servis, ENUMERES. Un dossier statique servi par extension inconnue rend `text/plain` ou
# pire ; et surtout, la liste EST la surface : ce qui n'est pas ici ne sort pas.
DOC_TYPES = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".svg": "image/svg+xml",
    ".png": "image/png",
    ".webp": "image/webp",
    ".woff2": "font/woff2",
    ".ico": "image/x-icon",
    ".json": "application/json; charset=utf-8",
    ".txt": "text/plain; charset=utf-8",
}
STATIC_FILES = {
    "xterm.js": "application/javascript; charset=utf-8",
    "xterm.css": "text/css; charset=utf-8",
    "addon-fit.js": "application/javascript; charset=utf-8",
}

# ── LA BOITE DE DEPOT ───────────────────────────────────────────────────────────────────────────
#
# CE SERVEUR N'ECRIT QUE DANS SA ZONE DE TRANSIT, ET C'EST LE POINT. Il tourne sous `lcars-system`,
# avec deux groupes accordes A L'EXEC (console-landing.sh) et aucun par adhesion : `lcars-console`
# pour joindre les consoles, et celui du service d'autorite pour joindre la porte de depot. Il ne
# peut ecrire ni dans `/home`, ni la ou vivent les jetons.
#
# LE FICHIER NE TRAVERSE PAS LA MEMOIRE. Le corps de la requete est ECRIT AU FIL DE L'EAU dans la
# zone de transit, l'empreinte se calcule pendant l'ecriture, et ce qui part sur la socket est le
# CHEMIN. Un base64 dans un corps JSON aurait coute un tiers de plus sur le fil et trois copies du
# fichier en memoire — tenable a 8 Mio, absurde a 50 Mo.
#
# ⚠ L'ATTRIBUTION EST DECLARATIVE, ET ELLE EST DITE TELLE QUELLE DANS L'ONGLET. Le commit porte
# l'humain comme AUTEUR ; la poussee reste celle du compte systeme, parce qu'aucun jeton personnel
# n'est CONSERVE dans ce conteneur. C'est une trace pour savoir qui a depose quoi, pas une preuve
# opposable a celui qui la conteste.
#
# DEUX FACONS DE DIRE QUI DEPOSE, UN SEUL DEPOT. La session du navigateur (cookie + `X-Deck-Csrf`),
# ou, pour un agent en ligne de commande sur une machine du LAN, le jeton d'acces personnel de
# l'humain dans `Authorization` (`deposit_identity`). Le jeton TRAVERSE la requete : il sert a
# demander a la forge qui il est, puis disparait avec la pile de l'appel — ni session, ni fichier,
# ni journal. La suite (gardes, transit, porte) est la meme, et l'attribution aussi.
DEPOSIT_SOCKET = lcars_facts.get("LCARS_DEPOSIT_SOCKET")
# Sur DISQUE, jamais sous `/run` : c'est un tmpfs, donc 50 Mo de transit y seraient 50 Mo de RAM.
DEPOSIT_SPOOL = lcars_facts.get("LCARS_DEPOSIT_SPOOL")
# La meme borne que la porte d'en face, et les deux se lisent : celle-ci refuse au fil de la
# lecture, celle d'en face mesure le fichier qu'elle trouve.
DEPOSIT_MAX_BYTES = int(lcars_facts.get("LCARS_DEPOSIT_MAX_BYTES"))
# Le temps d'un depot, pas celui d'une question : la porte pousse le fichier vers la forge pendant
# que ce delai court.
DEPOSIT_TIMEOUT = int(os.environ.get("LCARS_DEPOSIT_TIMEOUT", "600"))
# ⚠ NI LA BRANCHE NI LE REPERTOIRE NE SONT RECOPIES ICI. Ce serveur ne decide pas de la
# destination : il relaie, et la porte lui REND le depot et le chemin qu'elle a ecrits. Une copie de
# plus du nom de la branche serait un miroir que rien ne tient — l'autorite est
# `Fleet.Layout.workshop_branch/0`, et le seul miroir est la porte, tenu par un mur.
# Les causes que la porte rend sont des JETONS ; les phrases sont ici, parce que c'est cette page
# que l'operateur regarde. Une cause inconnue se montre telle quelle plutot que d'etre lissee en
# « erreur » : un jeton qu'on n'a pas prevu se cherche dans les logs, une phrase vague ne se cherche
# nulle part.
DEPOSIT_CAUSES = {
    "not_the_deck": "ce conteneur refuse le relais du deck — le service de depot ne le reconnait pas",
    "bad_request": "le deck a mal formule la demande",
    "bad_login": "le deck a relaye un login que la porte refuse",
    "bad_project": "nom de projet refuse",
    "bad_name": ("nom refuse : un segment vide, cache (commencant par un point) ou finissant par un "
                 "point, un nom reserve par Windows (CON, AUX, NUL, COM1…), un caractere de controle "
                 "ou l'un de \\ : * ? \" < > |, plus de 240 octets par segment ou plus de 8 niveaux "
                 "de dossiers"),
    "bad_digest": "empreinte du fichier illisible",
    "bad_spool": "le fichier de transit n'est pas la ou la porte l'attend",
    "size_mismatch": "la taille annoncee et le fichier ne concordent pas — rien n'est depose",
    "hash_mismatch": "le contenu recu ne correspond pas a son empreinte — rien n'est depose",
    "too_big": "fichier trop gros pour la boite de depot",
    "empty": "fichier vide",
    "unknown_project": "aucun catalogue de cette machine ne porte ce projet sur la forge",
    "no_workshop_branch": "ce projet n'a pas encore de face workshop sur la forge — rien n'est depose",
    "listing_too_long": "la ready room de ce projet est trop longue pour remplacer un fichier — fais le menage",
    "ambiguous_project": "ce nom de projet existe dans plusieurs catalogues — la porte ne choisit pas",
    "no_authority": "ce conteneur n'a pas de jeton utilisable pour deposer",
    "forge_unreachable": "la forge n'a pas repondu — rien n'est depose",
    "unknown_peer": "la porte de depot ne sait pas qui frappe",
    # Les trois dernieres ne viennent pas de la porte : c'est CE serveur qui les nomme, quand la
    # porte ne repond pas. Un depot refuse et un depot non tente appellent des gestes opposes.
    "porte_fermee": "le service de depot de ce conteneur est eteint — rien n'est depose",
    "porte_muette": "le service de depot accepte et se tait — rien n'est confirme",
    "verdict_illisible": "la porte de depot a repondu quelque chose d'inattendu",
}

# ── LES ENTREES APPRISES ────────────────────────────────────────────────────────────────────────
#
# UN HUMAIN DU LAN ENTRE PAR UNE ADRESSE QUE PERSONNE N'A DECLAREE : celle de la machine, un relais
# Windows devant un WSL, le port publie d'un conteneur, une redirection de routeur. L'adresse est
# dans la requete (`Host`), et c'est la que le deck l'apprend — pas en enumerant des interfaces, qui
# ne voient pas les relais. La forge ne renvoie que vers des `redirect_uris` enregistres ; le deck n'a
# aucun jeton forge, il DEMANDE l'enregistrement au service d'autorite, sur sa porte `entrance.sock`.
#
# ⚖ LA BORNE (capitaine, 2026-11-28 : le LAN est repute de confiance) : seuls les litteraux d'adresse
# privee s'apprennent — IPv4 de 10/8, 172.16/12, 192.168/16, 169.254/16, IPv6 de fc00::/7, avec ou
# sans port. Un nom (`.local`, nom de machine) ou une adresse publique passe par `LCARS_DECK_ORIGINS`,
# et la page de refus le dit. La loopback reste declaree par `deck-oidc.sh`, comme avant.
#
# ⚠ `entrance_learnable` A UNE COPIE CITEE chez le service d'autorite (`catalogue-executor.py`), qui
# rejuge la borne avant d'ecrire. Le banc des entrees joue la meme table sur les deux.
ENTRANCE_SOCKET = lcars_facts.get("LCARS_DECK_ENTRANCE_SOCKET")
# L'etat que le service d'autorite tient : les entrees apprises, et le secret que la forge a regenere
# en les enregistrant (un `PATCH` de l'application le regenere). Le deck le LIT, a chaque requete, et
# n'y ecrit jamais.
ENTRANCES_FILE = lcars_facts.get("LCARS_DECK_ENTRANCES_FILE")
ENTRANCE_TIMEOUT = int(os.environ.get("LCARS_DECK_ENTRANCE_TIMEOUT", "40"))
# Les plages qui s'apprennent (RFC 1918, RFC 3927, RFC 4193), ecrites par leurs octets et leur
# longueur de prefixe : ce sont des PLAGES, pas des adresses de machine — celles-ci, le mur MUR 15
# (`deploy/tests/variable_walls.bats`) les refuse en code, a juste titre, sous leur forme pointee.
ENTRANCE_NETS = tuple(ipaddress.ip_network((bytes(octets), prefixe)) for octets, prefixe in (
    ((10, 0, 0, 0), 8), ((172, 16, 0, 0), 12), ((192, 168, 0, 0), 16), ((169, 254, 0, 0), 16),
    ((0xfc,) + (0,) * 15, 7)))
ENTRANCE_HOST_RX = re.compile(r"(?:\[([0-9a-f:]+)\]|([0-9.]+))(?::([1-9][0-9]{0,4}))?")
# Ce que vaut un en-tete `Host` pour etre recopie vers la forge : un nom, un IPv4 ou un IPv6 entre
# crochets, et un port. Le reste n'est pas recopie dans un `Location`.
HOST_RX = re.compile(r"(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9](?:[A-Za-z0-9.-]{0,251}[A-Za-z0-9])?)(?::([0-9]{1,5}))?")
ENTRANCE_CAUSES = {
    "not_the_deck": "le service d'autorite ne reconnait pas ce deck",
    "unknown_peer": "le service d'autorite ne sait pas qui frappe",
    "bad_request": "le deck a mal formule la demande",
    "not_private": "le service d'autorite refuse d'apprendre cette adresse",
    "unknown_client": "la forge ne connait pas le client OAuth2 de ce deck — rejouer le provisioning le repose",
    "no_authority": "ce conteneur n'a pas de jeton utilisable pour ecrire sur la forge",
    "forge_refused": "la forge a refuse l'enregistrement",
    "forge_unreachable": "la forge n'a pas repondu",
    "store_unwritable": "le service d'autorite ne peut pas ecrire l'etat des entrees",
    # Les trois dernieres ne viennent pas de la porte : c'est CE serveur qui les nomme.
    "porte_fermee": "le service d'autorite de ce conteneur est eteint",
    "porte_muette": "le service d'autorite accepte et se tait",
    "verdict_illisible": "le service d'autorite a repondu quelque chose d'inattendu",
    "toujours_absente": "le service d'autorite dit l'avoir enregistree, et la configuration ne la porte pas",
}


def entrance_learnable(host):
    """
    Vrai si `host` (la valeur d'un en-tete `Host`) est un litteral d'adresse privee qui s'apprend.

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


def _is_loopback(hostname):
    """`localhost`, 127/8 ou ::1 — un nom ou une adresse que chaque machine resout chez elle."""
    h = (hostname or "").strip("[]").lower()
    if h == "localhost" or h.endswith(".localhost"):
        return True
    try:
        return ipaddress.ip_address(h).is_loopback
    except ValueError:
        return False


def browser_forge(public_url, host):
    """
    L'adresse de la forge pour CE navigateur : `public_url`, ou l'hote de son entree.

    ⚠ UNE LOOPBACK NE DESIGNE QUE LA MACHINE QUI LA RESOUT. `http://localhost:<port>` envoie le
    navigateur d'une autre machine du LAN chez lui-meme. Quand l'hote de `public_url` est une
    loopback, la forge est donc cherchee la ou le navigateur a trouve le deck — l'hote de la
    requete, au port de `public_url`. Une adresse de forge qui n'est pas une loopback a ete choisie
    pour etre vue de partout : elle reste telle quelle. Un `Host` absent, loopback ou d'une forme
    inattendue ne change rien non plus.
    """
    base = (public_url or "").rstrip("/")
    try:
        parts = urllib.parse.urlsplit(base)
        port = parts.port
    except ValueError:
        return base
    if not _is_loopback(parts.hostname):
        return base
    m = HOST_RX.fullmatch(host or "")
    if not m or _is_loopback(m.group(1)):
        return base
    netloc = m.group(1) + (f":{port}" if port else "")
    return urllib.parse.urlunsplit((parts.scheme, netloc, parts.path, "", ""))


def learn_entrance(client_id, host):
    """
    Demande au service d'autorite d'enregistrer `http://<host>/auth/callback`. Rend `(True,
    "learned" | "known")`, ou `(False, cause)`.

    Le fil est celui des autres portes : une ligne de requete, une ligne de verdict. Le secret que la
    forge regenere ne passe PAS par ici : le service l'ecrit dans `ENTRANCES_FILE`, que
    `oidc_config` relit.
    """
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(ENTRANCE_TIMEOUT)
            sock.connect(ENTRANCE_SOCKET)
            wire = sock.makefile("rw", encoding="utf-8", newline="\n")
            wire.write(f"entrance {client_id} {host}\n")
            wire.flush()
            verdict = (wire.readline() or "").rstrip("\r\n")
    except (ConnectionRefusedError, FileNotFoundError):
        print(f"[lcars-deck] entree {host} : rien n'ecoute sur {ENTRANCE_SOCKET}",
              file=sys.stderr, flush=True)
        return False, "porte_fermee"
    except (socket.timeout, TimeoutError):
        print(f"[lcars-deck] entree {host} : {ENTRANCE_SOCKET} accepte et se tait",
              file=sys.stderr, flush=True)
        return False, "porte_muette"
    except OSError as exc:
        print(f"[lcars-deck] entree {host} : {ENTRANCE_SOCKET} ({exc})", file=sys.stderr, flush=True)
        return False, "porte_fermee"
    if verdict in ("OK:learned", "OK:known"):
        print(f"[lcars-deck] entree http://{host}/auth/callback : "
              f"{'apprise' if verdict == 'OK:learned' else 'deja enregistree'}",
              file=sys.stderr, flush=True)
        return True, verdict[3:]
    cause = verdict[5:] if verdict.startswith("FAIL:") else "verdict_illisible"
    print(f"[lcars-deck] entree {host} REFUSEE : {cause}", file=sys.stderr, flush=True)
    return False, cause


# ── LES PROBES ──────────────────────────────────────────────────────────────────────────────────
#
# UNE PROBE APPELLE, LE DECK N'APPELLE JAMAIS. Une machine du LAN hors de la fleet frappe
# `POST /probe` avec son jeton forge, son nom, sa description et les resultats de ses ordres ; la
# requete reste ouverte jusqu'a l'arrivee d'un ordre, ou PROBE_WAIT_S. C'est a la fois l'annonce,
# le statut et le canal d'ordres (D10). Le deck ne garde rien : il verifie le jeton, puis il remet
# l'appel au runtime de la fleet de rattachement, sur sa porte `probe.sock`, et rend sa reponse.
#
# ⚠ LE COMPTE `probe` N'ENTRE PAS PAR LE LOGIN. `may_enter` reste la regle de la connexion OIDC et
# des depots ; la route qui accepte un jeton de probe — celle-ci — la CONSULTE et y ajoute le
# compte, sans la recopier (`probe_may_call`). Au login, `probe` reste refuse, et sur `/deposit`
# aussi : la boite de depot est celle des humains, une probe n'y depose pas (#571).
#
# Le nom du compte et la forme d'un nom de probe sont ceux du service d'autorite
# (`catalogue-executor.py`, PROBE_ACCOUNT et PROBE_NAME_RX), miroirs tenus egaux par
# `console-deck_probe_test.py` — comme le defaut de `var.probe_account` l'est par le sien.
PROBE_ACCOUNT = "probe"
PROBE_NAME_RX = re.compile(r"[a-z0-9-]{1,32}")
# L'ENREGISTREMENT PAR CODE (D14) PASSE PAR LA MEME ROUTE, SANS JETON. Une probe neuve n'a pas de
# jeton : elle presente, au lieu d'un jeton, le code de 4 chiffres que l'humain a obtenu par
# `lcars probe enroll` — `POST /probe` SANS `Authorization`, un corps `{"name", "code"}` — et recoit
# `{"ok": true, "name", "fleet", "token", "seat_key"}` : son jeton `probe-<nom>`, le login de la fleet
# qu'elle rejoint, celle de l'humain qui a demande le code (`probe_enroll`), et la cle publique du
# siege pour cette fleet (SEAT_KEY_FIELD, plus bas). Un corps sans `code` reste
# l'appel sans jeton d'avant, refuse `no_token` a l'octet.
#
# ⚠ LE DECK NE FORGE PAS. `probe-token.sock` n'admet que les humains de l'equipe, et le deck — la
# seule piece du siege exposee au LAN — tourne sous `lcars-system` : lui ouvrir la forge, sans code
# a presenter, deplacerait le mur a l'endroit le plus expose. Le code est tenu par le runtime de
# l'humain qui l'a demande ; le deck lui RELAIE l'echange par sa porte `probe.sock`, et c'est ce
# runtime, sous son humain, qui forge. Le jeton forge traverse le deck une fois, vers la probe, et
# n'est garde nulle part ici.
#
# LA LIGNE DU CAPITAINE NE PORTE QUE LE CODE : la fleet se retrouve par le code. Le deck demande a
# chaque fleet servie si elle le tient (`/enroll/check`, sans rien toucher), l'echange dans la seule
# qui le tient (`/enroll/redeem`), et l'ANNULE la ou deux le tiennent au meme moment
# (`/enroll/void`) : rien n'est forge, et l'humain redemande un code.
PROBE_CODE_RX = re.compile(r"[0-9]{4}")
# Un corps d'echange tient en quelques octets ; au-dela, ce n'est pas un echange, et l'appel sans
# jeton est refuse comme avant.
PROBE_ENROLL_BODY_MAX = 4 * 1024
# La question a chaque fleet est locale et immediate ; l'echange attend la forge du jeton, que le
# runtime borne a 65 s (`Fleet.Probe.TokenDoor`).
PROBE_ENROLL_CHECK_S = 3
PROBE_ENROLL_REDEEM_S = 70
# Les etats d'un code que rend `/enroll/check` (`Fleet.Probe.Enrollment`).
PROBE_CODE_STATES = ("live", "used", "expired", "void", "unknown")
# LA CLE DU SIEGE VOYAGE AVEC LE JETON (D21, D14). Un echange reussi rend aussi, sous SEAT_KEY_FIELD,
# la cle PUBLIQUE ssh de la fleet qui a emis le code : la probe la pose dans l'`authorized_keys` de
# son agent, derriere une commande forcee qui n'ouvre que l'attache de son tmux
# (`probe/bin/probe_seat_key.py`), et le terminal de la probe dans ce deck s'y connecte.
#
# UNE PAIRE PAR HUMAIN, PAS UNE POUR LE SIEGE ENTIER, et c'est l'isolation des consoles : la partie
# privee vit dans le home de l'humain, lisible par lui seul, et c'est SON ttyd qui lance le `ssh`
# (`console.sh`, `console-probe.py`). Une cle commune aux humains laisserait chacun atteindre les
# probes des autres fleets a cote du deck — le geste de panoptique qu'`authorize` refuse.
#
# Le deck n'en voit que la partie publique, que `console.sh` publie dans le repertoire de socket de
# l'humain (SEAT_KEY_FILE, groupe des consoles). Absente, l'echange reussit sans elle : le jeton est
# deja forge, et le refuser maintenant le perdrait.
SEAT_KEY_FIELD = "seat_key"
SEAT_KEY_FILE = "probe-ssh.pub"
SEAT_KEY_MAX = 4096
SEAT_KEY_RX = re.compile(r"(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa) [A-Za-z0-9+/]+={0,3}"
                         r"( [!-~]{1,128})?")
# L'attente d'un appel sans ordre : la porte du runtime la tient, le deck la lui donne. Une
# constante, pas un reglage : la probe y cale son propre delai (au-dela de PROBE_WAIT_S + marge).
PROBE_WAIT_S = 50
# Ce que le deck accorde au runtime au-dela de l'attente, pour repondre.
PROBE_MARGIN_S = 5
# La description est OPAQUE pour le deck (la probe en definit les champs) : il n'en borne que la
# taille, mesuree sur son encodage compact.
PROBE_DESCRIPTION_MAX = 64 * 1024
# Le corps entier : la description, plus les resultats (16 au plus, 16 Kio de sortie chacun).
PROBE_BODY_MAX = 512 * 1024
# Les causes sont des JETONS, rendus a la probe dans `cause` : elle decide de son geste sur le
# jeton, l'humain lit la phrase. `fleet_off` et `fleet_unreachable` sont deux etats, pas un :
# eteinte, la fleet a ete MESUREE absente ; injoignable, on n'a pas pu mesurer (`fleet_pods`).
PROBE_CAUSES = {
    "no_token": "jeton absent : « Authorization: token <jeton> »",
    "bad_header": "en-tete Authorization illisible : « token <jeton> » ou « Bearer <jeton> »",
    "no_forge": "ce deck n'a pas de forge configuree — la probe n'est pas inscrite",
    "token_refused": "jeton refuse par la forge",
    "token_scope": "ce jeton ne laisse pas lire l'utilisateur et ses equipes (portee read:user)",
    "forge_unreachable": "la forge n'a pas repondu — la probe n'est pas inscrite",
    "forge_garbled": "la forge a repondu quelque chose d'inattendu — la probe n'est pas inscrite",
    "length_required": "Content-Length requis",
    "too_big": "requete trop grosse pour un appel de probe",
    "bad_request": "corps illisible : un objet JSON est attendu",
    "bad_name": "nom de probe refuse : [a-z0-9-]{1,32}",
    "bad_fleet": "fleet de rattachement absente ou illisible : le login d'un humain de ce siege",
    "bad_description": "description absente : un objet JSON est attendu",
    "description_too_big": "description trop grosse (64 Kio au plus)",
    "bad_results": "resultats illisibles : une liste de {id, ok, sortie}",
    "bad_wait": "le deck a mal formule l'attente",
    "token_in_body": "le jeton figure dans le corps — rien n'est inscrit, et la liste ne le gardera pas",
    "humans_unreadable": "la liste des humains de ce siege est illisible — rien n'est inscrit",
    "unknown_fleet": "aucun humain de ce siege ne porte ce login — la probe n'est pas inscrite",
    "too_many_probes": "la liste de cette fleet est pleine (64 probes)",
    "fleet_off": "la fleet de rattachement est eteinte — la probe n'est pas inscrite, reessaie",
    "fleet_unreachable": "la fleet de rattachement ne repond pas — rien n'est confirme",
    "fleet_denied": "le deck n'a pas le droit d'ouvrir la porte des probes de cette fleet",
    "fleet_deaf": "la fleet de rattachement a repondu quelque chose d'inattendu",
    "bad_code": "code d'enregistrement illisible : 4 chiffres, en chaine",
    "unknown_code": "aucune fleet de ce siege ne tient ce code — l'humain en obtient un par "
                    "« lcars probe enroll »",
    "code_used": "ce code a deja servi : il ne s'echange qu'une fois — rien n'est forge, "
                 "demande un autre code",
    "code_expired": "ce code a expire (15 minutes) — rien n'est forge, demande un autre code",
    "code_void": "ce code a ete annule : deux fleets le tenaient — demande un autre code",
    "code_ambiguous": "deux fleets de ce siege tiennent ce code au meme moment : il est annule, "
                      "rien n'est forge — demande un autre code",
    "mint_failed": "le jeton n'a pas pu etre forge — le code reste valable, reessaie",
}

# Les phrases de l'etape du jeton (`Deck._token_identity`), une table par route : l'etape est
# commune, ce qu'elle dit a celui qu'elle refuse ne l'est pas.
DEPOSIT_TOKEN_DOOR = {
    "log": "depot par jeton",
    "outside": "hors de %s" % HUMANS_TEAM,
    "no_token": "session expiree — recharge la page",
    "bad_header": "en-tete Authorization illisible : « token <jeton> » ou « Bearer <jeton> »",
    "no_forge": "ce deck n'a pas de forge configuree — rien n'est depose",
    "token_refused": "jeton refuse par la forge",
    "token_scope": "ce jeton ne laisse pas lire l'utilisateur et ses equipes (portee read:user)",
    "forge_unreachable": DEPOSIT_CAUSES["forge_unreachable"],
    "forge_garbled": "la forge a repondu quelque chose d'inattendu — rien n'est depose",
    "not_admitted": "%(login)s n'est pas membre de %(team)s — le depot est refuse",
}
PROBE_TOKEN_DOOR = dict(
    {k: PROBE_CAUSES[k] for k in ("no_token", "bad_header", "no_forge", "token_refused",
                                  "token_scope", "forge_unreachable", "forge_garbled")},
    log="probe",
    outside="ni %s, ni admin de la forge, ni %s" % (HUMANS_TEAM, PROBE_ACCOUNT),
    not_admitted=("%(login)s n'est ni membre de %(team)s, ni admin de la forge, ni le compte "
                  "des probes — la probe n'est pas inscrite"),
)

# Nature d'une cible par-humain -> nom de la socket dans son repertoire. `probe-term` est le terminal
# des probes de la fleet de l'humain (D21) : un ttyd `--url-arg` sous l'humain, comme celui des pods,
# dont la commande est le `ssh` du siege vers l'agent d'une probe (`console.sh`, `console-probe.py`).
# Ni `probe` ni `probe.sock` : le premier est la route des probes, le second la porte des probes du
# runtime, dans ce meme repertoire.
PER_HUMAN_TARGETS = {"console": "console.sock", "pod": "pod.sock", "probe-term": "probe-term.sock"}
# Nature d'une cible systeme -> chemin de socket absolu. VIDE, ET C'EST HONNETE : le mecanisme
# d'autorisation admin existe et est teste ; aucun backend systeme n'est encore ecrit. Une entree
# ici suffira a en publier un, sans toucher a `authorize`.
SYSTEM_TARGETS = {}

_lock = threading.Lock()
_sessions = {}
_pending = {}


def deck_socket_for(login):
    """Ou ecoute le deck d'observation de cet humain. Meme derivation que le runtime, pas une table."""
    return os.path.join(CONSOLE_SOCK_ROOT, login, "deck.sock")


class _UnixHTTPConnection(http.client.HTTPConnection):
    """
    `http.client` sur une socket AF_UNIX. LA STDLIB NE SAIT PAS LE FAIRE, et c'est le seul motif de
    cette classe : `urlopen` ne connait que des URLs, or il n'y a plus d'URL — le deck n'a pas
    d'adresse. Tout le reste (requete, en-tetes, decoupage de la reponse) reste celui de la stdlib ;
    on ne remplace QUE l'etablissement de la connexion.
    """

    def __init__(self, sock_path, timeout):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        # ⚠ LES ERREURS DE `connect` REMONTENT TELLES QUELLES, ET C'EST DELIBERE. `PermissionError`,
        # `FileNotFoundError` et `ConnectionRefusedError` sont TROIS diagnostics differents que
        # l'appelant traduit en trois etats differents. Les envelopper dans une exception maison
        # ferait perdre exactement l'information qui distingue « la fleet est eteinte » de « je n'ai
        # pas le droit de lui parler ».
        s.connect(self._sock_path)
        self.sock = s


def unix_get(sock_path, path, timeout=2):
    """Un GET sur une socket AF_UNIX. Rend `(code, corps)`; les erreurs de connexion remontent."""
    conn = _UnixHTTPConnection(sock_path, timeout)
    try:
        conn.request("GET", path, headers={"Host": "lcars"})
        r = conn.getresponse()
        return r.status, r.read()
    finally:
        conn.close()


def deposit_wire(login, projet, name, spool, taille, digest):
    """
    Les deux lignes de requete du fil `deposit.sock` (lues par `serve_deposit`) : la requete, puis
    le chemin du fichier de transit.

        deposit <login> <slug> <sha256> <taille> <nom>

    Le nom du fichier est le dernier champ, et peut porter des espaces.
    """
    return f"deposit {login} {projet} {digest} {taille} {name}\n{spool}\n"


def deposit(login, projet, name, spool, taille, digest):
    """
    Un depot relaye a la porte qui detient le jeton. Rend `(ok, detail_ou_cause)`.

    LE FIL EST VOLONTAIREMENT BETE, comme celui des deux autres portes : une ligne de requete, une
    ligne qui donne le CHEMIN du fichier de transit, une ligne de verdict. Le fichier lui-meme ne
    passe pas par la socket — il est deja sur le disque, ecrit au fil de l'eau par la route qui l'a
    recu.

    ⚠ L'EMPREINTE EST CALCULEE ICI ET VERIFIEE LA-BAS. Ce n'est pas une ceinture de plus : c'est ce
    qui rend les deux journaux independants. Celui-ci ecrit ce qu'il a lu du navigateur, celui d'en
    face ce qu'il trouve sur le disque ; un transit altere se denonce.
    """
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(DEPOSIT_TIMEOUT)
            sock.connect(DEPOSIT_SOCKET)
            wire = sock.makefile("rw", encoding="utf-8", newline="\n")
            wire.write(deposit_wire(login, projet, name, spool, taille, digest))
            wire.flush()
            verdict = (wire.readline() or "").rstrip("\r\n")
    except (ConnectionRefusedError, FileNotFoundError):
        # PERSONNE N'ECOUTE = LE SERVICE EST ETEINT, et c'est une mesure, pas une supposition. La
        # meme distinction que pour les decks des humains : un refus de connexion se nomme, un
        # silence se nomme autrement.
        print(f"[lcars-deck] depot impossible : rien n'ecoute sur {DEPOSIT_SOCKET}",
              file=sys.stderr, flush=True)
        return False, "porte_fermee"
    except (socket.timeout, TimeoutError):
        print(f"[lcars-deck] depot: {DEPOSIT_SOCKET} accepte et se tait", file=sys.stderr, flush=True)
        return False, "porte_muette"
    except OSError as exc:
        print(f"[lcars-deck] depot: {DEPOSIT_SOCKET} ({exc})", file=sys.stderr, flush=True)
        return False, "porte_fermee"

    if verdict.startswith("OK:"):
        sha, _, reste = verdict[3:].partition(" ")
        repo, _, chemin = reste.partition(" ")
        print(f"[lcars-deck] depot de {login} : « {name} » ({taille} o, sha256 {digest[:12]}…) "
              f"-> {repo} {chemin} (commit {sha[:12]})", file=sys.stderr, flush=True)
        return True, {"sha": sha, "repo": repo, "path": chemin, "sha256": digest}
    cause = verdict[5:] if verdict.startswith("FAIL:") else "verdict_illisible"
    print(f"[lcars-deck] depot de {login} REFUSE : {cause}", file=sys.stderr, flush=True)
    return False, cause


def spool_write(source, annonce):
    """
    Ecrit le corps de la requete dans la zone de transit, par tranches. Rend `(chemin, taille, sha)`.

    ⚠ LA BORNE S'APPLIQUE AU FIL DE LA LECTURE, pas seulement sur la taille annoncee : un client qui
    ment sur `Content-Length` ne doit pas pouvoir remplir le disque parce qu'on l'a cru. On lit ce
    qui est annonce, on s'arrete a la borne, et le fichier part avec.

    Le fichier nait dans un repertoire `setgid` : il herite du groupe de la porte, qui doit le LIRE.
    Le mode est resserre a `0640` — le deck l'ecrit, la porte le lit, personne d'autre.
    """
    os.makedirs(DEPOSIT_SPOOL, exist_ok=True)
    fd, chemin = tempfile.mkstemp(prefix="depot-", dir=DEPOSIT_SPOOL)
    h = hashlib.sha256()
    taille = 0
    try:
        os.fchmod(fd, 0o640)
        with os.fdopen(fd, "wb") as sortie:
            reste = annonce
            while reste > 0:
                morceau = source.read(min(1024 * 1024, reste))
                if not morceau:
                    break
                taille += len(morceau)
                if taille > DEPOSIT_MAX_BYTES:
                    raise ValueError("depasse la borne")
                h.update(morceau)
                sortie.write(morceau)
                reste -= len(morceau)
    except BaseException:
        spool_remove(chemin)
        raise
    return chemin, taille, h.hexdigest()


def spool_remove(chemin):
    """Le transit ne survit pas au depot, reussi ou non — sinon le disque se remplit en silence."""
    try:
        os.unlink(chemin)
    except OSError as exc:
        print(f"[lcars-deck] transit non nettoye : {chemin} ({exc})", file=sys.stderr, flush=True)


def probe_may_call(login, groups, admin):
    """
    Qui peut entrer par jeton sur la route des probes (`/probe`) : la regle commune (`may_enter`),
    PLUS le compte `probe`.

    ⚠ ELLE CONSULTE `may_enter`, ELLE NE LA RECOPIE PAS : changer la regle commune change cette
    route avec la connexion OIDC. Et la connexion OIDC ne la consulte pas — c'est ce qui garde le
    compte `probe` hors du navigateur. Un humain de l'equipe (ou l'admin) entre aussi : D10 dit
    « le code de #130, tel quel, plus le compte probe ».
    """
    return may_enter(groups, admin) or login == PROBE_ACCOUNT


def deposit_may_call(login, groups, admin):
    """
    Qui peut deposer par jeton (`/deposit`) : la regle commune (`may_enter`), et elle seule — le
    compte `probe` n'y entre pas, la boite de depot est celle des humains.
    """
    return may_enter(groups, admin)


def probe_socket_for(login):
    """La porte des probes du runtime de cet humain, a cote de son deck d'observation."""
    return os.path.join(CONSOLE_SOCK_ROOT, login, "probe.sock")


def probe_refusal(cause):
    """Le corps d'un refus rendu a une probe : le jeton de la cause, et sa phrase."""
    return {"ok": False, "cause": cause,
            "why": PROBE_CAUSES.get(cause, f"refus de la porte des probes : {cause}")}


def probe_call_of(req, token):
    """
    L'appel d'une probe, verifie : `(call, None, None)`, ou `(None, code, cause)`.

    `call` est ce qui part au runtime : le nom, la description, les resultats — et rien d'autre.
    Ni la fleet (c'est l'ADRESSE de l'appel, pas son contenu), ni le jeton. Le detail des
    resultats est juge par la porte du runtime, qui les range ; le deck n'en verifie que la forme.

    ⚠ UN JETON DANS LE CORPS EST REFUSE, et c'est ce qui rend « la liste ne contient jamais le
    jeton » vrai sans condition : la description est opaque et gardee telle quelle, donc une probe
    qui y recopierait son jeton le ferait servir par `GET /api/probes`.
    """
    if not isinstance(req, dict):
        return None, 400, "bad_request"
    name = req.get("name")
    if not isinstance(name, str) or not PROBE_NAME_RX.fullmatch(name):
        return None, 400, "bad_name"
    fleet = req.get("fleet")
    if not isinstance(fleet, str) or not fleet:
        return None, 400, "bad_fleet"
    description = req.get("description")
    if not isinstance(description, dict):
        return None, 400, "bad_description"
    compact = json.dumps(description, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
    if len(compact) > PROBE_DESCRIPTION_MAX:
        return None, 413, "description_too_big"
    results = req.get("results", [])
    if not isinstance(results, list):
        return None, 400, "bad_results"
    call = {"name": name, "description": description, "results": results}
    if token and token in json.dumps(call, ensure_ascii=False):
        return None, 400, "token_in_body"
    return call, None, None


def probe_relay(fleet, call, wait_s):
    """
    Remet l'appel d'une probe a la porte du runtime de `fleet`. Rend `(code, corps)` pour la probe.

    LE FIL : `POST /poll`, un objet JSON `{name, description, results, wait_ms}` ; la porte rend
    `200 {"orders": [...], "syncthing": {...}, "master": {...}}` (les ordres, vides quand l'attente
    s'est epuisee ; le dossier et les pairs Syncthing que la fleet donne a cette probe,
    `Fleet.Probe.Syncthing` ; la probe qui sert le depot de fichiers de la fleet et son URL, ou
    aucune, `Fleet.Probe.Master`), ou `4xx {"error": <cause>}`. `syncthing` et `master` sont OPAQUES
    pour le deck, comme la description : il les rend tels quels a la probe quand ce sont des objets,
    et ne les rend pas sinon.

    TROIS ETATS, PAS DEUX, la regle de `fleet_pods` : pas de socket, ou une socket residuelle que
    personne n'accepte, c'est une fleet ETEINTE (`fleet_off`, mesure faite) ; un timeout ou une
    connexion coupee, c'est une fleet INJOIGNABLE (`fleet_unreachable`, pas de mesure) ; un refus de
    permission, c'est un deck qui n'a pas le groupe (`fleet_denied`), et ca se repare.
    """
    conn = _UnixHTTPConnection(probe_socket_for(fleet), wait_s + PROBE_MARGIN_S)
    try:
        conn.request("POST", "/poll", body=json.dumps(call).encode("utf-8"),
                     headers={"Host": "lcars", "Content-Type": "application/json"})
        r = conn.getresponse()
        code, raw = r.status, r.read()
    except PermissionError:
        return 503, probe_refusal("fleet_denied")
    except (FileNotFoundError, ConnectionRefusedError):
        return 503, probe_refusal("fleet_off")
    except (TimeoutError, socket.timeout, OSError, http.client.HTTPException):
        return 504, probe_refusal("fleet_unreachable")
    finally:
        conn.close()
    try:
        said = json.loads(raw)
    except ValueError:
        said = None
    if code == 200 and isinstance(said, dict) and isinstance(said.get("orders"), list):
        body = {"ok": True, "orders": said["orders"]}
        for k in ("syncthing", "master"):
            if isinstance(said.get(k), dict):
                body[k] = said[k]
        return 200, body
    if code in (400, 413, 429) and isinstance(said, dict) and isinstance(said.get("error"), str):
        return code, probe_refusal(said["error"])
    return 502, probe_refusal("fleet_deaf")


def enroll_ask(fleet, step, payload, timeout):
    """
    Une etape de l'echange d'un code, sur la porte `probe.sock` de `fleet` : `POST /enroll/<step>`.
    Rend `(code, corps, None)` — `corps` l'objet JSON rendu, ou `None` s'il est illisible —, ou
    `(None, None, cause)` quand la porte n'a pas repondu : `fleet_off`, `fleet_denied`,
    `fleet_unreachable`, les trois etats de `probe_relay`.
    """
    conn = _UnixHTTPConnection(probe_socket_for(fleet), timeout)
    try:
        conn.request("POST", "/enroll/" + step, body=json.dumps(payload).encode("utf-8"),
                     headers={"Host": "lcars", "Content-Type": "application/json"})
        r = conn.getresponse()
        code, raw = r.status, r.read()
    except PermissionError:
        return None, None, "fleet_denied"
    except (FileNotFoundError, ConnectionRefusedError):
        return None, None, "fleet_off"
    except (TimeoutError, socket.timeout, OSError, http.client.HTTPException):
        return None, None, "fleet_unreachable"
    finally:
        conn.close()
    try:
        said = json.loads(raw)
    except ValueError:
        said = None
    return code, (said if isinstance(said, dict) else None), None


def enroll_states(fleets, code):
    """
    Ce que chaque fleet dit du code : `({fleet: etat}, muettes)`. Une fleet eteinte ne tient aucun
    code (ils vivent en memoire) et n'est pas comptee ; une fleet qui ne repond pas, ou mal, est
    MUETTE : on ne sait pas si elle le tient.
    """
    states, muettes = {}, []
    for fleet in fleets:
        code_http, said, cause = enroll_ask(fleet, "check", {"code": code}, PROBE_ENROLL_CHECK_S)
        if cause == "fleet_off":
            continue
        if code_http == 200 and said and said.get("state") in PROBE_CODE_STATES:
            states[fleet] = said["state"]
        else:
            muettes.append(fleet)
    return states, muettes


def seat_key_of(fleet):
    """
    La cle publique du siege pour les probes de `fleet` (`ssh-ed25519 <base64> <commentaire>`), ou
    `None` quand elle n'est pas publiee ou n'a pas la forme d'une cle publique.

    `console.sh` la publie a cote du deck d'observation de l'humain (SEAT_KEY_FILE), sa paire vivant
    dans le home de l'humain. Le deck ne lit que ce fichier, et ne le rend que s'il est UNE ligne de
    cle publique : un fichier qui porterait autre chose — une cle privee posee la par erreur — n'est
    ni rendu ni cite, le journal ne dit que sa cause.
    """
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", fleet or ""):
        return None
    path = os.path.join(CONSOLE_SOCK_ROOT, fleet, SEAT_KEY_FILE)
    try:
        with open(path, "rb") as fh:
            raw = fh.read(SEAT_KEY_MAX + 1)
    except OSError as exc:
        print(f"[lcars-deck] cle du siege de la fleet {fleet} non lue ({type(exc).__name__}) : "
              "la probe s'enregistre sans elle, son terminal ne s'ouvrira pas",
              file=sys.stderr, flush=True)
        return None
    try:
        text = raw.decode("ascii").strip()
    except UnicodeDecodeError:
        text = ""
    if len(raw) > SEAT_KEY_MAX or not SEAT_KEY_RX.fullmatch(text):
        print(f"[lcars-deck] cle du siege de la fleet {fleet} REFUSEE : {path} n'est pas une ligne "
              "de cle publique ssh — rien n'en est rendu", file=sys.stderr, flush=True)
        return None
    return text


def probe_enroll(fleets, code, name):
    """
    L'echange d'un code contre le jeton `probe-<name>`, parmi les fleets servies. Rend
    `(code HTTP, corps pour la probe, fleet ou None)`.

    LE CODE NE SE RESOUT QUE DANS LA FLEET QUI L'A EMIS. Une seule le tient vivant : elle l'echange
    et forge, et la fleet rendue est CELLE QUE LE DECK A INTERROGEE — l'adresse de la porte, pas un
    dire du runtime. Deux le tiennent : il est annule dans chacune, refuse `code_ambiguous`, rien
    n'est forge. Aucune : la cause la plus parlante — deja servi, annule, expire —, puis une fleet
    muette (on ne peut pas dire « inconnu »), puis `unknown_code`.
    """
    states, muettes = enroll_states(fleets, code)
    holders = sorted(f for f, st in states.items() if st == "live")
    if len(holders) > 1:
        for fleet in holders:
            enroll_ask(fleet, "void", {"code": code}, PROBE_ENROLL_CHECK_S)
        return 409, probe_refusal("code_ambiguous"), None
    if not holders:
        for state, http_code, cause in (("used", 409, "code_used"), ("void", 410, "code_void"),
                                        ("expired", 410, "code_expired")):
            if state in states.values():
                return http_code, probe_refusal(cause), None
        if muettes:
            return 504, probe_refusal("fleet_unreachable"), None
        return 404, probe_refusal("unknown_code"), None

    fleet = holders[0]
    code_http, said, cause = enroll_ask(fleet, "redeem", {"code": code, "name": name},
                                        PROBE_ENROLL_REDEEM_S)
    if cause:
        return (504 if cause == "fleet_unreachable" else 503), probe_refusal(cause), fleet
    if code_http == 200 and said and isinstance(said.get("token"), str) and said["token"]:
        body = {"ok": True, "name": name, "fleet": fleet, "token": said["token"]}
        seat = seat_key_of(fleet)
        if seat:
            body[SEAT_KEY_FIELD] = seat
        return 200, body, fleet
    if code_http in (404, 409, 410) and said and said.get("error") in (
            "unknown_code", "code_used", "code_expired", "code_void"):
        return code_http, probe_refusal(said["error"]), fleet
    if code_http == 502 and said and said.get("error") == "mint_failed":
        body = probe_refusal("mint_failed")
        body["why"] += " (%s)" % str(said.get("detail") or "?")[:64]
        return 502, body, fleet
    if code_http == 400 and said and isinstance(said.get("error"), str):
        return 400, probe_refusal(said["error"]), fleet
    return 502, probe_refusal("fleet_deaf"), fleet


def parse_target(path):
    """
    `/console/alice/ws` -> ("console", "alice", "/ws") · `/admin/x` -> ("admin", None, "/x").

    Rend `None` pour tout le reste. LE DECOUPAGE EST STRICT PAR CONSTRUCTION : le segment de login
    est pris tel quel et compare ENSUITE a la session — il ne sert jamais a fabriquer un chemin
    avant d'avoir ete autorise (cf. `socket_for`, qui refuse tout login non canonique).
    """
    parts = path.split("/")
    if len(parts) < 3 or parts[0] != "":
        return None
    kind = parts[1]
    if kind in PER_HUMAN_TARGETS:
        if len(parts) < 4:
            return None
        return (kind, parts[2], "/" + "/".join(parts[3:]))
    if kind in SYSTEM_TARGETS:
        return (kind, None, "/" + "/".join(parts[2:]))
    return None


def authorize(sess, target):
    """
    LA REGLE S'ECRIT EN POSITIF, ET C'EST UN ARBITRAGE, PAS UN OUBLI.

        cible par-humain -> cible.login == sess.login, et RIEN D'AUTRE
        cible systeme    -> sess est admin

    ⚠ L'ADMIN N'ATTEINT PAS LA CONSOLE D'UN AUTRE HUMAIN — choix tranche : *ce serait un geste de
    panoptique, pas un geste d'admin*. Son perimetre est le SYSTEME (faire tourner le conteneur, ajouter
    des catalogues, purger des depots morts), jamais les cibles par-humain d'autrui.

    C'est pour ca que la premiere branche ne consulte PAS `groups` : une clause absente se relit
    comme un oubli et se fait combler par le premier qui trouve ca pratique. Ici il n'y a rien a
    combler — il faudrait retirer une egalite ecrite noir sur blanc, et le test qui la tient porte
    la phrase.
    """
    kind, login, _rest = target
    if kind in PER_HUMAN_TARGETS:
        return login == sess.get("login")
    if kind in SYSTEM_TARGETS:
        # `.get`, PAS un index : une session ecrite avant ce champ (ou par un test qui n'en parle
        # pas) doit valoir « pas admin », jamais une KeyError qui rendrait 500 sur une question
        # d'autorisation. L'absence de reponse est un refus.
        return bool(sess.get("admin"))
    return False


def socket_for(target):
    """Chemin de socket d'une cible AUTORISEE, ou `None` si la forme du login l'interdit."""
    kind, login, _rest = target
    if kind in SYSTEM_TARGETS:
        return SYSTEM_TARGETS[kind]

    # DEUXIEME GARDE, APRES L'AUTORISATION, ET ELLE N'EST PAS REDONDANTE. `authorize` a deja exige
    # `login == sess.login` — mais c'est la session qui devient alors la source du chemin, et une
    # session ne vaut que ce que vaut le login que la forge a rendu. Gitea accepte des logins que ce
    # decoupage n'attend pas ; on refuse tout ce qui n'est pas un nom simple plutot que de laisser un
    # `..` ou un `/` fabriquer un chemin hors de la racine.
    if not login or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", login):
        return None
    return os.path.join(CONSOLE_SOCK_ROOT, login, PER_HUMAN_TARGETS[kind])


def oidc_config():
    """
    The registered OAuth2 client, or `(None, why)` -- never a silent degraded mode.

    TWO FORGE URLS, AND CONFLATING THEM IS THE CLASSIC FIRST-TRY FAILURE. The browser is sent to
    `public_url` (an address a person's machine can reach); the code-for-token exchange goes to
    `internal_url` (which inside a container is the compose service name). One value cannot be
    both: `http://gitea:3000` resolves nowhere outside the network, and the host's address may not
    resolve inside it.
    """
    try:
        with open(OIDC_CONFIG) as fh:
            cfg = json.load(fh)
    except FileNotFoundError:
        return None, f"{OIDC_CONFIG} absent"
    except PermissionError:
        return None, f"{OIDC_CONFIG} illisible par uid {os.geteuid()} (le deck tourne sous « lcars-system » ; le fichier se pose 0640 root:lcars-system)"
    except (OSError, ValueError) as e:
        return None, f"{OIDC_CONFIG} illisible: {e}"
    missing = [k for k in ("client_id", "client_secret", "public_url") if not cfg.get(k)]
    if missing:
        return None, f"{OIDC_CONFIG}: champ(s) manquant(s) {', '.join(missing)}"
    cfg.setdefault("internal_url", cfg["public_url"])
    merge_entrances(cfg, entrances_state())
    return cfg, None


def entrances_state():
    """
    L'etat que le service d'autorite tient sur les entrees apprises, ou None (absent, illisible).

    ⚠ ILLISIBLE SE DIT, ABSENT NON. Absent est l'etat d'un deck qui n'a encore rien appris ; un
    fichier present et illisible laisse le deck sur un secret que la forge a peut-etre deja remplace,
    et l'echange du code le dira — ce journal dit pourquoi.
    """
    try:
        with open(ENTRANCES_FILE) as fh:
            etat = json.load(fh)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as e:
        print(f"[lcars-deck] {ENTRANCES_FILE} illisible ({type(e).__name__}) — entrees apprises "
              f"ignorees", file=sys.stderr, flush=True)
        return None
    return etat if isinstance(etat, dict) else None


def merge_entrances(cfg, etat):
    """
    Complete `cfg` par l'etat des entrees apprises : leurs retours, et le secret en vigueur.

    ⚠ LE SECRET N'EST PRIS QUE POUR SON CLIENT. Le service d'autorite l'a recu de la forge en
    enregistrant une entree sur le client `etat["client_id"]` ; un client repose depuis par
    `deck-oidc.sh` porte un autre `client_id` et son propre secret, dans `deck-oidc.json`. Le
    `client_id` est ce qui dit lequel des deux secrets est le vivant.

    Les retours appris s'ajoutent a la liste declaree quand elle existe : une config sans liste
    (d'avant les listes) ne refuse rien, et n'apprend donc rien non plus.
    """
    if not etat:
        return
    secret = etat.get("client_secret")
    if etat.get("client_id") == cfg.get("client_id") and isinstance(secret, str) and secret:
        cfg["client_secret"] = secret
    known = cfg.get("redirect_uris")
    entrees = etat.get("entrances")
    if isinstance(known, list) and isinstance(entrees, list):
        cfg["redirect_uris"] = known + [u for u in entrees if isinstance(u, str) and u not in known]


def _post_form(url, fields):
    body = urllib.parse.urlencode(fields).encode()
    req = Request(url, data=body, method="POST")
    req.add_header("Content-Type", "application/x-www-form-urlencoded")
    with urlopen(req, timeout=10) as r:
        return json.load(r)


def _get_json(url, token):
    req = Request(url)
    req.add_header("Authorization", "Bearer " + token)
    with urlopen(req, timeout=10) as r:
        return json.load(r)


def may_enter(groups, admin):
    """
    QUI PASSE LA PORTE DU DECK — LA REGLE, ECRITE UNE FOIS. L'equipe des humains, ou l'admin de la
    forge (cf. `_auth_callback`, sur admiral). Les deux entrees la consultent : la connexion OIDC et
    le depot par jeton. Deux copies finiraient par diverger, et toujours dans le sens qui laisse
    entrer quelqu'un par la porte qu'on a oubliee.
    """
    return HUMANS_TEAM in (groups or []) or bool(admin)


# Les pages de `/user/teams` : 50 est le plafond que Gitea sert par page. Au-dela de 20 pages
# (1000 equipes), on ne lit plus et on refuse : une liste qu'on n'a pas finie de lire ne prouve pas
# l'absence d'une equipe, mais elle ne prouve pas non plus sa presence.
TEAMS_PAGE = 50
TEAMS_MAX_PAGES = 20


def forge_identity(cfg, token):
    """
    Qui porte ce jeton d'acces personnel, selon la forge. Rend `(login, groups, admin)`.

    Leve `HTTPError` (la forge refuse le jeton, ou lui refuse la lecture des equipes), `URLError`,
    `TimeoutError` ou `ValueError` (reponse illisible) : c'est l'appelant qui nomme le refus.

    ⚠ `groups` A LA FORME DU CLAIM OIDC, et c'est ce qui permet a `may_enter` de rester UNE regle.
    Gitea emet, pour chaque organisation de l'utilisateur, `<org>` puis `<org>:<equipe en
    minuscules>` pour chaque equipe dont il est membre ; `/user/teams` donne les memes couples.
    Mesure sur Gitea 1.26.1 (essai du 2026-11-12) : `/user` et `/user/teams` repondent a un jeton
    de la seule portee `read:user`, sous `token` comme sous `Bearer` ; un jeton inconnu rend 401,
    une portee insuffisante 403.

    ⚠ LE JETON N'EST NI GARDE NI RECOPIE : il part dans l'en-tete de deux appels a la forge et nulle
    part ailleurs. Les exceptions de `urllib` portent l'URL et le statut, pas les en-tetes envoyes.
    """
    base = cfg["internal_url"].rstrip("/")
    user = _get_json(f"{base}/api/v1/user", token)
    login = user.get("login") or ""
    if not login:
        raise ValueError("la forge n'a pas nomme le porteur du jeton")
    groups = []
    for page in range(1, TEAMS_MAX_PAGES + 1):
        teams = _get_json(f"{base}/api/v1/user/teams?limit={TEAMS_PAGE}&page={page}", token)
        if not isinstance(teams, list):
            raise ValueError("liste des equipes illisible")
        for team in teams:
            org = (team.get("organization") or {}).get("username") or \
                (team.get("organization") or {}).get("name") or ""
            name = (team.get("name") or "").lower()
            if org and org not in groups:
                groups.append(org)
            if org and name:
                groups.append(f"{org}:{name}")
        if len(teams) < TEAMS_PAGE:
            return login, groups, bool(user.get("is_admin"))
    raise ValueError(f"plus de {TEAMS_PAGE * TEAMS_MAX_PAGES} equipes : liste non lue en entier")


def forge_is_admin(cfg, token):
    """
    Is the freshly authenticated user a forge admin? False when the forge does not say so.

    FAIL-CLOSED, AND THE FAILURE IS LOGGED. `userinfo` has already answered by the time this runs,
    so a failure here is not "the forge is down" -- it is this one endpoint refusing, and the only
    safe reading of "no answer" on an authority question is "no". A degraded mode that granted admin
    on a timeout would hand the tier to whoever can make the call time out.
    """
    try:
        return bool(_get_json(
            f"{cfg['internal_url'].rstrip('/')}/api/v1/user", token
        ).get("is_admin"))
    except (HTTPError, URLError, TimeoutError, socket.timeout, ValueError) as e:
        print(f"[lcars-deck] adminite non lue, session ordinaire : {e}", file=sys.stderr, flush=True)
        return False


def _sweep(now):
    for store, key in ((_sessions, "exp"), (_pending, "exp")):
        for k in [k for k, v in store.items() if v[key] <= now]:
            store.pop(k, None)


def refusal_for(login):
    """The converger's stated reason for refusing `login`, or None if it never refused it."""
    try:
        with open(REFUSED_FILE) as fh:
            for line in fh:
                name, _, reason = line.rstrip("\n").partition("\t")
                if name == login:
                    return reason or "raison non precisee par le convergeur"
    except OSError:
        pass
    return None


def session_of(cookie_header):
    """The live session a request carries, or None. Expiry is checked on READ, never on a timer."""
    if not cookie_header:
        return None
    sid = None
    for part in cookie_header.split(";"):
        k, _, v = part.strip().partition("=")
        if k == SESSION_COOKIE:
            sid = v
    if not sid:
        return None
    now = time.time()
    with _lock:
        _sweep(now)
        s = _sessions.get(sid)
        return dict(s, sid=sid) if s else None

# ⚠ AUCUNE FORMULE DE BLOC DE PORTS ICI, MEME EN COMMENTAIRE : une constante gardee « au cas ou »
# est une invitation a la reutiliser, et le prochain qui voudrait un port republierait une origine.

POD_ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
# Le ticket d'un pod d'etape : `Fleet.Pilot.IssueId.compose/1` ecrit `issue-<n>`. Un architecte porte
# son propre nom a cet endroit — ce n'est pas un ticket, et rien ne s'en affiche.
ISSUE_ID_RE = re.compile(r"issue-([1-9][0-9]*)")


def issue_number(issue_id):
    """Le numero du ticket qu'un pod traite, ou None : la seule info qu'ajoute sa ligne du rail."""
    m = ISSUE_ID_RE.fullmatch(issue_id) if isinstance(issue_id, str) else None
    return int(m.group(1)) if m else None


def block(uid):
    """
    ⚠ NE REND AUCUN PORT, ET C'EST UNE REPONSE, PAS UN MANQUE : plus une cible du conteneur n'a
    d'adresse (API, deck, console, pod — toutes sur socket). Publier un numero ici enverrait un
    consommateur frapper a une porte qui n'existe pas.

    ELLE RESTE parce que `humans()` pose la cle `ports` dans `/api/state`, et qu'un champ qui
    DISPARAIT d'une reponse est un changement de contrat plus brutal qu'un champ qui devient vide.
    Mesure du 2026-08-14 : `h.ports` a ZERO occurrence dans le JS de cette page — plus personne ne
    le lit. Le jour ou plus rien ne le lit non plus cote client, la cle part avec la fonction.
    """
    return {}


def humans():
    """
    Les humains servis par ce conteneur, DEMANDES a `console-humans.sh`.

    ⚠ PAS DE REGLE PROPRE ICI — CE SERAIT UNE SECONDE AUTORITE. Un filtre local sur `/etc/passwd`
    (`uid >= 1000 and uid < 65000`, un shell en `bash|sh|zsh`) divergerait de `console-humans.sh`
    sur ses bornes, et l'ecart qui mord est le home : le script REFUSE un compte sans home (« une
    console sans home s'ouvre sur / et ment ») ; une copie qui l'accepterait ferait lister un siege
    dont `console.sh --all` n'a jamais demarre la console, et la page rendrait « cette console ne
    fonctionne pas » a quelqu'un dont le compte va tres bien.

    La liste des humains est portee par la FORGE et derivee par le convergeur ; `console-humans.sh`
    derive a son tour qui peut recevoir une console ici. Ce fichier est un LECTEUR : il ne refait
    pas la derivation, il la demande.

    Leve `OSError` si le script ne peut pas repondre — voir `door_humans/1` pour pourquoi cette
    panne ne doit pas se dire « tu n'as pas de siege ».
    """
    out = []

    proc = subprocess.run(
        [HUMANS_SH], capture_output=True, text=True, timeout=10, check=False
    )

    if proc.returncode != 0:
        raise OSError(
            "%s exited %d: %s" % (HUMANS_SH, proc.returncode, (proc.stderr or "").strip()[:200])
        )

    for line in proc.stdout.splitlines():
        f = line.split()
        if len(f) != 3:
            continue
        name, uid, home = f[0], f[1], f[2]
        if not uid.isdigit():
            continue
        out.append({"human": name, "uid": int(uid), "home": home, "ports": block(int(uid))})

    return sorted(out, key=lambda h: h["uid"])


def fleet_pods(human):
    """
    Pods vivants d'un humain, vus par SA fleet (le deck d'observation, sur sa socket).

    Source unique volontaire : le runtime sait ce qu'il a spawne (role, phase), la ou une
    enumeration de sockets ne rend que des noms.

    TROIS ETATS, PAS DEUX. Une fleet eteinte est un etat NOMINAL ; un deck qu'on n'a pas pu
    joindre est une mesure RATEE, et les deux ne se disent pas de la meme facon. Rendre `None` sur
    n'importe quelle exception, traduit `fleet=False` par l'appelant, afficherait un timeout de 2 s
    en « fleet eteinte » — une assertion d'extinction tiree d'une absence de reponse. C'est le piege
    que le read-model du runtime ferme par `:live | :deaf | :unavailable`.

    Le discriminant est la CAUSE, pas l'echec : connexion refusee = personne n'ecoute = eteinte
    (on a mesure) ; timeout, reset, DNS = on n'a pas mesure.
    """
    sock = deck_socket_for(human["human"])
    try:
        code, body = unix_get(sock, "/api/pods", timeout=2)
    except PermissionError:
        # ⚠ CAUSE NOUVELLE, SANS EQUIVALENT TCP, ET C'EST TOUT L'INTERET DE LA NOMMER. Le deck
        # ECOUTE, on n'a simplement pas le droit d'ouvrir sa socket : le groupe supplementaire
        # manque au landing, ou le repertoire de l'humain n'a pas le bon mode. Ranger ca dans
        # « eteinte » serait exactement le mensonge que cette fonction a passe vingt lignes a
        # fermer — une assertion d'extinction tiree d'un refus de permission. Et c'est le seul etat
        # d'ici qui se repare par un geste PRECIS, donc le seul qu'il serait couteux de taire.
        return "denied", []
    except FileNotFoundError:
        # Pas de socket = personne n'ecoute. C'est une MESURE, pas une absence de mesure : le
        # listener retire son fichier en s'arretant, precisement pour que cet etat soit lisible.
        return "off", []
    except ConnectionRefusedError:
        # Socket residuelle d'un BEAM tue : le fichier survit, plus personne n'accepte. Meme
        # verdict qu'au-dessus, autre chemin.
        return "off", []
    except (TimeoutError, socket.timeout, OSError):
        return "unknown", []

    if code != 200:
        # Quelqu'un ecoute et repond autre chose que ce qu'on attend : mesure faite, etat anormal.
        return "deaf", []
    try:
        return "live", (json.loads(body).get("pods") or [])
    except ValueError:
        return "deaf", []


def fleet_projection(human):
    """
    La projection du read-model de cet humain : `(status, projection)`.

    ⚠ SECONDE SOURCE, ET ELLE EST NECESSAIRE. Le deck d'observation alimente SIX de ses sept
    panneaux avec `/api/projection` ; un landing qui n'appellerait que `/api/pods` perdrait ces six
    panneaux en silence, tout en ayant l'air d'avoir embarque le deck.

    ⚠ ET LA CICATRICE DE LA PAGE DU DECK SE GARDE : une projection `deaf`/`unavailable` est un FLUX
    FIGE, pas une flotte calme. La rendre comme un tableau vide serait exactement le mensonge que
    `fleet_pods` a passe vingt lignes a fermer, un etage plus haut. Le `_status` que le runtime pose
    dans la charge est donc REMONTE tel quel, jamais aplati.
    """
    sock = deck_socket_for(human["human"])
    try:
        code, body = unix_get(sock, "/api/projection", timeout=2)
    except PermissionError:
        return "denied", {}
    except (FileNotFoundError, ConnectionRefusedError):
        return "off", {}
    except (TimeoutError, socket.timeout, OSError):
        return "unknown", {}

    if code != 200:
        return "deaf", {}
    try:
        proj = json.loads(body)
    except ValueError:
        return "deaf", {}

    # Le runtime a son propre verdict sur la fraicheur de son flux, et il le publie. Le nôtre ne
    # porte que sur le transport : quand les deux existent, c'est le sien qui tranche.
    return (proj.get("_status") or "live"), proj


# Les bornes du resume d'une description de probe sur la page Statut. La description vient d'une
# machine du LAN, jusqu'a 64 Kio (PROBE_DESCRIPTION_MAX) : la page n'en montre qu'un apercu.
PROBE_SUMMARY_FIELDS = 8
PROBE_SUMMARY_KEY = 40
PROBE_SUMMARY_VALUE = 120
# Le nom d'un verbe, tel que la page le montre ; le runtime n'en connait que de courts.
PROBE_VERB_MAX = 32
# Les bornes de la sante du Syncthing d'une probe, telle que la page la montre (`probe_syncthing`).
PROBE_SYNCTHING_ETAT = 32
PROBE_SYNCTHING_DEPUIS = 40
PROBE_SYNCTHING_RAISON = 400
PROBE_SYNCTHING_CAUSE = 200


def _clip(text, limit):
    """`(texte borne, longueur d'origine ou None)` : la longueur n'est rendue que si on a coupe."""
    if len(text) <= limit:
        return text, None
    return text[:limit], len(text)


def probe_summary(description):
    """
    Le resume d'une description de probe : `{"fields": [{"key", "value", "cut"}], "hidden": n}`.

    ⚠ AUCUN SCHEMA N'EST SUPPOSE. Le superviseur (E) fixera les champs ; une page qui en nommerait
    se casserait a sa livraison. On ne montre que les champs de PREMIER niveau dont la valeur est un
    scalaire (chaine, nombre, booleen), dans l'ordre des cles, et au plus PROBE_SUMMARY_FIELDS.
    `hidden` compte ce qui n'est PAS montre — champs en trop, objets, listes, `null` : un resume qui
    tait qu'il resume se lirait comme la description entiere.

    `cut` est la longueur d'origine d'une valeur tronquee (None sinon) : la page dit la coupe.
    Le resume se fait ICI, pas dans la page, pour que `/api/state` ne transporte pas 64 Kio par probe
    toutes les 10 s.
    """
    if not isinstance(description, dict):
        return {"fields": [], "hidden": 0}
    fields, hidden = [], 0
    for key in sorted(description, key=str):
        value = description[key]
        if isinstance(value, bool):
            text = "true" if value else "false"
        elif isinstance(value, (int, float)):
            text = json.dumps(value)
        elif isinstance(value, str):
            text = value
        else:
            hidden += 1
            continue
        if len(fields) >= PROBE_SUMMARY_FIELDS:
            hidden += 1
            continue
        k, _ = _clip(str(key), PROBE_SUMMARY_KEY)
        v, cut = _clip(text, PROBE_SUMMARY_VALUE)
        fields.append({"key": k, "value": v, "cut": cut})
    return {"fields": fields, "hidden": hidden}


def probe_syncthing(description):
    """
    La sante du Syncthing d'une probe, telle que la page la montre : `{"rendue": True, "etat",
    "connectes", "configures", "depuis", "raison", "reprise"}`, ou `{"rendue": False, "raison"}`.
    `reprise` (None quand la sante ne la porte pas, un superviseur d'avant la reprise) : la derniere
    relance automatique (`relance`, son moment et sa cause), `relances_heure` sur `relances_max`,
    `differee` (une mesure differe la relance), `borne` (atteinte), `reveil` (le dernier reveil de
    l'agent : `genre`, `moment`, `remis`) — `sante.reprise` du superviseur.

    ⚠ LE SEUL CHAMP NOMME DE LA DESCRIPTION, ET IL EST HORS DU RESUME. La sante est un objet : le
    resume generique (`probe_summary`) la compterait parmi ce qu'il ne montre pas. Son contrat est
    `syncthing.sante` (probe/README.md, « La sante » ; probe/superviseur/README.md) : `etat`,
    `depuis`, `raison` quand l'etat n'est pas `sain`, `pairs.connectes` et `pairs.configures`. La page
    n'en suppose pas la liste des etats : elle montre celui qui vient, borne.

    UNE SANTE QUI N'EST PAS RENDUE NE SE DIT JAMAIS SAINE. Un superviseur d'avant la sante, un
    Syncthing qui n'a pas encore ecrit son appareil ou sa mesure, une forme illisible : chacun a sa
    raison, et la page dit « non rendue ».
    """
    st = description.get("syncthing") if isinstance(description, dict) else None
    if not isinstance(st, dict):
        return {"rendue": False, "raison": "la description ne porte pas `syncthing` (un superviseur d'avant Syncthing)"}
    sante = st.get("sante")
    if "absent" in st or "absent" in (sante if isinstance(sante, dict) else {}):
        why = (st if "absent" in st else sante).get("absent")
        return {"rendue": False, "raison": _clip(why if isinstance(why, str) else "absente", PROBE_SYNCTHING_RAISON)[0]}
    if not isinstance(sante, dict):
        return {"rendue": False, "raison": "la description ne porte pas `syncthing.sante` (un superviseur d'avant la sante)"}
    etat = sante.get("etat")
    if not isinstance(etat, str) or not etat:
        return {"rendue": False, "raison": "`syncthing.sante` sans etat lisible"}
    pairs = sante.get("pairs") if isinstance(sante.get("pairs"), dict) else {}

    def entier(v):
        return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else None

    def texte(v, n):
        return _clip(v, n)[0] if isinstance(v, str) else None

    rep = sante.get("reprise")
    reprise = None
    if isinstance(rep, dict):
        rel = rep.get("relance") if isinstance(rep.get("relance"), dict) else None
        rv = rep.get("reveil") if isinstance(rep.get("reveil"), dict) else None
        reprise = {"relance": {"moment": texte(rel.get("moment"), PROBE_SYNCTHING_DEPUIS),
                               "cause": texte(rel.get("cause"), PROBE_SYNCTHING_CAUSE)} if rel else None,
                   "relances_heure": entier(rep.get("relances_heure")), "relances_max": entier(rep.get("relances_max")),
                   "differee": rep.get("differee") is True, "borne": rep.get("borne") is True,
                   "reveil": {"genre": "retabli" if rv.get("genre") == "retabli" else "incident",
                              "moment": texte(rv.get("moment"), PROBE_SYNCTHING_DEPUIS),
                              "remis": rv.get("remis") is True} if rv else None}
    return {"rendue": True, "etat": _clip(etat, PROBE_SYNCTHING_ETAT)[0],
            "connectes": entier(pairs.get("connectes")), "configures": entier(pairs.get("configures")),
            "depuis": texte(sante.get("depuis"), PROBE_SYNCTHING_DEPUIS),
            "raison": None if etat == "sain" else (texte(sante.get("raison"), PROBE_SYNCTHING_RAISON) or "?"),
            "reprise": reprise}


def probe_view(p, now_ms):
    """
    Une probe de `GET /api/probes`, telle que la page la montre, ou None si elle n'a pas de nom.

    LE DERNIER RESULTAT EST LE PREMIER DE `results` : le registre empile en tete
    (`Fleet.Probe.Registry`, `[done | acc.results]`). `pending` compte aussi les ordres livres et
    sans resultat — ils y restent, marques `delivered_at_ms`, jusqu'a leur resultat.

    L'AGE EST CALCULE ICI, sur l'horloge de ce conteneur, celle-la meme qui a pose `seen_at_ms` :
    l'horloge du navigateur n'a pas a etre juste.
    """
    if not isinstance(p, dict):
        return None
    name = p.get("name")
    if not isinstance(name, str) or not PROBE_NAME_RX.fullmatch(name):
        return None
    seen = p.get("seen_at_ms")
    age = None
    if isinstance(seen, int) and not isinstance(seen, bool):
        age = max(0, (now_ms - seen) // 1000)
    pending = p.get("pending")
    results = p.get("results")
    last = None
    if isinstance(results, list) and results and isinstance(results[0], dict):
        verb = results[0].get("verb")
        ok = results[0].get("ok")
        last = {"verb": _clip(verb, PROBE_VERB_MAX)[0] if isinstance(verb, str) else None,
                "ok": ok if isinstance(ok, bool) else None}
    return {"name": name,
            "seen_age_s": age,
            "pending": len(pending) if isinstance(pending, list) else None,
            "last": last,
            "results": len(results) if isinstance(results, list) else None,
            "summary": probe_summary(p.get("description")),
            "syncthing": probe_syncthing(p.get("description"))}


def fleet_probes(human, now_ms=None):
    """
    Les probes de la fleet de cet humain (`GET /api/probes`, en lecture) : `(status, probes)`.

    MEME DISCRIMINANT QUE `fleet_pods` : la CAUSE, pas l'echec. Une lecture ratee ne se dit jamais
    « aucune probe » — c'est le meme mensonge que « fleet eteinte » sur un timeout. Un etat de plus,
    `unsupported` : la socket repond 404, c'est un runtime d'avant les probes, qui n'a rien de faux.

    Un corps sans liste `probes` est `deaf` : on attendait une liste, on a recu autre chose.
    """
    if now_ms is None:
        now_ms = int(time.time() * 1000)
    try:
        code, body = unix_get(deck_socket_for(human["human"]), "/api/probes", timeout=2)
    except PermissionError:
        return "denied", []
    except (FileNotFoundError, ConnectionRefusedError):
        return "off", []
    except (TimeoutError, socket.timeout):
        return "unknown", []
    except http.client.HTTPException:
        # Quelqu'un a repondu, et ce n'etait pas du HTTP lisible : mesure faite, etat anormal.
        return "deaf", []
    except OSError:
        return "unknown", []

    if code == 404:
        return "unsupported", []
    if code != 200:
        return "deaf", []
    try:
        said = json.loads(body)
    except ValueError:
        return "deaf", []
    probes = said.get("probes") if isinstance(said, dict) else None
    if not isinstance(probes, list):
        return "deaf", []
    views = [probe_view(p, now_ms) for p in probes]
    return "live", [v for v in views if v is not None]


def fleet_claude_login(human):
    """
    The human's Claude login as their OWN fleet reads it: "present" | "absent" | "unreadable", or
    None when it could not tell (no route on an older fleet, timeout, unreadable answer).

    WHY ASK THE FLEET. The landing runs under a service account; a home in `0750` -- Ubuntu's
    default -- keeps it out, and `claude_credentials` then said « NON MESUREES » for every human
    (beta, 2026-10-04). The fleet runs AS the human and reads the file where its spawn gate does.
    """
    try:
        code, body = unix_get(deck_socket_for(human["human"]), "/api/claude-login", timeout=2)
    except (TimeoutError, socket.timeout, OSError, http.client.HTTPException):
        return None
    if code != 200:
        return None
    try:
        said = json.loads(body)
        status, reason = said.get("status"), said.get("reason")
    except (ValueError, AttributeError):
        return None
    # The fleet could not resolve the human's home (NSS): nothing said about the login itself.
    if reason == "claude_dir_unresolved":
        return None
    return {"logged_in": "present", "not_logged_in": "absent", "unreadable": "unreadable"}.get(status)


# The span of each quota window, in seconds: the window opens `span` before its `resets_at`.
# Exact for the five-hour window; for the weekly one, the assumption the captain took (2026-11-12).
USAGE_SPANS = {"five_hour": 5 * 3600, "seven_day": 7 * 24 * 3600}
# The runtime's own bounds on `resets_at` (`claude_usage.ex`): after 2020, before 2100, both excluded.
USAGE_EPOCH_FLOOR = 1_577_836_800
USAGE_EPOCH_CEILING = 4_102_444_800


def _usage_window(w, span, now):
    """
    Une fenetre de quota EN COURS telle que la page la dessine -- `{"pct", "resets_at", "elapsed"}`
    -- ou None.

    `pct` est l'entier 0..100 consomme ; `resets_at` l'echeance en secondes epoch, entiere et dans
    les bornes du runtime ; `elapsed` la part ecoulee de la fenetre a `now`, 0..1. Une fenetre a qui
    manque l'un des deux champs, ou dont l'echeance est passee, est None EN ENTIER : un quota sans
    echeance a venir n'est pas un quota (capitaine, 2026-11-12). Le runtime ramene a 0 % une fenetre
    echue en gardant son echeance ; si le vendor ne la renvoie plus, ce 0 % resterait affiche pour
    toujours -- c'est ici qu'il cesse de l'etre.
    """
    if not isinstance(w, dict):
        return None
    pct, resets_at = w.get("pct"), w.get("resets_at")
    if isinstance(pct, bool) or not isinstance(pct, int) or not 0 <= pct <= 100:
        return None
    if isinstance(resets_at, bool) or not isinstance(resets_at, int) \
            or not USAGE_EPOCH_FLOOR < resets_at < USAGE_EPOCH_CEILING:
        return None
    if resets_at <= now:
        return None
    elapsed = (now - (resets_at - span)) / span
    return {"pct": pct, "resets_at": resets_at, "elapsed": min(1.0, max(0.0, elapsed))}


def fleet_claude_usage(human, now=None):
    """
    The human's Claude quotas as their fleet reads them (`/api/claude-usage`): `{"seven_day",
    "five_hour"}`, each `{"pct", "resets_at", "elapsed"}` or None -- or None as a whole when the
    fleet could not tell. `now` defaults to this machine's clock, the runtime's own.

    The reset time travels to the page now: the gauge draws the quota used AND the share of its
    window already elapsed, so ahead or behind the pace shows at a glance, and a window with no
    reset still to come is not drawn at all (the captain's call, 2026-11-12 -- revising the
    percentage-only gauge of 2026-10-19). No freshness travels, and the reset time is never written
    out as text.
    """
    if now is None:
        now = time.time()
    try:
        code, body = unix_get(deck_socket_for(human["human"]), "/api/claude-usage", timeout=2)
    except (TimeoutError, socket.timeout, OSError, http.client.HTTPException):
        return None
    if code != 200:
        return None
    try:
        said = json.loads(body)
    except ValueError:
        return None
    if not isinstance(said, dict):
        return None
    return {name: _usage_window(said.get(name), span, now) for name, span in USAGE_SPANS.items()}


# The two rings of the usage history (`Fleet.Observation.UsageHistory`): (span of a case in seconds,
# number of cases). 300 x 1 min and 336 x 30 min are the captain's (ticket #445).
USAGE_RINGS = {"minute": (60, 300), "half_hour": (1800, 336)}
# A case's dollars stay far below this (the runtime bounds one session at 1e6 $); above, the number
# is not one the runtime wrote.
USAGE_CASE_USD_MAX = 1e9
# L'etalonnage des barres (ticket #460) : k, en points du quota hebdo par $, borne comme le runtime le
# borne -- 1 % pour un million de dollars au plus bas, 1 % pour un cent au plus haut.
USAGE_K_RANGE = (1e-6, 100.0)
# Les tokens d'une case (ticket #494) : quatre compteurs lus dans les transcripts des pods, [entree,
# cache ecrit, cache lu, sortie]. Le runtime borne une case a 1e15 par compteur ; au-dessus, ce n'est
# pas un nombre qu'il a ecrit.
USAGE_CASE_TOKENS_MAX = 10 ** 15


def _usage_usd(x):
    """The dollars of one case: a finite number in 0..USAGE_CASE_USD_MAX, or None (an empty case)."""
    # La borne ecarte aussi `NaN` (qui ne se compare a rien) et `Infinity`, que le JSON de Python lit.
    if isinstance(x, bool) or not isinstance(x, (int, float)) or not 0 <= x <= USAGE_CASE_USD_MAX:
        return None
    return x


def _usage_k(x):
    """Le k de l'etalonnage : un nombre fini dans USAGE_K_RANGE, ou None (pas encore mesure)."""
    lo, hi = USAGE_K_RANGE
    if isinstance(x, bool) or not isinstance(x, (int, float)) or not lo <= x <= hi:
        return None
    return float(x)


def _usage_tokens(x):
    """Les tokens d'une case : quatre entiers dans 0..USAGE_CASE_TOKENS_MAX, ou None (une case vide,
    ou relevee avant que le runtime ne compte les tokens)."""
    if not isinstance(x, list) or len(x) != 4 or not all(
            isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= USAGE_CASE_TOKENS_MAX for v in x):
        return None
    return list(x)


def _usage_pct(x):
    """A quota percentage read in a case: an integer 0..100, or None."""
    if isinstance(x, bool) or not isinstance(x, int) or not 0 <= x <= 100:
        return None
    return x


def _usage_ring(r, step, size):
    """
    Un anneau de l'historique tel que la page le dessine -- `{"start", "step", "usd", "five_hour",
    "seven_day"}`, trois listes de `size` cases, la plus ancienne d'abord -- ou None.

    LA FORME EST CELLE DU RUNTIME OU RIEN : une duree de case, un nombre de cases, un debut qui ne
    sont pas les siens rendent l'anneau None EN ENTIER -- dessiner 336 barres sur un decoupage
    inconnu mentirait sur le temps. Une CASE illisible, elle, est seulement vide : elle ne fausse
    pas ses voisines. Les dollars viennent des instantanes que les pods ecrivent : seul un nombre
    borne traverse.

    LES TOKENS (ticket #494) : un runtime qui les compte porte `tokens`, une liste de `size` cases ;
    l'anneau la garde alors, chaque case illisible vide. Sans elle (un runtime d'avant), ou de
    travers, l'anneau reste celui d'avant, a ses cinq champs : ses barres se dessinent en % ou en $.
    """
    if not isinstance(r, dict) or r.get("step") != step or isinstance(r.get("step"), bool) \
            or r.get("size") != size or isinstance(r.get("size"), bool):
        return None
    start = r.get("start")
    if isinstance(start, bool) or not isinstance(start, int) \
            or not USAGE_EPOCH_FLOOR < start < USAGE_EPOCH_CEILING or start % step:
        return None
    usd = r.get("usd")
    if not isinstance(usd, list) or len(usd) != size:
        return None
    out = {"start": start, "step": step, "usd": [_usage_usd(x) for x in usd]}
    for key in ("five_hour", "seven_day"):
        pcts = r.get(key)
        ok = isinstance(pcts, list) and len(pcts) == size
        out[key] = [_usage_pct(x) for x in pcts] if ok else [None] * size
    toks = r.get("tokens")
    if isinstance(toks, list) and len(toks) == size:
        out["tokens"] = [_usage_tokens(x) for x in toks]
    return out


def fleet_claude_usage_history(human):
    """
    L'historique de consommation de la fleet de cet humain (`/api/usage-history`) : `{"minute",
    "half_hour", "k"}`, chacun des deux un anneau (`_usage_ring`) ou None, et `k` l'etalonnage
    (`_usage_k`) ou None -- ou None en entier quand la fleet n'a dit aucun anneau (une fleet d'avant
    la route, un releve qui ne tourne pas, une reponse illisible).

    Les cases sont en $ du CLI, pas en pourcentage : le quota est entier et donnerait des barres
    plates (ticket #445). La page les dessine en % du quota hebdo avec k, les points du quota par $
    mesures sur ses passages de point (ticket #460) ; sans k, en $. Elles ne comptent que les pods
    de la fleet de ce siege.

    EN TOKENS PAR DEFAUT (ticket #494, capitaine) : `bars` dit ce que la page dessine, et c'est le
    runtime qui le decide (`LCARS_USAGE_BARS` de sa fleet, `Fleet.Observation.UsageHistory.bars/0`) :
    "tokens" seulement quand il le dit ET qu'un anneau porte des tokens ; sinon `bars` est absent, et
    c'est le dessin d'avant (en % avec k, en $ sans) -- un runtime d'avant ne dit rien et reste
    dessine comme avant.
    Le reglage passe par les donnees : la page n'a aucun controle pour le changer.
    """
    try:
        code, body = unix_get(deck_socket_for(human["human"]), "/api/usage-history", timeout=2)
    except (TimeoutError, socket.timeout, OSError, http.client.HTTPException):
        return None
    if code != 200:
        return None
    try:
        said = json.loads(body)
    except ValueError:
        return None
    if not isinstance(said, dict):
        return None
    rings = {name: _usage_ring(said.get(name), step, size)
             for name, (step, size) in USAGE_RINGS.items()}
    if not any(rings.values()):
        return None
    # A cote des anneaux, pas dedans : un anneau ne porte que ses champs (cinq, et ses tokens).
    out = dict(rings, k=_usage_k(said.get("k")))
    # `bars` n'est la que pour dire "tokens" : son absence est le dessin d'avant, et l'historique d'un
    # runtime d'avant ou regle sur `quota` est alors exactement celui d'avant.
    if said.get("bars") == "tokens" and any(r and "tokens" in r for r in rings.values()):
        out["bars"] = "tokens"
    return out


# ── LE COUT DES PROJETS (`/api/costs` du deck d'observation, `Fleet.Observation.Costs`) ─────────
# Le report dit sa base ; la page la dit a son tour. Un report sur une autre base n'est pas un
# report que cette page sait dire : il est `deaf`, pas affiche sous une etiquette fausse.
COSTS_BASIS = {"currency": "USD", "basis": "api_equivalent", "day_basis": "UTC"}
# Les releves viennent de fichiers qu'un agent peut ecrire : seuls des nombres bornes traversent, et
# chaque repartition d'un projet est coupee — le reste COMPTE, jamais tu. La liste des projets,
# elle, est celle des catalogues du runtime : elle passe entiere. Un projet sert ses jours les plus
# recents d'abord, ses autres repartitions par montant decroissant.
COSTS_BREAKDOWN_MAX = 40
COSTS_DAYS_MAX = 62
COSTS_MODEL_FIELDS = ("requests", "input", "output", "cache_read", "cache_write")
# Les tokens d'un projet, d'un role, d'un ticket (`tokens`, `tokens_by_role`, `tokens_by_issue`,
# `unticketed_tokens` de l'agregat), dans l'ordre ou la page les lit : entree, cache ecrit, cache
# lu, sortie.
COSTS_TOKEN_FIELDS = ("input", "cache_write", "cache_read", "output")
COSTS_NAME_MAX = 128
COSTS_COUNT_MAX = 10 ** 18
COSTS_DATE_RX = re.compile(r"[0-9]{4}-[0-9]{2}-[0-9]{2}")


def _cost_usd(x):
    """Un montant : un nombre fini dans 0..USAGE_CASE_USD_MAX, sinon None."""
    if isinstance(x, bool) or not isinstance(x, (int, float)) or not 0 <= x <= USAGE_CASE_USD_MAX:
        return None
    return x


def _cost_count(x):
    """Un compte (sessions, releves, tokens) : un entier 0..COSTS_COUNT_MAX, sinon None."""
    if isinstance(x, bool) or not isinstance(x, int) or not 0 <= x <= COSTS_COUNT_MAX:
        return None
    return x


def _cost_name(x):
    """Une cle (projet, siege, role, ticket, modele) : du texte borne, sinon None."""
    if not isinstance(x, str) or not x:
        return None
    return x[:COSTS_NAME_MAX]


def _cost_split(m, by_day=False):
    """
    Une repartition `{cle: montant}` en `{"items": [[cle, montant], ...], "more": n}` : les jours
    les plus recents d'abord (`by_day`), sinon le montant le plus haut d'abord. Une entree illisible
    est ecartee ; ce que la coupe laisse de cote est compte dans `more`.
    """
    if not isinstance(m, dict):
        return {"items": [], "more": 0}
    pairs = []
    for k, v in m.items():
        name, usd = _cost_name(k), _cost_usd(v)
        if name is None or usd is None or (by_day and not COSTS_DATE_RX.fullmatch(name)):
            continue
        pairs.append([name, usd])
    if by_day:
        pairs.sort(key=lambda kv: kv[0], reverse=True)
        cap = COSTS_DAYS_MAX
    else:
        pairs.sort(key=lambda kv: (-kv[1], kv[0]))
        cap = COSTS_BREAKDOWN_MAX
    return {"items": pairs[:cap], "more": max(0, len(pairs) - cap)}


def _cost_models(m):
    """`by_model` : `{modele: {champ: tokens}}` en `{"items": [[modele, {champ: n}], ...], "more"}`."""
    if not isinstance(m, dict):
        return {"items": [], "more": 0}
    rows = []
    for k, counts in m.items():
        name = _cost_name(k)
        if name is None or not isinstance(counts, dict):
            continue
        kept = {f: _cost_count(counts.get(f)) for f in COSTS_MODEL_FIELDS}
        rows.append([name, {f: n for f, n in kept.items() if n is not None}])
    rows.sort(key=lambda r: (-sum(r[1].values()), r[0]))
    return {"items": rows[:COSTS_BREAKDOWN_MAX], "more": max(0, len(rows) - COSTS_BREAKDOWN_MAX)}


def _cost_tokens(t):
    """
    Les quatre compteurs de tokens `{champ: n}` en `[entree, cache ecrit, cache lu, sortie]`, ou None
    — des tokens inconnus — si l'un d'eux manque ou est illisible : un total partiel serait faux.
    """
    if not isinstance(t, dict):
        return None
    v = [_cost_count(t.get(f)) for f in COSTS_TOKEN_FIELDS]
    return None if None in v else v


def _cost_tokens_of(m, split):
    """
    Les tokens `{cle: compteurs}` des seules cles que la repartition en dollars `split` montre : la
    page les met a cote de leur montant, et la coupe de `split` borne celle-ci. Une cle sans tokens
    lisibles n'a pas d'entree : la page dit « — ».
    """
    if not isinstance(m, dict):
        return {}
    out = {}
    for k, _usd in split["items"]:
        v = _cost_tokens(m.get(k))
        if v is not None:
            out[k] = v
    return out


def cost_project_view(p):
    """
    Un projet de `/api/costs` tel que la page le dessine, ou None s'il n'a pas de nom lisible.

    Les champs de l'agregat (`Fleet.Observation.Costs.Aggregate`) : les montants, les comptes, les
    repartitions coupees (`_cost_split`) ; `stale` (une entree gardee d'une passe precedente) et
    `error` (un projet jamais lu, `generated_at` nul) passent tels quels — la page les dit.
    """
    if not isinstance(p, dict):
        return None
    name = _cost_name(p.get("project"))
    if name is None:
        return None
    gen = p.get("generated_at")
    view = {"project": name,
            "generated_at": gen[:64] if isinstance(gen, str) else None,
            "stale": p.get("stale") is True,
            "error": p["error"][:64] if isinstance(p.get("error"), str) else None}
    for k in ("total_usd", "last_7d_usd", "today_usd", "unticketed_usd"):
        view[k] = _cost_usd(p.get(k))
    for k in ("sessions", "uncosted_sessions", "skipped"):
        view[k] = _cost_count(p.get(k))
    for k in ("by_human", "by_role", "by_issue"):
        view[k] = _cost_split(p.get(k))
    view["by_day"] = _cost_split(p.get("by_day"), by_day=True)
    view["by_model"] = _cost_models(p.get("by_model"))
    # Les tokens viennent de l'agregat, comme les dollars : le deck ne lit aucun releve lui-meme.
    # Un runtime d'avant les tokens ne les envoie pas : la page dit « — ».
    view["tokens"] = _cost_tokens(p.get("tokens"))
    view["unticketed_tokens"] = _cost_tokens(p.get("unticketed_tokens"))
    view["tok_by_role"] = _cost_tokens_of(p.get("tokens_by_role"), view["by_role"])
    view["tok_by_issue"] = _cost_tokens_of(p.get("tokens_by_issue"), view["by_issue"])
    return view


def fleet_costs(human):
    """
    Le cout des projets selon la fleet de cet humain (`GET /api/costs`) : `(status, report)`.

    `status` : `ready` (un agregat calcule, `report` = `{"generated_at", "projects"}`), `pending`
    (la fleet n'a pas fini sa premiere passe : RIEN n'est calcule, ce qui ne se dit jamais « aucun
    projet »), ou la cause d'une lecture ratee, MEME DISCRIMINANT QUE `fleet_probes` : `denied`,
    `off`, `unknown` (pas de reponse dans le delai), `deaf` (une reponse illisible, une erreur, une
    base qui n'est pas celle qu'on sait dire), `unsupported` (404 : un runtime d'avant les couts).
    Le delai est celui des autres lectures du deck : une fleet lente ne retient pas `/api/state`.
    """
    try:
        code, body = unix_get(deck_socket_for(human["human"]), "/api/costs", timeout=2)
    except PermissionError:
        return "denied", None
    except (FileNotFoundError, ConnectionRefusedError):
        return "off", None
    except (TimeoutError, socket.timeout):
        return "unknown", None
    except http.client.HTTPException:
        return "deaf", None
    except OSError:
        return "unknown", None

    if code == 404:
        return "unsupported", None
    if code != 200:
        return "deaf", None
    try:
        said = json.loads(body)
    except ValueError:
        return "deaf", None
    if not isinstance(said, dict) or any(said.get(k) != v for k, v in COSTS_BASIS.items()):
        return "deaf", None
    if said.get("status") == "pending":
        return "pending", None
    projects = said.get("projects")
    if said.get("status") != "ready" or not isinstance(projects, list):
        return "deaf", None
    gen = said.get("generated_at")
    views = [v for v in (cost_project_view(p) for p in projects) if v]
    return "ready", {"generated_at": gen[:64] if isinstance(gen, str) else None,
                     "projects": views}


def _cost_instant(iso):
    """L'instant d'un `generated_at` ISO 8601, pour comparer deux reponses ; None s'il n'en est pas un."""
    if not isinstance(iso, str):
        return None
    try:
        t = datetime.datetime.fromisoformat(iso.replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo is not None else None


def merge_costs(reads):
    """
    Les reponses de plusieurs fleets, `[(status, report)]`, en UN report pour la page.

    LE RUNTIME ADDITIONNE DEJA TOUS LES HUMAINS ET TOUTES LES MACHINES (`Fleet.Observation.Costs`) :
    deux fleets qui servent le meme projet servent le MEME agregat, a la passe pres. Les additionner
    compterait chaque releve deux fois. Un projet n'apparait donc qu'une fois, et c'est l'entree la
    plus recente qui le dit (`generated_at`, un projet jamais lu passant en dernier).

    `status` : `ready` des qu'une fleet a rendu un agregat ; sinon `pending` si l'une calcule
    encore ; sinon la cause de la premiere lecture ratee (`none` quand il n'y avait aucune fleet a
    lire). La base (`currency`, `basis`, `day_basis`) voyage pour que la page la DISE.
    """
    ready = [r for st, r in reads if st == "ready" and r is not None]
    out = dict(COSTS_BASIS, generated_at=None, projects=[])
    if not ready:
        statuses = [st for st, _ in reads]
        out["status"] = "pending" if "pending" in statuses else (statuses[0] if statuses else "none")
        return out
    floor = datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)
    best = {}
    for r in ready:
        for p in r["projects"]:
            at = _cost_instant(p["generated_at"]) or floor
            if p["project"] not in best or at > best[p["project"]][0]:
                best[p["project"]] = (at, p)
    gens = [g for g in (_cost_instant(r["generated_at"]) for r in ready) if g is not None]
    newest = max(gens) if gens else None
    out.update(status="ready",
               generated_at=next((r["generated_at"] for r in ready
                                  if _cost_instant(r["generated_at"]) == newest), None)
               if newest else None,
               projects=sorted((p for _, p in best.values()),
                               key=lambda p: (-(p["total_usd"] or 0), p["project"])))
    return out


# Next to `~/.claude`, not under `~/.lcars`: that one is `0700`, and the deck's service account
# could then never see this file.
PODS_LOGIN_DIRNAME = ".claude-pods"


def claude_credentials(home):
    """
    Whether this human's sandboxed pods have their login yet: "present" | "absent" | "unknown".

    P5, SAID IN THE ENROLLMENT GESTURE RATHER THAN DISCOVERED AT THE FIRST FAILED SPAWN. A freshly
    converged human has a system account, a forge account, and ZERO ability to spawn a pod: what
    they lack is `~/.claude-pods/.credentials.json`, obtained by an interactive
    `CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login` nobody can perform for them. Nothing in the chain could tell them, so they met it as a spawn failure.

    PRESENT, NEVER "VALID", and the distinction is not caution. Measured on 2026-08-09: a file
    complete in shape -- scopes, subscriptionType, a future refreshTokenExpiresAt -- whose two
    tokens were both zero bytes. Announcing "wizard done" on that made every spawn die in
    `credentials_invalid`. The authority is the runtime's credentials gate, at spawn; this only
    reports that the file is there.

    We can see this as the deck's service account when the home and the login directory are
    traversable while the file itself stays 0600 -- presence is observable, content is not, which is
    exactly the right amount. A home or a login directory we cannot traverse (the vendor may create
    it `0700`) gets "unknown", and an unknown is never rendered as an absence.
    """
    if not home:
        return "unknown"
    try:
        os.stat(os.path.join(home, PODS_LOGIN_DIRNAME, ".credentials.json"))
        return "present"
    except FileNotFoundError:
        # Distinguish "looked and found nothing" from "could not look". `os.stat`, not
        # `os.path.exists`: exists() answers False to EACCES too, the false "absent" of a `0700`.
        try:
            return "absent" if os.path.isdir(home) and os.access(home, os.X_OK) else "unknown"
        except OSError:
            return "unknown"
    except OSError:
        return "unknown"


def state(only=None, admin=False, people=None):
    """
    The container's state, RESTRICTED to `only` when a session names a human.

    The filter is applied at the SOURCE, not in the page: an index that renders one human while
    `/api/state` still serves everybody has not made anything personal, it has hidden a list that
    is still one fetch away.

    `admin` travels with the payload for ONE reason: to let the page draw a tab. It is a
    projection of the session, never an authorization -- what the tier actually opens is decided
    by `authorize`, server-side, on the session and not on anything the browser sends back.
    """
    # `people` EVITE UN SECOND APPEL, il n'ouvre pas une seconde source. La porte vient d'appeler
    # `humans()` pour decider si ce visiteur a un siege ; relancer le script ici le ferait tourner
    # deux fois par requete, donc deux fois toutes les 10 s et par session. Quand personne ne
    # transmet la liste (les tests, un appel direct), on la redemande — jamais on ne la reconstruit.
    hs = []
    cost_reads = []
    for h in people if people is not None else humans():
        if only is not None and h["human"] != only:
            continue
        status, pods = fleet_pods(h)

        # LE COUT DES PROJETS, MEME REGLE QUE LES PROBES : lu seulement si le deck repond, et lu DANS
        # cette boucle, donc sous `only` — la socket d'un humain que cette session ne voit pas n'est
        # jamais ouverte. Les reponses de plusieurs fleets se fusionnent apres la boucle
        # (`merge_costs`) : chaque projet une fois, jamais additionne deux fois.
        cost_reads.append(fleet_costs(h) if status == "live" else (status, None))

        # LA PROJECTION N'EST TIREE QUE SI LE DECK REPOND. Sur une fleet eteinte, une seconde sonde
        # ne rendrait qu'un second « off » — au prix d'un timeout de 2 s de plus par humain sur
        # CHAQUE `/api/state`, c'est-a-dire toutes les 10 s. Le cout d'une sonde inutile se paie a
        # la periode, pas une fois.
        if status == "live":
            proj_status, proj = fleet_projection(h)
        else:
            proj_status, proj = status, {}

        # LES PROBES, MEME REGLE QUE LA PROJECTION : tirees seulement si le deck repond. Sur une fleet
        # qui ne repond pas, leur statut est celui de la fleet — jamais une liste vide qui dirait
        # « aucune probe ».
        if status == "live":
            probes_status, probes = fleet_probes(h)
        else:
            probes_status, probes = status, []

        # `fleet` reste le booleen « vivante », pour les consommateurs qui ne posent que cette
        # question ; `fleet_status` porte la distinction que le booleen ne peut pas porter.
        # The fleet tells when it is up; the file probe is the answer when it is not.
        claude = (fleet_claude_login(h) if status == "live" else None) \
            or claude_credentials(h.get("home"))
        usage = fleet_claude_usage(h) if status == "live" else None
        # L'HISTORIQUE N'EST TIRE QUE S'IL Y A UNE JAUGE pour le porter : sans quota en cours, la
        # bulle qui le dessine n'existe pas, et la sonde se paierait toutes les 10 s pour rien.
        history = fleet_claude_usage_history(h) if usage and any(usage.values()) else None
        h = dict(h, fleet=(status == "live"), fleet_status=status,
                 projection_status=proj_status, projection=proj,
                 claude=claude, pods=[],
                 probes_status=probes_status, probes=probes,
                 usage=usage, usage_history=history)
        for p in pods or []:
            pid = p.get("pod_id", "")
            if not POD_ID_RE.match(pid):
                continue
            h["pods"].append({
                "pod_id": pid,
                "role": p.get("role") or "?",
                # A pod that did not answer is shown from its card: its last phase, said as such.
                "phase": (p.get("phase") or "?")
                + (" (ne repond pas)" if p.get("unreachable") is True else ""),
                # LE RATTACHEMENT VIENT DU RUNTIME, plus d'une inspection de /proc.
                #
                # Le deck derivait le projet des montages du pod, et `pod_mounts_env` a retire
                # l'arbre ops de tous les pods de projet — deliberement. Le scan ne repondait donc
                # plus que pour les architectes, et son repli AFFIRMAIT « fleet-level » la ou il
                # voulait dire « je ne sais pas ». Trois couches d'accord sur une reponse fausse.
                #
                # `project_slug` absent = le pod n'appartient a aucun projet, et c'est le RUNTIME
                # qui le dit. La meme absence deduite d'un montage manquant ne disait rien.
                "project": p.get("project_slug"),
                # La place du pod dans la section de la fleet (starfleet 0, son siege 1, les pods de
                # son projet 2), ou None : le runtime la decide, la page ne fait que l'ordonner.
                "fleet_rank": p.get("fleet_rank"),
                "issue": issue_number(p.get("issue_id")),
            })
        hs.append(h)
    # `deposit` voyage pour que la page sache QUOI DIRE — la borne et la destination — jamais pour
    # decider : la porte d'en face lit les memes variables et retranche sur ce qu'elle lit, elle.
    # LE PROJET, LUI, NE VOYAGE PAS ICI : la page le tire des pods qu'elle recoit deja, comme elle
    # en tire les groupes de sa barre laterale. Une seconde liste serait une seconde verite.
    return {"hostname": socket.gethostname(), "humans": hs, "admin": bool(admin),
            "deposit": {"max_bytes": DEPOSIT_MAX_BYTES}, "costs": merge_costs(cost_reads)}


# ── THE THREE PAGES THAT ARE NOT THE DECK ───────────────────────────────────────────────────────
# Each says ONE thing and offers exactly the gesture that unblocks it. A door that refuses without
# naming what it wants sends the person to ask an admin what the deck already knows.
SHELL = r"""<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>LCARS &mdash; %(title)s</title>
<style>
  :root { --or:#FF9900; --am:#FFCC66; --bg:#000; --pan:#141414; --dim:#7a7a7a; --line:#262626 }
  * { box-sizing:border-box }
  body { margin:0; min-height:100vh; background:var(--bg); color:var(--am);
         font:15px/1.6 ui-monospace,"DejaVu Sans Mono",Menlo,monospace;
         display:flex; align-items:center; justify-content:center; padding:24px }
  .card { max-width:620px; width:100%%; background:var(--pan); border-left:4px solid var(--or); padding:26px 30px }
  h1 { color:var(--or); font-size:15px; letter-spacing:.22em; margin:0 0 18px; font-weight:700 }
  p { margin:0 0 14px }
  .dim { color:var(--dim) }
  code { color:var(--or); word-break:break-all }
  a.go { display:inline-block; margin-top:10px; padding:9px 20px; background:var(--or); color:#000;
         text-decoration:none; font-weight:700; letter-spacing:.08em }
  a.go:hover { background:var(--am) }
</style>
<div class="card">%(body)s</div>
"""


def page_login(forge=None):
    return SHELL % {
        "title": "identification",
        "body": (
            "<h1>LCARS</h1>"
            "<p>Ce conteneur est desservi par la forge : elle sait qui tu es, on ne redemande pas.</p>"
            '<p><a class="go" href="/auth/login">S\'identifier sur la forge</a></p>'
            '<p class="dim">Pas encore de compte ? La forge accepte les inscriptions. Un compte '
            "seul ne donne acces a rien ici : c'est l'ajout a l'equipe <code>" + html.escape(HUMANS_TEAM) +
            "</code> qui fait de toi un humain de la fleet.</p>"
            # LE LIEN VERS LA FORGE FERME UNE BOUCLE. Sans lui, quelqu'un qui veut changer de compte
            # n'a nulle part ou aller : notre porte le renvoie a la forge sans jamais en donner
            # l'adresse, et la forge le reconnait en silence. Une porte doit montrer ou elle mene.
            '<p class="dim">La forge : <a href="' + html.escape(forge or "#") + '">' +
            html.escape(forge or "(adresse non configuree)") + "</a></p>"
        ),
    }


def page_denied(login, groups):
    return SHELL % {
        "title": "compte reconnu",
        "body": (
            "<h1>COMPTE RECONNU</h1>"
            "<p>Tu es bien <code>" + html.escape(login or "?") + "</code> sur la forge, et c'est tout "
            "ce qui manquait de verifiable : ton compte existe et il fonctionne.</p>"
            "<p>Il n'est pas encore membre de <code>" + html.escape(HUMANS_TEAM) + "</code>. Tant "
            "qu'il ne l'est pas, tu n'as pas de fleet sur ce conteneur &mdash; rien n'est casse, il "
            "manque <b>un seul geste</b>, cote forge, par un proprietaire de l'organisation.</p>"
            '<p class="dim">Vu de la forge, tu appartiens a : <code>' +
            html.escape(", ".join(groups) if groups else "(aucune equipe)") + "</code></p>"
            '<p><a class="go" href="/auth/logout">Se deconnecter</a></p>'
        ),
    }


def page_no_block(login):
    return SHELL % {
        "title": "bloc absent",
        "body": (
            "<h1>PAS ENCORE DE BLOC</h1>"
            "<p>Tu es <code>" + html.escape(login) + "</code>, membre de <code>" +
            html.escape(HUMANS_TEAM) + "</code> &mdash; l'enrollment est fait cote forge.</p>"
            "<p>Mais aucun utilisateur systeme <code>" + html.escape(login) + "</code> n'existe "
            "encore sur ce conteneur, donc tu n'as ni bloc de ports ni fleet a montrer. C'est le "
            "convergeur qui pose cet utilisateur, et il ne l'a pas encore fait.</p>"
            '<p class="dim">Rien a faire de ton cote : ca converge tout seul. Si ca dure, c\'est '
            "le convergeur qu'il faut regarder, pas ton compte.</p>"
            '<p><a class="go" href="/auth/logout">Se deconnecter</a></p>'
        ),
    }


def page_refused(login, reason):
    return SHELL % {
        "title": "login inutilisable",
        "body": (
            "<h1>CE LOGIN NE PEUT PAS ABOUTIR</h1>"
            "<p>Tu es <code>" + html.escape(login) + "</code>, membre de <code>" +
            html.escape(HUMANS_TEAM) + "</code> : l'enrollment est fait, et il ne suffira pas.</p>"
            "<p><b>" + html.escape(reason) + "</b></p>"
            "<p>Ce n'est pas une attente : ce conteneur a REFUSE de creer ton utilisateur systeme, "
            "et elle le refusera a chaque passage. Rien ne se debloquera tout seul.</p>"
            '<p class="dim">Ce qu\'il faut faire : changer de login sur la forge (ou en creer un '
            "autre), puis se faire ajouter a l'equipe. Tant que ce login reste celui-la, cette page "
            "ne changera pas.</p>"
            '<p><a class="go" href="/auth/logout">Se deconnecter</a></p>'
        ),
    }


def page_unknown_entrance(uri, known):
    return SHELL % {
        "title": "entree non declaree",
        "body": (
            "<h1>CETTE ENTREE N'EST PAS DECLAREE</h1>"
            "<p>Tu es arrive par <code>" + html.escape(uri) + "</code>. La forge n'accepte de te "
            "renvoyer que vers des adresses <b>enregistrees a l'avance</b>, et celle-ci n'y est pas.</p>"
            "<p>Je m'arrete ici volontairement. Si je t'envoyais quand meme, tu t'identifierais "
            "normalement puis tu tomberais sur une erreur 400 de la forge qui ne dit pas pourquoi "
            "&mdash; apres coup, sur une page qui n'est pas la notre.</p>"
            '<p class="dim">Entrees declarees : <code>' +
            html.escape(", ".join(known) if known else "(aucune)") + "</code><br>"
            "Ce qu'il faut faire : passer par l'une d'elles, ou ajouter celle-ci a "
            "<code>LCARS_DECK_ORIGINS</code> et rejouer le provisioning.</p>"
        ),
    }


def page_entrance_unlearned(uri, cause):
    return SHELL % {
        "title": "entree non enregistree",
        "body": (
            "<h1>CETTE ENTREE N'A PAS PU ETRE ENREGISTREE</h1>"
            "<p>Tu es arrive par <code>" + html.escape(uri) + "</code>, une adresse privee que ce "
            "deck apprend d'habitude tout seul : il demande a la forge de l'accepter comme retour.</p>"
            "<p><b>" + html.escape(ENTRANCE_CAUSES.get(cause, cause)) + "</b></p>"
            "<p>Je m'arrete ici plutot que de t'envoyer t'identifier vers une forge qui te refuserait "
            "au retour.</p>"
            '<p class="dim">Cause : <code>' + html.escape(cause) + "</code>. En attendant, une "
            "entree declaree reste ouverte, ou celle-ci peut l'etre dans "
            "<code>LCARS_DECK_ORIGINS</code> (puis rejouer le provisioning).</p>"
        ),
    }


def page_unconfigured(why):
    return SHELL % {
        "title": "non configure",
        "body": (
            "<h1>DECK NON CONFIGURE</h1>"
            "<p>Ce deck exige l'identification par la forge, et son client OAuth2 n'est pas pose : "
            "<code>" + html.escape(why) + "</code></p>"
            "<p>Il ne sert donc RIEN &mdash; ni annuaire, ni liens. Un deck qui se rabattrait sur "
            "la liste complete des humains rendrait l'absence de configuration invisible, et "
            "personne n'irait la corriger.</p>"
            '<p class="dim">C\'est le provisioning qui pose ce fichier (client_id, client_secret, '
            "public_url, internal_url), lisible par le seul compte du deck, <code>lcars-system</code>.</p>"
        ),
    }


PAGE = r"""<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>LCARS &mdash; %(host)s</title>
<link rel="icon" type="image/svg+xml" href="/favicon.svg">
<link rel="alternate icon" href="/favicon.ico">
<link rel="stylesheet" href="/static/xterm.css">
<script src="/static/xterm.js"></script>
<script src="/static/addon-fit.js"></script>
<style>
  :root { --or:#FF9900; --am:#FFCC66; --bg:#000; --pan:#141414; --dim:#7a7a7a; --line:#262626 }
  * { box-sizing:border-box }
  html,body { height:100vh; overflow:hidden }
  body { margin:0; background:var(--bg); color:var(--am);
         font:15px/1.5 ui-monospace,"DejaVu Sans Mono",Menlo,monospace; display:flex }
  /* LE TITRE NE DEFILE PAS (capitaine, 2026-10-31) : c'est la liste qui porte l'ascenseur, pas le rail
     entier. Le rail est une colonne : le titre en tete, a sa taille, la liste prend le reste et defile
     seule — l'ascenseur commence sous le titre. Pas de position:sticky sur le titre : sa marge basse
     est transparente, la liste defilerait visiblement dessous. */
  nav { width:236px; flex:0 0 236px; background:var(--pan); border-right:3px solid var(--or);
        display:flex; flex-direction:column }
  #rail { flex:1; min-height:0; overflow-y:auto; padding-bottom:18px }
  /* Le titre remplit le rail : 24 px, centre, et de l'air dessous (capitaine, 2026-10-19). */
  nav h1 { color:var(--or); font-size:24px; letter-spacing:.22em; margin:18px 0 30px; text-align:center; font-weight:700; white-space:nowrap; flex:0 0 auto }
  /* « fleet » sur fond orange, dans la police du titre : la banderole noir et orange qu'on reconnait,
     a l'envers (capitaine, 2026-10-19). Pas de tiret : le bi-ton separe deja les deux mots. */
  nav h1 .fleet { background:var(--or); color:#000; padding:1px 3px 1px 4px; margin-left:3px; border-radius:3px }
  .grp { color:var(--dim); font-size:11px; letter-spacing:.16em; margin:16px 0 4px 18px; text-transform:uppercase }
  /* LES GROUPES D'AGENTS (fleet, chaque projet) SE DETACHENT : ce sont eux qu'on cherche des yeux dans
     un rail qui defile, pas les rubriques du conteneur. Une bande pleine dans l'orange de la ligne
     active, texte noir en gras — l'ambre clair petait les yeux — dans le style exact du cartouche
     « fleet » du titre : meme taille, meme espacement (capitaine, 2026-10-19). */
  .grp.agents { background:var(--or); color:#000; font-size:15px; letter-spacing:.22em; font-weight:1000;
                 margin:16px 0 4px; padding:3px 18px; text-transform:none }
  /* Une majuscule initiale, pas des capitales : a 15 px, un nom long en capitales passait sur deux
     lignes (capitaine, 2026-10-19). Le nom reste tel quel dans la page, seul son rendu change. */
  .grp.agents::first-letter { text-transform:uppercase }
  .tab { display:block; width:100%%; text-align:left; background:none; border:0; border-left:4px solid transparent;
         padding:7px 18px; color:var(--am); font:inherit; cursor:pointer }
  .tab:hover { background:#1f1f1f; color:var(--or) }
  .tab.here { border-left-color:var(--or); color:var(--or); background:#1a1a1a }
  .tab .meta { color:var(--dim); font-size:13px; display:block }
  .tab .tag { color:var(--dim); font-size:13px; margin-left:10px }
  main { flex:1; min-width:0; display:flex; flex-direction:column }
  header { flex:0 0 auto; padding:10px 18px; border-bottom:1px solid var(--line); color:var(--dim);
           font-size:12px; display:flex; gap:14px; align-items:center }
  header b { color:var(--or); font-weight:400; letter-spacing:.1em }
  header a { color:var(--dim); text-decoration:none; border-bottom:1px dotted var(--dim) }
  header a:hover { color:var(--or); border-bottom-color:var(--or) }
  header #pop { margin-left:auto }
  header #who { color:var(--or); letter-spacing:.08em }
  /* LES JAUGES : une barre de largeur FIXE, la valeur a cote. Hebdo d'abord — c'est la metrique de
     pilotage ; 5 h ensuite, en confort. Seul un quota EN COURS a sa jauge.
     DEUX LIGNES DANS LA BARRE (capitaine, 2026-11-12, regle en voyant le rendu) : en haut le quota
     consomme, vert tant qu'il suit le rythme de la fenetre, rouge vif des qu'il le depasse ; en bas
     la part ecoulee de la fenetre, en orange. Plus de palier a 90 %% : la couleur ne dit que le rythme.
     11 px de haut, border-box : 1 de cadre, 4 de quota, 1 de separation (couleur du cadre, toute la
     largeur), 4 de temps, 1 de cadre.
     LE POURCENTAGE A LA COULEUR DU QUOTA (capitaine, 2026-11-16) : il mesure la barre du haut, pas
     celle du temps — en ambre, il faisait penser a la ligne orange. Vert, rouge vif en avance, comme
     la barre ; en gras, pour garder le contraste que l'ambre avait. Le test lie les deux couleurs :
     changer celle de la barre sans celle du pourcentage le fait echouer. */
  header #gauges { margin-left:auto; display:flex; gap:22px; align-items:center }
  .gauge { display:inline-flex; align-items:center; gap:8px; position:relative }
  .gauge .lbl { color:var(--dim); letter-spacing:.08em }
  .gauge .bar { width:110px; height:11px; background:#0d0d0d; border:1px solid #3a3a3a; position:relative }
  .gauge .bar::after { content:""; position:absolute; left:0; right:0; top:4px; height:1px; background:#3a3a3a }
  .gauge .quota { position:absolute; left:0; top:0; height:4px; background:#87D787 }
  .gauge.ahead .quota { background:#FF005F }
  .gauge .time { position:absolute; left:0; bottom:0; height:4px; background:var(--or) }
  .gauge .val { color:#87D787; font-weight:bold; min-width:5ch; text-align:right; font-variant-numeric:tabular-nums }
  .gauge.ahead .val { color:#FF005F }
  /* Au survol d'une jauge, son detail (design du capitaine, 2026-11-25) : cachee, une grille cle/valeur
     sous la jauge, calee a droite. Le ratio d'avance en rouge, de retard en vert. */
  .gauge .tip { display:none; position:absolute; top:calc(100%% + 7px); right:0; z-index:50; background:#0d0d0d;
                border:1px solid #3a3a3a; padding:8px 12px; grid-template-columns:auto auto; column-gap:16px;
                row-gap:3px; white-space:nowrap; font-variant-numeric:tabular-nums; color:var(--am) }
  .gauge:hover .tip { display:grid }
  /* Le pont entre la jauge et sa bulle : la souris qui descend vers les barres ne perd pas le survol. */
  .gauge .tip::before { content:''; position:absolute; left:0; right:0; top:-8px; height:8px }
  .gauge .tip .t { grid-column:1 / -1; color:var(--or); letter-spacing:.08em; margin-bottom:4px }
  .gauge .tip .k { color:var(--dim) }
  .gauge .tip .ko { color:#FF005F; font-weight:bold }
  .gauge .tip .ok { color:#87D787; font-weight:bold }
  /* L'historique sous le detail (ticket #445) : un graphe par periode, sur toute la largeur de la bulle,
     une barre d'un pixel par case. Le vert du quota pour le $ depense, le gris du cadre pour le socle
     d'une case relevee ; une case sans releve reste noire. */
  .gauge .tip .hist { grid-column:1 / -1; display:flex; flex-direction:column; gap:2px; margin-top:8px }
  .gauge .tip .hist .hh { display:flex; justify-content:space-between; gap:16px }
  .gauge .tip .hist .hv { color:#87D787; font-weight:bold }
  .gauge .tip .hist svg { display:block; background:#000 }
  .gauge .tip .hist .bars { fill:#87D787 }
  /* Une case hors echelle (un pic isole, ticket #460) : coupee en haut du graphe, en orange. */
  .gauge .tip .hist .cut { fill:#FF9900 }
  /* Une zone de survol par case relevee : invisible, son titre dit la case, elle s'eclaire sous la souris. */
  .gauge .tip .hist .hits rect { fill:#fff; fill-opacity:0; pointer-events:all }
  .gauge .tip .hist .hits rect:hover { fill-opacity:.3 }
  .gauge .tip .hist .seen { fill:#3a3a3a }
  /* En tokens (ticket #494) : la part d'une barre qui n'est pas de la lecture de cache, en bleu, du bas. */
  .gauge .tip .hist .nc { fill:#5F87FF }
  .gauge .tip .hist .hf { color:var(--dim) }
  .gauge .tip .hnote { grid-column:1 / -1; color:var(--dim); margin-top:6px }
  /* FENETRE ETROITE : mon rail (236px) + celui de la page embarquee (110px) mangent 346px avant
     le moindre contenu. Sous 900px, le rail se reduit a une colonne d'icones-texte pour rendre
     la place a ce qu'on est venu regarder. */
  @media (max-width: 900px) {
    nav { width:104px; flex:0 0 104px }
    nav h1 { margin:18px 0 14px 8px; text-align:left; font-size:11px; letter-spacing:.04em }
    .grp { margin-left:10px; font-size:10px }
    .grp.agents { margin-left:0; padding:3px 10px }
    .tab { padding:6px 10px; font-size:12px }
    .tab .meta { display:none }
  }
  /* LA SCENE : position:relative + panneaux en inset:0 absolu, parce que xterm.js MESURE son
     conteneur pour calculer colonnes et lignes. Un panneau sans taille propre lui ferait proposer
     une geometrie fausse, que le shell croirait. En absolu dans une scene qui a une taille, la
     question ne se pose ni pour l'un ni pour l'autre. */
  #stage { flex:1; min-height:0; position:relative }
  .pane { position:absolute; inset:0; width:100%%; height:100%%; border:0; background:#000 }
  .pane[hidden] { display:none }
  #panel { position:absolute; inset:0; overflow-y:auto; padding:22px 26px }
  table { border-collapse:collapse; width:100%%; max-width:820px; margin-bottom:22px }
  th,td { text-align:left; padding:6px 10px; border-bottom:1px solid var(--line) }
  th { color:var(--or); font-weight:400; width:200px; white-space:nowrap }
  .note { border-left:3px solid var(--or); background:var(--pan); padding:11px 14px; color:var(--dim); max-width:820px }
  .note b { color:var(--am); font-weight:400 }
  table.costs th { width:auto }
  table.costs td.num { text-align:right; white-space:nowrap }
  tr.cost-row { cursor:pointer }
  tr.cost-row:hover td { color:var(--or) }
  .costs-detail { padding:4px 0 4px 14px; border-left:2px solid var(--line) }
</style>
<nav>
  <h1>LCARS<span class="fleet">fleet</span></h1>
  <div id="rail"></div>
</nav>
<main>
  <!-- PAS DE « ouvrir dans une fenetre » : il n'y a aucune URL a ouvrir. Une cible sur son propre
       port donnerait une adresse a chaque onglet — la seconde origine que cette page refuse. -->
  <header><b id="crumb">STATUT</b><span id="hint"></span><span id="gauges"></span><span id="who">%(who)s</span><a href="/auth/logout">sortir</a></header>
  <div id="stage"><div id="panel"></div></div>
</main>
<script>
// PAS DE `HOST` : aucune cible n'a d'adresse. Un `http://<hote>:<port>` par onglet serait la
// seconde origine, en une ligne.
let current = null;
// La derniere reponse de `/api/state` : la page Statut se dessine sur elle.
let latest = null;
// Ecrit par le serveur dans CETTE page, pour CETTE session : le seul moyen d'en obtenir
// un est d'avoir recu la page, donc d'avoir passe la porte.
const CSRF = '%(csrf)s';

// ⚠ `stage` ET `panel` SONT AU SCOPE DU MODULE, JAMAIS DANS `show()`. `termPane()`, defini au meme
// niveau que `show()`, les utilise (`stage.appendChild(host)`) — et JavaScript resout les noms
// LEXICALEMENT, pas depuis l'appelant : declares en `const` dans `show()`, le nom se resoudrait au
// global dans `termPane`, ou il n'existe pas — `ReferenceError: stage is not defined` AU PREMIER
// CLIC sur un terminal, c'est-a-dire sur la fonctionnalite entiere.
//
// Et rien ne l'attraperait : ce n'est pas une erreur de SYNTAXE, donc `node --check` la voit
// passer, et aucun test n'execute ce client. C'est le cout exact de « jamais execute ».
const stage = document.getElementById('stage');
const panel = document.getElementById('panel');

function el(t, cls, txt) { const e = document.createElement(t); if (cls) e.className = cls; if (txt != null) e.textContent = txt; return e; }

function show(tab) {
  current = tab.key;
  document.querySelectorAll('.tab').forEach(b => b.classList.toggle('here', b.dataset.key === tab.key));
  document.getElementById('crumb').textContent = tab.crumb;
  document.getElementById('hint').textContent = tab.hint || '';

  // UN PANNEAU PAR ONGLET, CREE UNE FOIS ET JAMAIS RECONSTRUIT : le terminal est un objet de CETTE
  // page, le recreer fermerait sa socket et rouvrirait une session. Montrer/cacher ne detruit rien.
  // On ne masque JAMAIS le panneau qu'on s'apprete a montrer. `hidden` vaut `display:none` : un
  // aller-retour, meme d'un seul tick, RETIRE le contenu de la chaine de focus et le demasquage ne
  // le rend pas. Or `build()` rejoue `show()` sur CHAQUE changement de signature (une transition de
  // phase d'un pod qu'on ne regarde meme pas suffit) — donc l'humain qui tapait dans un terminal
  // perdait la main sans que rien de visible n'ait bouge. Un seul passage qui pose l'etat final :
  // la cible n'est pas touchee, les autres sont masquees. Mesure: document.activeElement retombait
  // sur <body> a chaque update de la liste des workers.
  stage.querySelectorAll('.pane').forEach(f => { f.hidden = (f.dataset.key !== tab.key); });
  if (tab.term) {
    panel.style.display = 'none';
    let t = terms.get(tab.key);
    if (!t) { t = termPane(tab); terms.set(tab.key, t); }
    t.host.hidden = false;
    // AJUSTER AU MOMENT OU ON MONTRE, ET PAS AVANT : un panneau cache a une taille CSS nulle, donc
    // tout `fit()` fait pendant qu'il l'etait a mesure du vide. Sans ce rappel, un terminal ouvert
    // en arriere-plan garde la geometrie qu'il avait a sa creation et le shell croit un ecran qui
    // n'existe pas.
    t.fit.fit();
    t.term.focus();
  } else if (tab.frame) {
    // ⚠ UN CADRE, ICI, ET CE N'EST PAS UNE SECONDE ORIGINE : `/doc/` est une route de CE serveur,
    // derriere CETTE session — rien a recoudre, contrairement a un ttyd sur son propre port. Et le contenu est un document, pas un terminal : il n'a ni socket a perdre ni
    // geometrie a ajuster.
    //
    // Cree UNE fois, comme les terminaux : recharger l'iframe a chaque clic reperdrait la page ou
    // le lecteur en etait.
    panel.style.display = 'none';
    let f = stage.querySelector(`.pane[data-key="${tab.key}"]`);
    if (!f) {
      f = el('div', 'pane');
      f.dataset.key = tab.key;
      const fr = document.createElement('iframe');
      fr.src = tab.frame;
      fr.title = tab.crumb;
      // ⚠ LE SIGNE POUR-CENT SE DOUBLE ICI, PARTOUT, Y COMPRIS DANS CE COMMENTAIRE. Ce bloc vit
      // dans PAGE, rendu par un formatage pour-cent de Python : un signe seul y est lu comme le
      // debut d'une conversion, et la page AUTHENTIFIEE meurt en « TypeError: not enough arguments
      // for format string ». La page no-auth marche, elle — donc le defaut n'apparait qu'APRES un
      // login reussi, ce qui est exactement la moitie qu'aucun temoin ne rend. Le reste du gabarit
      // est double depuis toujours ; ces deux-ci sont arrives avec l'onglet doc.
      fr.style.cssText = 'width:100%%;height:100%%;border:0;background:var(--bg)';
      f.appendChild(fr);
      stage.appendChild(f);
    }
    f.hidden = false;
  } else {
    panel.style.display = '';
    panel.innerHTML = ''; panel.appendChild(tab.render());
  }
}

// ─── LE TERMINAL, RENDU ICI, DANS CETTE PAGE ───────────────────────────────────────────────────
// PLUS D'IFRAME, ET CE N'ETAIT PAS UN DEFAUT DE GOUT. Le cadre existait pour recoudre DEUX ORIGINES
// — cette page d'un cote, un ttyd sur son propre port de l'autre — et c'est cette seconde origine
// qui ne demandait rien a personne. Le meme geste supprime le cadre et le trou : il n'y a plus qu'un
// serveur, celui qui a deja verifie la session, et le terminal vit dans SON dom.
//
// LE PROTOCOLE DE ttyd, MESURE DANS L'IMAGE SUR LE BINAIRE PINNE (1.7.7-40e79c7), pas recite :
//   ouverture : WebSocket(url, ["tty"]) sur .../ws
//   1re trame : JSON {AuthToken, columns, rows} ENCODE EN BINAIRE, sans prefixe
//   client -> : '0' saisie · '1' redimensionnement {columns,rows} · '2' pause · '3' reprise
//   -> client : '0' sortie · '1' titre de fenetre · '2' preferences
//   trame     : prefixe = 1er octet, charge = le reste ; binaryType = "arraybuffer"
//
// `AuthToken` part VIDE et c'est correct : l'authentification a eu lieu a la porte, et le relais
// pose l'identite dans un en-tete que le navigateur ne peut pas ecrire. Ce champ est celui d'un
// ttyd qu'on aurait publie ; ici il n'y a rien a authentifier une seconde fois.
const TERM_ENC = new TextEncoder();
const TERM_DEC = new TextDecoder();

function termPane(tab) {
  const host = el('div', 'pane');
  host.dataset.key = tab.key;

  const term = new Terminal({
    fontSize: 15, fontFamily: 'ui-monospace,"DejaVu Sans Mono",Menlo,monospace',
    theme: { background: '#000000', foreground: '#FF9900' },
    // Le scrollback du navigateur ne voit rien : tmux possede l'ecran. C'est xterm.js qui doit le
    // porter, sinon ce qui defile est perdu.
    scrollback: 10000, cursorBlink: true,
  });
  const fit = new FitAddon.FitAddon();
  term.loadAddon(fit);

  // OUVRIR AVANT DE MESURER. `fit()` lit les dimensions CSS du conteneur : appele avant que le
  // noeud ne soit dans le document, il n'a rien a mesurer et le terminal s'ouvre a une taille
  // arbitraire que le shell croit vraie.
  stage.appendChild(host);
  term.open(host);
  fit.fit();

  // LE COPIER AUTOMATIQUE SUR SELECTION, PORTE PAR CE CLIENT.
  //
  // Ce comportement n'est PAS celui de xterm.js : il vit dans le frontend applicatif de ttyd.
  // Mesure du 2026-08-15 sur le ttyd 1.7.7 pinne de l'image (frontend recupere sur sa socket, il
  // est gzippe dans le binaire et invisible a un `strings`) :
  //   term.onSelectionChange(() => { if (getSelection() !== '') { execCommand('copy'); overlay('✂') } })
  // Un client maison qui reporte le protocole ttyd (trames '0'/'1'/'2', init, sous-protocole) sans
  // ce comportement SELECTIONNE toujours ; c'est la copie qui manque, le geste echoue a la derniere
  // marche et rien ne le dit.
  //
  // POURQUOI SHIFT EST DANS LE GESTE (cf. console.tmux.conf) : `mouse on` donne le drag a tmux, et
  // relacher efface la selection. Shift contourne la capture — xterm.js reprend la souris et fait sa
  // propre selection. C'est CETTE selection que le handler ci-dessous copie.
  //
  // `execCommand('copy')` et pas `navigator.clipboard.writeText(term.getSelection())` : c'est la
  // forme MESUREE comme fonctionnelle dans ce deploiement. xterm.js pose sa selection dans son
  // textarea cache et cable un `copyHandler` sur l'evenement `copy` (verifie present dans le
  // xterm.js servi par le deck) — l'API moderne exige en plus un contexte sur et une activation
  // utilisateur que cet evenement ne garantit pas. Deprecie, mais c'est celle qui marche ici.
  term.onSelectionChange(() => {
    if (!term.getSelection()) return;
    try { document.execCommand('copy'); } catch (e) { /* pas de presse-papier : la selection reste */ }
  });

  const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
  const sock = new WebSocket(`${proto}//${location.host}${tab.term}`, ['tty']);
  sock.binaryType = 'arraybuffer';

  const sendResize = () => {
    if (sock.readyState !== WebSocket.OPEN) return;
    sock.send(TERM_ENC.encode('1' + JSON.stringify({ columns: term.cols, rows: term.rows })));
  };

  sock.onopen = () => {
    sock.send(TERM_ENC.encode(JSON.stringify({
      AuthToken: '', columns: term.cols, rows: term.rows,
    })));
    term.onData(d => {
      if (sock.readyState === WebSocket.OPEN) sock.send(TERM_ENC.encode('0' + d));
    });
    term.onResize(sendResize);
  };

  sock.onmessage = (ev) => {
    const buf = new Uint8Array(ev.data);
    if (!buf.length) return;
    switch (String.fromCharCode(buf[0])) {
      case '0': term.write(buf.subarray(1)); break;
      case '1': document.title = TERM_DEC.decode(buf.subarray(1)); break;
      case '2': break;  // preferences : les notres sont deja posees a la construction
    }
  };

  // UNE FERMETURE SE DIT, ELLE NE SE DEVINE PAS A UN ECRAN QUI NE REPOND PLUS. Un terminal mort et
  // un terminal inactif sont indiscernables sans ca, et l'humain tape dans le vide.
  sock.onclose = () => term.write('\r\n\x1b[33m[connexion fermee]\x1b[0m\r\n');
  sock.onerror = () => term.write('\r\n\x1b[31m[connexion impossible]\x1b[0m\r\n');

  // `ResizeObserver` plutot que l'evenement `resize` de la fenetre : le panneau change aussi de
  // taille quand le rail se replie ou qu'un autre onglet s'ouvre, sans que la fenetre bouge.
  const ro = new ResizeObserver(() => { if (!host.hidden) fit.fit(); });
  ro.observe(host);

  return { host, term, sock, ro, fit };
}

// Les terminaux vivants, par cle d'onglet. Ils SURVIVENT au changement d'onglet — c'est la meme
// raison qu'avec les iframes : recreer le terminal a chaque retour perdrait l'ecran et rouvrirait
// une session. Montrer/cacher ne decharge rien.
const terms = new Map();

// Un onglet dont l'agent est mort n'a plus de cible : son cadre se ferme avec lui, sinon la page
// garderait des terminaux fantomes en memoire pour des pods qui n'existent plus.
//
// ⚠ UN TERMINAL SE FERME EN TROIS GESTES, ET EN OUBLIER UN LAISSE UNE FUITE MUETTE : la socket
// (sinon le relais garde un conduit ouvert vers un ttyd, cote serveur, pour un onglet qui n'existe
// plus), l'observateur de taille, et l'instance xterm. Retirer le seul noeud du DOM n'en fait aucun.
function dropPanes(keys) {
  for (const [key, t] of terms) {
    if (keys.has(key)) continue;
    try { t.sock.close(); } catch (e) {}
    try { t.ro.disconnect(); } catch (e) {}
    try { t.term.dispose(); } catch (e) {}
    terms.delete(key);
  }
  document.querySelectorAll('.pane').forEach(f => {
    if (!keys.has(f.dataset.key)) f.remove();
  });
}

// TROIS ETATS, ET AUCUN NE SE DIT COMME UN AUTRE. « eteinte » est une AFFIRMATION : on ne la
// prononce que quand la connexion a ete refusee, c'est-a-dire qu'on a mesure que personne n'ecoute.
// Un timeout ne dit rien, et une page qui le traduit en « eteinte » ment a son lecteur.
function fleetLabel(h) {
  switch (h.fleet_status) {
    case 'live':    return `fleet vivante — ${h.pods.length} pod(s)`;
    case 'off':     return 'fleet eteinte';
    case 'deaf':    return 'deck present, reponse illisible';
    // Le deck ECOUTE ; c'est nous qui n'avons pas le droit d'ouvrir sa socket. Un etat a part, et
    // le seul de cette liste qui se repare par un geste precis.
    case 'denied':  return 'deck present, ACCES REFUSE a sa socket';
    default:        return 'fleet NON MESUREE (deck injoignable)';
  }
}

function fleetHint(h) {
  switch (h.fleet_status) {
    case 'live':    return '';
    case 'off':     return '(la fleet de cet humain ne tourne pas)';
    case 'deaf':    return '(le deck repond, mais pas ce qu\'on attend)';
    // L'indice DIT LE GESTE, parce que celui-la est reparable : il manque au landing le groupe
    // supplementaire, ou le repertoire de socket de cet humain n'a pas le mode attendu.
    case 'denied':  return '(socket presente, ouverture refusee — groupe du deck ou mode du repertoire)';
    default:        return '(pas de reponse en 2 s — on ne sait PAS si elle tourne)';
  }
}

// CE QUE L'ENROLLMENT NE PEUT PAS FABRIQUER, DIT ICI ET PAS AU PREMIER SPAWN QUI ECHOUE. Un humain
// tout juste convergé a un compte systeme, un compte forge, et AUCUNE capacite a spawner : il lui
// manque son `claude /login`, que personne ne peut faire a sa place. Rien dans la chaine ne le lui
// disait — il le rencontrait sous forme de pod mort.
// « posees », jamais « valides » : la validite se tranche au spawn, dans le runtime.
function claudeLabel(h) {
  switch (h.claude) {
    case 'present': return 'login dedie aux pods pose (sa validite se tranche au spawn)';
    case 'absent':  return 'AUCUN login dedie aux pods — aucun pod ne peut naitre (CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login)';
    case 'unreadable': return 'login dedie aux pods ILLISIBLE — aucun pod ne peut naitre (CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login)';
    default:        return 'login dedie aux pods NON MESURE (fleet eteinte, home ou repertoire du login non traversable)';
  }
}

// ─── L'OBSERVATION, RENDUE ICI ─────────────────────────────────────────────────────────────────
// PAS DE CADRE, PAS DE SECONDE ORIGINE. Le deck d'observation n'a plus de port : ses deux routes
// sont lues par le serveur sur la socket de l'humain, et cette fonction rend ce qu'elles disent.
//
// ⚠ IL FAUT LES DEUX ROUTES. `/api/pods` alimente UN panneau ; les six autres viennent de
// `/api/projection`. Rendre depuis les seuls pods perdrait six panneaux en silence tout en ayant
// l'air d'avoir embarque le deck.
//
// ⚠ ET LA CICATRICE DU DECK SE GARDE : une projection `deaf`/`unavailable` est un FLUX FIGE, pas
// une flotte calme. Un read-model mort rend `total:0` et des listes vides — exactement ce que rend
// une fleet paisible. Sans le bandeau ci-dessous, la page affirme le calme sur un aveuglement.
function projectionBanner(h) {
  switch (h.projection_status) {
    case 'live':        return null;
    case 'deaf':        return 'projection SOURDE — le read-model vit mais ne recoit plus rien : flux FIGE, PAS une flotte calme';
    case 'unavailable': return 'projection INDISPONIBLE — le read-model est tombe : ce qui suit est vide par panne, pas par calme';
    case 'denied':      return 'projection NON LUE — acces refuse a la socket du deck';
    case 'off':         return 'fleet eteinte — rien a projeter';
    default:            return 'projection NON MESUREE — on ne sait pas si ces panneaux sont a jour';
  }
}

function observationPanel(h) {
  const wrap = el('div');
  const banner = projectionBanner(h);
  if (banner) {
    const b = el('div', 'note');
    b.textContent = '⚠ ' + banner;
    wrap.appendChild(b);
  }

  const proj = h.projection || {};
  const t = el('table');
  const rows = [['pods vivants', String((h.pods || []).length)],
                ['evenements projetes', String(proj.total != null ? proj.total : '—')]];
  for (const [k, v] of Object.entries(proj.counts || {})) rows.push(['  ' + k, String(v)]);
  for (const [k, v] of rows) {
    const tr = el('tr'); tr.appendChild(el('th', null, k)); tr.appendChild(el('td', null, v)); t.appendChild(tr);
  }
  wrap.appendChild(t);

  // Les cinq listes du read-model, dans l'ordre ou le deck les presente. Une liste VIDE se dit
  // « aucun », jamais rien : une section absente et une section vide se lisent pareil, et seule la
  // seconde est une information.
  for (const [key, label] of [['stream', 'flux'], ['workflow_runs', 'runs de workflow'],
                              ['gatekeeper', 'gatekeeper'], ['coordination', 'coordination'],
                              ['diagnostics', 'diagnostics']]) {
    const items = proj[key] || [];
    wrap.appendChild(el('div', 'grp', label));
    if (!items.length) { wrap.appendChild(el('div', 'note', 'aucun')); continue; }
    const ul = el('table');
    for (const it of items.slice(0, 40)) {
      const tr = el('tr');
      tr.appendChild(el('td', null, typeof it === 'string' ? it : JSON.stringify(it)));
      ul.appendChild(tr);
    }
    wrap.appendChild(ul);
    if (items.length > 40) wrap.appendChild(el('div', 'note', `… ${items.length - 40} de plus`));
  }
  return wrap;
}

// LES PROBES D'UNE FLEET, SOUS LEUR HUMAIN. Une liste qu'on n'a pas lue ne se dit JAMAIS « aucune
// probe » : une fleet eteinte, une socket refusee, un deck muet ou illisible ont chacun leur phrase,
// comme `fleetLabel`. « aucune probe » est une MESURE, et seule une fleet vivante la rend.
function probesLabel(h) {
  const n = (h.probes || []).length;
  switch (h.probes_status) {
    case 'live':        return n ? `${n} probe(s)` : 'aucune probe';
    case 'off':         return 'liste NON LUE — la fleet est eteinte';
    case 'denied':      return 'liste NON LUE — acces refuse a la socket du deck';
    case 'deaf':        return 'liste ILLISIBLE — le deck repond autre chose que ce qu\'on attend';
    case 'unsupported': return 'liste INDISPONIBLE — ce runtime ne sert pas encore les probes';
    default:            return 'liste NON MESUREE — le deck n\'a pas repondu';
  }
}

function probeAge(sec) {
  if (!Number.isInteger(sec)) return 'dernier appel : heure inconnue';
  if (sec < 120) return `dernier appel il y a ${sec} s`;
  if (sec < 7200) return `dernier appel il y a ${Math.floor(sec / 60)} min`;
  return `dernier appel il y a ${Math.floor(sec / 3600)} h`;
}

function probeLine(p) {
  const pending = Number.isInteger(p.pending) ? `${p.pending} ordre(s) en attente` : 'ordres en attente : ?';
  const ok = p.last ? (p.last.ok === true ? 'ok' : p.last.ok === false ? 'ECHEC' : '?') : null;
  const last = p.last ? `dernier resultat : ${p.last.verb || '?'}, ${ok}` : 'aucun resultat';
  return [probeAge(p.seen_age_s), pending, last].join(' — ');
}

// LA DESCRIPTION EST DU TEXTE, JAMAIS DU HTML : elle vient d'une machine du LAN. Elle ne passe que
// par `textContent` (`el`), et le serveur n'en envoie qu'un resume borne (`probe_summary`) : ses
// champs scalaires de premier niveau, la coupe dite, et le compte de ce qui n'est pas montre.
// LA SANTE DE SON SYNCTHING (`probe_syncthing`), sur sa ligne : l'etat, les pairs connectes sur les
// configures, depuis quand, et la raison quand l'etat n'est pas « sain ». Une sante non rendue se dit
// telle, jamais saine. Puis LA REPRISE, ce qui s'en est passe : la derniere relance automatique (son
// moment, sa cause, le compte de l'heure), la relance differee par une mesure, la borne atteinte, et
// le dernier reveil de l'agent (remis ou non).
function probeSyncthing(p) {
  const s = p.syncthing;
  if (!s || s.rendue !== true) return `sante NON RENDUE — ${(s && s.raison) || 'absente de la vue de la probe'}`;
  const n = (v) => (Number.isInteger(v) ? String(v) : '?');
  const parts = [s.etat === 'sain' ? 'sain' : s.etat.toUpperCase(),
                 `${n(s.connectes)}/${n(s.configures)} pair(s) connecte(s)`,
                 `depuis ${s.depuis || '?'}`];
  if (s.etat !== 'sain') parts.push(s.raison || '?');
  const r = s.reprise;
  if (r) {
    if (r.relance) {
      parts.push(`relance auto ${r.relance.moment || '?'} (${r.relance.cause || '?'}), ` +
                 `${n(r.relances_heure)}/${n(r.relances_max)} sur l'heure`);
    }
    if (r.differee) parts.push('relance differee : mesure en cours');
    if (r.borne) parts.push(`BORNE ATTEINTE : ${n(r.relances_max)} relances sur l'heure, plus aucune`);
    if (r.reveil) {
      parts.push(`${r.reveil.genre === 'retabli' ? 'agent informe du retablissement' : 'agent reveille'} ` +
                 `${r.reveil.moment || '?'}${r.reveil.remis ? '' : ' (pas encore remis)'}`);
    }
  }
  return parts.join(' — ');
}

function probeSummary(p) {
  const sm = p.summary || {};
  const parts = (sm.fields || []).map((f) =>
    `${f.key} : ${f.value}` + (Number.isInteger(f.cut) ? ` … (coupe, ${f.cut} car.)` : ''));
  if (sm.hidden) parts.push(`… ${sm.hidden} champ(s) non montre(s)`);
  return parts.length ? parts.join(' · ') : 'description sans champ simple';
}

// LE COUT DES PROJETS (`costs` de `/api/state`, lu au deck de la fleet par `fleet_costs`). La page le
// LIT et le MONTRE : une ligne s'ouvre sur son detail, rien n'agit sur la fleet. Un cout qu'on n'a
// pas lu ne se dit JAMAIS « aucun projet » : une fleet qui calcule encore, eteinte, refusee, muette
// ou illisible a chacune sa phrase, comme `probesLabel`. Tout nom passe par `textContent` (`el`) :
// les releves viennent de fichiers qu'un agent peut ecrire.
//
// LE DETAIL OUVERT EST UN ETAT DE LA PAGE, PAS DU PANNEAU : `tick` reconstruit la page Statut (une
// signature qui change, l'age d'une probe), et un detail range dans le panneau se refermerait toutes
// les 10 s sous les yeux de celui qui le lit.
let costOpen = null;

function costsLabel(c) {
  switch (c && c.status) {
    case 'pending':     return 'couts PAS ENCORE CALCULES — la fleet fait sa premiere passe, rien n\'est encore compte';
    case 'off':         return 'couts INDISPONIBLES — la fleet est eteinte';
    case 'denied':      return 'couts INDISPONIBLES — acces refuse a la socket du deck';
    case 'deaf':        return 'couts INDISPONIBLES — le deck repond autre chose qu\'un agregat lisible';
    case 'unsupported': return 'couts INDISPONIBLES — ce runtime ne sert pas encore le cout des projets';
    case 'none':        return 'couts INDISPONIBLES — aucune fleet a lire';
    default:            return 'couts INDISPONIBLES — le deck n\'a pas repondu';
  }
}

function usd(x) {
  if (typeof x !== 'number' || !Number.isFinite(x)) return '—';
  if (x > 0 && x < 0.01) return '< 0.01 $';
  return x.toFixed(2) + ' $';
}

function costInstant(iso) {
  if (typeof iso !== 'string' || !iso) return 'heure inconnue';
  return iso.replace('T', ' ').replace(/\.[0-9]+/, '').replace(/(Z|\+00:00)$/, '') + ' UTC';
}

function costRemarks(p) {
  const r = [];
  if (p.error) r.push('jamais lu');
  else if (p.stale) r.push('passe precedente, du ' + costInstant(p.generated_at));
  if (p.uncosted_sessions) r.push(`${p.uncosted_sessions} session(s) sans cout, hors montants`);
  if (p.skipped) r.push(`${p.skipped} releve(s) ecarte(s)`);
  return r.join(' · ');
}

const COST_TOKENS = [['input', 'entree'], ['output', 'sortie'], ['cache_read', 'cache lu'],
                     ['cache_write', 'cache ecrit'], ['requests', 'requetes']];

// Les tokens : [entree, cache ecrit, cache lu, sortie] (`cost_project_view`), ou null s'ils sont
// inconnus. Lus en k, M, G : « 12,3 M tok (hors cache lu 0,4 M) ».
function tokSum(v) { return Array.isArray(v) && v.length === 4 ? v[0] + v[1] + v[2] + v[3] : null; }
function tokFmt(x) {
  if (typeof x !== 'number' || !Number.isFinite(x)) return '—';
  const f = (v, d) => v.toFixed(d).replace('.', ',');
  if (x >= 1e9) return f(x / 1e9, 2) + ' G';
  if (x >= 1e6) return f(x / 1e6, 1) + ' M';
  if (x >= 1e3) return f(x / 1e3, 0) + ' k';
  return String(x);
}
function tokCell(v) {
  const s = tokSum(v);
  if (s == null) return '—';
  return tokFmt(s) + ' tok (hors cache lu ' + tokFmt(s - v[2]) + ')';
}
function tokOf(m, k) {
  return m && Object.prototype.hasOwnProperty.call(m, k) ? m[k] : null;
}

function costDetail(p) {
  const d = el('div', 'costs-detail');
  const head = [`${p.sessions != null ? p.sessions : '?'} session(s)`];
  if (p.uncosted_sessions) head.push(`dont ${p.uncosted_sessions} sans cout (dans aucun montant)`);
  if (p.skipped) head.push(`${p.skipped} releve(s) ecarte(s)`);
  head.push('agrege le ' + costInstant(p.generated_at));
  d.appendChild(el('div', 'note', head.join(' · ')));
  const split = (title, sp, key, value, extra) => {
    d.appendChild(el('div', 'grp', title));
    const items = (sp && sp.items) || [];
    const rows = items.map(([k, v]) => [key(k), value(v, k)]);
    if (extra) rows.push(extra);
    if (!rows.length) { d.appendChild(el('div', 'note', 'aucun')); return; }
    const t = el('table', 'costs');
    for (const [k, v] of rows) {
      const tr = el('tr'); tr.appendChild(el('th', null, k)); tr.appendChild(el('td', null, v)); t.appendChild(tr);
    }
    d.appendChild(t);
    if (sp && sp.more) d.appendChild(el('div', 'note', `… ${sp.more} de plus, non montre(s)`));
  };
  const same = (k) => k;
  split('par humain (siege humain@machine)', p.by_human, same, usd);
  const withTok = (tok) => (v, k) => usd(v) + ' · ' + tokCell(tokOf(tok, k));
  split('par role', p.by_role, same, withTok(p.tok_by_role));
  split('par ticket', p.by_issue, (k) => '#' + k, withTok(p.tok_by_issue),
        p.unticketed_usd ? ['sans ticket', usd(p.unticketed_usd) + ' · ' + tokCell(p.unticketed_tokens)]
                         : null);
  split('par modele (tokens)', p.by_model, same, (counts) => COST_TOKENS
        .filter(([f]) => Number.isInteger((counts || {})[f]))
        .map(([f, label]) => `${label} ${counts[f].toLocaleString('fr-FR')}`).join(' · ') || '—');
  split('par jour (UTC)', p.by_day, same, usd);
  return d;
}

function costsSection(c) {
  const sec = el('div', 'costs-section');
  const fill = () => {
    sec.innerHTML = '';
    sec.appendChild(el('div', 'grp', 'cout des projets'));
    if (!c || c.status !== 'ready' || c.basis !== 'api_equivalent' || c.day_basis !== 'UTC') {
      sec.appendChild(el('div', 'note', '⚠ ' + costsLabel(c && c.status === 'ready' ? { status: 'deaf' } : c)));
      return;
    }
    sec.appendChild(el('div', 'note',
      `Montants en equivalent API (${c.currency}) : le cout des tokens au tarif public, pas une facture ` +
      `sous abonnement. Les jours sont des jours UTC. Agregat du ${costInstant(c.generated_at)}, ` +
      'recalcule par la fleet a sa cadence. Une ligne ouvre son detail.'));
    sec.appendChild(el('div', 'note',
      'Tokens : entree + cache ecrit + cache lu + sortie, sessions sans cout comprises. « 7 jours », ' +
      '« aujourd\'hui » et « par jour » restent en dollars seulement : les releves ne datent que les dollars.'));
    const projects = c.projects || [];
    if (!projects.length) { sec.appendChild(el('div', 'note', 'aucun projet')); return; }
    const t = el('table', 'costs');
    const hr = el('tr');
    for (const h of ['projet', 'total', 'tokens', '7 jours', 'aujourd\'hui', 'sessions', 'remarques']) hr.appendChild(el('th', null, h));
    t.appendChild(hr);
    for (const p of projects) {
      const open = costOpen === p.project;
      const tr = el('tr', 'cost-row');
      tr.dataset.project = p.project;
      tr.appendChild(el('td', null, (open ? '▾ ' : '▸ ') + p.project));
      for (const v of [usd(p.total_usd), tokFmt(tokSum(p.tokens)), usd(p.last_7d_usd), usd(p.today_usd)]) {
        tr.appendChild(el('td', 'num', v));
      }
      tr.appendChild(el('td', 'num', p.sessions != null ? String(p.sessions) : '?'));
      tr.appendChild(el('td', null, costRemarks(p)));
      // OUVRIR, C'EST MONTRER : la section se redessine sur place, la page ne se recharge pas.
      tr.onclick = () => { costOpen = open ? null : p.project; fill(); };
      t.appendChild(tr);
      if (open) {
        const dr = el('tr', 'cost-detail');
        const td = el('td');
        td.colSpan = 7;
        td.appendChild(costDetail(p));
        dr.appendChild(td);
        t.appendChild(dr);
      }
    }
    sec.appendChild(t);
  };
  fill();
  return sec;
}

function statusPanel(s) {
  const wrap = el('div');
  const t = el('table');
  const rows = [['hostname', s.hostname]];
  for (const h of s.humans) {
    rows.push([`humain ${h.human} (uid ${h.uid})`, fleetLabel(h)]);
    rows.push(['  acces claude', claudeLabel(h)]);
    rows.push(['  probes', probesLabel(h)]);
    if (h.probes_status === 'live') {
      for (const p of h.probes || []) {
        rows.push([`    probe ${p.name}`, probeLine(p)]);
        rows.push(['      syncthing', probeSyncthing(p)]);
        rows.push(['      description', probeSummary(p)]);
      }
    }
  }
  for (const [k, v] of rows) {
    const tr = el('tr'); tr.appendChild(el('th', null, k)); tr.appendChild(el('td', null, v)); t.appendChild(tr);
  }
  wrap.appendChild(t);
  wrap.appendChild(costsSection(s.costs));
  if (s.humans.some(h => h.claude === 'absent')) {
    const g = el('div', 'note');
    g.innerHTML = "Il te reste <b>un geste, et un seul</b>, que personne ne peut faire a ta place : " +
      "ouvre ta console, tape <b>CLAUDE_CONFIG_DIR=~/.claude-pods claude auth login</b>. " +
      "Tant qu'il n'est pas fait, ta fleet refuse de demarrer et <b>aucun agent ne peut naitre</b> — " +
      "ce n'est pas une panne, c'est ton identite chez le fournisseur, et elle t'appartient. " +
      "Un nouveau login peut ne pas atteindre les pods deja lances : il faut alors les relancer.";
    wrap.appendChild(g);
  }
  const n = el('div', 'note');
  n.innerHTML = "Cette page ne <b>pilote</b> rien : elle lit et elle montre. " +
    "La liste des agents, celle des probes et le cout des projets sont relus toutes les 10 s — un pod qui nait ou meurt, comme une " +
    "probe qui arrive ou se tait, apparait ou disparait ici sans rechargement.";
  wrap.appendChild(n);
  return wrap;
}

// L'ONGLET QUI DIT CE QU'IL N'EST PAS ENCORE. Une page vide sous un onglet nomme se lit comme une
// panne ; celle-ci enonce qu'elle est un emplacement, et ce qui viendra s'y poser. Le jour ou le
// premier pouvoir arrive, c'est ce texte qu'on remplace — pas un onglet qu'on ajoute.
function adminPanel() {
  const wrap = el('div');
  const n = el('div', 'note');
  n.innerHTML = "Cet onglet n'est visible que des <b>administrateurs de la forge</b> — " +
    "la forge repond <b>is_admin</b>, le deck le lit a ta connexion, et il n'existe " +
    "<b>aucune autre liste</b> a tenir a jour ici. Un second administrateur, c'est un compte " +
    "marque admin sur la forge : rien a poser sur le conteneur.<br><br>" +
    "Il est <b>vide, et c'est exact</b> : le chemin d'autorisation existe et il est teste, " +
    "aucun pouvoir ne s'y branche encore. Le premier prevu est l'<b>edition des cartes</b>. " +
    "Ce que la forge affirme ne franchit d'ailleurs pas tout : elle fait autorite sur les " +
    "<b>personnes</b>, pas sur la machine — installer, monter un volume, parler a docker " +
    "reste <b>ssh</b> et <b>root</b>.";
  wrap.appendChild(n);
  return wrap;
}

function depositPanel(s) {
  const wrap = el('div');
  const cfg = s.deposit || {};
  const max = cfg.max_bytes || 0;

  // LES PROJETS OUVERTS SORTENT DES PODS QU'ON A DEJA, comme les groupes de la barre laterale : un
  // projet est ouvert quand un de ses pods vit, et l'ouvrir lance son architecte. Une seconde liste,
  // calculee autrement, divergerait de ce que le rail affiche a gauche.
  const ouverts = [...new Set(
    (s.humans || []).flatMap(h => (h.pods || []).map(p => p.project).filter(Boolean))
  )].sort();

  const n = el('div', 'note');
  if (!ouverts.length) {
    n.innerHTML = "<b>Aucun projet ouvert.</b> Un dépôt vise le dépôt d'un projet dont la fleet " +
      "porte au moins un pod ; ouvre un projet, son architecte se lance, et il apparaîtra ici.";
    wrap.appendChild(n);
    return wrap;
  }
  n.innerHTML = "Les fichiers partent dans le dépôt du projet, <b>dans la ready room de sa face " +
    "workshop</b>, avec <b>toi comme auteur du commit</b> — <b>un commit par fichier</b>. " +
    "Le chemin exact est celui que la porte renvoie, et il s'affiche ici après le dépôt. " +
    "La poussée reste celle du compte système : ce conteneur n'a pas de jeton personnel. " +
    "C'est une <b>trace</b> de qui a déposé quoi, vérifiable dans l'historique.<br><br>" +
    "Taille maximale : <b>" + Math.floor(max / 1000000) + " Mo</b> par fichier. " +
    "Un fichier du même nom est <b>remplacé</b> : l'ancien reste dans l'historique du dépôt.<br><br>" +
    "Plusieurs fichiers d'un coup, ou <b>un dossier</b> : il garde sa forme sous la ready room " +
    "(<code>ready-room/&lt;dossier&gt;/…</code>). Ce qui est <b>caché</b> (<code>.git</code>, " +
    "<code>.env</code>…) est <b>laissé de côté</b>, et nommé. Un espace dans un nom devient " +
    "<code>_</code>.<br><br>" +
    "L'atelier du projet, là où l'architecte le voit, le reçoit <b>au passage suivant du " +
    "pilote</b> (toutes les 30 s environ, tant que la fleet tourne). Si l'architecte y modifie " +
    "un fichier du même nom, l'atelier <b>attend</b> plutôt que d'écraser son travail. " +
    "Un <code>CLAUDE.md</code> ou un <code>AGENTS.md</code> est déposé sous " +
    "<code>&lt;nom&gt;.safety</code> : sous son vrai nom, l'agent le chargerait comme consignes.";
  wrap.appendChild(n);

  const choix = document.createElement('select');
  choix.style.cssText = 'background:#111;color:var(--or);border:2px solid var(--or);padding:6px 10px;margin-right:12px';
  for (const proj of ouverts) {
    const o = document.createElement('option');
    o.value = proj; o.textContent = proj;
    choix.appendChild(o);
  }
  const pick = document.createElement('input');
  pick.type = 'file';
  pick.multiple = true;
  // UN DOSSIER EST UN SECOND SELECTEUR : un meme `<input>` choisit des fichiers OU un dossier.
  const pickDir = document.createElement('input');
  pickDir.type = 'file';
  pickDir.webkitdirectory = true;
  const go = el('button', 'tab', 'Deposer');
  go.style.cssText = 'width:auto;padding:8px 18px;border:2px solid var(--or);margin:14px 0';
  const out = el('div', 'note');
  out.style.display = 'none';
  out.style.whiteSpace = 'pre-wrap';
  const ligne = el('div');
  ligne.appendChild(choix); ligne.appendChild(pick);
  const ligneDir = el('div', null, 'ou un dossier : ');
  ligneDir.style.marginTop = '8px';
  ligneDir.appendChild(pickDir);
  wrap.appendChild(ligne); wrap.appendChild(ligneDir); wrap.appendChild(go); wrap.appendChild(out);

  const say = (txt, bad) => {
    out.style.display = '';
    out.style.borderLeftColor = bad ? '#c33' : 'var(--or)';
    out.textContent = txt;
  };
  // Le chemin DANS le dossier choisi (`dossier/sous/fichier`), ou le nom seul pour un fichier.
  const chemin = f => f.webkitRelativePath || f.name;

  go.onclick = async () => {
    const choisis = [...(pick.files || []), ...(pickDir.files || [])];
    if (!choisis.length) { say('choisis des fichiers ou un dossier', true); return; }
    // CE QUI EST CACHE NE PART PAS : un dossier de projet porte son `.git`, des milliers d'objets que
    // personne ne veut dans la ready room, et la porte les refuserait un par un. On les ecarte ici, et
    // on les nomme par leur racine cachee (`src/.git/` et son compte), pas fichier par fichier.
    // Le segment tel que la porte le jugera : bords rognes, blancs en `_`. Un ` .env` est un `.env`.
    const propre = s => s.trim().replace(/\s/g, '_');
    const caches = new Map();
    const sansCaches = choisis.filter(f => {
      const segs = chemin(f).split('/');
      const i = segs.findIndex(s => propre(s).startsWith('.'));
      if (i < 0) return true;
      const racine = segs.slice(0, i + 1).join('/') + (i < segs.length - 1 ? '/' : '');
      caches.set(racine, (caches.get(racine) || 0) + 1);
      return false;
    });
    const ecartes = [...caches].map(([r, n]) => '  ' + r + (n > 1 ? ' (' + n + ' fichiers)' : ''));
    // DEUX NOMS QUI DONNENT LE MEME CHEMIN S'ECRASERAIENT : `rapport 1.pdf` et `rapport_1.pdf`
    // deviennent tous deux `rapport_1.pdf`, et le second remplacerait le premier sans un mot. Le
    // premier part, les suivants sont refuses ici, nommes. Un fichier vide aussi : la porte le refuse.
    const vus = new Set(), refus = [];
    const lot = sansCaches.filter(f => {
      const cible = chemin(f).split('/').map(propre).join('/');
      if (f.size === 0) { refus.push('  ' + chemin(f) + ' — fichier vide'); return false; }
      if (vus.has(cible)) { refus.push('  ' + chemin(f) + ' — meme chemin qu\'un autre fichier de ce depot (' + cible + ')'); return false; }
      vus.add(cible);
      return true;
    });
    if (!lot.length) {
      say(['rien a deposer.', ...(refus.length ? ['refuse(s) :', ...refus] : []),
           ...(ecartes.length ? ['laisse de cote, cache :', ...ecartes] : [])].join('\n'), true);
      return;
    }
    if (lot.length > 50 && !confirm(lot.length + ' fichiers, donc ' + lot.length + ' commits. Deposer ?')) return;

    go.disabled = true;
    const faits = [];
    let repo = '';
    // UN PAR UN : chaque depot est un commit sur la meme branche, et deux envois paralleles se
    // disputeraient sa tete.
    for (const [i, f] of lot.entries()) {
      say('depot ' + (i + 1) + '/' + lot.length + ' : ' + chemin(f) + '…');
      if (max && f.size > max) { refus.push('  ' + chemin(f) + ' — depasse la borne du depot'); continue; }
      try {
        // LE FICHIER EST LE CORPS, TEL QUEL. `fetch` prend l'objet File : le navigateur le lit
        // depuis le disque en le transmettant, sans le charger en memoire, et le serveur l'ecrit au
        // fil de l'eau. Le chemin et le projet voyagent dans la ligne de requete.
        const url = '/deposit?project=' + encodeURIComponent(choix.value) +
                    '&name=' + encodeURIComponent(chemin(f));
        const rep = await fetch(url, {
          method: 'POST',
          headers: { 'Content-Type': 'application/octet-stream', 'X-Deck-Csrf': CSRF },
          body: f,
        });
        const j = await rep.json().catch(() => ({}));
        if (rep.ok && j.ok) {
          repo = j.repo;
          faits.push('  ' + j.path + ' (commit ' + String(j.sha).slice(0, 12) + ')');
        } else {
          refus.push('  ' + chemin(f) + ' — ' + (j.why || j.error || rep.status));
        }
      } catch (e) {
        refus.push('  ' + chemin(f) + ' — depot interrompu : ' + e);
      }
    }
    go.disabled = false;
    pick.value = ''; pickDir.value = '';

    const bilan = [];
    if (faits.length) bilan.push(faits.length + ' depose(s) sur la forge, ' + repo + ' :', ...faits);
    if (refus.length) bilan.push(refus.length + ' refuse(s) :', ...refus);
    if (ecartes.length) bilan.push('laisse de cote, cache :', ...ecartes);
    if (faits.length) bilan.push('l\'atelier suit la forge au passage du pilote');
    say(bilan.join('\n'), refus.length > 0);
  };
  return wrap;
}

// UNE LIGNE DE POD NE DIT QUE CE QUE LE RAIL NE DIT PAS DEJA. Le projet est le groupe, le nom brut
// du pod (`fleet-cyclops-issue-177-engineer`) le repete en moins lisible : il ne reste que le rôle, le
// ticket qu'il traite SUR LA MEME LIGNE (le rail defile deja), et sa phase en dessous QUAND elle sort
// du regime de croisiere (`monitoring`) — un pod qui demarre, qui s'eteint ou qui ne repond pas.
const STEADY_PHASE = 'monitoring';
function podEntry(p) {
  return { label: p.role,
           tag: Number.isInteger(p.issue) ? '#' + p.issue : null,
           meta: p.phase && p.phase !== STEADY_PHASE ? p.phase : null };
}

function build(s) {
  const rail = document.getElementById('rail');
  const tabs = [];
  rail.innerHTML = '';

  const add = (group, label, meta, tab, groupCls) => {
    if (group) rail.appendChild(el('div', groupCls || 'grp', group));
    const b = el('button', 'tab');
    b.dataset.key = tab.key;
    b.appendChild(document.createTextNode(label));
    if (tab.tag) b.appendChild(el('span', 'tag', tab.tag));
    if (meta) b.appendChild(el('span', 'meta', meta));
    b.onclick = () => show(tab);
    rail.appendChild(b);
    tabs.push(tab);
  };

  // SANS TITRE DE RUBRIQUE (capitaine, 2026-10-19) : Statut, Doc, Admin ouvrent le rail tels quels.
  // `latest`, pas `s` : l'age d'une probe bouge sans reconstruire le rail (voir `tick`), et un clic
  // sur Statut doit montrer la derniere sonde, pas celle du dernier `build`.
  add(null, 'Statut', null, { key: 'status', crumb: 'STATUT', render: () => statusPanel(latest || s) });
  // LA DOC DE CETTE VERSION, servie par CE serveur. Pas un lien vers le site en ligne : celui-la
  // decrit la derniere version publiee, celle-ci decrit le conteneur qu'on regarde. Meme origine, meme
  // porte — le cadre charge une route du deck, derriere la session deja verifiee.
  //
  // INCONDITIONNEL. Un `if (s.doc)` au motif qu'une image batie avant le stage `site` n'aurait rien
  // a servir ne garderait rien : cette image N'EXISTE PAS (les bancs se rebatissent entiers, et le
  // Dockerfile pose la doc au meme titre que le runtime) — et il CACHERAIT une image cassee au lieu
  // de la montrer. Doc absente = image ratee : l'onglet s'ouvre, la route rend 404, ca se voit.
  add(null, 'Doc', 'cette version', { key: 'doc', crumb: 'DOC', frame: '/doc/' });
  // BOITE DE DEPOT : un onglet pour tout le monde, parce que tout visiteur d'ici est de l'equipe
  // humans — la porte l'a deja etabli, et la porte d'en face le redemande a la forge. Elle se range
  // SOUS LA CONSOLE de l'humain de la session (capitaine, 2026-10-19) ; sans humain listé, ici, pour
  // ne jamais disparaitre.
  const deposit = () => add(null, 'Boite de depot', 'vers un projet ouvert',
      { key: 'deposit', crumb: 'BOITE DE DEPOT', render: () => depositPanel(s) });
  const who = (document.getElementById('who') || {}).textContent;
  const depositHuman = (s.humans.find((x) => x.human === who) || s.humans[0] || {}).human;
  if (depositHuman === undefined) deposit();
  // Cache l'ONGLET, pas le pouvoir : le serveur re-tranche sur la session a chaque cible. Retirer ce
  // `if` depuis la console du navigateur ne ferait apparaitre qu'un onglet — et 404 sur ce qu'il
  // ouvre. Un rail qui se dessine sur une reponse du serveur est un confort de lecture ; s'il etait
  // AUSSI la barriere, la barriere vivrait chez le visiteur.
  if (s.admin) {
    add(null, 'Admin', 'forge', { key: 'admin', crumb: 'ADMIN', render: () => adminPanel() });
  }

  for (const h of s.humans) {
    // MEME ORIGINE, CHEMIN RELATIF : plus de `http://HOST:port`. La cible n'est plus une adresse
    // qu'on pourrait taper ailleurs, c'est une route de CE serveur, derriere la session qu'il a
    // deja verifiee. C'est toute la these du lot en une ligne.
    // Le titre est le NOM de l'humain, en bande comme les projets : c'est sous lui que vivent sa
    // console et ses agents (capitaine, 2026-10-19 — plus de « humain » devant).
    add(h.human, 'Console', 'shell ' + h.human,
        { key: 'console-' + h.human, crumb: 'CONSOLE — ' + h.human,
          term: `/console/${encodeURIComponent(h.human)}/ws` },
        'grp agents');
    if (h.human === depositHuman) deposit();
    // LE DECK D'OBSERVATION EST MASQUE (capitaine, 2026-10-19) : son onglet ne se pose plus, son rendu
    // (`observationPanel`) et ses deux routes restent — le remettre est une ligne :
    //   add(null, 'Deck d\'observation', fleetLabel(h), { key: 'deck-' + h.human,
    //       crumb: 'DECK — ' + h.human, hint: fleetHint(h), render: () => observationPanel(h) });

    // Les agents, GROUPES PAR PROJET. Le rattachement est celui que le RUNTIME publie ; un pod
    // sans projet est fleet-level, il a son propre groupe au lieu d'etre range de force.
    //
    // FLEET EN TETE, ET SANS LE MOT « PROJET ». Le groupe fleet-level est FIXE — il existe a
    // chaque boot, avant tout projet, et il n'en est pas un. Le trier alphabetiquement le ferait
    // apparaitre au milieu des projets, a une place qui changerait avec eux ; l'appeler « projet
    // fleet » le rangerait dans une categorie a laquelle il n'appartient pas.
    //
    // LA SECTION DE LA FLEET PORTE AUSSI SON PROJET : starfleet, puis le siege de la fleet (l'arch du
    // projet LCARS), puis les pods de ce projet. Le RANG vient du runtime (`fleet_rank`) ; un pod sans
    // projet et sans rang ferme la marche, par `pod_id`.
    const FLEET = 'Fleet';
    const byProject = {};
    for (const p of h.pods) {
      const g = (p.fleet_rank !== null && p.fleet_rank !== undefined) ? FLEET : (p.project || FLEET);
      (byProject[g] ||= []).push(p);
    }
    const groups = Object.keys(byProject).filter((k) => k !== FLEET).sort();
    if (byProject[FLEET]) groups.unshift(FLEET);
    const rank = (p) => (p.fleet_rank === null || p.fleet_rank === undefined) ? 9 : p.fleet_rank;
    for (const proj of groups) {
      let first = true;
      for (const p of byProject[proj].sort((a, b) => rank(a) - rank(b) || a.pod_id.localeCompare(b.pod_id))) {
        const entry = podEntry(p);
        // Le nom du projet seul : la bande dit deja que c'est un groupe (capitaine, 2026-10-19).
        add(first ? proj : null,
            entry.label, entry.meta,
            { key: 'pod-' + p.pod_id, crumb: p.role.toUpperCase() + ' — ' + proj, tag: entry.tag,
              // `?arg=` reste : c'est `--url-arg` de ttyd, et `console-pod.sh` le valide encore
              // (forme, unicite, socket existante), et il ne suffit pas : la socket atteinte est
              // celle de CET humain — l'appelant est etabli AVANT que l'argument n'arrive (6-098).
              term: `/pod/${encodeURIComponent(h.human)}/ws?arg=${encodeURIComponent(p.pod_id)}` },
            'grp agents');
        first = false;
      }
    }

    // LES PROBES DE SA FLEET (D21) : un onglet par probe que la fleet liste, et seulement quand la
    // liste a ete LUE — une fleet eteinte ou illisible n'en montre aucune, sans dire « aucune ». Le
    // registre du runtime retire une probe muette depuis 150 s : elle quitte la liste, donc le rail.
    // L'onglet attache le tmux de l'agent de la probe, par le `ssh` du siege que lance le ttyd de CET
    // humain ; `?arg=` est le nom, que `console-probe.py` revalide contre la meme liste.
    if (h.fleet_status === 'live' && h.probes_status === 'live') {
      let firstProbe = true;
      for (const p of [...(h.probes || [])].sort((a, b) => a.name.localeCompare(b.name))) {
        add(firstProbe ? 'Probes' : null, p.name, 'agent de la probe',
            { key: 'probe-' + p.name, crumb: 'PROBE — ' + p.name,
              term: `/probe-term/${encodeURIComponent(h.human)}/ws?arg=${encodeURIComponent(p.name)}` },
            'grp agents');
        firstProbe = false;
      }
    }
  }

  dropPanes(new Set(tabs.map(t => t.key)));
  const keep = tabs.find(t => t.key === current) || tabs[0];
  show(keep);
}

// LES DEUX JAUGES DE L'EN-TETE : le quota de l'humain de cette session. Redessinees a chaque sonde,
// hors de la signature du rail — un pourcentage qui bouge ne reconstruit pas la barre laterale.
// Une fenetre absente n'a PAS de jauge — ni libelle, ni barre, ni tiret : le serveur ne laisse
// passer qu'un quota en cours (`pct`, et `elapsed` calcule sur l'horloge du runtime), et un quota
// sans echeance a venir n'est pas un quota (capitaine, 2026-11-12).
//
// AU SURVOL, LE DETAIL DE LA FENETRE (design du capitaine, 2026-11-25) : ecoule, restant, renouvellement,
// consomme, rythme et rythme soutenable, ratio d'avance ou de retard, projection. Tout se calcule ici,
// sur ce que le serveur envoie deja (`pct`, `resets_at`, `elapsed`) — aucun appel de plus. La fenetre
// hebdo est supposee durer 7 j, celle de 5 h, 5 h : l'hypothese du capitaine du 2026-11-12, la meme que
// `USAGE_SPANS` cote serveur.
const GAUGE_SPANS = { 'hebdo': 7 * 86400, '5h': 5 * 3600 };
function fmtDur(s) {
  s = Math.max(0, Math.round(s));
  const j = Math.floor(s / 86400), h = Math.floor((s %% 86400) / 3600), m = Math.floor((s %% 3600) / 60);
  if (j) return j + ' j ' + String(h).padStart(2, '0') + ' h';
  if (h) return h + ' h ' + String(m).padStart(2, '0');
  return m + ' min';
}
// L'heure seule si c'est aujourd'hui, precedee du jour sinon.
function fmtQuand(t, now) {
  const d = new Date(t * 1000);
  const hm = d.toLocaleTimeString('fr-FR', { hour: '2-digit', minute: '2-digit' });
  if (new Date(now * 1000).toDateString() === d.toDateString()) return hm;
  return d.toLocaleDateString('fr-FR', { weekday: 'short', day: '2-digit', month: '2-digit' }) + ' ' + hm;
}
function fr1(x) { return x.toFixed(1).replace('.', ','); }
// L'infobulle d'une jauge, ou null : sans duree connue ni echeance entiere, il n'y a rien a calculer.
// `part` est la part ecoulee de la fenetre, 0..1.
function gaugeTip(label, w, pct, part) {
  const span = GAUGE_SPANS[label];
  if (!span || !Number.isInteger(w.resets_at)) return null;
  const now = Date.now() / 1000;
  const reste = Math.max(0, w.resets_at - now), ecoule = part * span;
  const hebdo = label === 'hebdo', unite = hebdo ? 86400 : 3600, u = hebdo ? ' %%/j' : ' %%/h';
  const tip = el('span', 'tip');
  const ligne = (k, v, cls) => { tip.appendChild(el('span', 'k', k)); tip.appendChild(el('span', cls || '', v)); };
  tip.appendChild(el('span', 't', hebdo ? 'HEBDO — fenêtre de 7 j' : '5H — fenêtre de 5 h'));
  ligne('écoulé', fmtDur(ecoule) + '  (' + Math.round(part * 100) + ' %%)');
  ligne('restant', fmtDur(reste));
  ligne('renouvelé', fmtQuand(w.resets_at, now));
  ligne('consommé', pct + ' %%   reste ' + (100 - pct) + ' %%');
  // Sous 5 %% de la fenetre, le vendor ne donne qu'un pourcentage entier : rythme et ratio n'y veulent rien dire.
  if (part < 0.05) { ligne('estimation', 'trop tôt pour estimer'); return tip; }
  const rythme = pct / (ecoule / unite);
  const soutenable = reste > 0 ? (100 - pct) / (reste / unite) : 0;
  ligne('rythme', fr1(rythme) + u + '   soutenable ' + fr1(soutenable) + u);
  const ratio = pct / (part * 100), avance = pct > part * 100;
  ligne('ratio', ratio.toFixed(2).replace('.', ',') + ' → ' + (ratio >= 1
    ? Math.round((ratio - 1) * 100) + ' %% d’avance' : Math.round((1 - ratio) * 100) + ' %% de retard'), avance ? 'ko' : 'ok');
  if (pct === 0) { ligne('projection', '0 %% au renouvellement'); return tip; }
  const parSec = pct / ecoule, avantFin = (100 - pct) / parSec;
  // Au rythme exact, a la minute pres, c'est 100 %% au renouvellement — pas un epuisement « 0 min avant ».
  if (reste - avantFin >= 60) {
    ligne('projection', 'épuisé ' + fmtQuand(now + avantFin, now) + ', ' + fmtDur(reste - avantFin) + ' avant le renouvellement', 'ko');
  } else {
    ligne('projection', Math.round(pct + parSec * reste) + ' %% au renouvellement');
  }
  return tip;
}
// L'HISTORIQUE DE CONSOMMATION SOUS LE DETAIL (ticket #445) : les cases viennent du runtime
// (`/api/usage-history`), en $ du CLI (un equivalent API), la plus ancienne a gauche ; une case vide (aucun
// releve : le runtime etait arrete) n'a ni barre ni socle, une case relevee a son socle gris, et sa barre si
// elle a coute. La bulle hebdo porte les deux graphes — l'abonnement Ultra n'a pas de jauge 5 h (capitaine) —,
// la bulle 5 h celui des minutes.
//
// EN %% DU QUOTA HEBDO (ticket #460, capitaine) : le quota est un pourcentage entier — 1 %% de la semaine,
// c'est 1 h 40 de consommation —, des barres faites de sa difference seraient plates. Le runtime mesure k, les
// points du quota hebdo par $, sur les passages du quota d'un point au suivant : une case vaut usd × k %%. Les
// deux graphes, celui des 5 h compris, sont en %% du quota HEBDO : la fenetre de 5 h n'a pas d'etalonnage.
// Sans k (deux passages pas encore vus), les barres restent en $, et la bulle le dit.
const HIST_GRAPHS = {
  'hebdo': [['7 j · cases de 30 min', 'half_hour'], ['5 h · cases de 1 min', 'minute']],
  '5h': [['5 h · cases de 1 min', 'minute']],
};
const HIST_H = 36, SVG_NS = 'http://www.w3.org/2000/svg';
// UN PIC ISOLE N'ECRASE PAS L'ECHELLE (ticket #460) : une case de plus de HIST_PEAK fois la mediane des autres
// cases qui ont coute est hors echelle. L'echelle reste lineaire, a la plus haute case dans l'echelle, et seules
// les cases hors echelle sont coupees : pleine hauteur, en orange, entaillees pres du haut. Leur vraie valeur
// reste au survol et dans le « max » du pied. A 16, une case qui vaut la mediane garde au moins 34/16 px sur 36
// (5,9 %%) ; une compaction de quelques fois la mediane ne coupe rien.
const HIST_PEAK = 16;
function fmtUsd(x) { return x.toFixed(2).replace('.', ',') + ' $'; }
// Un pourcentage du quota hebdo : une case de 30 min en vaut quelques dixiemes, une minute quelques millièmes.
function fmtPct(x) { return x.toFixed(x < 0.1 ? 3 : 2).replace('.', ',') + ' %%'; }
function svgEl(t, attrs) {
  const e = document.createElementNS(SVG_NS, t);
  for (const k in attrs) e.setAttribute(k, attrs[k]);
  return e;
}
// L'echelle des barres de `vals` (les $ de chaque case, null pour une case vide) : la plus haute case, ou,
// quand un pic depasse HIST_PEAK fois la mediane des autres cases qui ont coute, la plus haute case dans
// l'echelle — le pic se coupe.
function histScale(vals) {
  const pos = vals.filter((v) => v > 0).sort((a, b) => a - b);
  const max = pos.length ? pos[pos.length - 1] : 0;
  if (pos.length < 2) return max;
  const others = pos.slice(0, -1), m = others.length;
  const med = m %% 2 ? others[(m - 1) / 2] : (others[m / 2 - 1] + others[m / 2]) / 2;
  const cap = HIST_PEAK * med;
  return max <= cap ? max : pos.filter((v) => v <= cap).pop();
}
// Un graphe : son titre et le total de la periode, les barres, puis la case la plus haute et le quota lu
// au debut et a la fin de la periode — le pourcentage reste, comme repere. `k` (points du quota hebdo par $)
// ou null : en %% avec, en $ sans. null sans anneau lisible.
function histGraph(titre, ring, win, k) {
  if (!ring || !Array.isArray(ring.usd) || !ring.usd.length) return null;
  const vals = ring.usd.map((v) => (typeof v === 'number' && isFinite(v) && v >= 0 ? v : null));
  const fmt = k ? ((v) => fmtPct(v * k)) : fmtUsd;
  const total = vals.reduce((a, v) => a + (v || 0), 0);
  const max = vals.reduce((a, v) => Math.max(a, v || 0), 0);
  const scale = histScale(vals);
  const n = vals.length;
  const now = Date.now() / 1000;
  const timed = Number.isInteger(ring.start) && Number.isInteger(ring.step);
  let bars = '', seen = '', cut = '';
  const hits = svgEl('g', { class: 'hits' });
  vals.forEach((v, i) => {
    if (v === null) return;
    seen += 'M' + i + ' ' + (HIST_H - 1) + 'h1v1h-1z';
    if (v > scale) {
      // Coupee : du bas jusqu'a 6 px du haut, une entaille de 2 px, puis le bout jusqu'en haut du graphe.
      cut += 'M' + i + ' ' + (HIST_H - 1) + 'v-' + (HIST_H - 7) + 'h1v' + (HIST_H - 7) + 'z'
        + 'M' + i + ' 4v-3h1v3z';
    } else if (v > 0 && scale > 0) {
      const h = Math.max(1, (v / scale) * (HIST_H - 2));
      bars += 'M' + i + ' ' + (HIST_H - 1) + 'v-' + h.toFixed(2) + 'h1v' + h.toFixed(2) + 'z';
    }
    // Le survol de la case : quand, et ce qu'elle vaut — en %% et en $ quand k est connu.
    const hit = svgEl('rect', { x: i, y: 0, width: 1, height: HIST_H });
    const title = svgEl('title', {});
    title.textContent = (timed ? fmtQuand(ring.start + i * ring.step, now) + ' · ' : '')
      + (k ? fmtPct(v * k) + ' · ' : '') + fmtUsd(v) + (v > scale ? ' (hors échelle)' : '');
    hit.appendChild(title);
    hits.appendChild(hit);
  });
  const graph = el('span', 'hist');
  const head = el('span', 'hh');
  head.appendChild(el('span', 'k', titre + (k ? ' · %% du quota hebdo' : '')));
  head.appendChild(el('span', 'hv', fmt(total)));
  graph.appendChild(head);
  const svg = svgEl('svg', { width: n, height: HIST_H, viewBox: '0 0 ' + n + ' ' + HIST_H, preserveAspectRatio: 'none' });
  svg.appendChild(svgEl('path', { class: 'seen', d: seen }));
  svg.appendChild(svgEl('path', { class: 'bars', d: bars }));
  if (cut) svg.appendChild(svgEl('path', { class: 'cut', d: cut }));
  svg.appendChild(hits);
  graph.appendChild(svg);
  const pcts = (Array.isArray(ring[win]) ? ring[win] : []).filter(Number.isInteger);
  let foot = 'max ' + fmt(max) + ' par case';
  if (cut) foot += ', hors échelle (échelle ' + fmt(scale) + ')';
  if (pcts.length) foot += '   quota ' + pcts[0] + ' %% → ' + pcts[pcts.length - 1] + ' %%';
  graph.appendChild(el('span', 'hf', foot));
  return graph;
}
// EN TOKENS PAR DEFAUT (ticket #494, capitaine) : les barres sont les tokens consommes par les pods de la fleet
// de ce siege, que le runtime lit dans leurs transcripts — la somme des quatre compteurs d'une case, entree +
// cache ecrit + cache lu + sortie. La lecture de cache en fait l'essentiel (97 %% mesure le 03/12) : la part
// qui n'en est pas monte en bleu du bas de chaque barre, a sa proportion, et le survol d'une case dit ses
// quatre compteurs. Une case sans tokens (aucun releve, ou relevee avant qu'ils ne soient comptes) est vide.
// Le dessin d'avant (en %% du quota hebdo, en $ sans k) reste celui de `histGraph` : le runtime dit lequel
// (`bars`, son reglage LCARS_USAGE_BARS) et la page n'a pas de bouton.
function fmtTok(x) {
  const f = (v, d) => v.toFixed(d).replace('.', ',');
  if (x >= 1e9) return f(x / 1e9, 2) + ' G';
  if (x >= 1e6) return f(x / 1e6, x >= 1e8 ? 0 : 1) + ' M';
  if (x >= 1e3) return f(x / 1e3, 0) + ' k';
  return String(Math.round(x));
}
// Les tokens d'une case, [entree, cache ecrit, cache lu, sortie], ou null pour une case vide.
function histTok(c) {
  return Array.isArray(c) && c.length === 4 && c.every((v) => Number.isInteger(v) && v >= 0) ? c : null;
}
// Un graphe en tokens : son titre et le total de la periode, les barres (l'echelle et les pics coupes de
// `histScale`), puis la case la plus haute, la part hors lecture de cache de la periode et le quota en repere.
// null sans tokens lisibles.
function histGraphTok(titre, ring, win) {
  if (!ring || !Array.isArray(ring.tokens) || !ring.tokens.length) return null;
  const cases = ring.tokens.map(histTok);
  if (!cases.some(Boolean)) return null;
  const vals = cases.map((c) => (c ? c[0] + c[1] + c[2] + c[3] : null));
  const total = vals.reduce((a, v) => a + (v || 0), 0);
  const hors = cases.reduce((a, c) => a + (c ? c[0] + c[1] + c[3] : 0), 0);
  const max = vals.reduce((a, v) => Math.max(a, v || 0), 0);
  const scale = histScale(vals);
  const n = vals.length;
  const now = Date.now() / 1000;
  const timed = Number.isInteger(ring.start) && Number.isInteger(ring.step);
  let bars = '', seen = '', cut = '', nc = '';
  const hits = svgEl('g', { class: 'hits' });
  vals.forEach((v, i) => {
    if (v === null) return;
    const c = cases[i];
    seen += 'M' + i + ' ' + (HIST_H - 1) + 'h1v1h-1z';
    let h = 0;
    if (v > scale) {
      cut += 'M' + i + ' ' + (HIST_H - 1) + 'v-' + (HIST_H - 7) + 'h1v' + (HIST_H - 7) + 'z'
        + 'M' + i + ' 4v-3h1v3z';
      h = HIST_H - 7;
    } else if (v > 0 && scale > 0) {
      h = Math.max(1, (v / scale) * (HIST_H - 2));
      bars += 'M' + i + ' ' + (HIST_H - 1) + 'v-' + h.toFixed(2) + 'h1v' + h.toFixed(2) + 'z';
    }
    // La part hors lecture de cache, a sa proportion de la barre : un pixel au moins quand elle existe.
    const autre = c[0] + c[1] + c[3];
    if (h > 0 && autre > 0) {
      const b = Math.min(h, Math.max(1, (autre / v) * h));
      nc += 'M' + i + ' ' + (HIST_H - 1) + 'v-' + b.toFixed(2) + 'h1v' + b.toFixed(2) + 'z';
    }
    const hit = svgEl('rect', { x: i, y: 0, width: 1, height: HIST_H });
    const title = svgEl('title', {});
    title.textContent = (timed ? fmtQuand(ring.start + i * ring.step, now) + ' · ' : '')
      + fmtTok(v) + ' tokens' + (v > scale ? ' (hors échelle)' : '')
      + '\nentrée ' + fmtTok(c[0]) + ' · cache écrit ' + fmtTok(c[1]) + ' · cache lu ' + fmtTok(c[2])
      + ' · sortie ' + fmtTok(c[3]);
    hit.appendChild(title);
    hits.appendChild(hit);
  });
  const graph = el('span', 'hist');
  const head = el('span', 'hh');
  head.appendChild(el('span', 'k', titre + ' · tokens'));
  head.appendChild(el('span', 'hv', fmtTok(total)));
  graph.appendChild(head);
  const svg = svgEl('svg', { width: n, height: HIST_H, viewBox: '0 0 ' + n + ' ' + HIST_H, preserveAspectRatio: 'none' });
  svg.appendChild(svgEl('path', { class: 'seen', d: seen }));
  svg.appendChild(svgEl('path', { class: 'bars', d: bars }));
  if (cut) svg.appendChild(svgEl('path', { class: 'cut', d: cut }));
  svg.appendChild(svgEl('path', { class: 'nc', d: nc }));
  svg.appendChild(hits);
  graph.appendChild(svg);
  const pcts = (Array.isArray(ring[win]) ? ring[win] : []).filter(Number.isInteger);
  let foot = 'max ' + fmtTok(max) + ' par case';
  if (cut) foot += ', hors échelle (échelle ' + fmtTok(scale) + ')';
  foot += '   hors lecture de cache ' + fmtTok(hors) + (total > 0 ? ' (' + fr1(hors / total * 100) + ' %%)' : '');
  if (pcts.length) foot += '   quota ' + pcts[0] + ' %% → ' + pcts[pcts.length - 1] + ' %%';
  graph.appendChild(el('span', 'hf', foot));
  return graph;
}
// Les graphes en tokens de la bulle `label`, ajoutes a `tip`, et leur nombre : 0 quand aucun anneau ne porte
// de tokens lisibles — la bulle se dessine alors comme avant.
function histTipTok(tip, label, hist, win) {
  let drawn = 0;
  for (const [titre, key] of HIST_GRAPHS[label] || []) {
    const g = histGraphTok(titre, hist[key], win);
    if (g) { tip.appendChild(g); drawn++; }
  }
  if (!drawn) return 0;
  tip.appendChild(el('span', 'hnote', 'barres en tokens : entrée + cache écrit + cache lu + sortie, lus dans les '
    + 'transcripts des pods ; en bleu, la part hors lecture de cache — le détail d’une case est dans sa bulle'));
  tip.appendChild(el('span', 'hnote', 'barres : pods de la fleet de ce siège seuls — une consommation hors fleet '
    + '(claude.ai, app, mobile, claude à la main) n’y est pas'));
  return drawn;
}
// Les graphes de la bulle `label`, ajoutes a `tip` ; rien sans historique (une fleet d'avant la route).
// En tokens quand le runtime le dit (`bars`), sinon le dessin d'avant, a l'identique.
function histTip(tip, label, hist) {
  if (!hist) return;
  if (hist.bars === 'tokens' && histTipTok(tip, label, hist, label === 'hebdo' ? 'seven_day' : 'five_hour')) return;
  const win = label === 'hebdo' ? 'seven_day' : 'five_hour';
  const k = typeof hist.k === 'number' && isFinite(hist.k) && hist.k > 0 ? hist.k : null;
  let drawn = 0;
  for (const [titre, key] of HIST_GRAPHS[label] || []) {
    const g = histGraph(titre, hist[key], win, k);
    if (g) { tip.appendChild(g); drawn++; }
  }
  if (!drawn) return;
  tip.appendChild(el('span', 'hnote', k
    ? 'barres en %% du quota hebdo : 1 %% ≈ ' + fmtUsd(1 / k) + ', étalonné sur ses passages de point'
    : 'barres en $ : en %% du quota hebdo dès qu’il aura passé deux points (étalonnage)'));
  tip.appendChild(el('span', 'hnote', 'barres : pods de la fleet de ce siège seuls — une consommation hors fleet '
    + '(claude.ai, app, mobile, claude à la main) n’y est pas et fausse l’étalonnage'));
}
function gauge(label, w, hist) {
  if (!w || !Number.isInteger(w.pct) || typeof w.elapsed !== 'number' || !isFinite(w.elapsed)) return null;
  const pct = Math.min(100, Math.max(0, w.pct));
  const elapsed = Math.min(1, Math.max(0, w.elapsed)) * 100;
  const g = el('span', 'gauge');
  g.appendChild(el('span', 'lbl', label));
  const bar = el('span', 'bar');
  const quota = el('span', 'quota');
  quota.style.width = pct + '%%';
  const time = el('span', 'time');
  time.style.width = elapsed.toFixed(2) + '%%';
  bar.appendChild(quota);
  bar.appendChild(time);
  g.appendChild(bar);
  g.appendChild(el('span', 'val', pct + ' %%'));
  // En avance sur le temps : plus de quota consomme que de fenetre ecoulee.
  if (pct > elapsed) g.classList.add('ahead');
  const tip = gaugeTip(label, w, pct, elapsed / 100);
  if (tip) { histTip(tip, label, hist); g.appendChild(tip); }
  g.dataset.label = label;
  return g;
}
function renderGauges(s) {
  const zone = document.getElementById('gauges');
  if (!zone) return;
  const who = (document.getElementById('who') || {}).textContent;
  const hs = s.humans || [];
  const h = hs.find((x) => x.human === who) || hs[0];
  const u = h && h.usage, hist = h && h.usage_history;
  // LA JAUGE SURVOLEE RESTE EN PLACE : le rafraichissement de 10 s remplace son contenu, pas elle. Un
  // noeud recree perd le `:hover`, et l'infobulle clignoterait sous la souris a chaque sonde.
  const neuves = [gauge('hebdo', u && u.seven_day, hist), gauge('5h', u && u.five_hour, hist)].filter(Boolean);
  const anciennes = Array.from(zone.children);
  if (anciennes.length === neuves.length && anciennes.every((a, i) => a.dataset.label === neuves[i].dataset.label)) {
    anciennes.forEach((a, i) => { a.className = neuves[i].className; a.replaceChildren(...neuves[i].childNodes); });
  } else {
    zone.innerHTML = '';
    for (const g of neuves) zone.appendChild(g);
  }
}

async function tick() {
  try {
    const r = await fetch('/api/state', { cache: 'no-store' });
    // UNE SESSION MORTE NE SE GARDE PAS A L'ECRAN. Sans ce test, un 401 tomberait dans le `catch`
    // avec le reste et la page continuerait d'afficher son dernier etat : un deck d'apparence
    // vivante pour quelqu'un qui n'est plus identifie. La porte tranche, pas le cadre — on
    // recharge et c'est le serveur qui dit ce qu'on a le droit de voir.
    if (!r.ok) { location.reload(); return; }
    const s = await r.json();
    // `claude` fait partie de la signature : le jour ou la personne finit son `/login`, la page
    // doit cesser de lui reclamer sans qu'elle ait a recharger — sinon elle croit que ca n'a pas
    // marche et le refait.
    // LES PROBES Y SONT AUSSI, SAUF LEUR AGE : une probe qui arrive ou part, un ordre, un resultat,
    // une liste qui devient illisible reconstruisent la page au tick ; l'age, qui bouge a chaque
    // sonde, ne reconstruit pas le rail — il redessine la seule page Statut, plus bas.
    const sig = JSON.stringify(s.humans.map(h => [h.human, h.fleet_status, h.claude, h.pods.map(p => [p.pod_id, p.role, p.phase, p.project, p.issue]),
                                                  h.probes_status, (h.probes || []).map(p => [p.name, p.pending, p.last, p.results, p.summary])]));
    // LE COUT DES PROJETS N'Y EST PAS : il ne touche pas au rail. Quand il change, seule la page
    // Statut se redessine — et le detail ouvert reste ouvert (`costOpen`).
    const csig = JSON.stringify(s.costs || null);
    const costsMoved = csig !== window.__csig;
    window.__csig = csig;
    latest = s;
    if (sig !== window.__sig) { window.__sig = sig; build(s); }
    else if (current === 'status' && (costsMoved || s.humans.some(h => (h.probes || []).length))) {
      // Un age fige mentirait : la page Statut se redessine, seule, quand elle montre des probes.
      panel.innerHTML = ''; panel.appendChild(statusPanel(s));
    }
    renderGauges(s);
  } catch (e) { /* la page survit a une sonde ratee : elle garde son dernier etat vrai */ }
}
tick(); setInterval(tick, 10000);
</script>
"""


class Deck(BaseHTTPRequestHandler):
    server_version = "lcars-deck"

    # ⚠ HTTP/1.1 IS A PREREQUISITE, NOT A MODERNISATION: `BaseHTTPRequestHandler` defaults to 1.0,
    # and a 1.0 responder CANNOT perform `101 Switching Protocols` — so the deck could not terminate
    # a WebSocket at all, and every terminal would need its own origin behind its own port.
    #
    # ⚠ SAFE ONLY BECAUSE EVERY RESPONSE PATH IS LENGTH-DELIMITED: 1.1 keeps the connection alive, so
    # a reply with neither `Content-Length` nor chunked encoding leaves the client waiting for an end
    # that never comes. Both paths here set it, and there is no `send_error` call. A THIRD PATH ADDED
    # LATER MUST SET IT TOO.
    protocol_version = "HTTP/1.1"

    # ⚠ `rbufsize = 0` EST UNE CONDITION DU RELAIS, PAS UN REGLAGE DE PERFORMANCE : le
    # `BufferedReader` par defaut peut tirer PLUS d'octets que la requete en lisant les en-tetes, et
    # ces octets resteraient dans un tampon que `_pump` — qui lit la socket brute — ne verra jamais.
    # Perdus silencieusement, et seulement quand le client parle en premier : la panne la plus
    # difficile a attribuer qui soit.
    #
    # LE PRIX EST ASSUME : un appel systeme par caractere d'en-tete, sur une poignee de requetes par
    # session humaine.
    rbufsize = 0

    def _send(self, code, body, ctype, cookie=None):
        raw = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(raw)

    def _redirect(self, where, cookie=None):
        self.send_response(302)
        self.send_header("Location", where)
        self.send_header("Cache-Control", "no-store")
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _callback_uri(self):
        """
        Where the forge sends the person back -- DERIVED FROM THE REQUEST, not from config.

        The same deck is reached as `127.0.0.1:20999` from the container's own host and as
        `<lan-addr>:20999` from anyone else's machine, and OAuth2 matches the redirect URI
        EXACTLY against the registered list. Echoing the Host we were actually asked on is the
        only value that can be right for both; the registration must carry every entrance in use.
        A private address that is missing is learned at arrival (`_auth_login`, LES ENTREES
        APPRISES); any other missing one is refused there, with the URI printed.
        """
        host = self.headers.get("Host") or f"127.0.0.1:{PORT}"
        return f"http://{host}/auth/callback"

    def _forge(self, cfg):
        """La forge telle que CE navigateur la joint (`browser_forge`) — les trois liens qui y menent."""
        return browser_forge(cfg.get("public_url"), self.headers.get("Host"))

    # ── the door ────────────────────────────────────────────────────────────────────────────────
    def _auth_login(self, cfg):
        st = secrets.token_urlsafe(24)
        redirect = self._callback_uri()
        # REFUSER ICI PLUTOT QUE DE LAISSER LA FORGE LE FAIRE APRES COUP. OAuth2 compare le
        # `redirect_uri` a une liste enregistree ; une entree absente donne une 400 de Gitea au titre
        # generique, qui ne nomme meme pas `redirect_uri` (mesure) — et elle tombe APRES
        # l'identification, sur une page qui n'est pas la notre. On a la liste, on tranche avant.
        # Absente de la config (fichier d'avant cette version) = on ne sait pas, donc on n'invente
        # aucun refus : la forge reste l'autorite.
        known = cfg.get("redirect_uris")
        if known and redirect not in known:
            # UNE ADRESSE PRIVEE S'APPREND ICI, A L'ARRIVEE (cf. LES ENTREES APPRISES) ; tout le
            # reste — un nom, une adresse publique, une autre ecriture de la loopback — garde le
            # refus, qui nomme le reglage.
            host = self.headers.get("Host") or ""
            if not entrance_learnable(host):
                self._send(409, page_unknown_entrance(redirect, known), "text/html; charset=utf-8")
                return
            appris, cause = learn_entrance(cfg["client_id"], host)
            if appris:
                cfg, why = oidc_config()
                if not cfg:
                    self._send(503, page_unconfigured(why), "text/html; charset=utf-8")
                    return
                # « known » : la forge la porte deja, quoi que dise l'etat relu. « learned » : le
                # service dit l'avoir ecrite — une config qui ne la porte pas contredit ce recit.
                if cause == "learned" and redirect not in (cfg.get("redirect_uris") or []):
                    appris, cause = False, "toujours_absente"
            if not appris:
                self._send(503, page_entrance_unlearned(redirect, cause),
                           "text/html; charset=utf-8")
                return
        now = time.time()
        with _lock:
            _sweep(now)
            _pending[st] = {"redirect": redirect, "exp": now + PENDING_TTL}
        q = urllib.parse.urlencode({
            "client_id": cfg["client_id"],
            "redirect_uri": redirect,
            "response_type": "code",
            # `groups` is the whole point: it carries the team membership that decides the gate.
            "scope": "openid profile email groups",
            "state": st,
        })
        self._redirect(f"{self._forge(cfg)}/login/oauth/authorize?{q}")

    def _auth_callback(self, cfg, query):
        args = urllib.parse.parse_qs(query)
        st = (args.get("state") or [""])[0]
        code = (args.get("code") or [""])[0]
        with _lock:
            pending = _pending.pop(st, None)
        # An unknown `state` is a callback we never started: a forged one, or one that outlived its
        # ten minutes. Refusing it is what stops a third party from planting their session here.
        if not pending or not code:
            self._send(400, page_login(self._forge(cfg)), "text/html; charset=utf-8")
            return
        try:
            tokens = _post_form(f"{cfg['internal_url'].rstrip('/')}/login/oauth/access_token", {
                "grant_type": "authorization_code",
                "client_id": cfg["client_id"],
                "client_secret": cfg["client_secret"],
                "redirect_uri": pending["redirect"],
                "code": code,
            })
            info = _get_json(
                f"{cfg['internal_url'].rstrip('/')}/login/oauth/userinfo", tokens["access_token"]
            )
        except (HTTPError, URLError, TimeoutError, socket.timeout, KeyError, ValueError) as e:
            self._send(502, page_unconfigured(f"echange OAuth2 refuse par la forge: {e}"),
                       "text/html; charset=utf-8")
            return

        login = info.get("preferred_username") or ""
        groups = info.get("groups") or []
        # LU ICI, ET NULLE PART AILLEURS : c'est le seul endroit du deck ou un jeton d'acces OAuth2
        # existe (l'autre jeton que le deck voit passer, le jeton personnel d'un depot par
        # `Authorization`, ne vit que le temps de sa requete et n'ouvre aucune session). Le lire
        # plus tard couterait un credential de service stocke sur le conteneur — exactement ce
        # que ce lot passe son temps a retirer. Lu AVANT la porte : admiral (le master/sysadmin) est
        # site-admin mais PAS dans lcars:humans — il entre par la porte ADMIN (is_admin), distincte
        # de la porte worker. Une fois entre, tout est transparent : sa console tourne sous lui (uid
        # 1000, sudo -> root ; le deck ne fait que relayer un shell), Guard B lui interdit de lancer
        # une fleet, et is_admin lui donne l'onglet admin.
        admin = forge_is_admin(cfg, tokens["access_token"])
        if not may_enter(groups, admin):
            self._send(403, page_denied(login, groups), "text/html; charset=utf-8")
            return

        sid = secrets.token_urlsafe(32)
        with _lock:
            # ⚠ LE JETON ANTI-REJEU NAIT AVEC LA SESSION, ET IL NE VOYAGE PAS DANS LE COOKIE.
            # `SameSite=Lax` empeche deja un POST venu d'un autre site d'emporter le cookie ; ce
            # jeton ferme ce que Lax laisse — une page de ce meme deck, ouverte ailleurs, et les
            # navigateurs qui n'appliquent pas Lax. Il est lu dans un en-tete, que seule une
            # requete ecrite par cette page peut poser.
            _sessions[sid] = {"login": login, "groups": groups, "admin": admin,
                              "csrf": secrets.token_urlsafe(32),
                              "exp": time.time() + SESSION_TTL}
        # No `Secure`: the deck serves plain HTTP on a LAN port by design (there is no TLS to opt
        # into here). `HttpOnly` + `SameSite=Lax` still hold -- they cost nothing and remove the
        # two ways a page in another tab could reach this cookie.
        self._redirect("/", f"{SESSION_COOKIE}={sid}; HttpOnly; SameSite=Lax; Path=/; Max-Age={SESSION_TTL}")

    def _auth_logout(self, cfg):
        """
        SE DECONNECTER DOIT DECONNECTER — LES DEUX SESSIONS.

        Fermer NOTRE session seule laisse celle de la forge — et comme l'application est deja
        autorisee, le `/auth/login` suivant traverse sans une seule question et remet la personne
        dedans. Vu du dehors ce n'est pas une deconnexion, c'est un aller-retour avec des etapes en
        plus. Et sans lien vers la forge sur la page de login, on ne pourrait meme pas aller s'y
        deconnecter sans connaitre son URL.

        Gitea n'expose PAS d'`end_session_endpoint` (verifie dans sa decouverte OIDC), donc pas de
        deconnexion RP-initiee standard. Mais `GET /user/logout` marche comme un simple lien et tue
        bien la session — mesure : `/user/settings` passe de 200 a 303 apres l'appel. Il ignore
        `redirect_to`, donc la personne atterrit sur l'accueil de la forge : c'est le comportement de
        la forge, pas le notre, et ca la laisse a un endroit ou elle voit qu'elle est deconnectee.

        Ce qu'on ne peut pas promettre : que la deconnexion cote forge ait REUSSI. C'est le
        navigateur qui la fait, pas nous. Notre session, elle, est morte avant la redirection.
        """
        sess = session_of(self.headers.get("Cookie"))
        if sess:
            with _lock:
                _sessions.pop(sess["sid"], None)
        where = f"{self._forge(cfg)}/user/logout" if cfg else "/"
        self._redirect(where, f"{SESSION_COOKIE}=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0")

    # ─── LE DEPOT, LA SEULE ROUTE QUI ECRIT SUR LE DISQUE ───────────────────────────────────────
    #
    # ⚠ ELLE N'ECRIT QUE DANS LA ZONE DE TRANSIT. Le deck pose le fichier sur le disque, en donne le
    # chemin a la porte qui detient le jeton, et le retire ensuite. Ce process reste sans jeton,
    # sans groupe `fleet`, et sans rien a ecrire ailleurs.
    #
    # ⚠ LE CORPS EST LE FICHIER, BRUT. Le nom et le projet voyagent dans la ligne de requete : un
    # corps JSON aurait impose du base64, donc un tiers de plus sur le fil et trois copies en
    # memoire. A 50 Mo, c'est la difference entre un depot et un incident.
    #
    # ⚠ `Content-Length` SUR CHAQUE SORTIE, y compris les refus : la classe est en HTTP/1.1, une
    # reponse sans longueur laisserait le navigateur attendre une fin qui ne vient pas.
    def _deposit_identity(self, refuse):
        """
        Qui depose : le login, ou `None` une fois le refus envoye. SEULE CETTE ETAPE DIFFERE entre
        le navigateur et le jeton ; tout ce qui suit dans `do_POST` est commun.

        ⚠ UNE SESSION VIVANTE DECIDE SEULE. Si le cookie designe une session, c'est le chemin du
        navigateur, CSRF compris, et un `Authorization` a cote n'y change rien : sinon un
        `Authorization` quelconque pose sur une requete sans jeton de page servirait a
        contourner la garde anti-rejeu. Le jeton n'est lu que sans session.
        """
        sess = session_of(self.headers.get("Cookie"))
        if sess:
            # ⚠ UNE SESSION SANS JETON NE VAUT PAS UN JETON VIDE. `compare_digest("", "")` rend
            # VRAI : une session nee avant ce champ — ou fabriquee par un test qui l'ignore — aurait
            # accepte une requete sans en-tete du tout. L'absence de reponse est un refus, ici comme
            # ailleurs. La comparaison, elle, est a temps constant : elle porte sur un secret de
            # session.
            attendu = sess.get("csrf") or ""
            if not attendu or not secrets.compare_digest(self.headers.get("X-Deck-Csrf", ""),
                                                         attendu):
                refuse(403, "jeton de page invalide — recharge la page")
                return None
            return sess["login"]

        return self._token_identity(refuse, deposit_may_call, DEPOSIT_TOKEN_DOOR)

    def _bearer(self):
        """Le jeton de `Authorization` (`token <jeton>` ou `Bearer <jeton>`), ou `None`."""
        scheme, _, token = (self.headers.get("Authorization") or "").strip().partition(" ")
        token = token.strip()
        return token if scheme.lower() in ("token", "bearer") and token else None

    def _token_identity(self, refuse, admit, door):
        """
        Qui porte le jeton de `Authorization`, selon la forge : le login, ou `None` une fois le
        refus envoye par `refuse(code, phrase, cause)`.

        LE CODE DE #130, ECRIT UNE FOIS, pour les deux routes qui acceptent un jeton : le depot et
        l'appel d'une probe. Les refus sont les memes (401, 403, 502, 503) ; seuls changent la
        regle d'admission `admit(login, groups, admin)` et les phrases de `door`, parce que l'une
        dit « rien n'est depose » et l'autre « la probe n'est pas inscrite ».
        """
        token = self._bearer()
        if not token:
            if not self.headers.get("Authorization"):
                refuse(401, door["no_token"], "no_token")
            else:
                refuse(401, door["bad_header"], "bad_header")
            return None
        # A partir d'ici le corps n'est pas lu tant que la forge n'a pas repondu ; un refus le
        # laisse sur la connexion, qui ne peut donc pas resservir.
        cfg, why = oidc_config()
        if not cfg:
            print(f"[lcars-deck] {door['log']} impossible : {why}", file=sys.stderr, flush=True)
            self.close_connection = True
            refuse(503, door["no_forge"], "no_forge")
            return None
        try:
            login, groups, admin = forge_identity(cfg, token)
        except HTTPError as e:
            # 401 : la forge ne reconnait pas le jeton. 403 : elle le reconnait, mais sa portee ne
            # lui laisse pas lire l'utilisateur ou ses equipes — la porte ne se decide pas sans, et
            # elle ne se relache pas. Le reste (5xx…) est une forge qui n'a pas su repondre.
            print(f"[lcars-deck] {door['log']} : la forge rend HTTP {e.code}",
                  file=sys.stderr, flush=True)
            self.close_connection = True
            if e.code == 401:
                refuse(401, door["token_refused"], "token_refused")
            elif e.code == 403:
                refuse(403, door["token_scope"], "token_scope")
            else:
                refuse(502, door["forge_unreachable"], "forge_unreachable")
            return None
        except (URLError, TimeoutError, socket.timeout, OSError) as e:
            print(f"[lcars-deck] {door['log']} : forge injoignable ({type(e).__name__})",
                  file=sys.stderr, flush=True)
            self.close_connection = True
            refuse(502, door["forge_unreachable"], "forge_unreachable")
            return None
        except (ValueError, AttributeError, TypeError) as e:
            print(f"[lcars-deck] {door['log']} : reponse de la forge illisible ({e})",
                  file=sys.stderr, flush=True)
            self.close_connection = True
            refuse(502, door["forge_garbled"], "forge_garbled")
            return None
        if not admit(login, groups, admin):
            print(f"[lcars-deck] {door['log']} de {login} REFUSE : {door['outside']}",
                  file=sys.stderr, flush=True)
            self.close_connection = True
            refuse(403, door["not_admitted"] % {"login": login, "team": HUMANS_TEAM},
                   "not_admitted")
            return None
        return login

    # ─── L'APPEL D'UNE PROBE ─────────────────────────────────────────────────────────────────────
    #
    # `POST /probe`, `Authorization: token <jeton>`, un corps JSON :
    #   {"name": <[a-z0-9-]{1,32}>, "fleet": <login de l'humain>, "description": {...},
    #    "results": [{"id": ..., "ok": true|false, "sortie": "..."}]}
    # Rend `200 {"ok": true, "orders": [{"id", "verb", "args"}]}` — vide au bout de PROBE_WAIT_S —,
    # ou `{"ok": false, "cause": <jeton>, "why": <phrase>}` (PROBE_CAUSES).
    #
    # ⚠ RIEN N'EST GARDE ICI, PAS MEME LE TEMPS DE L'APPEL : ni session, ni liste, ni journal de
    # l'appel. La liste est celle du runtime de la fleet ; une fleet eteinte refuse, et la probe
    # reessaie a l'appel suivant. Le jeton ne quitte pas la pile de cette requete : il part a la
    # forge, jamais au runtime.
    #
    # Sans `Authorization`, un corps `{"name", "code"}` est l'ECHANGE d'un code d'enregistrement
    # (`probe_enroll`) : `200 {"ok": true, "name", "fleet", "token"}`, ou un refus nomme.
    def _probe_call(self):
        def refuse(code, why, cause=None):
            self._send(code, json.dumps({"ok": False, "cause": cause, "why": why}),
                       "application/json; charset=utf-8")

        def refuse_cause(code, cause):
            self._send(code, json.dumps(probe_refusal(cause)), "application/json; charset=utf-8")

        # Sans jeton, un corps qui porte un code est un ECHANGE ; tout autre reste l'appel sans
        # jeton d'avant, que `_token_identity` refuse `no_token`.
        if not self.headers.get("Authorization"):
            req = self._probe_code_body()
            if req is not None:
                self._probe_enroll(req)
                return
        login = self._token_identity(refuse, probe_may_call, PROBE_TOKEN_DOOR)
        if not login:
            return
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self.close_connection = True
            refuse_cause(411, "length_required")
            return
        if length <= 0:
            refuse_cause(400, "bad_request")
            return
        if length > PROBE_BODY_MAX:
            # On ne draine pas un corps qu'on refuse : la connexion ne peut pas resservir.
            self.close_connection = True
            refuse_cause(413, "too_big")
            return
        raw = self.rfile.read(length)
        try:
            req = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            req = None
        call, code, cause = probe_call_of(req, self._bearer())
        if cause:
            refuse_cause(code, cause)
            return
        fleet = req["fleet"]
        try:
            served = [h["human"] for h in humans()]
        except (OSError, subprocess.SubprocessError) as exc:
            # ⚠ UNE PANNE DE LA LISTE N'EST PAS « HUMAIN NON SERVI » : la probe d'un humain bien
            # servi ne doit pas lire qu'elle s'est trompee de fleet parce qu'un script a echoue.
            print(f"[lcars-deck] probe {call['name']} : liste des humains illisible ({exc})",
                  file=sys.stderr, flush=True)
            refuse_cause(503, "humans_unreadable")
            return
        if fleet not in served:
            print(f"[lcars-deck] probe {call['name']} de {login} REFUSE : fleet inconnue",
                  file=sys.stderr, flush=True)
            refuse_cause(422, "unknown_fleet")
            return
        code, body = probe_relay(fleet, dict(call, wait_ms=int(PROBE_WAIT_S * 1000)), PROBE_WAIT_S)
        if not body.get("ok"):
            print(f"[lcars-deck] probe {call['name']} -> fleet {fleet} REFUSE : {body['cause']}",
                  file=sys.stderr, flush=True)
        self._send(code, json.dumps(body), "application/json; charset=utf-8")

    def _probe_code_body(self):
        """
        Le corps d'un appel sans jeton, s'il porte un code (`{"name", "code"}`) : l'objet, ou `None`.

        `None` ne rend rien : l'appelant refuse alors `no_token`, comme avant l'echange. Un corps
        absent, illisible ou trop gros pour un echange n'est pas lu au-dela de sa borne.
        """
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return None
        if length <= 0:
            return None
        if length > PROBE_ENROLL_BODY_MAX:
            self.close_connection = True
            return None
        try:
            req = json.loads(self.rfile.read(length).decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return None
        return req if isinstance(req, dict) and "code" in req else None

    def _probe_enroll(self, req):
        """
        L'echange d'un code (`probe_enroll`). Le code et le jeton ne sont dans aucune ligne du
        journal : le nom de la probe et la fleet suffisent a suivre ce qui s'est passe.
        """
        def send(code, body):
            self._send(code, json.dumps(body), "application/json; charset=utf-8")

        name, code = req.get("name"), req.get("code")
        if not isinstance(name, str) or not PROBE_NAME_RX.fullmatch(name):
            send(400, probe_refusal("bad_name"))
            return
        if not isinstance(code, str) or not PROBE_CODE_RX.fullmatch(code):
            send(400, probe_refusal("bad_code"))
            return
        try:
            served = [h["human"] for h in humans()]
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"[lcars-deck] enregistrement de la probe {name} : liste des humains illisible "
                  f"({exc})", file=sys.stderr, flush=True)
            send(503, probe_refusal("humans_unreadable"))
            return
        http_code, body, fleet = probe_enroll(served, code, name)
        if body.get("ok"):
            print(f"[lcars-deck] probe {name} enregistree par code dans la fleet {fleet}",
                  file=sys.stderr, flush=True)
        else:
            print(f"[lcars-deck] enregistrement de la probe {name} REFUSE : {body['cause']}",
                  file=sys.stderr, flush=True)
        send(http_code, body)

    def do_POST(self):
        path, _, query = self.path.partition("?")
        if path == "/probe":
            self._probe_call()
            return
        if path != "/deposit":
            self._send(404, "not found\n", "text/plain; charset=utf-8")
            return

        def refuse(code, why, cause=None):
            self._send(code, json.dumps({"ok": False, "why": why}),
                       "application/json; charset=utf-8")

        login = self._deposit_identity(refuse)
        if not login:
            return

        params = urllib.parse.parse_qs(query)
        projet = (params.get("project") or [""])[0].strip()
        # LE NOM EST UN CHEMIN RELATIF : la page envoie celui d'un fichier DANS le dossier choisi
        # (`webkitRelativePath`). Le deck n'en juge pas les segments — la porte le fait, et rend le
        # chemin final ; il ne fait que l'ecrire dans le sens de la forge.
        name = (params.get("name") or [""])[0].replace("\\", "/").strip().strip("/")
        if not projet or not name:
            refuse(400, "projet ou nom de fichier manquant")
            return
        # Le projet est un champ du fil, comme le nom : un `%0A` decode y ecrirait la ligne suivante.
        # Il n'a qu'une forme possible, celle d'un slug — la meme que la porte exige.
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", projet):
            refuse(400, DEPOSIT_CAUSES["bad_project"])
            return
        # ⚠ SAUF LES FINS DE LIGNE : le nom est le dernier champ d'une ligne du fil, et un `%0A`
        # decode y ecrirait la ligne suivante — celle qui designe le fichier a commiter.
        if any(ord(c) < 32 or ord(c) == 127 for c in name):
            refuse(400, DEPOSIT_CAUSES["bad_name"])
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            refuse(400, "requete illisible")
            return
        if length <= 0:
            refuse(400, "fichier vide ou sans nom")
            return
        if length > DEPOSIT_MAX_BYTES:
            # On ne draine pas un corps qu'on refuse : la connexion ne peut pas resservir.
            self.close_connection = True
            refuse(413, "fichier trop gros pour la boite de depot")
            return

        try:
            spool, taille, digest = spool_write(self.rfile, length)
        except ValueError:
            self.close_connection = True
            refuse(413, "fichier trop gros pour la boite de depot")
            return
        except OSError as exc:
            print(f"[lcars-deck] transit impossible ({DEPOSIT_SPOOL}) : {exc}",
                  file=sys.stderr, flush=True)
            refuse(503, "ce conteneur n'a pas de zone de transit ecrivable")
            return

        try:
            if taille == 0:
                refuse(400, "fichier vide ou sans nom")
                return
            ok, detail = deposit(login, projet, name, spool, taille, digest)
        finally:
            spool_remove(spool)

        if ok:
            self._send(200, json.dumps({"ok": True, "sha": detail["sha"], "repo": detail["repo"],
                                        "path": detail["path"], "sha256": detail["sha256"]}),
                       "application/json; charset=utf-8")
            return
        # La cause est un jeton ; la phrase vit dans `DEPOSIT_CAUSES`, ici, parce que c'est cette
        # page que l'operateur regarde. Ce qui n'y est pas se montre tel quel.
        code = 502 if detail in ("porte_fermee", "porte_muette", "forge_unreachable") else 422
        refuse(code, DEPOSIT_CAUSES.get(detail, f"refus de la porte de depot : {detail}"))

    def do_GET(self):
        path, _, query = self.path.partition("?")

        # `/health` answers BEFORE the door: it reports that this process is up, which is true
        # whether or not anyone is logged in, and the container's healthcheck has no session.
        if path == "/health":
            self._send(200, "ok\n", "text/plain; charset=utf-8")
            return

        # Le favicon AUSSI avant la porte : le navigateur le demande sur chaque page, login comprise,
        # et il n'a rien de sensible — c'est la marque. Source unique dans l'image (DECK_FAVICON),
        # jamais recopiee ici. Deux noms figes, aucune traversee de chemin depuis l'URL.
        if path in ("/favicon.svg", "/favicon.ico"):
            fav, ctype = (("favicon.svg", "image/svg+xml") if path.endswith(".svg")
                          else ("favicon.ico", "image/x-icon"))
            try:
                with open(os.path.join(DECK_FAVICON, fav), "rb") as fh:
                    raw = fh.read()
            except OSError:
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)
            return

        cfg, why = oidc_config()
        if not cfg:
            self._send(503, page_unconfigured(why), "text/html; charset=utf-8")
            return

        if path == "/auth/login":
            self._auth_login(cfg)
            return
        if path == "/auth/callback":
            self._auth_callback(cfg, query)
            return
        if path == "/auth/logout":
            self._auth_logout(cfg)
            return

        sess = session_of(self.headers.get("Cookie"))
        if not sess:
            if path == "/api/state":
                self._send(401, json.dumps({"error": "unauthenticated"}),
                           "application/json; charset=utf-8")
            else:
                self._send(200, page_login(self._forge(cfg)), "text/html; charset=utf-8")
            return

        # Enrolled on the forge, no system user here. TWO STATES, AND THEY MUST NOT BE SAID ALIKE:
        # either the converger has not got to it yet (wait), or the converger REFUSED this login
        # and always will (act). Collapsing them into "it converges on its own" is a lie to the
        # second person, and it is the kind of lie nobody ever comes back to check.
        # ⚠ « JE N'AI PAS PU LIRE LA LISTE » N'EST PAS « TU N'AS PAS DE SIEGE ». Les deux etats
        # ci-dessous accusent le convergeur — l'un dit « pas encore », l'autre « jamais ». Les
        # servir sur une panne de lecture ferait accuser le convergeur d'un tort qui n'est pas le
        # sien, a quelqu'un qui n'a rien a corriger. Un refus qui nomme le mauvais coupable coute
        # plus cher qu'un refus qui dit « je ne sais pas ».
        try:
            people = humans()
        except (OSError, ValueError, subprocess.SubprocessError) as e:
            print(f"[lcars-deck] liste des humains ILLISIBLE : {e}", file=sys.stderr, flush=True)
            if path == "/api/state":
                self._send(503, json.dumps({"error": "humans_unreadable"}),
                           "application/json; charset=utf-8")
            else:
                self._send(503, page_unconfigured(
                    "la liste des humains de ce conteneur est illisible (console-humans.sh) — "
                    "ce n'est PAS un refus te concernant, et rien ne se debloquera en rechargeant"
                ), "text/html; charset=utf-8")
            return

        # ⚠ `and not admin`, MEME TERME QU'A LA PORTE D'ENTREE : un site-admin peut n'avoir aucun
        # compte local — GUARD A ne converge jamais le siege — et son absence est alors NORMALE. Les
        # deux pages ci-dessous accusent le convergeur, elles ne sont justes que pour qui l'attend.
        if not any(h["human"] == sess["login"] for h in people) and not sess.get("admin"):
            refused = refusal_for(sess["login"])
            if refused is not None:
                if path == "/api/state":
                    self._send(422, json.dumps({"error": "login_refused", "login": sess["login"],
                                                "reason": refused}),
                               "application/json; charset=utf-8")
                else:
                    self._send(200, page_refused(sess["login"], refused), "text/html; charset=utf-8")
            elif path == "/api/state":
                self._send(409, json.dumps({"error": "no_local_block", "login": sess["login"]}),
                           "application/json; charset=utf-8")
            else:
                self._send(200, page_no_block(sess["login"]), "text/html; charset=utf-8")
            return

        # LE RELAIS EST DERRIERE LA PORTE, ET SON ORDRE DANS CETTE FONCTION EST LE CONTRAT. Tout ce
        # qui precede a deja etabli trois choses : une session Gitea valide, l'appartenance a
        # `lcars:humans`, et un bloc local converge. Une cible atteinte ici l'est donc par quelqu'un
        # que la forge a nomme — c'est la « seule auth » : on ne redemande rien parce qu'on ne peut
        # plus arriver par ailleurs.
        # Le statique vit DERRIERE la porte, comme la page qui le charge : il n'a aucun usage pour
        # qui n'est pas identifie, et le navigateur porte deja le cookie en le demandant.
        # LA DOC — derriere la porte, meme origine, chemin relatif. Le site est bati avec
        # ⚠ LE CHEMIN EST RESOLU PUIS VERIFIE CONTRE SA RACINE : un `..` sortirait ici du cote d'un
        # prefixe qui porte les jetons du conteneur. `realpath` + prefixe, sinon 404.
        if path == "/doc" or path.startswith("/doc/"):
            rel = path[len("/doc"):].lstrip("/") or "index.html"
            if rel.endswith("/"):
                rel += "index.html"
            full = os.path.realpath(os.path.join(DECK_DOC, rel))
            root = os.path.realpath(DECK_DOC)
            if not (full == root or full.startswith(root + os.sep)):
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            if os.path.isdir(full):
                full = os.path.join(full, "index.html")
            ctype = DOC_TYPES.get(os.path.splitext(full)[1].lower())
            if not ctype:
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            try:
                with open(full, "rb") as fh:
                    raw = fh.read()
            except OSError:
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)
            return

        if path.startswith("/static/"):
            name = path[len("/static/"):]
            ctype = STATIC_FILES.get(name)
            if not ctype:
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            try:
                with open(os.path.join(DECK_STATIC, name), "rb") as fh:
                    raw = fh.read()
            except OSError as e:
                # LE MOTIF EST POUR L'OPERATEUR : un client de terminal absent donne une page qui
                # s'ouvre sur un cadre noir, et rien a l'ecran ne dit que c'est le BUILD qui a rate.
                print(f"[lcars-deck] statique absent : {name} ({e})", file=sys.stderr, flush=True)
                self._send(503, "client de terminal absent de l'image\n",
                           "text/plain; charset=utf-8")
                return
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)
            return

        target = parse_target(path)
        if target:
            # ⚠ LA QUERY EST RECOLLEE ICI, ET SON ABSENCE EST UNE PANNE MUETTE. `do_GET` a coupe sur
            # `?` des la premiere ligne — donc sans ce recollage, `/pod/<login>/ws?arg=<pod_id>`
            # arriverait a ttyd sans son argument. `--url-arg` est precisement ce qui laisse le client
            # nommer le pod : l'onglet s'ouvrirait sur un terminal sans cible, sans erreur.
            # Elle ne participe PAS a l'autorisation : `authorize` ne regarde que la nature et le
            # login, jamais ce que le client a mis apres le `?`.
            if query:
                target = (target[0], target[1], target[2] + "?" + query)
            if not authorize(sess, target):
                # 404, PAS 403, ET C'EST DELIBERE : repondre « interdit » sur la console d'autrui
                # confirme qu'elle existe et qui est connecte. Un humain n'a aucun usage de cette
                # information, et l'operateur a le motif dans le log ci-dessous.
                print(f"[lcars-deck] refus : {sess['login']} -> {path}", file=sys.stderr, flush=True)
                self._send(404, "not found\n", "text/plain; charset=utf-8")
                return
            self._relay(sess, target)
            return

        if path == "/api/state":
            self._send(200,
                       json.dumps(state(only=sess["login"], admin=sess.get("admin"),
                                        people=people)),
                       "application/json; charset=utf-8")
        elif path in ("/", "/index.html"):
            self._send(200, PAGE % {
                "host": html.escape(socket.gethostname()),
                "who": html.escape(sess["login"]),
                "csrf": html.escape(sess.get("csrf", "")),
            }, "text/html; charset=utf-8")
        else:
            self._send(404, "not found\n", "text/plain; charset=utf-8")

    # ─── LE RELAIS ──────────────────────────────────────────────────────────────────────────────
    # APRES LE `101`, CE RELAIS NE COMPREND PLUS RIEN A CE QU'IL TRANSPORTE, ET C'EST LE POINT. Les
    # deux cotes parlent le meme protocole ; le relais n'est qu'un conduit d'octets. Il n'y a donc
    # aucune trame WebSocket a decoder, aucun masque a appliquer, aucun `Sec-WebSocket-Accept` a
    # calculer — ttyd repond le sien et on le recopie. Une route de plus dans la table de montage ne
    # demandera pas une ligne ici.
    def _relay(self, sess, target):
        # ⚠ CE RELAIS TRANSPORTE UN UPGRADE, ET RIEN D'AUTRE — DIT PLUTOT QUE SOUS-ENTENDU. Apres le
        # `101` il est un conduit d'octets, ce qui marche parce que plus personne ne compte les
        # octets. Une reponse HTTP ORDINAIRE, elle, a un corps delimite par `Content-Length` ou par
        # un decoupage en morceaux : recopier les en-tetes puis s'arreter la tronquerait la reponse
        # EN SILENCE, et recopier jusqu'a la fermeture pendrait sur une connexion persistante.
        #
        # Aujourd'hui aucune cible n'emprunte ce chemin — le deck d'observation est CONSOMME comme
        # une API par le serveur, pas relaye vers le navigateur. Le jour ou une cible systeme voudra
        # de l'HTTP ordinaire, ce refus est ce qui l'obligera a ecrire le transport au lieu de
        # decouvrir une troncature.
        if (self.headers.get("Upgrade") or "").lower() != "websocket":
            self._send(400, "ce relais ne transporte qu'un upgrade websocket\n",
                       "text/plain; charset=utf-8")
            return

        sock_path = socket_for(target)
        if not sock_path:
            self._send(400, "cible invalide\n", "text/plain; charset=utf-8")
            return

        try:
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            upstream.settimeout(5)
            upstream.connect(sock_path)
            upstream.settimeout(None)
        except OSError as e:
            # LE MOTIF EST POUR L'OPERATEUR, PAS POUR LE CLIENT : « la console de <login> ne tourne
            # pas » et « le deck n'a pas le droit de traverser son repertoire » sont deux pannes
            # opposees, et celui qui repare a besoin de les distinguer. Le navigateur, lui, n'a
            # besoin que de savoir que ce n'est pas de son fait.
            print(f"[lcars-deck] relais {target[0]} -> {sock_path} : {e}",
                  file=sys.stderr, flush=True)
            self._send(502, "console injoignable\n", "text/plain; charset=utf-8")
            return

        try:
            self._pump(sess, target, upstream)
        finally:
            try:
                upstream.close()
            except OSError:
                pass

    def _pump(self, sess, target, upstream):
        _kind, _login, rest = target

        # ⚠ L'EN-TETE D'IDENTITE EST POSEE PAR NOUS, ET TOUTE VERSION VENANT DU CLIENT EST JETEE.
        # ttyd verifie la PRESENCE de `X-LCARS-Human` (mesure dans l'image : 407 sans, 200 avec) —
        # jamais sa valeur, ni qui l'envoie. Recopier les en-tetes du client en bloc rendrait donc la
        # garde inutile : n'importe qui pourrait la fournir lui-meme. On reconstruit une liste
        # BLANCHE, et l'identite vient de la session, seule chose que la forge a authentifiee.
        forwarded = []
        for name, value in self.headers.items():
            low = name.lower()
            if low in ("host", "connection", "upgrade", "sec-websocket-key",
                       "sec-websocket-version", "sec-websocket-protocol",
                       "sec-websocket-extensions"):
                forwarded.append((name, value))
            # Tout le reste tombe : cookies (la session est deja resolue, ttyd n'en a que faire),
            # `x-lcars-*` (forge), `authorization` (rien a lui transmettre).

        req = [f"GET {rest} HTTP/1.1"]
        req += [f"{n}: {v}" for n, v in forwarded]
        req.append(f"X-LCARS-Human: {sess['login']}")
        raw = ("\r\n".join(req) + "\r\n\r\n").encode("latin-1")

        client = self.connection
        try:
            upstream.sendall(raw)
        except OSError:
            return

        # La reponse d'amont est recopiee TELLE QUELLE, en-tetes compris : c'est ttyd qui calcule le
        # `Sec-WebSocket-Accept`, et un relais qui le recalculerait pourrait diverger de lui.
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = upstream.recv(4096)
            if not chunk:
                return
            head += chunk
            if len(head) > 65536:
                return

        try:
            client.sendall(head)
        except OSError:
            return

        # Un amont qui ne bascule pas (407, 404, 500) a deja ete recopie au client : il n'y a rien a
        # pomper derriere, et rester dans la boucle laisserait la connexion ouverte pour rien.
        if not head.startswith(b"HTTP/1.1 101") and not head.startswith(b"HTTP/1.0 101"):
            self.close_connection = True
            return

        self.close_connection = True
        pair = {client: upstream, upstream: client}
        while True:
            try:
                ready, _, _ = select.select([client, upstream], [], [])
            except (OSError, ValueError):
                return
            for src in ready:
                try:
                    data = src.recv(65536)
                except OSError:
                    return
                if not data:
                    return
                try:
                    pair[src].sendall(data)
                except OSError:
                    return

    def log_message(self, fmt, *args):  # une page consultee n'est pas un evenement
        pass


if __name__ == "__main__":
    # 0.0.0.0 DANS le conteneur : la frontiere reelle est la publication compose, qui n'expose que
    # sur la loopback de l'hote. Meme raison que ttyd (cf. console.sh) — un bind loopback ici
    # rendrait la page injoignable depuis un navigateur, donc inutile.
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Deck)
    print(f"[lcars-deck] deck servi sur :{PORT}", file=sys.stderr, flush=True)
    srv.serve_forever()
