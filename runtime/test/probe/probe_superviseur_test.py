#!/usr/bin/env python3
# Le superviseur d'une probe (probe/superviseur/superviseur.py) contre une doublure du deck, un faux
# systemctl, une fausse forge et des fausses racines /sys et /proc.
#
# CE QUI EST EPINGLE :
#   · la requete longue : jeton, nom, fleet, description ; l'appel tenu est attendu ; rappel aussitot
#     apres une reponse vide ; les resultats d'un appel partent au suivant, `sortie` bornee en octets ;
#   · les refus (401, 403, 502, 503 fleet_off, 504, connexion refusee, deck muet) : une attente qui
#     croit, lue a horloge injectee, et une seule ligne de journal par changement d'etat ;
#   · les cinq verbes sur `lcars-agent.service`, un verbe inconnu qui ne lance rien, `update` contre une
#     forge factice (un depot nu) : sur une probe d'avant H1, le checkout, la pose de l'agent, la vraie
#     pose du superviseur (ses repertoires, son unite rechargee), la relance de l'agent ; le resultat
#     rendu au deck, PUIS la boucle qui rend la main pour la relance du superviseur — jamais relance par
#     update lui-meme ; update joue a la main, qui relance le superviseur ;
#   · l'etat de mesure, pose et leve par le geste local de l'agent, qui protege stop/restart/update ;
#     probe_update.sh joue en root pendant une mesure, qui ne touche a rien (ni fetch, ni reset, ni
#     pose, ni relance) ;
#   · describe sur trois racines (laptop, Pi, rien de lisible), les capteurs par leur nom ; sur un Mac
#     factice (les sorties de sysctl, sw_vers, vm_stat, ioreg, pmset, launchctl print et ps injectees),
#     les cles du laptop, la locale a virgule decimale, une borne de temps a chaque commande ; le reste
#     du superviseur sous Darwin est epingle par probe_superviseur_macos_test.py ;
#   · la description poussee au deck dit ou le siege joint la probe par ssh (adresse sur la route du
#     deck, port, cle d'hote) ; /info ne le dit pas ;
#   · GET /info, sans le jeton ni le contenu d'un fichier d'identifiants ; tout le reste en 404/405 ;
#   · la declaration mDNS et l'unite rendues par la pose ;
#   · status : les dernieres lignes du journal de l'unite (journalctl), un refus de droits dit absent ;
#     le HOME de claude (/proc/<pid>/environ) et son ecart a celui de la pose ; la sortie sous la borne
#     au pire cas ; describe sans le journal ;
#   · N cycles sans changement : aucun fichier ecrit, une ligne de journal.
#
# La doublure du deck rejoue le contrat de `POST /probe` du commit e6c7e21ce (corps, reponses, causes) ;
# le vrai deck est epingle par runtime/test/services/console-deck_probe_test.py.

import http.client
import importlib.util
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
SUT = os.path.join(REPO, "probe", "superviseur", "superviseur.py")
POSE = os.path.join(REPO, "probe", "superviseur", "probe_superviseur_pose.sh")
UPDATE = os.path.join(REPO, "probe", "superviseur", "probe_update.sh")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY",
           "LCARS_PROBE_ROOT"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (SUT, POSE, UPDATE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("probe_superviseur", SUT)
sv = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sv)

TMP = tempfile.mkdtemp(prefix="probe-superviseur-")
# un jeton de forge a la forme de ceux de probe-token.sock : 40 hex
JETON = "5ec2e7f00d0123456789abcdef0123456789abcd"


def ecrire(root, chemin, texte):
    p = os.path.join(root, chemin.lstrip("/"))
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as fh:
        fh.write(texte)


# ─── le faux systemctl, le faux vcgencmd ───────────────────────────────────────────────────────────

FAUX = os.path.join(TMP, "bin")
os.makedirs(FAUX)
APPELS = os.path.join(TMP, "systemctl.appels")
ETAT_UNITE = os.path.join(TMP, "systemctl.etat")
with open(os.path.join(FAUX, "systemctl"), "w") as _fh:
    _fh.write("""#!/usr/bin/env bash
etat="$(cat "$FAUX_ETAT" 2>/dev/null || echo inactive)"
case "$1" in
  show) printf 'ActiveState=%s\\nSubState=%s\\nNRestarts=0\\nLoadState=loaded\\n' "$etat" \\
          "$([[ $etat == active ]] && echo running || echo dead)"; exit 0 ;;
  start|restart) echo active > "$FAUX_ETAT" ;;
  stop) echo inactive > "$FAUX_ETAT" ;;
esac
echo "$*" >> "$FAUX_APPELS"
[[ -n "${FAUX_SORTIE:-}" ]] && echo "$FAUX_SORTIE"
exit 0
""")
with open(os.path.join(FAUX, "vcgencmd"), "w") as _fh:
    _fh.write("#!/bin/sh\n[ \"$1\" = get_throttled ] && echo throttled=0x50005\n")
UPDATE_FAUX = os.path.join(FAUX, "update")
UPDATE_APPELS = os.path.join(TMP, "update.appels")
with open(UPDATE_FAUX, "w") as _fh:
    _fh.write("#!/bin/sh\necho \"$*\" >> \"$FAUX_UPDATE\"\necho harnais : a → b\n")
# le faux journalctl : il rend le contenu de $FAUX_JOURNAL (sur stdout) et de $FAUX_JOURNAL_ERR (sur
# stderr), et sort en $FAUX_JOURNAL_CODE — le journal de l'unite, lisible ou refuse
JOURNALCTL_FAUX = os.path.join(FAUX, "journalctl")
JOURNAL_SORTIE = os.path.join(TMP, "journal.sortie")
JOURNAL_ERR = os.path.join(TMP, "journal.err")
JOURNAL_APPELS = os.path.join(TMP, "journal.appels")
with open(JOURNALCTL_FAUX, "w") as _fh:
    _fh.write("""#!/usr/bin/env bash
echo "$*" >> "$FAUX_JOURNAL_APPELS"
[[ -f "$FAUX_JOURNAL" ]] && cat "$FAUX_JOURNAL"
[[ -f "$FAUX_JOURNAL_ERR" ]] && cat "$FAUX_JOURNAL_ERR" >&2
exit "${FAUX_JOURNAL_CODE:-0}"
""")
os.environ.update(FAUX_JOURNAL=JOURNAL_SORTIE, FAUX_JOURNAL_ERR=JOURNAL_ERR,
                  FAUX_JOURNAL_APPELS=JOURNAL_APPELS)
for _f in os.listdir(FAUX):
    os.chmod(os.path.join(FAUX, _f), 0o755)
os.environ.update(FAUX_ETAT=ETAT_UNITE, FAUX_APPELS=APPELS, FAUX_UPDATE=UPDATE_APPELS)
os.environ["PATH"] = FAUX + os.pathsep + os.environ.get("PATH", "")


def appels():
    try:
        with open(APPELS) as fh:
            return fh.read().split("\n")[:-1]
    except FileNotFoundError:
        return []


def raz_appels(etat="active"):
    for p in (APPELS, UPDATE_APPELS):
        if os.path.exists(p):
            os.unlink(p)
    with open(ETAT_UNITE, "w") as fh:
        fh.write(etat + "\n")


# ─── les racines factices ──────────────────────────────────────────────────────────────────────────

def racine(profil, nom=None, hwmon_ordre=(0, 1, 2)):
    root = os.path.join(TMP, nom or profil)
    shutil.rmtree(root, ignore_errors=True)
    os.makedirs(root)
    if profil == "rien":
        return os.path.join(root, "absente")
    ecrire(root, "/proc/sys/kernel/hostname", "%s-host\n" % profil)
    ecrire(root, "/proc/sys/kernel/osrelease", "6.8.0-test\n")
    ecrire(root, "/proc/loadavg", "0.25 0.50 0.75 1/300 4242\n")
    ecrire(root, "/proc/meminfo", "MemTotal:        8000000 kB\nMemFree:  1 kB\n"
                                  "MemAvailable:    6000000 kB\nSwapTotal:   0 kB\nSwapFree: 0 kB\n")
    ecrire(root, "/sys/devices/system/cpu/online", "0-3\n")
    os.makedirs(os.path.join(root, "var/lib/lcars-probe/mesure"))
    if profil == "laptop":
        ecrire(root, "/etc/os-release", 'NAME="Ubuntu"\nPRETTY_NAME="Ubuntu 24.04.1 LTS"\n')
        ecrire(root, "/sys/class/dmi/id/product_name", "ThinkPad X1 Carbon Gen 9\n")
        ecrire(root, "/sys/class/dmi/id/sys_vendor", "LENOVO\n")
        capteurs = [("coretemp", [("Package id 0", 47000), ("Core 0", 45000)]),
                    ("acpitz", [("", 44000)]), ("nvme", [("Composite", 38850)])]
        ecrire(root, "/sys/class/power_supply/AC/type", "Mains\n")
        ecrire(root, "/sys/class/power_supply/AC/online", "1\n")
        ecrire(root, "/sys/class/power_supply/BAT0/type", "Battery\n")
        ecrire(root, "/sys/class/power_supply/BAT0/capacity", "87\n")
        ecrire(root, "/sys/class/power_supply/BAT0/status", "Charging\n")
        ecrire(root, "/sys/firmware/acpi/platform_profile", "balanced\n")
        ecrire(root, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", "powersave\n")
        ecrire(root, "/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference",
               "balance_power\n")
    else:
        ecrire(root, "/etc/os-release", 'PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"\n')
        ecrire(root, "/proc/device-tree/model", "Raspberry Pi 4 Model B Rev 1.4\0")
        capteurs = [("cpu_thermal", [("", 52350)]), ("rpi_volt", []), ("pwmfan", [])]
        ecrire(root, "/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", "ondemand\n")
    for i, (nom_c, temps) in zip(hwmon_ordre, capteurs):
        d = "/sys/class/hwmon/hwmon%d/" % i
        ecrire(root, d + "name", nom_c + "\n")
        for j, (label, v) in enumerate(temps, 1):
            ecrire(root, d + "temp%d_input" % j, "%d\n" % v)
            if label:
                ecrire(root, d + "temp%d_label" % j, label + "\n")
    ecrire(root, "/proc/4242/cmdline", "\0".join(["/home/lcars-agent/.local/bin/claude",
                                                   "--remote-control", "probe-essai", ""]))
    return root


class Horloge:
    """Le temps reel, plus ce que le superviseur a dormi : ses attentes sont notees, pas subies."""

    def __init__(self):
        self.decalage = 0.0
        self.attentes = []

    def monotonic(self):
        return time.monotonic() + self.decalage

    def sleep(self, s):
        self.attentes.append(s)
        self.decalage += s


def machine(root, journal=None, horloge=None, **kw):
    h = horloge or Horloge()
    opts = dict(root=root, sudo=[], systemctl=os.path.join(FAUX, "systemctl"), update=UPDATE_FAUX,
                vcgencmd="", uname="x86_64", forge_url="", monotonic=h.monotonic, sleep=h.sleep,
                log=(journal.append if journal is not None else (lambda _l: None)), plancher_s=0.25)
    opts.setdefault("journalctl", JOURNALCTL_FAUX)
    opts.update(kw)
    return sv.Machine("essai", **opts)


# ─── la doublure du deck ───────────────────────────────────────────────────────────────────────────

class Deck:
    """`POST /probe` : chaque appel recoit la reponse suivante du script (tenue, code, corps)."""

    def __init__(self):
        self.script = []
        self.recus = []
        deck = self

        class H(BaseHTTPRequestHandler):
            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                brut = self.rfile.read(n)
                deck.recus.append({"path": self.path, "auth": self.headers.get("Authorization"),
                                   "brut": brut, "corps": json.loads(brut.decode("utf-8")),
                                   "t": time.monotonic()})
                tenue, code, corps = (deck.script.pop(0) if deck.script
                                      else (0, 200, {"ok": True, "orders": []}))
                time.sleep(tenue)
                out = json.dumps(corps).encode("utf-8")
                try:
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(out)))
                    self.end_headers()
                    self.wfile.write(out)
                except OSError:
                    pass

            def log_message(self, *a):
                pass

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.srv.daemon_threads = True
        self.url = "http://127.0.0.1:%d" % self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def raz(self, script=()):
        self.script = list(script)
        self.recus = []


