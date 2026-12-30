#!/usr/bin/env python3
# Le prompt et les outils d'un lancement, avant la reprise d'une probe (probe/bin/probe_reprise.py), sur
# des transcripts à la forme que Claude Code écrit.
#
# LES FIXTURES : celles des pods (runtime/test/fixtures/prompt_pins, tool_pins — les mêmes règles sur les
# mêmes fichiers), et probe_reprise/avant-586.jsonl, la session d'une probe : la forme de
# prompt_pins/append.jsonl, où la section du prompt est probe/agent/system-prompt.md au commit d68a9556a
# (le dernier avant #586) et où les outils sont ceux que le superviseur servait à ce commit.
#
# CE QUI EST EPINGLE :
#   · le prompt : périmé, sa clé retirée ; courant, ou absent, le fichier identique octet pour octet ;
#   · les outils du serveur : changés, chaque champ d'outils vidé, natifs compris ; courants, natifs
#     seuls changés ou aucun de ce serveur, rien de touché ;
#   · la conversation : le même nombre de lignes, les autres identiques, les autres clés intactes ;
#   · l'incompris, la session vivante, le transcript qui bouge : intact, la cause au journal ;
#   · le vrai serveur des outils du superviseur, joint par sa socket, et le geste joué comme le lanceur.

import importlib.util
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import threading

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "bin", "probe_reprise.py")
FIXTURES = os.path.join(REPO, "runtime", "test", "fixtures")
AVANT_586 = os.path.join(FIXTURES, "probe_reprise", "avant-586.jsonl")
APPEND = os.path.join(FIXTURES, "prompt_pins", "append.jsonl")
REPLACE = os.path.join(FIXTURES, "prompt_pins", "replace.jsonl")
EAGER = os.path.join(FIXTURES, "tool_pins", "eager.jsonl")
DEFERRED = os.path.join(FIXTURES, "tool_pins", "deferred.jsonl")

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


spec = importlib.util.spec_from_file_location("probe_reprise", SUT)
rp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rp)
sv = rp.charger_superviseur()

# court : le chemin d'une socket AF_UNIX tient en 108 octets
TMP = tempfile.mkdtemp(prefix="pr-", dir="/tmp" if os.path.isdir("/tmp") else None)
HOME = os.path.join(TMP, "home")
os.makedirs(os.path.join(HOME, ".lcars"))
T = os.path.join(HOME, "5e1f0c2d-7a3b-4c5d-9e6f-0a1b2c3d4e5f.jsonl")
PROMPT = os.path.join(HOME, ".lcars", "system-prompt.md")


def lire(p):
    with open(p, "rb") as fh:
        return fh.read()


def lignes(p):
    return [json.loads(x) for x in lire(p).split(b"\n") if x]


def attaches(p, genre="prompt_snapshot"):
    return [o["attachment"] for o in lignes(p)
            if o.get("type") == "attachment" and o["attachment"]["type"] == genre]


def poser(source, prompt):
    """Le transcript et le prompt du lancement (None : absent)."""
    shutil.copyfile(source, T)
    if os.path.lexists(PROMPT):
        os.unlink(PROMPT)
    if prompt is not None:
        with open(PROMPT, "wb") as fh:
            fh.write(prompt.encode("utf-8") if isinstance(prompt, str) else prompt)


def ecrire(objets):
    with open(T, "w", encoding="utf-8") as fh:
        for o in objets:
            fh.write((o if isinstance(o, str) else json.dumps(o, ensure_ascii=False,
                                                              separators=(",", ":"))) + "\n")


def interdit():
    raise AssertionError("le serveur a été interrogé")


def jouer(servir=interdit, serveur="probe"):
    """Le geste sur T ; rend son journal."""
    journal = []
    rp.rafraichir(HOME, T, servir, serveur, journal.append)
    return "\n".join(journal)


def cause_de(servir=interdit):
    try:
        jouer(servir)
    except rp.NonCompris as exc:
        return str(exc)
    return None


