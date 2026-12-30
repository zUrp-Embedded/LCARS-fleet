#!/usr/bin/env python3
"""
L'echange d'un code d'enregistrement, cote probe : presente le code au deck du siege, et range le
jeton `probe-<nom>` et la fleet recus dans un fichier, que le superviseur et `probe.sh` liront.

USAGE  probe_enroll.py [--out <fichier>] <deck> <nom> <code>
         <deck>   l'adresse du deck du siege, `http://<siege>:<port>`
         <nom>    le nom de la probe, [a-z0-9-]{1,32} — celui de son jeton `probe-<nom>`
         <code>   les 4 chiffres que l'humain a obtenus par `lcars probe enroll`
         --out    le fichier ecrit (defaut : /etc/lcars-probe/enrollment.json)

LE FIL : `POST <deck>/probe` SANS `Authorization`, le corps `{"name": <nom>, "code": <code>}` ; le
deck rend `200 {"ok": true, "name", "fleet", "token", ...}`, ou `{"ok": false, "cause", "why"}`.

LE FICHIER est l'objet rendu par le deck, sans `ok`, plus `deck` (l'adresse presentee) : un objet
JSON, mode 0600, ecrit d'un coup (fichier temporaire du meme repertoire, puis `rename`). LES CHAMPS
INCONNUS DU CLIENT Y SONT RECOPIES TELS QUELS : la reponse s'enrichira (la cle du siege, D21) sans
que ce client change. Un fichier precedent est remplace.

⚠ NI LE JETON NI LA FLEET NE SONT ECRITS SUR LA SORTIE STANDARD OU D'ERREUR : la sortie dit ou le
fichier est range, un refus dit sa cause et sa phrase. Aucun journal n'est tenu ici.

Dependances : la bibliotheque standard de python3, que portent Ubuntu et Raspberry Pi OS.

EXIT  0 range · 2 usage · 3 refus du deck (cause nommee) · 4 deck injoignable ou reponse illisible
      · 5 fichier non ecrit
"""

import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.request

DEFAULT_OUT = "/etc/lcars-probe/enrollment.json"
NAME_RX = re.compile(r"[a-z0-9-]{1,32}")
CODE_RX = re.compile(r"[0-9]{4}")
# Le deck interroge chaque fleet, puis attend la forge du jeton (70 s au plus de son cote).
TIMEOUT_S = 120


def usage(why):
    print("probe_enroll: %s" % why, file=sys.stderr)
    print("usage: probe_enroll.py [--out <fichier>] <deck> <nom> <code>", file=sys.stderr)
    sys.exit(2)


def parse(argv):
    out, rest = DEFAULT_OUT, []
    i = 0
    while i < len(argv):
        if argv[i] == "--out":
            if i + 1 >= len(argv) or not argv[i + 1]:
                usage("--out exige un chemin")
            out, i = argv[i + 1], i + 2
        elif argv[i].startswith("--"):
            usage("option inconnue %s" % argv[i])
        else:
            rest.append(argv[i])
            i += 1
    if len(rest) != 3:
        usage("trois arguments attendus")
    deck, name, code = rest
    if not deck.startswith(("http://", "https://")):
        usage("le deck est une adresse http://<siege>:<port>")
    if not NAME_RX.fullmatch(name):
        usage("nom de probe refuse : [a-z0-9-]{1,32}")
    if not CODE_RX.fullmatch(code):
        usage("le code est fait de 4 chiffres")
    return deck.rstrip("/"), name, code, out


def exchange(deck, name, code):
    """`(code HTTP, objet JSON ou None)` ; `(None, None)` si le deck n'a pas repondu."""
    body = json.dumps({"name": name, "code": code}).encode("utf-8")
    req = urllib.request.Request(deck + "/probe", data=body, method="POST",
                                 headers={"Content-Type": "application/json"})
    # Le deck est sur le LAN : un proxy de l'environnement n'a rien a voir avec lui.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=TIMEOUT_S) as r:
            status, raw = r.status, r.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
    except (urllib.error.URLError, OSError, ValueError):
        return None, None
    try:
        said = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return status, None
    return status, (said if isinstance(said, dict) else None)


def granted(said, name):
    """La reponse d'un echange reussi, verifiee : le jeton, la fleet, et le nom demande."""
    return (isinstance(said, dict) and said.get("ok") is True
            and isinstance(said.get("token"), str) and said["token"].strip() == said["token"]
            and said["token"] != ""
            and isinstance(said.get("fleet"), str) and said["fleet"] != ""
            and said.get("name") == name)


def store(out, record):
    """Ecrit `record` dans `out`, mode 0600, d'un coup."""
    target = os.path.abspath(out)
    directory = os.path.dirname(target)
    os.makedirs(directory, mode=0o755, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".enrollment-", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            # Windows (Python 3.10) n'a pas fchmod : le fichier y est gardé par le profil de l'humain,
            # et mkstemp le crée déjà à son seul compte
            if hasattr(os, "fchmod"):
                os.fchmod(fh.fileno(), 0o600)
            json.dump(record, fh, ensure_ascii=False, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, target)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return target


def main(argv):
    deck, name, code, out = parse(argv)
    status, said = exchange(deck, name, code)
    if status is None:
        print("probe_enroll: le deck %s ne repond pas — rien n'est range" % deck, file=sys.stderr)
        return 4
    if granted(said, name):
        record = {k: v for k, v in said.items() if k != "ok"}
        record["deck"] = deck
        try:
            where = store(out, record)
        except OSError as e:
            print("probe_enroll: le fichier %s n'a pas pu etre ecrit (%s) — le jeton est perdu, "
                  "demande un autre code" % (out, e.strerror or type(e).__name__), file=sys.stderr)
            return 5
        print("probe %s enregistree : jeton et fleet ranges dans %s" % (name, where))
        return 0
    if isinstance(said, dict) and said.get("ok") is False and isinstance(said.get("cause"), str):
        print("probe_enroll: refuse par le deck (HTTP %d) — %s : %s"
              % (status, said["cause"], str(said.get("why") or "")), file=sys.stderr)
        return 3
    print("probe_enroll: le deck a repondu quelque chose d'inattendu (HTTP %d) — rien n'est range"
          % status, file=sys.stderr)
    return 4


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