def configurer(root, deck_url, jeton=JETON, fleet="capitaine"):
    ecrire(root, sv.CONF, json.dumps({"deck": deck_url, "fleet": fleet}) + "\n")
    ecrire(root, sv.TOKEN, jeton + "\n")


VIDE = {"ok": True, "orders": []}


def ordres(*verbes):
    return {"ok": True, "orders": [{"id": "%016x" % (0xabc000 + i), "verb": v, "args": {}}
                                   for i, v in enumerate(verbes)]}


DECK = Deck()

# ═══ CRITERE 1 — la requete longue ═════════════════════════════════════════════════════════════════

check(sv.APPEL_S > 55, "appel: le client attend au-dela de 55 s (APPEL_S=%s)" % sv.APPEL_S)
check(sv.Machine("essai", root="").appel_s == sv.APPEL_S,
      "appel: c'est l'attente du service, par defaut")

R1 = racine("laptop", "c1")
configurer(R1, DECK.url)
raz_appels()
j1 = []
m1 = machine(R1, j1, appel_s=5)
s1 = sv.Superviseur(m1)
DECK.raz([(1.5, 200, ordres("status")), (0.5, 200, VIDE), (0.5, 200, VIDE)])
w1 = s1.cycle()
r0 = DECK.recus[0] if DECK.recus else {}
c0 = r0.get("corps", {})
check(r0.get("path") == "/probe" and r0.get("auth") == "token " + JETON,
      "appel: POST /probe, Authorization: token <jeton> (%s)" % r0.get("path"))
check(c0.get("name") == "essai" and c0.get("fleet") == "capitaine"
      and isinstance(c0.get("description"), dict) and c0.get("results") == [],
      "appel: nom, fleet, description (un objet), results vide au premier appel")
check(c0.get("description", {}).get("materiel", {}).get("modele") == "ThinkPad X1 Carbon Gen 9",
      "appel: la description poussee est celle de describe")
check(w1 == 0, "appel: un appel tenu 1,5 s est attendu, et ses ordres executes -> rappel aussitot")
w2 = s1.cycle()
r1 = DECK.recus[1]["corps"] if len(DECK.recus) > 1 else {}
res = r1.get("results") or [{}]
check(len(r1.get("results", [])) == 1 and res[0].get("id") == "0000000000abc000"
      and res[0].get("ok") is True and "active" in res[0].get("sortie", ""),
      "appel: le resultat de l'ordre part a l'appel suivant, dans results (%s)" % res)
check(w2 == 0, "appel: apres une reponse vide (tenue), rappel aussitot (attente %s)" % w2)
w3 = s1.cycle()
check(len(DECK.recus) == 3 and DECK.recus[2]["corps"]["results"] == [],
      "appel: un resultat rendu ne repart pas")
DECK.raz([(0, 200, VIDE)])
w4 = s1.cycle()
check(0 < w4 <= 0.25,
      "appel: une reponse vide rendue sur-le-champ ne fait pas une boucle serree (plancher %s)" % w4)