def servis(source, serveur):
    """Les outils qu'un serveur servirait pour que `source` soit courante — avec le `…` que le client
    réécrit en `...`."""
    def servi(v):
        return json.loads(json.dumps(v, ensure_ascii=False).replace("...", "…"))
    out = {}
    for a in attaches(source) + attaches(source, "deferred_tools_record"):
        for d in a.get("tools", a.get("entries", [])):
            if d["name"].startswith("mcp__%s__" % serveur):
                nom = d["name"].split("__", 2)[2]
                schema = d["schema"]["input_schema"] if "schema" in d else d["input_schema"]
                out[nom] = {"name": nom, "description": servi(d["description"]), "inputSchema": servi(schema)}
    return list(out.values())


def seules_changent(avant, apres, changees, cle):
    """Les mêmes lignes, dans l'ordre ; seules `changees` diffèrent, et de la seule clé `cle` de leur
    attachment, les autres dans leur ordre."""
    a, b = avant.split(b"\n"), apres.split(b"\n")
    if len(a) != len(b) or [i for i in range(len(a)) if a[i] != b[i]] != changees:
        return False
    for i in changees:
        x, y = json.loads(a[i]), json.loads(b[i])
        ordre = [k for k in x["attachment"] if k in y["attachment"]]
        if list(x) != list(y) or list(y["attachment"]) != ordre:
            return False
        x["attachment"].pop(cle), y["attachment"].pop(cle, None)
        if x != y:
            return False
    return True


# ─── le prompt ─────────────────────────────────────────────────────────────────────────────────────

ENREGISTRE = attaches(APPEND)[0]["systemPrompt"][-1]

for source, quoi in ((APPEND, "append"), (REPLACE, "replace")):
    poser(source, "# une autre doctrine\n")
    j = jouer()
    check([("systemPrompt" in a) for a in attaches(T)] == [False, False],
          "prompt (%s): périmé, la clé est retirée de chaque enregistrement, jamais vidée" % quoi)
    check(seules_changent(lire(source), lire(T), [1, 5], "systemPrompt"),
          "prompt (%s): les mêmes lignes ; seules les périmées réécrites, leurs autres clés intactes" % quoi)
    check("2 enregistrement(s) du prompt système retiré(s)" in j, "prompt (%s): le journal le dit" % quoi)

    poser(source, attaches(source)[0]["systemPrompt"][-1 if quoi == "append" else 0])
    st = os.stat(T)
    j = jouer()
    check(lire(T) == lire(source) and os.stat(T).st_mtime_ns == st.st_mtime_ns
          and os.stat(T).st_ino == st.st_ino and "non touché" in j,
          "prompt (%s): courant, le fichier n'est pas touché" % quoi)

poser(APPEND, ENREGISTRE[:-1])
jouer()
check("systemPrompt" not in attaches(T)[0],
      "prompt: une section qui CONTIENT le prompt sans lui être égale est périmée — le texte entier")

poser(APPEND, "neuf\n")
jouer()
sans = lire(T)
j = jouer()
check(lire(T) == sans and "aucun prompt système enregistré" in j,
      "prompt: aucun enregistrement, le fichier reste identique — rejoué, le geste ne fait rien")

objets = lignes(APPEND)
objets[5]["attachment"]["systemPrompt"][-1] = "neuf\n"
poser(APPEND, "neuf\n")
ecrire(objets)
avant = lire(T)
jouer()
check(seules_changent(avant, lire(T), [1], "systemPrompt"),
      "prompt: de deux enregistrements, seul le périmé est réécrit")

for prompt, quoi in ((None, "absent"), (b"\xff\xfe", "illisible")):
    poser(APPEND, prompt)
    j = jouer()
    check("systemPrompt" not in attaches(T)[1] and "ne se lit pas" in j,
          "prompt: celui du lancement %s, dans le doute l'enregistrement est retiré" % quoi)

# ─── les outils ────────────────────────────────────────────────────────────────────────────────────

