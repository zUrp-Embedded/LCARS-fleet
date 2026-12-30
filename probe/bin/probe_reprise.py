#!/usr/bin/env python3
"""
Avant une reprise (`--resume`), retire du transcript d'une probe le prompt système et les définitions
d'outils qu'il a enregistrés, quand ils ne sont plus ceux de ce lancement. La conversation est gardée.

Claude Code enregistre dans le `.jsonl` d'une session le prompt système rendu au premier échange
(`prompt_snapshot.systemPrompt`, une liste de textes) et les définitions d'outils envoyées au modèle
(`prompt_snapshot.tools`, `deferred_tools_record.entries`), puis renvoie ces copies à chaque requête et
à chaque reprise, quoi que le lanceur passe (mesuré en 2.1.327 ; même forme en 2.1.354). Retirées, le
client rend le prompt du lancement et les outils servis, et les enregistre de nouveau.

LES RÈGLES sont celles des pods de la fleet, `Fleet.Spawner.Pod.PromptPins` et `ToolPins`
(runtime/lib/fleet/spawner/pod/), qui disent le pourquoi de chacune ; les témoins d'ici lisent leurs
fixtures. Une règle qui change là-bas change ici :
  - le prompt se compare sur le texte entier : il est courant quand il est, à l'identique, une des
    sections de l'enregistrement. Périmé, sa clé est SUPPRIMÉE : une liste vide serait un prompt vide ;
  - des outils, seuls ceux du serveur `probe` sont comparés à ce que le superviseur sert, après la
    réécriture du client (`…` en `...`). Un seul différent, et les champs d'outils sont VIDÉS (`[]`)
    dans chaque enregistrement qui en porte, outils natifs compris ; aucun, et rien n'est touché ;
  - dans le doute, on retire : un prompt de lancement ou des définitions servies illisibles comptent
    comme changés ;
  - rien de périmé, rien d'écrit : le fichier reste le même, octet pour octet ;
  - un transcript qu'on ne comprend pas (une ligne qui n'est pas un objet JSON, un enregistrement d'une
    forme inattendue) reste intact en entier, et le journal nomme la cause ;
  - une session vivante n'est jamais réécrite.

Seules les lignes périmées sont réécrites, leurs autres clés dans leur ordre ; aucune n'est ajoutée ni
retirée. Le fichier neuf remplace l'ancien d'un coup.

USAGE  probe_reprise.py <nom> <home> <transcript>
         joué par probe_launch.sh, avant claude, pour une reprise seulement ; <home> est le pod_dir de
         l'agent, dont .lcars/system-prompt.md est le prompt du lancement
SORTIE le journal, sur l'erreur standard
EXIT   0   toujours, quoi que le geste ait trouvé : il n'arrête jamais un lancement
       2   usage
"""

import importlib.util
import json
import os
import shutil
import sys
import time

HERE = os.path.dirname(os.path.realpath(__file__))
SUPERVISEUR = os.path.join(HERE, "..", "superviseur", "superviseur.py")

CHAMPS_OUTILS = {"prompt_snapshot": "tools", "deferred_tools_record": "entries"}

# Le superviseur répond aussitôt quand il tourne ; au boot, il démarre en même temps que l'agent.
SERVEUR_ATTENTE_S = 15
SERVEUR_LECTURE_S = 10
# un claude dont le serveur tmux vient d'être tué met un instant à finir
VIVANT_ATTENTE_S = 5


class NonCompris(Exception):
    """Un transcript dont la forme n'est pas celle qu'on connaît : il reste intact."""