# Le terminal de la probe (M, D21) : la description poussee dit ou le siege la joint par ssh.
R_SSH = racine("laptop", "ssh")
ecrire(R_SSH, sv.SSH_HOST_KEY, "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDeLaProbe root@laptop-host\n")
configurer(R_SSH, DECK.url)
_routes = []
m_ssh = machine(R_SSH, adresse=lambda h, p: (_routes.append((h, p)), "192.168.1.42")[1])
DECK.raz([(0, 200, VIDE)])
sv.Superviseur(m_ssh).cycle()
d_ssh = DECK.recus[0]["corps"]["description"] if DECK.recus else {}
check(d_ssh.get("ssh") == {"adresse": "192.168.1.42", "port": 22,
                           "cle_hote": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHoteDeLaProbe"},
      "ssh: la description poussee porte l'adresse, le port 22 et la cle d'hote sans commentaire (%r)"
      % d_ssh.get("ssh"))
check(_routes == [("127.0.0.1", DECK.srv.server_address[1])],
      "ssh: l'adresse est celle de la route vers le deck de la configuration (%r)" % _routes)
check("ssh" not in sv.describe(m_ssh), "ssh: describe sans deck (/info, la CLI) ne la porte pas")
_s2 = sv._ssh(machine(racine("pi", "ssh-pi")), DECK.url)
check(_s2.get("adresse") == "127.0.0.1" and sv.est_absent(_s2.get("cle_hote")),
      "ssh: sans doublure, la route vers un deck en loopback donne 127.0.0.1 ; sans "
      "openssh-server, la cle d'hote se dit absente (%r)" % _s2)
check(sv.est_absent(sv._ssh(machine(R_SSH, adresse=lambda h, p: None), DECK.url)["adresse"]),
      "ssh: aucune route -> l'adresse se dit absente, rien n'est invente")

# 20 ordres -> 16 resultats, puis 4 ; une sortie de plus de 16 Kio d'octets est bornee en octets
DECK.raz([(0, 200, {"ok": True, "orders": [{"id": "x%02d" % i, "verb": "inconnu-%d" % i}
                                            for i in range(19)]
                    + [{"id": "gros", "verb": "é" * 20000}]}), (0.3, 200, VIDE), (0.3, 200, VIDE)])
s1.cycle()
s1.cycle()
s1.cycle()
lots = [len(r["corps"]["results"]) for r in DECK.recus]
check(lots == [0, 16, 4], "appel: 20 resultats partent par 16 au plus (%s)" % lots)
gros = [r for d in DECK.recus for r in d["corps"]["results"] if r["id"] == "gros"]
check(gros and len(gros[0]["sortie"].encode("utf-8")) <= 16384
      and len(gros[0]["sortie"].encode("utf-8")) > 16000,
      "appel: sortie bornee a 16 Kio EN OCTETS (%s octets)"
      % (len(gros[0]["sortie"].encode("utf-8")) if gros else None))
check(sv.borne_sortie("é" * 9000).encode("utf-8").decode("utf-8") is not None
      and len(sv.borne_sortie("é" * 9000).encode("utf-8")) <= 16384,
      "appel: la troncature ne coupe pas un caractere UTF-8")

# ═══ CRITERE 2 — les refus ne le font pas tourner en rond ══════════════════════════════════════════

def refus(code, cause):
    return (0, code, {"ok": False, "cause": cause, "why": "doublure"})


CAS = [(401, "token_refused"), (403, "not_admitted"), (502, "forge_unreachable"),
       (503, "fleet_off"), (504, "fleet_unreachable")]
for code, cause in CAS:
    R2 = racine("laptop", "c2")
    configurer(R2, DECK.url)
    h = Horloge()
    j = []
    s = sv.Superviseur(machine(R2, j, horloge=h))
    DECK.raz([refus(code, cause)] * 4 + [(0.3, 200, VIDE)])
    s.boucle(cycles=6)
    croit = all(b > a for a, b in zip(h.attentes, h.attentes[1:4]))
    check(len(DECK.recus) == 6 and len(h.attentes) == 4 and croit,
          "refus %d %s: 4 refus -> 4 attentes qui croissent (%s), 6 appels en tout (%d)"
          % (code, cause, h.attentes, len(DECK.recus)))
    lignes_refus = [x for x in j if "refus du deck" in x]
    check(len(lignes_refus) == 1 and str(code) in lignes_refus[0] and cause in lignes_refus[0]
          and len([x for x in j if "inscrite" in x]) == 1,
          "refus %d %s: la cause au journal une fois, au changement d'etat (%d lignes)"
          % (code, cause, len(j)))
    if code in (401, 403):
        check(h.attentes and h.attentes[0] >= 30,
              "refus %d: pas de boucle serree, la premiere attente est de %s s" % (code, h.attentes[:1]))

# une connexion refusee : un port ou personne n'ecoute
_s = socket.socket()
_s.bind(("127.0.0.1", 0))
PORT_MORT = _s.getsockname()[1]
_s.close()
R2 = racine("laptop", "c2")
configurer(R2, "http://127.0.0.1:%d" % PORT_MORT)
h = Horloge()
j = []
s = sv.Superviseur(machine(R2, j, horloge=h))
s.boucle(cycles=5)
check(len(h.attentes) == 4 and all(b > a for a, b in zip(h.attentes, h.attentes[1:])),
      "refus connexion refusee: les attentes croissent (%s)" % h.attentes)
check(len(j) == 1 and "injoignable" in j[0], "refus connexion refusee: une ligne de journal (%s)" % j)

# un deck muet : l'appel depasse l'attente du client
R2 = racine("laptop", "c2")
configurer(R2, DECK.url)
h = Horloge()
j = []
s = sv.Superviseur(machine(R2, j, horloge=h, appel_s=0.3))
DECK.raz([(1.0, 200, VIDE)] * 3)
s.boucle(cycles=3)
check(len(h.attentes) == 2 and h.attentes[1] > h.attentes[0] and len(j) == 1 and "pas répondu" in j[0],
      "refus deck muet: attente qui croit (%s), une ligne (%s)" % (h.attentes, j))

# le plafond, puis la remise a zero apres un appel accepte
s = sv.Superviseur(machine(R2))
w = [s.attente(503) for _ in range(12)]
check(max(w) == sv.ATTENTE_MAX_S and w == sorted(w), "refus: l'attente croit jusqu'au plafond (%s)" % w)
configurer(R2, DECK.url)
DECK.raz([refus(503, "fleet_off"), (0.3, 200, VIDE), refus(503, "fleet_off")])
w = [s.cycle(), s.cycle(), s.cycle()]
check(w[2] == sv.ATTENTE_BASE_S, "refus: apres un appel accepte, l'attente repart de la base (%s)" % w)

# une configuration incomplete : aucun appel, une ligne
R2 = racine("laptop", "c2")
ecrire(R2, sv.CONF, '{"deck": "", "fleet": ""}\n')
h = Horloge()
j = []
DECK.raz()
s = sv.Superviseur(machine(R2, j, horloge=h))
s.boucle(cycles=3)
check(not DECK.recus and len(j) == 1 and "configuration incomplète" in j[0]
      and h.attentes == sorted(h.attentes) and h.attentes[0] > 0,
      "config: incomplete -> aucun appel, une ligne, une attente qui croit (%s)" % j)

# un 400 du aux resultats ne se rejoue pas ; un texte qui porte le jeton est caviarde
R2 = racine("laptop", "c2")
configurer(R2, DECK.url)
os.environ["FAUX_SORTIE"] = "fuite " + JETON
raz_appels()
s = sv.Superviseur(machine(R2))
DECK.raz([(0, 200, ordres("start")), refus(400, "bad_results"), (0.3, 200, VIDE)])
s.cycle()
s.cycle()
s.cycle()
del os.environ["FAUX_SORTIE"]
envoye = DECK.recus[1]["corps"]["results"] if len(DECK.recus) > 1 else []
check(envoye and "<jeton>" in envoye[0]["sortie"]
      and not any(JETON.encode() in r["brut"] for r in DECK.recus),
      "jeton: une sortie qui le recopie part caviardee — aucun corps ne le porte")
check(len(DECK.recus) == 3 and DECK.recus[2]["corps"]["results"] == [],
      "refus 400 bad_results: les resultats refuses ne repartent pas")

# ═══ CRITERE 3 — les ordres ════════════════════════════════════════════════════════════════════════

R3 = racine("laptop", "c3")
m3 = machine(R3)
for verbe, attendu in (("start", "active"), ("stop", "inactive"), ("restart", "active")):
    raz_appels("inactive" if verbe != "stop" else "active")
    okv, sortie = sv.executer(m3, {"id": "1", "verb": verbe})
    check(okv and appels() == ["%s lcars-agent.service" % verbe]
          and ("systemctl %s lcars-agent.service : fait" % verbe) in sortie
          and ("maintenant %s/" % attendu) in sortie,
          "ordre %s: systemctl %s lcars-agent.service, ok, la sortie dit l'etat (%s)"
          % (verbe, verbe, sortie.splitlines()[0]))
raz_appels("active")
okv, sortie = sv.executer(m3, {"id": "1", "verb": "status"})
check(okv and appels() == [] and '"etat": "active"' in sortie and '"claude": true' in sortie
      and '"en_cours": false' in sortie,
      "ordre status: l'etat de l'unite et de l'agent, sans rien changer")
raz_appels("active")
okv, sortie = sv.executer(m3, {"id": "1", "verb": "reboot"})
check(not okv and "verbe inconnu" in sortie and appels() == []
      and not os.path.exists(UPDATE_APPELS),
      "ordre inconnu: ok false, une cause, rien d'execute (%s)" % sortie)
okv, sortie = sv.executer(m3, {"id": "1"})
check(not okv and "verbe inconnu" in sortie, "ordre sans verbe: ok false")
raz_appels("active")
s_fail = machine(R3, systemctl=os.path.join(TMP, "absent-systemctl"))
okv, sortie = sv.executer(s_fail, {"id": "1", "verb": "start"})
check(not okv and "ÉCHEC" in sortie, "ordre start: une commande en echec rend ok false (%s)"
      % sortie.splitlines()[0])


# update : une forge factice (un depot nu), un checkout qui en est le clone, le vrai probe_update.sh,
# la vraie pose du superviseur (sous une racine factice, ses commandes privilegiees doublees) et une
# fausse pose de l'agent
def git(*args, cwd=None):
    return subprocess.run(["git", "-c", "user.name=temoin", "-c", "user.email=temoin@lcars.local",
                           "-c", "init.defaultBranch=main", "-c", "protocol.file.allow=always"]
                          + list(args), cwd=cwd, check=True, capture_output=True,
                          text=True).stdout.strip()


FORGE = os.path.join(TMP, "forge.git")
SEME = os.path.join(TMP, "seme")
CHECKOUT = os.path.join(TMP, "checkout")
POSE_APPELS = os.path.join(TMP, "pose.appels")
os.environ["FAUX_POSE"] = POSE_APPELS
git("init", "-q", "--bare", FORGE)
git("init", "-q", SEME)
os.makedirs(os.path.join(SEME, "probe", "bin"))
os.makedirs(os.path.join(SEME, "probe", "superviseur"))
for _f in ("probe_update.sh", "probe_superviseur_pose.sh", "mesure_garde.sh", "superviseur.py"):
    shutil.copy(os.path.join(os.path.dirname(UPDATE), _f), os.path.join(SEME, "probe", "superviseur", _f))
ecrire(SEME, "/probe/bin/probe_pose.sh", '#!/usr/bin/env bash\necho "$*" >> "$FAUX_POSE"\n'
                                         'echo "probe_pose: agent posé"\n')
git("add", "-A", cwd=SEME)
git("commit", "-q", "-m", "v1", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
git("clone", "-q", FORGE, CHECKOUT)
V1 = git("rev-parse", "HEAD", cwd=CHECKOUT)
ecrire(SEME, "/probe/NOUVEAU", "v2\n")
git("add", "-A", cwd=SEME)
git("commit", "-q", "-m", "v2", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
V2 = git("rev-parse", "HEAD", cwd=SEME)
UPDATE_CO = os.path.join(CHECKOUT, "probe", "superviseur", "probe_update.sh")
POSE_CO = os.path.join(CHECKOUT, "probe", "superviseur", "probe_superviseur_pose.sh")

# les doublures des commandes privilegiees de la pose du superviseur (celles de
# probe_superviseur_pose.bats) ; systemctl est le faux de ce temoin, qui note ses appels
PRIV = os.path.join(TMP, "priv")
PRIV_APPELS = os.path.join(TMP, "priv.appels")
os.makedirs(PRIV)
ecrire(PRIV, "/getent", '#!/usr/bin/env bash\ncase "$1" in\n'
                        '  passwd) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/passwd" ;;\n'
                        '  group) grep -m1 "^$2:" "$LCARS_PROBE_ROOT/etc/group" ;;\n'
                        '  *) exit 2 ;;\nesac || exit 2\n')
for _c in ("useradd", "chown", "visudo"):
    ecrire(PRIV, "/" + _c, '#!/usr/bin/env bash\necho "%s $*" >> "%s"\n' % (_c, PRIV_APPELS))
for _f in os.listdir(PRIV):
    os.chmod(os.path.join(PRIV, _f), 0o755)


def probe_avant_h1(nom):
    """Une probe Linux posee avec un harnais d'avant H1 : l'agent et le superviseur poses, leur compte,
    la mesure — ni outils/, ni miroirs/, ni environnements/ ; une unite d'avant H1 (sa Description a
    change depuis), le superviseur configure."""
    r = racine("laptop", nom)
    ecrire(r, "/etc/passwd", "lcars-agent:x:1500:1500::/home/lcars-agent:/bin/bash\n"
                             "lcars-probe:x:990:990::/var/lib/lcars-probe:/usr/sbin/nologin\n")
    ecrire(r, "/etc/group", "lcars-agent:x:1500:\nlcars-probe:x:990:\n")
    ecrire(r, "/etc/systemd/system/lcars-probe.service",
           "[Unit]\nDescription=LCARS — le superviseur de la probe essai (sous lcars-probe : ordres du "
           "deck, GET /info, mDNS)\n")
    configurer(r, DECK.url)
    return r


def mode(r, chemin):
    try:
        return oct(os.stat(os.path.join(r, chemin.lstrip("/"))).st_mode & 0o7777)
    except FileNotFoundError:
        return None


def en_root(r, par_superviseur):
    """Le prefixe d'un geste joue en root sur la racine `r` : par le superviseur, sudo pose
    SUDO_USER=lcars-probe ; a la main, rien."""
    return (["env"] + ([] if par_superviseur else ["-u", "SUDO_USER"])
            + ["LCARS_PROBE_ROOT=" + r, "PATH=" + PRIV + os.pathsep + os.environ["PATH"]]
            + (["SUDO_USER=lcars-probe"] if par_superviseur else []))


def sans_poses():
    if os.path.exists(POSE_APPELS):
        os.unlink(POSE_APPELS)


# CRITERE 1 et 2 — un seul update, joue par le superviseur sur l'ordre du deck, met la probe a jour, et
# son resultat arrive au deck avant que le superviseur ne se relance
R_UP = probe_avant_h1("up")
raz_appels("active")
j_up = []
m_up = machine(R_UP, j_up, update=UPDATE_CO, sudo=en_root(R_UP, True))
s_up = sv.Superviseur(m_up)
DECK.raz([(0, 200, ordres("update")), (0, 200, VIDE), (0, 200, VIDE), (0, 200, VIDE)])
s_up.boucle(cycles=4)
with open(POSE_APPELS) as _fh:
    poses = _fh.read().split()
res_up = [r for d in DECK.recus for r in d["corps"]["results"]]
sortie = res_up[0]["sortie"] if res_up else ""
check(git("rev-parse", "HEAD", cwd=CHECKOUT) == V2,
      "ordre update: le checkout suit main de la forge (%s)" % sortie.replace("\n", " | "))
check(poses == ["essai"], "ordre update: la pose de l'agent rejouee avec le nom (%s)" % poses)
check([(d, mode(R_UP, "/var/lib/lcars-probe/" + d)) for d in ("outils", "miroirs", "environnements")]
      == [("outils", "0o2750"), ("miroirs", "0o755"), ("environnements", "0o2770")],
      "ordre update: la pose du superviseur rejouee — les repertoires des outils de l'agent existent, "
      "aux modes de probe_superviseur_pose.sh")
with open(os.path.join(R_UP, "etc/systemd/system/lcars-probe.service"), encoding="utf-8") as _fh:
    unite_up = _fh.read()
check(unite_up == subprocess.run(en_root(R_UP, True) + ["bash", POSE_CO, "--unit", "essai"],
                                 capture_output=True, text=True).stdout
      and "Restart=always" in unite_up,
      "ordre update: l'unite du superviseur est celle du harnais a jour (Restart=always : sa sortie le "
      "relance)")
check(appels() == ["restart lcars-agent.service", "daemon-reload", "enable lcars-probe.service",
                   "start lcars-probe.service"],
      "ordre update: l'agent relance, l'unite du superviseur rechargee — et le superviseur PAS relance "
      "par update, qui mourrait avec lui (%s)" % appels())
check(len(res_up) == 1 and res_up[0]["id"] == "0000000000abc000" and res_up[0]["ok"] is True
      and "harnais : %s → %s (main)" % (V1[:12], V2[:12]) in sortie and "agent relancé" in sortie
      and "superviseur reposé" in sortie and "fait (0)" in sortie,
      "ordre update: le resultat (ok, sortie) arrive au deck, a l'appel suivant (%s)"
      % sortie.replace("\n", " | "))
check(getattr(s_up, "fini", False) and len(DECK.recus) == 2,
      "ordre update: la boucle rend la main (le superviseur sort pour se relancer) juste apres l'appel "
      "qui a rendu le resultat, et pas avant (%d appels)" % len(DECK.recus))
check(any("relance après update" in l for l in j_up),
      "ordre update: le journal dit la relance (%s)" % j_up[-1:])
j_rel = []
check(sv.relancer(machine(R_UP, j_rel)) == "sortie" and "systemd (Restart=always)" in j_rel[-1],
      "ordre update: sous Linux, la relance est la sortie du superviseur — systemd le relance (%s)" % j_rel)
_d = subprocess.run([sys.executable, "-I", "-B", os.path.join(CHECKOUT, "probe", "superviseur",
                                                               "superviseur.py"), "describe", "essai"],
                    env=dict(os.environ, LCARS_PROBE_ROOT=R_UP), capture_output=True, text=True)
check(_d.returncode == 0 and json.loads(_d.stdout)["superviseur"]["harnais"]["commit"] == V2,
      "ordre update: le superviseur relance sur le checkout dit le harnais a jour (/info, describe)")

# l'ordre suivi d'autres ordres : la relance attend que leurs resultats soient rendus aussi
raz_appels("active")
R_UP2 = probe_avant_h1("up2")
s_up2 = sv.Superviseur(machine(R_UP2, update=UPDATE_FAUX))
DECK.raz([(0, 200, ordres("update", "status")), (0, 200, ordres("status")), (0, 200, VIDE),
          (0, 200, VIDE)])
s_up2.boucle(cycles=4)
check(s_up2.fini and [len(d["corps"]["results"]) for d in DECK.recus] == [0, 2, 1],
      "relance apres update: elle attend que tous les resultats dus soient rendus (%s)"
      % [len(d["corps"]["results"]) for d in DECK.recus])

# un deck qui ne prend pas le resultat : pas de relance, le resultat repart
raz_appels("active")
s_up3 = sv.Superviseur(machine(R_UP2, update=UPDATE_FAUX))
DECK.raz([(0, 200, ordres("update")), (0, 503, {"ok": False, "cause": "fleet_off"}),
          (0, 200, VIDE), (0, 200, VIDE)])
s_up3.boucle(cycles=4)
check(s_up3.fini and [len(d["corps"]["results"]) for d in DECK.recus] == [0, 1, 1],
      "relance apres update: un appel refuse ne la declenche pas, le resultat repart a l'appel suivant "
      "(%s)" % [len(d["corps"]["results"]) for d in DECK.recus])

# joue a la main en root (ssh) : update relance le superviseur lui-meme, une fois l'agent relance
raz_appels("active")
sans_poses()
r = subprocess.run(en_root(R_UP, False) + ["bash", UPDATE_CO, "essai"], capture_output=True, text=True)
check(r.returncode == 0 and appels() == ["restart lcars-agent.service", "enable lcars-probe.service",
                                         "restart lcars-probe.service"]
      and "superviseur reposé et relancé" in r.stdout,
      "update a la main: l'agent relance, puis le superviseur (son unite inchangee) (%s, %s)"
      % (appels(), r.stderr.strip()))
R_NU = racine("laptop", "nu")
raz_appels("active")
sans_poses()
r = subprocess.run(en_root(R_NU, False) + ["bash", UPDATE_CO, "essai"], capture_output=True, text=True)
check(r.returncode == 0 and appels() == ["restart lcars-agent.service"]
      and "pas posé sur cette machine" in r.stdout
      and not os.path.exists(os.path.join(R_NU, "etc/systemd/system/lcars-probe.service")),
      "update a la main, sans superviseur pose : il n'en pose pas un (%s)" % appels())

# CRITERE 3 — une mesure declaree : update joue en root ne touche a rien, ni fetch, ni reset, ni pose,
# ni relance
MESURE_UP = os.path.join(R_UP, sv.MESURE.lstrip("/"))
ecrire(R_UP, sv.MESURE, json.dumps({"depuis": "2026-11-24T10:00:00+0100", "raison": "als point 11"},
                                   ensure_ascii=False) + "\n")
ecrire(SEME, "/probe/NOUVEAU", "v3\n")
git("commit", "-q", "-am", "v3", cwd=SEME)
git("push", "-q", FORGE, "HEAD:main", cwd=SEME)
V3 = git("rev-parse", "HEAD", cwd=SEME)


def etat_racine(r):
    out = []
    for d, _sd, fs in os.walk(r):
        for f in sorted(fs):
            p = os.path.join(d, f)
            st = os.lstat(p)
            with open(p, "rb") as fh:
                out.append((p, st.st_mode, st.st_mtime_ns, fh.read()))
    return sorted(out)


for par_sv in (False, True):
    raz_appels("active")
    sans_poses()
    if os.path.exists(PRIV_APPELS):
        os.unlink(PRIV_APPELS)
    avant_r = etat_racine(R_UP)
    r = subprocess.run(en_root(R_UP, par_sv) + ["bash", UPDATE_CO, "essai"], capture_output=True,
                       text=True)
    connu = subprocess.run(["git", "-C", CHECKOUT, "cat-file", "-e", V3 + "^{commit}"],
                           capture_output=True).returncode == 0
    check(r.returncode == 1
          and "mesure en cours (depuis 2026-11-24T10:00:00+0100, raison : als point 11)" in r.stderr
          and git("rev-parse", "HEAD", cwd=CHECKOUT) == V2 and not connu
          and not os.path.exists(POSE_APPELS) and appels() == [] and not os.path.exists(PRIV_APPELS)
          and etat_racine(R_UP) == avant_r,
          "mesure declaree: update en root (%s) sort en echec sur la ligne qui la nomme ; ni fetch, ni "
          "reset, ni pose, ni relance (%s)" % ("par le superviseur" if par_sv else "a la main",
                                               r.stderr.strip()))
os.unlink(MESURE_UP)

shutil.rmtree(FORGE)
raz_appels("active")
s_ko = sv.Superviseur(m_up)
okv, sortie = sv.executer(m_up, {"id": "1", "verb": "update"})
check(not okv and "ÉCHEC" in sortie and appels() == [],
      "ordre update: une forge injoignable rend ok false, et l'agent n'est pas relance")
DECK.raz([(0, 200, ordres("update")), (0, 200, VIDE), (0, 200, VIDE)])
s_ko.boucle(cycles=3)
check(not s_ko.relance and not s_ko.fini and len(DECK.recus) == 3,
      "ordre update en echec: le superviseur ne se relance pas")

# ═══ CRITERE 3 bis — status : le journal de l'agent et le HOME de claude ════════════════════════════
# Sous Linux, le journal est celui de l'unite (journalctl, ici le faux) ; le HOME, celui de
# /proc/<pid>/environ du process `--remote-control probe-<nom>`.


def etat_status(sortie):
    """L'etat JSON de la sortie de status : entre l'en-tete et les lignes ⚠."""
    return json.loads(sortie.split("\n", 1)[1].split("\n⚠", 1)[0])


def journal_rend(entrees=None, err=None):
    for p, contenu in ((JOURNAL_SORTIE, entrees), (JOURNAL_ERR, err)):
        if os.path.exists(p):
            os.unlink(p)
        if contenu is not None:
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(contenu)
    if os.path.exists(JOURNAL_APPELS):
        os.unlink(JOURNAL_APPELS)


def journal_appels():
    try:
        with open(JOURNAL_APPELS) as fh:
            return fh.read().split("\n")[:-1]
    except FileNotFoundError:
        return []


def entrees_json(messages):
    return "".join(json.dumps({"_SYSTEMD_UNIT": "lcars-agent.service", "MESSAGE": x}) + "\n"
                   for x in messages)


RST = racine("laptop", "status")
mst = machine(RST)
ENVIRON = os.path.join(RST, "proc", "4242", "environ")


def environ(home):
    with open(ENVIRON, "wb") as fh:
        fh.write(b"LANG=C.UTF-8\0" + (b"HOME=" + home.encode() + b"\0" if home else b"") + b"USER=x\0")


# le journal lisible : les STATUS_LIGNES dernieres entrees, sans les sequences du terminal
raz_appels("active")
journal_rend(entrees_json(["ligne %02d" % i for i in range(30)] + ["\x1b[1mgras\x1b[0m\tfin"]
                          + [[104, 105]]))
environ(sv._home_pose(mst))
okv, sortie = sv.executer(mst, {"id": "1", "verb": "status"})
est = etat_status(sortie)
jst = est["journal"]
check(okv and appels() == [] and jst.get("source") == "journalctl -u lcars-agent.service"
      and journal_appels() == ["-u lcars-agent.service -n %d --no-pager -o json" % sv.STATUS_LIGNES]
      and len(jst["lignes"]) == sv.STATUS_LIGNES == 20
      and jst["lignes"][-3:] == ["ligne 29", "gras fin", "hi"] and jst["lignes"][0] == "ligne 12",
      "status (Linux): les %d dernieres lignes du journal de l'unite (journalctl), nettoyees, "
      "sans toucher systemctl (%s)" % (sv.STATUS_LIGNES, jst.get("lignes", jst)[-3:]))
# le journal refuse : journalctl sort en 0 sans entree, l'avertissement sur stderr
journal_rend(None, "Hint: You are currently not seeing messages from other users and the system.\n"
                   "      Users in groups 'adm', 'systemd-journal' can see all messages.\n"
                   "      Pass -q to turn off this notice.\n-- No entries --\n")
est = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])
check(sv.est_absent(est["journal"]) and "illisible" in est["journal"][sv.ABSENT]
      and "not seeing messages" in est["journal"][sv.ABSENT],
      "status (Linux): un journal que le compte ne lit pas se dit absent avec sa raison, jamais "
      "une liste vide (%s)" % est["journal"])
journal_rend(None, "No journal files were opened due to insufficient permissions.\n")
os.environ["FAUX_JOURNAL_CODE"] = "1"
est = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])
del os.environ["FAUX_JOURNAL_CODE"]
check(sv.est_absent(est["journal"]) and "(1)" in est["journal"][sv.ABSENT]
      and "insufficient permissions" in est["journal"][sv.ABSENT],
      "status (Linux): journalctl en echec -> journal absent, avec son code et son message (%s)"
      % est["journal"])