for source, quoi, ligne, champ in ((EAGER, "eager", 4, "tools"), (DEFERRED, "deferred", 7, "entries")):
    courant = attaches(source)[0]["systemPrompt"][0]
    bons = servis(source, "fleet")
    check(len(bons) == 2 and "…" in json.dumps(bons, ensure_ascii=False),
          "outils (%s): la fixture porte deux outils du serveur, et un `…` que le client réécrit" % quoi)

    poser(source, courant)
    j = jouer(lambda: bons, "fleet")
    check(lire(T) == lire(source) and "sont ceux que le superviseur sert" in j,
          "outils (%s): courants, le fichier reste identique octet pour octet" % quoi)

    changees = [i for i, o in enumerate(lignes(source))
                if o.get("attachment", {}).get("tools") or o.get("attachment", {}).get("entries")]
    for change, servi in (("la description", [dict(bons[0], description="neuve"), bons[1]]),
                          ("le schéma", [bons[0], dict(bons[1], inputSchema={"type": "object"})]),
                          ("un outil retiré", bons[:1])):
        poser(source, courant)
        j = jouer(lambda servi=servi: servi, "fleet")
        vides = [a[c] for g, c in rp.CHAMPS_OUTILS.items() for a in attaches(T, g) if c in a]
        check(vides == [[]] * len(changees) and "outils vidé(s)" in j,
              "outils (%s): %s a changé, chaque champ d'outils est vidé (`[]`), natifs compris" % (quoi, change))
    a, b = lire(source).split(b"\n"), lire(T).split(b"\n")
    check(ligne in changees and len(a) == len(b) and [i for i in range(len(a)) if a[i] != b[i]] == changees
          and [a["systemPrompt"] for a in attaches(T)] == [a["systemPrompt"] for a in attaches(source)],
          "outils (%s): seules les lignes d'outils sont réécrites, leur prompt courant gardé" % quoi)
    vide = lire(T)
    jouer(interdit, "fleet")
    check(lire(T) == vide, "outils (%s): rejoué sur des champs vides, le geste ne fait rien" % quoi)

    def muet():
        raise ConnectionRefusedError("rien n'écoute")
    poser(source, courant)
    j = jouer(muet, "fleet")
    check(lire(T) == vide and "ne se lisent pas : rien n'écoute" in j,
          "outils (%s): servis illisibles, dans le doute ils sont vidés, et le journal dit pourquoi" % quoi)

poser(EAGER, attaches(EAGER)[0]["systemPrompt"][0])
objets = lignes(EAGER)
for d in objets[4]["attachment"]["tools"]:
    if not d["name"].startswith("mcp__"):
        d["description"] = "un outil natif d'une autre version"
ecrire(objets)
avant = lire(T)
jouer(lambda: servis(EAGER, "fleet"), "fleet")
check(lire(T) == avant, "outils: un écart sur un outil natif ne déclenche rien")
j = jouer(interdit, "probe")
check(lire(T) == avant and "aucun outil du serveur probe enregistré" in j,
      "outils: aucune définition du serveur, rien n'est touché ni demandé")

# ─── le cas réel : une session de probe d'avant #586 ───────────────────────────────────────────────

VIEUX = attaches(AVANT_586)[0]["systemPrompt"][-1]
check("## Le dépôt du master" not in VIEUX and VIEUX.startswith("# "),
      "avant #586: le prompt enregistré de la fixture n'a pas la section du dépôt du master")
for prompt in ("system-prompt.md", "system-prompt-macos.md", "system-prompt-windows.md"):
    neuf = lire(os.path.join(REPO, "probe", "agent", prompt)).decode("utf-8")
    poser(AVANT_586, neuf)
    jouer(lambda: servis(AVANT_586, "probe"))
    check(VIEUX not in json.dumps(attaches(T), ensure_ascii=False)
          and not any("systemPrompt" in a for a in attaches(T))
          and seules_changent(lire(AVANT_586), lire(T), [1, 5], "systemPrompt"),
          "avant #586: rejouée contre %s, elle ressort sans l'enregistrement périmé, et entière" % prompt)