def charger_superviseur():
    spec = importlib.util.spec_from_file_location("probe_superviseur", SUPERVISEUR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ─── lire ──────────────────────────────────────────────────────────────────────────────────────────

def _constante(nom):
    raise ValueError("%s n'est pas du JSON" % nom)


def decoder(ligne):
    return json.loads(ligne.decode("utf-8"), parse_constant=_constante)


def _liste_de(valeur, genre):
    return isinstance(valeur, list) and all(isinstance(x, genre) for x in valeur)


class Releve:
    """Ce qu'un transcript a enregistré. Les lignes sont comptées à partir de 1."""

    def __init__(self):
        self.tours = False
        self.snapshots = False
        self.prompts = []  # (ligne, sections)
        self.outils = []  # (ligne, champ, définitions)


def relever(lignes):
    r = Releve()
    for n, ligne in enumerate(lignes, 1):
        try:
            obj = decoder(ligne)
        except (ValueError, RecursionError):
            raise NonCompris("la ligne %d n'est pas du JSON" % n) from None
        if not isinstance(obj, dict):
            raise NonCompris("la ligne %d n'est pas un objet JSON" % n)
        if obj.get("type") in ("user", "assistant"):
            r.tours = True
        att = obj.get("attachment")
        if obj.get("type") != "attachment" or not isinstance(att, dict):
            continue
        genre = att.get("type")
        if genre not in ("prompt_snapshot", "deferred_tools_record"):
            continue
        if genre == "prompt_snapshot":
            r.snapshots = True
            if "systemPrompt" in att:
                if not _liste_de(att["systemPrompt"], str):
                    raise NonCompris("ligne %d : prompt_snapshot.systemPrompt d'une forme inattendue" % n)
                r.prompts.append((n, att["systemPrompt"]))
        champ = CHAMPS_OUTILS[genre]
        # le client écrit un premier prompt_snapshot avant sa première requête, encore sans outils
        if champ in att or genre == "deferred_tools_record":
            if not _liste_de(att.get(champ), dict):
                raise NonCompris("ligne %d : %s.%s d'une forme inattendue" % (n, genre, champ))
            r.outils.append((n, champ, att[champ]))
    return r


# ─── décider ───────────────────────────────────────────────────────────────────────────────────────

def forme_client(v):
    """La valeur telle que le client l'enregistre : `…` y devient `...`."""
    if isinstance(v, str):
        return v.replace("…", "...")
    if isinstance(v, list):
        return [forme_client(x) for x in v]
    if isinstance(v, dict):
        return {forme_client(k): forme_client(x) for k, x in v.items()}
    return v


def prompts_perimes(releve, prompt):
    """Les lignes dont l'enregistrement ne porte pas `prompt` (None : illisible, toutes le sont)."""
    return [n for n, sections in releve.prompts if prompt is None or prompt not in sections]


def definitions_du_serveur(releve, serveur):
    prefixe = "mcp__%s__" % serveur
    return [d for _, _, defs in releve.outils for d in defs
            if d.get("server") == serveur or str(d.get("name")).startswith(prefixe)]


def courante(d, servis, serveur):
    """
    Vrai quand la définition enregistrée `d` est celle que le serveur sert. Un prompt_snapshot porte
    `description` et `schema.{description, input_schema}` (sans `schema`, une description seule) ; un
    deferred_tools_record, `description` et `input_schema`.
    """
    prefixe = "mcp__%s__" % serveur
    nom = str(d.get("name"))
    servi = servis.get(nom[len(prefixe):]) if nom.startswith(prefixe) else None
    if servi is None or forme_client(d.get("description")) != servi["description"]:
        return False
    if "schema" in d:
        s = d["schema"]
        return isinstance(s, dict) and forme_client({k: s.get(k) for k in servi}) == servi
    return "input_schema" not in d or forme_client(d["input_schema"]) == servi["input_schema"]


def index_servi(outils):
    if not _liste_de(outils, dict):
        raise ValueError("tools/list ne rend pas une liste d'outils")
    return {o.get("name"): forme_client({"description": o.get("description"),
                                         "input_schema": o.get("inputSchema")}) for o in outils}


# ─── écrire ────────────────────────────────────────────────────────────────────────────────────────

def reecrire_ligne(ligne, sans_prompt, champ_vide):
    corps = ligne.rstrip(b"\r\n")
    obj = decoder(corps)
    if sans_prompt:
        del obj["attachment"]["systemPrompt"]
    if champ_vide:
        obj["attachment"][champ_vide] = []
    # la forme du client, compacte : le lanceur y cherche `"type":"user"`. Un demi-caractère seul, que
    # l'UTF-8 ne porte pas, reprend sa forme échappée
    texte = json.dumps(obj, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    return texte.encode("utf-8", "backslashreplace") + ligne[len(corps):]


def _identite(chemin):
    st = os.stat(chemin)
    return st.st_ino, st.st_size, st.st_mtime_ns


def reecrire(chemin, avant, prompts, outils):
    """
    Réécrit les lignes de `prompts` (sans leur prompt) et de `outils` ({ligne: champ à vider}).
    `avant` est l'identité du fichier quand il a été lu : changé depuis, quelqu'un y écrit.
    """
    # ni un `.jsonl`, que le lanceur prendrait pour un transcript, ni un nom neuf à chaque fois
    tmp = chemin + ".reprise.tmp"
    prompts = set(prompts)
    try:
        with open(chemin, "rb") as src, open(tmp, "wb") as dst:
            shutil.copymode(chemin, tmp)
            for n, ligne in enumerate(src, 1):
                if n in prompts or n in outils:
                    ligne = reecrire_ligne(ligne, n in prompts, outils.get(n))
                dst.write(ligne)
            dst.flush()
            os.fsync(dst.fileno())
        if _identite(chemin) != avant:
            raise OSError("le transcript a changé pendant sa lecture : une session y écrit")
        os.replace(tmp, chemin)
    finally:
        if os.path.lexists(tmp):
            os.unlink(tmp)


# ─── le geste ──────────────────────────────────────────────────────────────────────────────────────

def lire_prompt(home):
    """(le prompt de ce lancement ou None, pourquoi il ne se lit pas)"""
    try:
        with open(os.path.join(home, ".lcars", "system-prompt.md"), "rb") as fh:
            return fh.read().decode("utf-8"), None
    except (OSError, UnicodeDecodeError) as exc:
        return None, str(exc)


def rafraichir(home, transcript, servir, serveur, dire):
    """
    Le geste sur un transcript. `servir()` rend les outils que le serveur sert, ou lève ; il n'est
    appelé que si le transcript porte des définitions de ce serveur.
    """
    nom = os.path.basename(transcript)
    avant = _identite(transcript)
    with open(transcript, "rb") as fh:
        r = relever(fh)
    if not r.tours:
        dire("reprise : %s ne porte pas encore d'échange, il n'est pas touché" % nom)
        return

    prompt, illisible = lire_prompt(home)
    prompts = prompts_perimes(r, prompt)
    if prompts:
        dit_prompt = "%d enregistrement(s) du prompt système retiré(s) (%s)" % (
            len(prompts), "le prompt de ce lancement ne se lit pas : %s" % illisible if illisible
            else "ce n'était pas le prompt de ce lancement")
    elif r.prompts:
        dit_prompt = "le prompt système enregistré est celui de ce lancement"
    elif r.snapshots:
        dit_prompt = "aucun prompt système enregistré"
    else:
        dit_prompt = ("⚠ des échanges et aucun prompt_snapshot : le format de Claude Code a peut-être "
                      "changé, et l'agent peut garder un ancien prompt")

    outils = {}
    siennes = definitions_du_serveur(r, serveur)
    if siennes:
        try:
            servis, pourquoi = index_servi(servir()), "une définition servie a changé"
        except Exception as exc:  # quelle qu'en soit la cause, une définition illisible compte comme changée
            servis, pourquoi = {}, "les définitions servies ne se lisent pas : %s" % exc
        if not all(courante(d, servis, serveur) for d in siennes):
            outils = {n: champ for n, champ, defs in r.outils if defs}
    if outils:
        dit_outils = "%d enregistrement(s) d'outils vidé(s) (%s)" % (len(outils), pourquoi)
    elif siennes:
        dit_outils = "les outils enregistrés sont ceux que le superviseur sert"
    elif r.outils:
        dit_outils = "aucun outil du serveur %s enregistré" % serveur
    else:
        dit_outils = ("⚠ des échanges et aucun enregistrement d'outils : le format de Claude Code a "
                      "peut-être changé, et l'agent peut garder d'anciens outils")

    if prompts or outils:
        reecrire(transcript, avant, prompts, outils)
    dire("reprise : %s — %s ; %s%s" % (nom, dit_prompt, dit_outils,
                                       "" if prompts or outils else " ; transcript non touché"))


def encore_vivant(sv, m):
    """Vrai quand un claude de cette probe tourne encore, l'attente de sa fin passée."""
    fin = time.monotonic() + VIVANT_ATTENTE_S
    while sv._claude_vivant(m) is True:
        if time.monotonic() >= fin:
            return True
        time.sleep(0.2)
    return False


def main(argv):
    if len(argv) != 3:
        print("usage : probe_reprise.py <nom> <home> <transcript>", file=sys.stderr)
        return 2
    nom, home, transcript = argv
    if os.name == "nt":
        # le journal de l'agent est en UTF-8, quelle que soit la page de code de la session
        sys.stderr.reconfigure(encoding="utf-8")

    def dire(phrase):
        print("probe: %s" % phrase, file=sys.stderr, flush=True)

    intact = "⚠ reprise : %s laissé intact, la conversation reprend comme avant" % os.path.basename(transcript)
    try:
        sv = charger_superviseur()
        if encore_vivant(sv, sv.Machine(nom)):
            dire("%s — un claude de probe-%s tourne encore, une session vivante n'est jamais réécrite"
                 % (intact, nom))
            return 0

        def servir():
            pont = sv.Pont(attente_s=SERVEUR_ATTENTE_S, lecture_s=SERVEUR_LECTURE_S)
            return pont.serveur("tools/list", {}, attendre=True).get("tools")

        rafraichir(home, transcript, servir, sv.OUTILS_SERVEUR, dire)
    except NonCompris as exc:
        dire("%s — il n'est pas compris (%s) : l'agent peut garder un ancien prompt et d'anciens "
             "outils ; le format de Claude Code a peut-être changé" % (intact, exc))
    except Exception as exc:  # le geste n'arrête jamais un lancement
        dire("%s — le geste a échoué (%s: %s)" % (intact, type(exc).__name__, exc))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