# aucune entree et aucun avertissement : seul un compte qui lit le journal du systeme le croit vide
journal_rend()
_voit = sv.voit_le_journal_systeme
sv.voit_le_journal_systeme = lambda _m: False
est_sans = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])
sv.voit_le_journal_systeme = lambda _m: True
est_avec = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])
sv.voit_le_journal_systeme = _voit
check(sv.est_absent(est_sans["journal"]) and "systemd-journal" in est_sans["journal"][sv.ABSENT]
      and est_avec["journal"] == {"source": "journalctl -u lcars-agent.service", "lignes": []},
      "status (Linux): sans entree ni avertissement, un compte sans droits sur le journal le dit absent ; "
      "un compte qui le lit le dit vide (%s / %s)" % (est_sans["journal"], est_avec["journal"]))

# le HOME de claude : celui que la pose ecrit, puis l'ancien HOME detourne (le cas du 04/12)
journal_rend(entrees_json(["x"]))
environ(sv._home_pose(mst))
okv, sortie = sv.executer(mst, {"id": "1", "verb": "status"})
hst = etat_status(sortie)["home"]
check(hst.get("attendu") == sv._home_pose(mst) == "/home/lcars-agent"
      and hst.get("processus") == [{"pid": 4242, "HOME": "/home/lcars-agent"}]
      and hst.get("ecarts") == [] and "⚠" not in sortie,
      "status (Linux): le HOME de claude (/proc/<pid>/environ), celui que la pose ecrit, sans ecart (%s)"
      % hst)