poser(AVANT_586, VIEUX)
jouer(lambda: servis(AVANT_586, "probe"))
check(lire(T) == lire(AVANT_586), "avant #586: contre son propre prompt, elle ne bouge pas d'un octet")

poser(AVANT_586, "neuf\n")
jouer(lambda: [])
check([sorted(set(("systemPrompt", "tools")) & set(a)) for a in attaches(T)] == [[], ["tools"]]
      and attaches(T)[1]["tools"] == [], "prompt et outils périmés sur la même ligne : les deux sont retirés")

# ─── l'incompris : intact, sa cause nommée ─────────────────────────────────────────────────────────

BASE = lignes(AVANT_586)


def avec(i, **champs):
    o = json.loads(json.dumps(BASE[i]))
    o["attachment"].update(champs)
    return BASE[:i] + [o] + BASE[i + 1:]


for objets, attendu, quoi in (
        (BASE + ["{tronqué"], "la ligne 8 n'est pas du JSON", "une ligne tronquée"),
        (BASE[:3] + [""] + BASE[3:], "la ligne 4 n'est pas du JSON", "une ligne vide au milieu"),
        (BASE + ['{"a":NaN}'], "la ligne 8 n'est pas du JSON", "un NaN"),
        (BASE + ["[1]"], "la ligne 8 n'est pas un objet JSON", "une ligne qui n'est pas un objet"),
        (avec(1, systemPrompt="un texte"), "ligne 2 : prompt_snapshot.systemPrompt", "un prompt en texte"),
        (avec(1, systemPrompt=["a", {"b": 1}]), "ligne 2 : prompt_snapshot.systemPrompt", "une section objet"),
        (avec(5, tools={"Bash": {}}), "ligne 6 : prompt_snapshot.tools", "des outils en objet"),
        (avec(5, type="deferred_tools_record"), "ligne 6 : deferred_tools_record.entries",
         "un deferred_tools_record sans entries")):
    poser(AVANT_586, "neuf\n")
    ecrire(objets)
    avant = lire(T)
    cause = cause_de(lambda: [])
    check(cause is not None and attendu in cause and lire(T) == avant,
          "incompris: %s, le transcript périmé reste intact en entier (%s)" % (quoi, cause))

poser(APPEND, "neuf\n")
ecrire([o for o in lignes(APPEND) if o["type"] != "attachment"])
avant = lire(T)
j = jouer()
check(lire(T) == avant and "aucun prompt_snapshot" in j and "aucun enregistrement d'outils" in j,
      "incompris: des échanges et aucun enregistrement, intact, et le journal en avertit")
ecrire([o for o in lignes(APPEND) if o["type"] == "attachment"])
avant = lire(T)
check("pas encore d'échange" in jouer() and lire(T) == avant, "sans échange: le transcript n'est pas touché")

# ─── l'écriture ────────────────────────────────────────────────────────────────────────────────────

poser(APPEND, "neuf\n")
objets = lignes(APPEND)
objets[1]["attachment"]["note"] = "é … \u2028 \x7f \" \\ \n\t 𝄞"
ecrire(objets)
brut = lire(T).replace(b'"note":"', b'"nombre":1.50,"note":"\\ud83d ').rstrip(b"\n")
with open(T, "wb") as fh:
    fh.write(brut)
os.chmod(T, 0o600)
jouer()
check(b'"note":"\\ud83d ' + "é … \u2028 \x7f".encode() in lire(T) and not lire(T).endswith(b"\n")
      and attaches(T)[0]["note"] == "\ud83d " + objets[1]["attachment"]["note"],
      "écriture: les caractères gardent leur forme, un demi-caractère échappé aussi ; pas de saut de ligne ajouté")
check(stat.S_IMODE(os.stat(T).st_mode) == 0o600 and sorted(os.listdir(HOME)) == [".lcars", os.path.basename(T)],
      "écriture: le mode est gardé, aucun fichier temporaire ne reste")

poser(APPEND, "neuf\n")
vrai = rp.reecrire_ligne