environ("/home/lcars-agent/.lcars-agent")
okv, sortie = sv.executer(mst, {"id": "1", "verb": "status"})
hst = etat_status(sortie)["home"]
check(okv and hst.get("ecarts") == [{"pid": 4242, "variable": "HOME",
                                      "valeur": "/home/lcars-agent/.lcars-agent"}]
      and "⚠ claude (pid 4242) tourne sous HOME = /home/lcars-agent/.lcars-agent" in sortie,
      "status (Linux): un HOME qui n'est pas celui que la pose ecrit est signale (%s)" % hst)
environ("")
hst = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])["home"]
check(sv.est_absent(hst["processus"][0]["HOME"]) and "environ" in hst["processus"][0]["HOME"][sv.ABSENT]
      and hst["ecarts"] == [],
      "status (Linux): un environnement sans HOME le dit absent (%s)" % hst["processus"])
if os.geteuid() != 0:
    os.chmod(ENVIRON, 0)
    hst = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])["home"]
    os.chmod(ENVIRON, 0o644)
    raison = hst["processus"][0]["HOME"].get(sv.ABSENT, "") if hst.get("processus") else ""
    check("/proc/4242/environ" in raison and "sans élévation" in raison and "autre compte" in raison
          and hst["ecarts"] == [],
          "status (Linux): l'environnement d'un process d'un autre compte (lcars-agent) ne se lit pas : "
          "HOME illisible, avec la raison (%s)" % raison)
os.unlink(os.path.join(RST, "proc", "4242", "cmdline"))
hst = etat_status(sv.executer(mst, {"id": "1", "verb": "status"})[1])["home"]
check(sv.est_absent(hst) and "probe-essai" in hst[sv.ABSENT],
      "status (Linux): sans process claude, le HOME se dit absent, avec la raison (%s)" % hst)
ecrire(RST, "/proc/4242/cmdline", "\0".join(["/home/lcars-agent/.local/bin/claude",
                                              "--remote-control", "probe-essai", ""]))

# la taille : au pire cas (STATUS_LIGNES lignes de longueur maximale, chaque caractere echappe en
# JSON, la mesure et le HOME au plus long), la sortie n'est pas tronquee par borne_sortie
ecrire(RST, sv.MESURE, json.dumps({"depuis": '"' * 500, "raison": "\U0001F600" * 500}, ensure_ascii=False))
environ("/" + "\\" * 400)
journal_rend(entrees_json(["\\" * 300] * 40))
okv, sortie = sv.executer(mst, {"id": "1", "verb": "status"})
borne = sv.borne_sortie(sortie)
est = etat_status(borne)
check(okv and borne == sortie and len(sortie.encode("utf-8")) <= sv.SORTIE_MAX
      and len(est["journal"]["lignes"]) == sv.STATUS_LIGNES and "omises" not in est["journal"]
      and all(len(x.encode("utf-8")) <= sv.STATUS_LIGNE_OCTETS for x in est["journal"]["lignes"])
      and est["mesure"].get("raison") == "\U0001F600" * 500 and est["mesure"].get("depuis") == '"' * 500,
      "status: au pire cas, %d lignes de %d octets, la sortie (%d octets) reste sous %d sans etre tronquee"
      % (sv.STATUS_LIGNES, sv.STATUS_LIGNE_OCTETS, len(sortie.encode("utf-8")), sv.SORTIE_MAX))
# au-dela (des lignes plus longues que la borne), les plus anciennes sont retirees, jamais le JSON coupe
_ligne_octets = sv.STATUS_LIGNE_OCTETS
sv.STATUS_LIGNE_OCTETS = 2000
journal_rend(entrees_json(["%02d" % i + "\\" * 1998 for i in range(40)]))
okv, sortie = sv.executer(mst, {"id": "1", "verb": "status"})
sv.STATUS_LIGNE_OCTETS = _ligne_octets
est = etat_status(sortie)
check(okv and sv.borne_sortie(sortie) == sortie and len(sortie.encode("utf-8")) <= sv.SORTIE_MAX
      and est["journal"].get("omises", 0) > 0
      and len(est["journal"]["lignes"]) + est["journal"]["omises"] == sv.STATUS_LIGNES
      and est["journal"]["lignes"][-1].startswith("39"),
      "status: une sortie qui depasserait la borne perd ses plus anciennes lignes du journal, comptees "
      "(%s omises), jamais le JSON coupe" % est["journal"].get("omises"))
os.unlink(os.path.join(RST, sv.MESURE.lstrip("/")))

# /info et describe ne portent pas le journal : status seul le lit
journal_rend(entrees_json(["MARQUEUR-DU-JOURNAL"]))
_d = json.dumps(sv.describe(mst), ensure_ascii=False)
check("MARQUEUR-DU-JOURNAL" not in _d and journal_appels() == []
      and "journal" not in sv.describe(mst)["agent"],
      "status: describe (la description de /info et du deck) ne lit ni ne porte le journal de l'agent")
journal_rend()

# ═══ CRITERE 4 — l'etat « mesure en cours » ═════════════════════════════════════════════════════════

R4 = racine("laptop", "c4")
configurer(R4, DECK.url)
env4 = dict(os.environ, LCARS_PROBE_ROOT=R4)


def geste(*args):
    return subprocess.run([sys.executable, "-B", SUT, "mesure"] + list(args), env=env4,
                          capture_output=True, text=True)


g = geste("pose", "bench", "als")
fichier = os.path.join(R4, sv.MESURE.lstrip("/"))
check(g.returncode == 0 and os.path.isfile(fichier) and json.loads(g.stdout)["en_cours"] is True
      and (os.stat(fichier).st_mode & 0o777) == 0o644,
      "mesure: le geste local la pose (fichier 0644, sans reseau ni jeton) — %s" % g.stdout.strip())
m4 = machine(R4)
d4 = sv.describe(m4)
check(d4["mesure"] == {"en_cours": True, "depuis": d4["mesure"].get("depuis"), "raison": "bench als"}
      and d4["mesure"].get("depuis"), "mesure: describe la porte, avec sa raison (%s)" % d4["mesure"])
for verbe in ("stop", "restart", "update"):
    raz_appels("active")
    okv, sortie = sv.executer(m4, {"id": "1", "verb": verbe})
    check(not okv and "mesure_en_cours" in sortie and appels() == []
          and not os.path.exists(UPDATE_APPELS),
          "mesure posee: %s refuse, cause nommee, rien n'agit sur l'agent" % verbe)
for verbe in ("start", "status"):
    raz_appels("inactive")
    okv, sortie = sv.executer(m4, {"id": "1", "verb": verbe})
    check(okv, "mesure posee: %s reste permis" % verbe)
DECK.raz([(0.3, 200, VIDE)])
sv.Superviseur(m4).cycle()
check(DECK.recus and DECK.recus[0]["corps"]["description"]["mesure"]["en_cours"] is True,
      "mesure: la description poussee au deck la porte")
_srv4 = sv.serveur_info(machine(R4, port=0), hote="127.0.0.1")
threading.Thread(target=_srv4.serve_forever, daemon=True).start()
_c = http.client.HTTPConnection("127.0.0.1", _srv4.server_address[1], timeout=5)
_c.request("GET", "/info")
_info4 = json.loads(_c.getresponse().read())
_c.close()
_srv4.shutdown()
check(_info4["mesure"]["en_cours"] is True, "mesure: /info la porte")
g = geste("leve")
check(g.returncode == 0 and not os.path.exists(fichier) and json.loads(g.stdout)["en_cours"] is False,
      "mesure: le geste local la leve")
for verbe, attendu in (("stop", ["stop lcars-agent.service"]),
                       ("restart", ["restart lcars-agent.service"])):
    raz_appels("active")
    okv, _ = sv.executer(m4, {"id": "1", "verb": verbe})
    check(okv and appels() == attendu, "mesure levee: %s agit (%s)" % (verbe, appels()))
raz_appels("active")
okv, _ = sv.executer(m4, {"id": "1", "verb": "update"})
with open(UPDATE_APPELS) as _fh:
    check(okv and _fh.read().split() == ["essai"], "mesure levee: update agit")
check(geste("leve").returncode == 0, "mesure: la lever deux fois n'est pas une erreur")
check(geste("etat").returncode == 0 and json.loads(geste("etat").stdout) == {"en_cours": False},
      "mesure: etat la lit")

# ═══ CRITERE 5 — describe ══════════════════════════════════════════════════════════════════════════

CHAMPS = ("nom", "hote", "materiel", "architecture", "os", "memoire", "charge", "temperature",
          "bridage", "alimentation", "energie", "disque", "mesure", "agent", "forge")
raz_appels("active")
dl = sv.describe(machine(racine("laptop", "c5l")))
check(all(c in dl for c in CHAMPS), "describe laptop: tous les champs (%s)"
      % [c for c in CHAMPS if c not in dl])
check(dl["materiel"] == {"modele": "ThinkPad X1 Carbon Gen 9", "fabricant": "LENOVO",
                         "source": "/sys/class/dmi/id/product_name"},
      "describe laptop: le materiel par product_name (%s)" % dl["materiel"])
check(dl["temperature"]["cpu_c"] == 47.0 and dl["temperature"]["cpu_source"] == "coretemp"
      and dl["temperature"]["capteurs"]["nvme"] == {"Composite": 38.85},
      "describe laptop: la temperature du processeur par le nom du capteur (%s)" % dl["temperature"])
check(dl["alimentation"] == {"secteur": True, "batteries": [
    {"nom": "BAT0", "charge_pct": 87, "etat": "Charging"}]},
    "describe laptop: secteur et batterie (%s)" % dl["alimentation"])
check(dl["energie"] == {"profil_plateforme": "balanced", "gouverneur": "powersave",
                        "preference_energie": "balance_power"},
      "describe laptop: le profil d'energie (%s)" % dl["energie"])
check(sv.est_absent(dl["bridage"]), "describe laptop: sans vcgencmd, le bridage est absent")
check(dl["charge"] == {"1m": 0.25, "5m": 0.5, "15m": 0.75, "cpus": 4}
      and dl["memoire"]["total_kio"] == 8000000 and dl["memoire"]["disponible_kio"] == 6000000
      and dl["os"] == {"nom": "Ubuntu 24.04.1 LTS", "noyau": "6.8.0-test"}
      and dl["architecture"] == "x86_64" and dl["hote"] == "laptop-host",
      "describe laptop: charge, memoire, OS, architecture, hote")
check(dl["disque"]["chemin"] == "/" and dl["disque"]["total_kio"] > 0
      and 0 <= dl["disque"]["libre_kio"] <= dl["disque"]["total_kio"], "describe laptop: le disque")
check(dl["agent"] == {"unite": {"etat": "active", "sous_etat": "running", "chargee": "loaded",
                                "relances": 0}, "claude": True}
      and dl["mesure"] == {"en_cours": False},
      "describe laptop: l'etat de l'agent (unite et process) et de mesure (%s)" % dl["agent"])
check(sv.est_absent(dl["forge"]), "describe: sans remote origin, la forge est absente")
melange = sv.describe(machine(racine("laptop", "c5m", hwmon_ordre=(7, 2, 4))))
check(melange["temperature"] == dl["temperature"],
      "describe: les capteurs par leur nom — une autre numerotation hwmon, la meme mesure")

dp = sv.describe(machine(racine("pi", "c5p"), vcgencmd=os.path.join(FAUX, "vcgencmd"),
                         uname="aarch64"))
check(dp["materiel"] == {"modele": "Raspberry Pi 4 Model B Rev 1.4",
                         "source": "/proc/device-tree/model"},
      "describe Pi: le modele du Pi, sans product_name (%s)" % dp["materiel"])
check(dp["temperature"]["cpu_source"] == "cpu_thermal" and dp["temperature"]["cpu_c"] == 52.35,
      "describe Pi: cpu_thermal par son nom (%s)" % dp["temperature"])
check(dp["bridage"]["brut"] == "0x50005" and dp["bridage"]["maintenant"]["sous_tension"] is True
      and dp["bridage"]["maintenant"]["bride"] is True
      and dp["bridage"]["maintenant"]["frequence_plafonnee"] is False
      and dp["bridage"]["depuis_demarrage"]["sous_tension"] is True,
      "describe Pi: vcgencmd get_throttled lu et decode (%s)" % dp["bridage"])
check(sv.est_absent(dp["alimentation"]) and dp["energie"]["gouverneur"] == "ondemand"
      and sv.est_absent(dp["energie"]["profil_plateforme"]) and dp["architecture"] == "aarch64",
      "describe Pi: ni secteur ni batterie declares -> absent ; le gouverneur sans profil")

raz_appels("active")
dr = sv.describe(machine(racine("rien"), systemctl=os.path.join(TMP, "absent-systemctl")))
absents = [c for c in ("hote", "materiel", "memoire", "charge", "temperature", "bridage",
                       "alimentation", "energie", "disque", "forge") if sv.est_absent(dr[c])]
check(len(absents) == 10, "describe rien: chaque mesure se dit absente (%s)" % absents)
check(sv.est_absent(dr["os"]["nom"]) and sv.est_absent(dr["os"]["noyau"])
      and sv.est_absent(dr["agent"]["unite"]) and sv.est_absent(dr["agent"]["claude"])
      and dr["mesure"] == {"en_cours": False},
      "describe rien: OS, agent absents explicitement ; aucune mesure declaree")
check(all(isinstance(v[sv.ABSENT], str) and v[sv.ABSENT] for v in
          (dr[c] for c in absents)), "describe rien: chaque absence dit pourquoi")

# ─── describe sur un Mac factice : les sorties des commandes injectees ────────────────────────────
# Les sorties sont celles du releve de macbenth (Mac mini M1, 23/11), sous sa locale francaise —
# `vm.loadavg` et `vm.swapusage` a virgule decimale —, et la forme documentee des autres.

SYSCTL_MACMINI = {
    "kern.hostname": "StarGazer", "kern.osrelease": "27.2.0", "hw.model": "Macmini9,1",
    "hw.memsize": "8589934592", "hw.activecpu": "8", "vm.loadavg": "{ 1,92 1,88 1,63 }",
    "vm.swapusage": "total = 1024,00M  used = 300,50M  free = 723,50M  (encrypted)",
    "hw.perflevel0.name": "Performance", "hw.perflevel0.physicalcpu": "4",
    "hw.perflevel1.name": "Efficiency", "hw.perflevel1.physicalcpu": "4"}
SW_VERS_SORTIE = "ProductName:\t\tmacOS\nProductVersion:\t\t27.2.1\nBuildVersion:\t\t26B131\n"
VM_STAT_SORTIE = """Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                3539.
Pages active:                            115230.
Pages inactive:                          112718.
Pages speculative:                         2380.
Pages throttled:                              0.
Pages wired down:                         79330.
Pages purgeable:                           1234.
"Translation faults":                 123456789.
Pages stored in compressor:              201234.
Pages occupied by compressor:             60123.
"""
IOREG_SORTIE = """+-o Macmini9,1  <class IOPlatformExpertDevice, id 0x100000202, registered, matched, active>
    {
      "manufacturer" = <"Apple Inc.">
      "compatible" = <"Macmini9,1","AppleARM">
      "model" = <"Macmini9,1">
      "IOPlatformSerialNumber" = "C07NUMEROSERIE"
    }
"""
BATT_SECTEUR = "Now drawing from 'AC Power'\n"
BATT_MACBOOK = ("Now drawing from 'Battery Power'\n"
                " -InternalBattery-0 (id=4653155)\t76%; discharging; 5:12 remaining present: true\n")