def pendant(*args):
    with open(T, "ab") as fh:
        fh.write(b'{"type":"user"}\n')
    rp.reecrire_ligne = vrai
    return vrai(*args)


rp.reecrire_ligne = pendant
try:
    jouer()
    leve = None
except OSError as exc:
    leve = str(exc)
check(leve and "une session y écrit" in leve and lire(T) == lire(APPEND) + b'{"type":"user"}\n'
      and sorted(os.listdir(HOME)) == [".lcars", os.path.basename(T)],
      "écriture: le transcript a bougé pendant le geste, il est laissé tel quel, sa ligne neuve comprise")

# ─── le geste tel que le lanceur le joue ───────────────────────────────────────────────────────────

RACINE = os.path.join(TMP, "r")
os.makedirs(os.path.join(RACINE, "proc"))
os.makedirs(os.path.join(RACINE, "var/lib/lcars-probe/outils"))
M = sv.Machine("essai", root=RACINE, log=lambda _: None)


def lancer(*args):
    p = subprocess.run([sys.executable, "-I", "-B", SUT] + list(args or ("essai", HOME, T)),
                       env={"PATH": os.environ["PATH"], "HOME": HOME, "LCARS_PROBE_ROOT": RACINE},
                       capture_output=True, text=True, timeout=60)
    return p.returncode, p.stdout, p.stderr


SRV = sv.ServeurOutils(sv.Outils(M), M.path(sv.OUTILS_SOCK))
threading.Thread(target=SRV.servir, daemon=True).start()


def client(v):
    return json.loads(json.dumps(v, ensure_ascii=False).replace("…", "..."))


poser(AVANT_586, "neuf\n")
objets = lignes(AVANT_586)
objets[5]["attachment"]["tools"] = objets[5]["attachment"]["tools"][:1] + [
    {"name": "mcp__probe__" + o["name"], "description": client(o["description"]), "server": "probe",
     "schema": {"description": client(o["description"]), "input_schema": client(o["inputSchema"])}}
    for o in sv.OUTILS]
ecrire(objets)
outils = attaches(T)[1]["tools"]
rc, out, err = lancer()
check(rc == 0 and out == "" and attaches(T)[1].get("tools") == outils and "systemPrompt" not in attaches(T)[1]
      and "sont ceux que le superviseur sert" in err,
      "geste: les outils du vrai serveur, par sa socket, sont courants et restent ; le prompt périmé part")
objets[5]["attachment"]["tools"][2]["schema"]["input_schema"] = {"type": "object"}
ecrire(objets)
rc, out, err = lancer()
check(rc == 0 and attaches(T)[1]["tools"] == [] and "une définition servie a changé" in err,
      "geste: un schéma qui n'est plus celui du vrai serveur, les outils sont vidés")
SRV.fermer()

ecrire(BASE + ["{tronqué"])
avant = lire(T)
rc, out, err = lancer()
check(rc == 0 and lire(T) == avant and err.count("\n") == 1 and err.startswith("probe: ⚠ reprise : ")
      and "laissé intact" in err and "la ligne 8 n'est pas du JSON" in err,
      "geste: un transcript incompris sort en 0, intact, sa cause au journal")

proc = os.path.join(RACINE, "proc", "4242")
os.makedirs(proc)
with open(os.path.join(proc, "cmdline"), "wb") as fh:
    fh.write(b"claude\0--remote-control\0probe-essai\0")
poser(AVANT_586, "neuf\n")
rc, out, err = lancer()
check(rc == 0 and lire(T) == lire(AVANT_586) and "tourne encore" in err,
      "geste: un claude de cette probe vit encore, son transcript n'est pas réécrit")
shutil.rmtree(proc)

rc, out, err = lancer("essai", HOME, os.path.join(HOME, "absent.jsonl"))
check(rc == 0 and "le geste a échoué (FileNotFoundError" in err, "geste: un transcript absent n'arrête rien")
check(lancer("essai")[0] == 2, "geste: usage")

shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