PMSET_SORTIE = """System-wide power settings:
Currently in use:
 standby              0
 Sleep On Power Button 1
 powernap             1
 disksleep            10
 sleep                0 (sleep prevented by caffeinate)
 displaysleep         10
 lowpowermode         0
 womp                 1
"""
# `launchctl print gui/<uid>/lcars-agent` : les lignes du job a un niveau d'indentation, et des blocs
# imbriques qui portent leur propre `state` (celui-ci ne doit pas etre lu)
LAUNCHCTL_PRINT = """gui/<uid>/lcars-agent = {
\tactive count = 1
\tpath = /Users/<humain>/Library/LaunchAgents/lcars-agent.plist
\ttype = LaunchAgent
\tstate = running

\tprogram = /opt/homebrew/bin/bash
\tendpoints = {
\t\tstate = active
\t}
\truns = 3
\tpid = 4242
\tlast exit code = 3
\tspawn type = interactive (4)
}
"""
PS_SORTIE = ("/opt/homebrew/bin/bash /Users/<humain>/lcars-fleet/probe/bin/probe_launch.sh essai\n"
             "/Users/<humain>/.local/bin/claude --remote-control probe-essai2 --session-id x\n"
             "/Users/<humain>/.local/bin/claude --remote-control probe-essai --session-id 1234\n"
             "/Users/<humain>/.local/bin/claude\n")


class Mac:
    """Un Mac factice : il rend la sortie de chaque commande et note chaque appel (argv, timeout, env).
    Son sysctl s'arrete au premier nom inconnu, comme celui de FreeBSD dont il vient."""

    def __init__(self, sysctl=None, batt=BATT_SECTEUR):
        self.sysctl = dict(SYSCTL_MACMINI if sysctl is None else sysctl)
        self.batt = batt
        self.appels = []

    def __call__(self, argv, timeout, env):
        self.appels.append((argv, timeout, env))
        if argv[0] == "/usr/sbin/sysctl":
            lignes = []
            for nom in argv[1:]:
                if nom not in self.sysctl:
                    return 1, "\n".join(lignes + ["sysctl: unknown oid '%s'" % nom]) + "\n"
                lignes.append("%s: %s" % (nom, self.sysctl[nom]))
            return 0, "\n".join(lignes) + "\n"
        sorties = {("/usr/bin/sw_vers",): SW_VERS_SORTIE, ("/usr/bin/vm_stat",): VM_STAT_SORTIE,
                   ("/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice"): IOREG_SORTIE,
                   ("/usr/bin/pmset", "-g", "batt"): self.batt, ("/usr/bin/pmset", "-g"): PMSET_SORTIE,
                   ("/bin/launchctl", "print", "gui/%d/lcars-agent" % os.getuid()): LAUNCHCTL_PRINT,
                   ("/bin/ps", "-axww", "-o", "args="): PS_SORTIE}
        if tuple(argv) in sorties:
            return 0, sorties[tuple(argv)]
        return 127, "%s : No such file or directory" % argv[0]


# La racine est celle d'un laptop, son jeton pose : une valeur lue sous /proc ou /sys au lieu des
# commandes du Mac se verrait (hote laptop-host, 4 cpus, coretemp, l'agent vivant).
RMAC = racine("laptop", "c5mac")
configurer(RMAC, DECK.url)
mac = Mac()
dm = sv.describe(machine(RMAC, systeme="Darwin", commande=mac, uname="arm64"))
check(dm["hote"] == "StarGazer" and dm["architecture"] == "arm64",
      "describe Mac: l'hote par sysctl kern.hostname (%s)" % dm["hote"])
check(dm["materiel"] == {"modele": "Macmini9,1", "fabricant": "Apple Inc.",
                         "source": "sysctl hw.model"},
      "describe Mac: le modele par sysctl hw.model, le fabricant par ioreg (%s)" % dm["materiel"])
check("C07NUMEROSERIE" not in json.dumps(dm), "describe Mac: le numero de serie d'ioreg ne sort pas")
check(dm["os"] == {"nom": "macOS 27.2.1 (26B131)", "noyau": "27.2.0"},
      "describe Mac: OS par sw_vers, noyau par sysctl kern.osrelease (%s)" % dm["os"])
check(dm["memoire"] == {"total_kio": 8388608, "disponible_kio": (3539 + 112718 + 2380) * 16,
                        "swap_total_kio": 1048576, "swap_libre_kio": 740864},
      "describe Mac: memoire en Kio — hw.memsize, vm_stat en pages de 16 Ko, vm.swapusage (%s)"
      % dm["memoire"])
check(dm["charge"] == {"1m": 1.92, "5m": 1.88, "15m": 1.63, "cpus": 8,
                       "coeurs": {"performance": 4, "efficacite": 4}}
      and all(type(dm["charge"][k]) is float for k in ("1m", "5m", "15m")),
      "describe Mac: « { 1,92 1,88 1,63 } » (virgule decimale) -> des flottants justes ; "
      "4 coeurs P et 4 coeurs E (%s)" % dm["charge"])
check(dm["alimentation"] == {"secteur": True, "batteries": []},
      "describe Mac: un Mac mini sur secteur, sans batterie -> liste vide (%s)" % dm["alimentation"])
check(dm["energie"]["profil_plateforme"] == "lowpowermode 0" and dm["energie"]["veille_min"] == 0
      and sv.est_absent(dm["energie"]["gouverneur"])
      and sv.est_absent(dm["energie"]["preference_energie"]),
      "describe Mac: l'energie par pmset -g, sans gouverneur cpufreq (%s)" % dm["energie"])
check(dm["disque"]["chemin"] == "/" and dm["disque"]["total_kio"] > 0,
      "describe Mac: le disque de la racine")
absents_mac = {c: dm[c][sv.ABSENT] for c in ("temperature", "bridage") if sv.est_absent(dm[c])}
absents_mac.update({"agent." + c: v[sv.ABSENT] for c, v in dm["agent"].items() if sv.est_absent(v)})
check(sorted(absents_mac) == ["bridage", "temperature"]
      and all("macOS" in r and "/proc" not in r and "/sys" not in r and "systemctl show" not in r
              for r in absents_mac.values()),
      "describe Mac: temperature et bridage absents, la raison le dit pour macOS, sans chemin Linux "
      "(%s)" % absents_mac)
check(dm["agent"] == {"unite": {"job": "gui/%d/lcars-agent" % os.getuid(), "etat": "running",
                                "pid": 4242, "lancements": 3, "derniere_sortie": "3", "halt": False},
                      "claude": True},
      "describe Mac: l'etat de l'agent par launchctl print (le state du job, pas celui d'un bloc "
      "imbrique) et son process par ps, argv --remote-control probe-essai (%s)" % dm["agent"])
check(not any(isinstance(v, str) and ("/proc" in v or "/sys/" in v)
              for v in json.dumps(dm).split('"')),
      "describe Mac: aucune raison ne nomme un chemin Linux")
check(JETON not in json.dumps(dm) and "capitaine" not in json.dumps(dm),
      "describe Mac: ni le jeton ni la configuration")

# Aucune cle du laptop n'est retiree ni renommee, et chaque valeur garde son type. Un champ que le
# Mac ne sait pas lire sans root (temperature, bridage) compte par sa cle de premier niveau.
ENTIERS_ABSENTS_PERMIS = ("temperature", "bridage")
manques, types = [], []
for c, vl in dl.items():
    if c not in dm:
        manques.append(c)
        continue
    vm = dm[c]
    if not isinstance(vl, dict) or sv.est_absent(vl) or (c in ENTIERS_ABSENTS_PERMIS
                                                          and sv.est_absent(vm)):
        continue
    if not isinstance(vm, dict) or sv.est_absent(vm):
        manques.append(c + ".*")
        continue
    manques += ["%s.%s" % (c, k) for k in vl if k not in vm]
    types += ["%s.%s" % (c, k) for k in vl if k in vm and not sv.est_absent(vm[k])
              and not sv.est_absent(vl[k]) and type(vm[k]) is not type(vl[k])]
check(not manques, "describe Mac: les cles de premier et de second niveau du laptop sont toutes la "
      "(manquent : %s)" % manques)
check(not types, "describe Mac: chaque valeur garde le type de son equivalent Linux (%s)" % types)

# Chaque commande lancee : bornee en temps, fournie par macOS (rien de brew), sous la locale C.
check(len(mac.appels) == 8 and all(
    isinstance(t, (int, float)) and 0 < t <= 2 for _, t, _ in mac.appels),
      "describe Mac: 8 commandes, chacune avec un timeout de 2 s au plus (%s)"
      % [(a[0], t) for a, t, _ in mac.appels])
check(all(a[0].startswith(("/usr/bin/", "/usr/sbin/", "/bin/")) for a, _, _ in mac.appels),
      "describe Mac: des commandes de macOS, par leur chemin (%s)" % [a[0] for a, _, _ in mac.appels])
check(all(e and e.get("LC_ALL") == "C" for _, _, e in mac.appels),
      "describe Mac: chaque commande sous la locale C")
_t0 = time.monotonic()
_code, _ = sv.Machine("essai", root="").run(["sleep", "5"], timeout=0.3, env=dict(os.environ))
check(_code == 124 and time.monotonic() - _t0 < 3,
      "describe Mac: le timeout d'une commande l'interrompt vraiment (%d)" % _code)
_j = []
_code, _sortie = sv.Machine("essai", root="", log=_j.append).run(["sleep", "5"], timeout=0.3)
check(_code == 124 and "(interrompu après 0 s)" in _sortie and len(_j) == 1
      and "sans réponse après 0.3 s" in _j[0] and _j[0].endswith(": sleep 5"),
      "delai: une commande qui ne rend pas la main se dit au journal, avec la commande (%s)" % _j)

# Un MacBook rend sa batterie ; un Mac Intel (sans hw.perflevel*) garde le reste.
dmb = sv.describe(machine(RMAC, systeme="Darwin", commande=Mac(batt=BATT_MACBOOK)))
check(dmb["alimentation"] == {"secteur": False, "batteries": [
    {"nom": "InternalBattery-0", "charge_pct": 76, "etat": "discharging"}]}
      and set(dmb["alimentation"]["batteries"][0]) == set(dl["alimentation"]["batteries"][0]),
      "describe MacBook: sur batterie, la batterie rendue avec les cles de Linux (%s)"
      % dmb["alimentation"])
intel = {k: v for k, v in SYSCTL_MACMINI.items() if not k.startswith("hw.perflevel")}
dmi = sv.describe(machine(RMAC, systeme="Darwin", commande=Mac(sysctl=intel)))
check(sv.est_absent(dmi["charge"]["coeurs"]) and "hw.perflevel" in dmi["charge"]["coeurs"][sv.ABSENT]
      and dmi["charge"]["1m"] == 1.92 and dmi["memoire"]["total_kio"] == 8388608
      and dmi["hote"] == "StarGazer",
      "describe Mac Intel: sysctl s'arrete a hw.perflevel0 -> coeurs absent, le reste lu (%s)"
      % dmi["charge"])
dmr = sv.describe(machine(RMAC, systeme="Darwin", commande=lambda a, t, e: (127, "absent")))
raisons = [dmr[c][sv.ABSENT] for c in ("hote", "materiel", "alimentation", "energie")]
check(all(sv.est_absent(dmr[c]) for c in ("hote", "materiel", "alimentation", "energie"))
      and sv.est_absent(dmr["os"]["nom"]) and sv.est_absent(dmr["memoire"]["disponible_kio"])
      and sv.est_absent(dmr["charge"])
      and "sysctl kern.hostname" in raisons[0] and "sysctl hw.model" in raisons[1]
      and "pmset -g batt" in raisons[2] and "pmset -g" in raisons[3]
      and "sw_vers" in dmr["os"]["nom"][sv.ABSENT]
      and "vm_stat" in dmr["memoire"]["disponible_kio"][sv.ABSENT],
      "describe Mac muet: chaque champ absent, la raison nomme la commande macOS (%s)" % raisons)

# la joignabilite de la forge : une connexion, gardee FORGE_TTL_S
_ecoute = socket.socket()
_ecoute.bind(("127.0.0.1", 0))
_ecoute.listen(4)
hf = Horloge()
mf = machine(racine("laptop", "c5f"), forge_url="http://u:secret@127.0.0.1:%d/fleet/lcars-fleet.git"
             % _ecoute.getsockname()[1], horloge=hf)
f1 = sv.describe(mf)["forge"]
_ecoute.close()
f2 = sv.describe(mf)["forge"]
hf.sleep(sv.FORGE_TTL_S)
f3 = sv.describe(mf)["forge"]
check(f1["joignable"] is True and f2 == f1 and f3["joignable"] is False,
      "describe: la forge joignable, mesure gardee %d s puis refaite (%s / %s)"
      % (sv.FORGE_TTL_S, f1, f3))
check("secret" not in json.dumps(f1) and f1["url"].startswith("http://127.0.0.1:"),
      "describe: l'URL de la forge sans ses identifiants (%s)" % f1["url"])
check(len(json.dumps(dl, separators=(",", ":"), ensure_ascii=False).encode()) < 64 * 1024,
      "describe: sous la borne de 64 Kio du deck")
gonfle = dict(dl, temperature={"capteurs": {"x" * 70000: {}}})
check(len(json.dumps(sv.borne_description(gonfle), separators=(",", ":")).encode())
      <= sv.DESCRIPTION_MAX, "describe: une description trop grosse est ramenee sous la borne")
# le partage de chaque probe ne revient pas (#571) ; le role master, si (#586) : une probe qui ne le
# porte pas le dit, et la forme bornee le garde (sans lui, le deck ne donnerait plus l'URL du depot)
_reduite = sv.borne_description(dict(dl, agent={"x" * 70000: 1}))
check("partage" not in dl and dl.get("master", {}).get("role") is False and "url" not in dl["master"]
      and set(_reduite) == {"schema", "nom", "mesure", "trop_grosse", "master"},
      "describe: pas de partage ; le role master non pose se dit, la forme reduite le garde (%s)"
      % sorted(_reduite))

# ═══ CRITERE 6 — GET /info ═════════════════════════════════════════════════════════════════════════

R6 = racine("laptop", "c6")
MARQUE_CONF = "conf-marque-7f3a"
MARQUE_CRED = "marque-identifiants-9c1e"
ecrire(R6, sv.CONF, json.dumps({"deck": "http://%s:1" % MARQUE_CONF, "fleet": MARQUE_CONF}))
ecrire(R6, sv.TOKEN, JETON + "\n")
ecrire(R6, "/home/lcars-agent/.claude/.credentials.json",
       json.dumps({"claudeAiOauth": {"accessToken": MARQUE_CRED}}))
_srv = sv.serveur_info(machine(R6, port=0), hote="127.0.0.1")
threading.Thread(target=_srv.serve_forever, daemon=True).start()
PORT6 = _srv.server_address[1]


def demande(methode, chemin, corps=None):
    c = http.client.HTTPConnection("127.0.0.1", PORT6, timeout=5)
    c.request(methode, chemin, body=corps)
    r = c.getresponse()
    out = (r.status, r.getheader("Allow"), r.read())
    c.close()
    return out


code, _, brut = demande("GET", "/info")
info = json.loads(brut)
check(code == 200 and info["nom"] == "essai" and info["materiel"]["modele"].startswith("ThinkPad"),
      "info: GET /info rend describe (%d)" % code)
check(JETON.encode() not in brut and MARQUE_CONF.encode() not in brut
      and MARQUE_CRED.encode() not in brut,
      "info: ni le jeton, ni la configuration, ni le contenu de .credentials.json dans la reponse")
# une probe qui ne porte pas le role master ne sert aucun depot : seul /info repond (le depot du
# master, probe_superviseur_depot_test.py)
check("partage" not in info and info.get("master", {}).get("role") is False,
      "info: /info n'annonce pas de partage, et dit le role master non pose (%s)" % info.get("master"))
for chemin in ("/partage/depot.txt", "/depot/depot.txt", "/depot/"):
    code, allow, _ = demande("PUT", chemin, corps=b"x")
    check(code == 405 and allow == "GET",
          "info: sans le role master, PUT %s -> 405, Allow: GET — la probe ne recoit rien" % chemin)
for chemin in ("/depot/", "/depot/x.bin", "/partage/"):
    code, _, _ = demande("GET", chemin)
    check(code == 404, "info: sans le role master, GET %s -> 404 — aucun depot servi" % chemin)
for methode in ("POST", "PUT", "DELETE", "PATCH", "OPTIONS", "FAIRE"):
    code, allow, brut = demande(methode, "/info", corps=b'{"verb": "stop"}')
    check(code == 405 and allow == "GET",
          "info: %s /info -> 405, Allow: GET (la probe n'accepte aucun ordre entrant)" % methode)
for chemin in ("/", "/probe", "/info/../etc/passwd", "/orders"):
    code, _, _ = demande("GET", chemin)
    check(code == 404, "info: GET %s -> 404" % chemin)
code, _, brut = demande("POST", "/probe", corps=b"{}")
check(code == 405 and JETON.encode() not in brut, "info: POST /probe -> 405")
_srv.shutdown()

# ═══ CRITERE 7 — l'annonce mDNS ════════════════════════════════════════════════════════════════════

avahi = subprocess.run(["bash", POSE, "--avahi", "essai"], capture_output=True, text=True)
unite = subprocess.run(["bash", POSE, "--unit", "essai"], capture_output=True, text=True).stdout
try:
    svc = ET.fromstring(avahi.stdout).find("service")
except ET.ParseError as exc:
    svc = None
    print("FAIL: avahi: XML illisible — %s" % exc)
    ok = False
txt = [t.text for t in svc.findall("txt-record")] if svc is not None else []
port_avahi = svc.findtext("port") if svc is not None else None
check(avahi.returncode == 0 and svc is not None and svc.findtext("type") == "_lcars-probe._tcp",
      "mdns: le type de service est _lcars-probe._tcp (D9)")
check("name=essai" in txt, "mdns: le TXT porte le nom de la probe (%s)" % txt)
check(port_avahi and (" run essai --port %s\n" % port_avahi) in unite
      and int(port_avahi) == sv.PORT_DEFAUT,
      "mdns: le port annonce est celui que l'unite donne au serveur (%s)" % port_avahi)

# ═══ CRITERE 8 — il ne pese rien ═══════════════════════════════════════════════════════════════════

lignes = unite.splitlines()
nice = [x for x in lignes if x.startswith("Nice=")]
check(len(nice) == 1 and int(nice[0][5:]) > 0, "leger: Nice= positif dans l'unite (%s)" % nice)
check("IOSchedulingClass=idle" in lignes, "leger: E/S en classe idle dans l'unite")


def photo(*racines):
    vu = {}
    for r in racines:
        for d, _, fichiers in os.walk(r):
            for f in fichiers + [""]:
                p = os.path.join(d, f)
                st = os.lstat(p)
                vu[p] = (st.st_mtime_ns, st.st_size)
    return vu


R8 = racine("laptop", "c8")
configurer(R8, DECK.url)
avant = photo(R8, os.path.dirname(SUT))
h8 = Horloge()
j8 = []
DECK.raz([(0.3, 200, VIDE)] * 6)
s8 = sv.Superviseur(machine(R8, j8, horloge=h8))
s8.boucle(cycles=6)
check(len(DECK.recus) == 6 and h8.attentes == [],
      "leger: 6 cycles, aucune attente entre deux appels tenus — la seule attente est l'appel")
check(photo(R8, os.path.dirname(SUT)) == avant,
      "leger: 6 cycles sans changement d'etat n'ecrivent aucun fichier (racine et checkout)")
check(len(j8) == 1 and "inscrite" in j8[0], "leger: une ligne de journal pour 6 cycles (%s)" % j8)
DECK.raz([refus(503, "fleet_off")] * 6)
s8.boucle(cycles=6)
check(photo(R8, os.path.dirname(SUT)) == avant and len(j8) == 2,
      "leger: 6 refus identiques, aucun fichier, une ligne de plus (%d)" % len(j8))
sortie_cli = subprocess.run([sys.executable, "-B", SUT, "describe", "essai"],
                            env=dict(os.environ, LCARS_PROBE_ROOT=R8), capture_output=True,
                            text=True)
check(sortie_cli.returncode == 0 and json.loads(sortie_cli.stdout)["nom"] == "essai"
      and photo(R8, os.path.dirname(SUT)) == avant,
      "leger: describe en ligne de commande n'ecrit rien non plus")

DECK.srv.shutdown()
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(0 if ok else 1)
