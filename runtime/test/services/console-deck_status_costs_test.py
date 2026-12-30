#!/usr/bin/env python3
# La page Statut du deck montre le cout de chaque projet (`GET /api/costs` du deck d'observation,
# `Fleet.Observation.Costs`).
#
# CE QUI EST EPINGLE :
#   · `fleet_costs` lit `/api/costs` avec le delai des autres lectures du deck, et une lecture ratee
#     a sa cause (`off`, `denied`, `unknown`, `deaf`, `unsupported`) ; une fleet qui n'a pas fini sa
#     premiere passe est `pending`, jamais « aucun projet » ;
#   · `state()` lit les couts dans sa boucle par humain, donc sous `only`, seulement si la fleet
#     repond ; une fleet lente ne retient pas `/api/state` ;
#   · deux fleets qui servent le meme projet le montrent UNE fois, sans additionner leurs reponses ;
#   · la page : un tableau trie par total decroissant ; une ligne ouvre son detail sans recharger, et
#     le detail survit aux reconstructions du tick ; la base (equivalent API, jours UTC, heure de
#     l'agregat) est dite ; sessions sans cout et releves ecartes sont signales ; une fleet muette
#     laisse la page entiere ; tout nom s'affiche en TEXTE ;
#   · les tokens, venus de l'agregat (`tokens`, `tokens_by_role`, `tokens_by_issue`,
#     `unticketed_tokens`), jamais d'un releve lu par le deck : une colonne « tokens » au total du
#     projet, et par role et par ticket « <$> · <total> tok (hors cache lu <total - cache lu>) »
#     en k, M, G, « — » quand ils sont inconnus ; « par jour », « 7 jours » et « aujourd'hui »
#     restent en dollars, et la page le dit en une ligne.
#
# Le deck d'observation est une DOUBLURE sur une vraie socket AF_UNIX, comme dans
# `console-deck_status_probes_test.py` ; la page est EXECUTEE dans node sur un faux DOM. Sans node,
# le rendu n'est pas verifie, et ce fichier le dit en SKIP.

import importlib.util
import json
import os
import re
import secrets
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


if not os.path.isfile(DECK):
    print("FAIL: console-deck.py introuvable (%s) — sujet manquant" % DECK)
    sys.exit(1)

_spec = importlib.util.spec_from_file_location("console_deck_status_costs", DECK)
deck = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(deck)

ROOT = tempfile.mkdtemp(dir="/tmp", prefix="lcsc.")
deck.CONSOLE_SOCK_ROOT = ROOT
_cleanup = []


def serve_fleet(login, cfg):
    """
    Le deck d'observation de `login`, sur sa socket. `cfg` est lu A CHAQUE requete, et chaque chemin
    demande est note dans `cfg["seen"]`.
      pods_code    code de `/api/pods` (200 par defaut)
      costs        le report servi par `/api/costs`
      costs_code   son code (200 par defaut)
      costs_raw    un corps brut a la place du JSON
      costs_delay  secondes d'attente avant de repondre a `/api/costs`
    """
    cfg.setdefault("seen", [])

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            cfg["seen"].append(self.path)
            code, payload, raw = 200, None, None
            if self.path.startswith("/api/pods"):
                code = cfg.get("pods_code", 200)
                payload = {"pods": [], "count": 0}
            elif self.path.startswith("/api/projection"):
                payload = {"_status": "live", "total": 0}
            elif self.path.startswith("/api/probes"):
                payload = {"probes": [], "count": 0}
            elif self.path.startswith("/api/costs"):
                time.sleep(cfg.get("costs_delay", 0))
                code = cfg.get("costs_code", 200)
                raw = cfg.get("costs_raw")
                payload = cfg.get("costs")
            else:
                code, payload = 404, {"error": "deck route not found"}
            body = raw if raw is not None else json.dumps(payload).encode()
            try:
                self.send_response(code)
                self.send_header("content-type", "application/json")
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except OSError:
                pass

        def log_message(self, *a):
            pass

    class S(ThreadingHTTPServer):
        address_family = socket.AF_UNIX
        daemon_threads = True

        def server_bind(self):
            socketserver.TCPServer.server_bind(self)
            self.server_name = "lcars"
            self.server_port = 0

    d = os.path.join(ROOT, login)
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "deck.sock")
    if os.path.exists(path):
        os.unlink(path)
    srv = S(path, H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    _cleanup.append(srv)
    return srv


def four(i, cw, cr, o):
    """Les quatre compteurs de tokens de l'agregat."""
    return {"input": i, "cache_write": cw, "cache_read": cr, "output": o}


# Les tokens du projet type : 12 345 000 au total, dont 10 000 000 de cache lu ; son ingenieur en a
# 2 500 004 567 (dont 1 000 000 000 de cache lu), son ticket #452 16 000 (dont 3 000), ses sessions
# sans ticket 10 (dont 2). L'architecte n'a pas de tokens connus.
TOK_PROJECT = four(2000000, 300000, 10000000, 45000)
TOK_ENGINEER = four(1500000000, 0, 1000000000, 4567)
TOK_452 = four(12000, 400, 3000, 600)
TOK_UNTICKETED = four(7, 0, 2, 1)


def project(name, total, at="2026-12-02T07:00:00.000000Z", **extra):
    """Une entree de projet au format de `Fleet.Observation.Costs.Aggregate`."""
    p = {"project": name, "generated_at": at, "sessions": 4, "uncosted_sessions": 0, "skipped": 0,
         "total_usd": total, "last_7d_usd": total / 2, "today_usd": total / 4,
         "unticketed_usd": 1.5,
         "by_day": {"2026-12-01": total / 4, "2026-12-02": total / 4, "2026-11-01": total / 2},
         "by_human": {"zoe@beta": total * 0.75, "max@alpha": total * 0.25},
         "by_role": {"engineer": total - 1.5, "architect": 1.5},
         "by_issue": {"452": total - 1.5},
         "by_model": {"claude-opus": {"requests": 3, "input": 1200, "output": 3400,
                                     "cache_read": 50000, "cache_write": 700}},
         "tokens": TOK_PROJECT,
         "tokens_by_role": {"engineer": TOK_ENGINEER},
         "tokens_by_issue": {"452": TOK_452},
         "unticketed_tokens": TOK_UNTICKETED}
    p.update(extra)
    return p


def report(projects, at="2026-12-02T07:00:00.000000Z", status="ready", **extra):
    r = {"generated_at": at, "status": status, "currency": "USD", "basis": "api_equivalent",
         "day_basis": "UTC", "projects": projects}
    r.update(extra)
    return r


def person(login, uid=1001):
    return {"human": login, "uid": uid, "home": "/nonexistent", "ports": {}}


# ─── 1. LA LECTURE : `fleet_costs` ─────────────────────────────────────────────────────────────
c_live = {"costs": report([project("lcars-fleet", 42.0, uncosted_sessions=2, skipped=1),
                           project("atelier", 7.25)])}
serve_fleet("vivante", c_live)
st, rep = deck.fleet_costs(person("vivante"))
check(st == "ready" and len(rep["projects"]) == 2,
      "une fleet qui sert ses couts -> 'ready', deux projets (vu: %s)" % st)
_lf = next((p for p in (rep or {}).get("projects", []) if p["project"] == "lcars-fleet"), {})
check(_lf.get("total_usd") == 42.0 and _lf.get("last_7d_usd") == 21.0 and _lf.get("today_usd") == 10.5
      and _lf.get("sessions") == 4 and _lf.get("uncosted_sessions") == 2 and _lf.get("skipped") == 1,
      "les montants et les comptes d'un projet traversent (vu: %r)" % {k: _lf.get(k) for k in (
          "total_usd", "last_7d_usd", "today_usd", "sessions", "uncosted_sessions", "skipped")})
check([d for d, _ in _lf.get("by_day", {}).get("items", [])] == ["2026-12-02", "2026-12-01", "2026-11-01"],
      "les jours viennent du plus recent au plus ancien (vu: %r)" % _lf.get("by_day"))
check([k for k, _ in _lf.get("by_human", {}).get("items", [])] == ["zoe@beta", "max@alpha"],
      "les autres repartitions, du montant le plus haut au plus bas (vu: %r)" % _lf.get("by_human"))
check(_lf.get("by_model", {}).get("items") == [["claude-opus", {"requests": 3, "input": 1200,
                                                                 "output": 3400, "cache_read": 50000,
                                                                 "cache_write": 700}]],
      "par modele : les compteurs de tokens (vu: %r)" % _lf.get("by_model"))
check(rep.get("generated_at") == "2026-12-02T07:00:00.000000Z", "l'heure de l'agregat traverse")
check(_lf.get("tokens") == [2000000, 300000, 10000000, 45000],
      "les tokens du projet traversent : [entree, cache ecrit, cache lu, sortie] (vu: %r)"
      % _lf.get("tokens"))
check(_lf.get("tok_by_role") == {"engineer": [1500000000, 0, 1000000000, 4567]}
      and _lf.get("tok_by_issue") == {"452": [12000, 400, 3000, 600]}
      and _lf.get("unticketed_tokens") == [7, 0, 2, 1],
      "les tokens par role, par ticket et sans ticket traversent ; l'architecte, sans tokens, "
      "n'en a pas (vu: %r, %r, %r)" % (_lf.get("tok_by_role"), _lf.get("tok_by_issue"),
                                       _lf.get("unticketed_tokens")))

serve_fleet("calcule", {"costs": report([], at=None, status="pending")})
check(deck.fleet_costs(person("calcule")) == ("pending", None),
      "avant la premiere passe -> 'pending', jamais une liste vide")
serve_fleet("vide", {"costs": report([])})
check(deck.fleet_costs(person("vide")) == ("ready", {"generated_at": "2026-12-02T07:00:00.000000Z",
                                                     "projects": []}),
      "un agregat calcule sans projet -> 'ready', liste vide : la seule qui dira « aucun projet »")

for login, cfg, want, why in (
        ("avant", {"costs_code": 404, "costs": {"error": "deck route not found"}}, "unsupported",
         "un runtime d'avant les couts (404)"),
        ("panne", {"costs_code": 500, "costs": {"error": "boom"}}, "deaf", "une reponse 500"),
        ("bruit", {"costs_raw": b"<html>pas du json"}, "deaf", "un corps illisible"),
        ("autre", {"costs": [1, 2]}, "deaf", "un corps qui n'est pas un objet"),
        ("base", {"costs": report([project("x", 1.0)], basis="invoice")}, "deaf",
         "une base qui n'est pas l'equivalent API"),
        ("jours", {"costs": report([project("x", 1.0)], day_basis="Europe/Paris")}, "deaf",
         "des jours qui ne sont pas UTC"),
        ("liste", {"costs": report({"x": 1})}, "deaf", "`projects` qui n'est pas une liste")):
    serve_fleet(login, cfg)
    got = deck.fleet_costs(person(login))
    check(got == (want, None), "%s -> %r (vu: %r)" % (why, want, got))
check(deck.fleet_costs(person("absente")) == ("off", None), "pas de socket -> 'off'")

# Une socket qui accepte et se tait : la lecture rend la main dans le delai des autres (2 s).
_dm = os.path.join(ROOT, "muette")
os.makedirs(_dm, exist_ok=True)
_silent = socket.socket(socket.AF_UNIX)
_silent.bind(os.path.join(_dm, "deck.sock"))
_silent.listen(4)
_t0 = time.monotonic()
_got = deck.fleet_costs(person("muette"))
_dt = time.monotonic() - _t0
check(_got == ("unknown", None) and _dt < 3.5,
      "une fleet muette -> 'unknown' en %.1f s, dans le delai court (vu: %r)" % (_dt, _got))
_silent.close()

# ─── 2. LES VALEURS SONT BORNEES ────────────────────────────────────────────────────────────────
_v = deck.cost_project_view(project("p", 3.0, total_usd=float("nan"), sessions=True, skipped=-1,
                                    by_role={"a": "12", "b": 2.0, "": 1.0, "c": float("inf")},
                                    by_day={"hier": 1.0, "2026-12-01": 2.0}, stale=True))
check(_v["total_usd"] is None and _v["sessions"] is None and _v["skipped"] is None,
      "un montant NaN, un compte booleen ou negatif ne traversent pas (vu: %r)"
      % {k: _v[k] for k in ("total_usd", "sessions", "skipped")})
check(_v["by_role"]["items"] == [["b", 2.0]], "une repartition ne garde que des montants lisibles (vu: %r)"
      % _v["by_role"])
check(_v["by_day"]["items"] == [["2026-12-01", 2.0]], "un jour qui n'est pas une date est ecarte")
check(_v["stale"] is True and _v["error"] is None, "`stale` traverse")
_many = deck.cost_project_view(project("p", 1.0, by_issue={str(i): 1.0 + i for i in range(500)},
                                       by_day={"2026-%02d-%02d" % (m, d): 1.0
                                               for m in range(1, 13) for d in range(1, 29)}))
check(len(_many["by_issue"]["items"]) == deck.COSTS_BREAKDOWN_MAX
      and _many["by_issue"]["more"] == 500 - deck.COSTS_BREAKDOWN_MAX
      and _many["by_issue"]["items"][0] == ["499", 500.0],
      "500 tickets -> les %d plus chers, et le reste COMPTE (vu: %r)"
      % (deck.COSTS_BREAKDOWN_MAX, _many["by_issue"]["more"]))
check(len(_many["by_day"]["items"]) == deck.COSTS_DAYS_MAX
      and _many["by_day"]["items"][0][0] == "2026-12-28",
      "336 jours -> les %d plus recents (vu: %r)" % (deck.COSTS_DAYS_MAX, _many["by_day"]["items"][:1]))
check(deck.cost_project_view({"project": None}) is None and deck.cost_project_view("x") is None,
      "un projet sans nom n'est pas montre")
# Les tokens sont bornes comme les montants : un compteur illisible rend les tokens INCONNUS (un
# total partiel serait faux), et seules les cles que la repartition en dollars montre ont des tokens.
_tv = deck.cost_project_view(project(
    "p", 3.0, tokens={"input": 1, "cache_write": 2, "cache_read": True, "output": 4},
    unticketed_tokens={"input": 1, "cache_write": 2, "cache_read": 3},
    tokens_by_role={"engineer": four(1, 2, 3, -4), "architect": four(5, 6, 7, 8),
                    "fantome": four(1, 1, 1, 1)},
    tokens_by_issue=[1, 2]))
check(_tv["tokens"] is None and _tv["unticketed_tokens"] is None,
      "un compteur booleen ou absent -> tokens inconnus (vu: %r, %r)"
      % (_tv["tokens"], _tv["unticketed_tokens"]))
check(_tv["tok_by_role"] == {"architect": [5, 6, 7, 8]},
      "par role : un compteur negatif est ecarte, une cle hors de la repartition aussi (vu: %r)"
      % _tv["tok_by_role"])
check(_tv["tok_by_issue"] == {}, "des tokens par ticket illisibles -> aucun (vu: %r)" % _tv["tok_by_issue"])
_many_tok = deck.cost_project_view(project(
    "p", 1.0, by_issue={str(i): 1.0 + i for i in range(500)},
    tokens_by_issue={str(i): four(i, 0, 0, 0) for i in range(500)}))
check(len(_many_tok["tok_by_issue"]) == deck.COSTS_BREAKDOWN_MAX
      and set(_many_tok["tok_by_issue"]) == {k for k, _ in _many_tok["by_issue"]["items"]},
      "500 tickets -> les tokens des %d montres, pas plus (vu: %d)"
      % (deck.COSTS_BREAKDOWN_MAX, len(_many_tok["tok_by_issue"])))
# Un runtime d'avant les tokens : rien ne casse, les tokens sont inconnus.
_old = project("p", 3.0)
for _k in ("tokens", "tokens_by_role", "tokens_by_issue", "unticketed_tokens"):
    del _old[_k]
_ov = deck.cost_project_view(_old)
check(_ov["tokens"] is None and _ov["unticketed_tokens"] is None and _ov["tok_by_role"] == {}
      and _ov["tok_by_issue"] == {} and _ov["total_usd"] == 3.0,
      "un agregat sans tokens -> tokens inconnus, les dollars intacts (vu: %r)"
      % {k: _ov[k] for k in ("tokens", "tok_by_role", "tok_by_issue", "total_usd")})

# Le deck ne lit aucun releve : les tokens viennent de l'agregat, `/api/costs`, seul.
_deck_src = open(DECK, encoding="utf-8").read()
check("metrics/sessions" not in _deck_src and "projects.ops" not in _deck_src,
      "le deck ne nomme ni `metrics/sessions` ni l'arbre d'ops")

# ─── 3. `state()` : SOUS `only`, SEULEMENT SI LA FLEET REPOND, ET JAMAIS RETENU ─────────────────
_reads = []
_real_unix_get = deck.unix_get


def _spy_unix_get(sock_path, path, timeout=2):
    _reads.append((sock_path, path, timeout))
    return _real_unix_get(sock_path, path, timeout=timeout)


deck.unix_get = _spy_unix_get


def cost_reads():
    return [(os.path.basename(os.path.dirname(s)), t) for s, p, t in _reads if p == "/api/costs"]


_reads.clear()
s = deck.state(only="vivante", people=[person("vivante")])
check(s["costs"]["status"] == "ready" and [p["project"] for p in s["costs"]["projects"]]
      == ["lcars-fleet", "atelier"],
      "state() porte les couts, tries par total decroissant (vu: %r)" % (s["costs"].get("status"),))
check(cost_reads() == [("vivante", 2)], "et lit `/api/costs` une fois, delai 2 s (vu: %r)" % cost_reads())
check(s["costs"]["basis"] == "api_equivalent" and s["costs"]["day_basis"] == "UTC"
      and s["costs"]["currency"] == "USD", "la base voyage jusqu'a la page")

_reads.clear()
s = deck.state(only="absente", people=[person("absente")])
check(s["costs"]["status"] == "off" and s["costs"]["projects"] == [] and cost_reads() == [],
      "fleet eteinte -> 'off', AUCUNE lecture de /api/costs (vu: %r, %r)" % (s["costs"]["status"],
                                                                             cost_reads()))
check(s["humans"][0]["fleet_status"] == "off" and s["hostname"],
      "et le reste de l'etat est la")

c_deaf = {"pods_code": 500, "costs": report([project("x", 1.0)])}
serve_fleet("sourde", c_deaf)
s = deck.state(only="sourde", people=[person("sourde")])
check(s["costs"]["status"] == "deaf" and "/api/costs" not in c_deaf["seen"],
      "deck illisible -> 'deaf', aucune lecture de /api/costs")

s = deck.state(only="panne", people=[person("panne")])
check(s["costs"]["status"] == "deaf" and s["humans"][0]["fleet_status"] == "live",
      "fleet vivante, /api/costs en erreur -> 'deaf', la fleet reste 'live'")

check(deck.state(only=None, people=[])["costs"]["status"] == "none",
      "aucune fleet a lire -> 'none', pas « aucun projet »")

# Une fleet LENTE : la route met 6 s a repondre. `/api/state` n'attend pas plus que le delai court.
c_slow = {"costs": report([project("x", 1.0)]), "costs_delay": 6}
serve_fleet("lente", c_slow)
_t0 = time.monotonic()
s = deck.state(only="lente", people=[person("lente")])
_dt = time.monotonic() - _t0
check(s["costs"]["status"] == "unknown" and s["humans"][0]["fleet_status"] == "live" and _dt < 4,
      "une fleet lente sur /api/costs -> 'unknown', state() rendu en %.1f s (vu: %r)"
      % (_dt, s["costs"]["status"]))

# ─── 4. PLUSIEURS HUMAINS : CHAQUE PROJET UNE FOIS ──────────────────────────────────────────────
# Deux fleets, un projet commun (le meme agregat, a la passe pres : T2 additionne tous les humains),
# et chacune un projet a elle. La fleet de `bea` a fait sa passe APRES celle d'`ana`.
OLD, NEW = "2026-12-02T06:50:00.000000Z", "2026-12-02T07:00:00.000000Z"
serve_fleet("ana", {"costs": report([project("commun", 30.0, at=OLD), project("seul-ana", 5.0, at=OLD)],
                                    at=OLD)})
serve_fleet("bea", {"costs": report([project("commun", 31.0, at=NEW), project("seul-bea", 2.0, at=NEW),
                                     project("jamais-lu", 0, at=None, error="unreadable")], at=NEW)})
_reads.clear()
s = deck.state(only=None, people=[person("ana", 1001), person("bea", 1002)])
_names = [p["project"] for p in s["costs"]["projects"]]
check(_names.count("commun") == 1, "le projet commun apparait UNE fois (vu: %r)" % _names)
check(sorted(_names) == ["commun", "jamais-lu", "seul-ana", "seul-bea"],
      "et chaque projet de chaque fleet est la (vu: %r)" % _names)
_commun = next(p for p in s["costs"]["projects"] if p["project"] == "commun")
check(_commun["total_usd"] == 31.0 and _commun["sessions"] == 4,
      "sans additionner les deux reponses : l'agregat le plus recent fait foi (vu: %r, %r sessions)"
      % (_commun["total_usd"], _commun["sessions"]))
check(_names == ["commun", "seul-ana", "seul-bea", "jamais-lu"], "trie par total decroissant (vu: %r)"
      % _names)
check(s["costs"]["generated_at"] == NEW, "l'heure de l'agregat est la plus recente (vu: %r)"
      % s["costs"]["generated_at"])
# L'ordre des fleets ne change rien : la plus recente gagne aussi lue en premier.
s2 = deck.state(only=None, people=[person("bea", 1002), person("ana", 1001)])
check(next(p for p in s2["costs"]["projects"] if p["project"] == "commun")["total_usd"] == 31.0,
      "lue en premier ou en second, la reponse la plus recente fait foi")
# Une session ne lit QUE la fleet de son humain.
_reads.clear()
s = deck.state(only="ana", people=[person("ana", 1001), person("bea", 1002)])
check([who for who, _ in cost_reads()] == ["ana"]
      and sorted(p["project"] for p in s["costs"]["projects"]) == ["commun", "seul-ana"],
      "sous `only`, la socket de l'autre humain n'est jamais ouverte (vu: %r)" % cost_reads())
# Une fleet ready et une fleet eteinte : la page a l'agregat de la premiere.
s = deck.state(only=None, people=[person("absente", 1003), person("ana", 1001)])
check(s["costs"]["status"] == "ready" and len(s["costs"]["projects"]) == 2,
      "une fleet eteinte a cote d'une vivante ne cache pas l'agregat (vu: %r)" % s["costs"]["status"])
s = deck.state(only=None, people=[person("absente", 1003), person("calcule", 1004)])
check(s["costs"]["status"] == "pending", "eteinte + en calcul -> 'pending' (vu: %r)" % s["costs"]["status"])

deck.unix_get = _real_unix_get

# ─── 5. `/api/state`, PAR LA ROUTE ──────────────────────────────────────────────────────────────
_cfg_dir = tempfile.mkdtemp(prefix="lcsc-oidc.")
_cfg = os.path.join(_cfg_dir, "client.json")
with open(_cfg, "w") as fh:
    json.dump({"client_id": "c", "client_secret": "s", "public_url": "http://forge.invalid"}, fh)
deck.OIDC_CONFIG = _cfg
deck.humans = lambda: [person("vivante")]
_sid = secrets.token_urlsafe(16)
deck._sessions[_sid] = {"login": "vivante", "groups": [], "admin": False, "csrf": "c",
                        "exp": time.time() + 3600}
_dsrv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=_dsrv.serve_forever, daemon=True).start()
_cleanup.append(_dsrv)
_req = urllib.request.Request("http://127.0.0.1:%d/api/state" % _dsrv.server_address[1])
_req.add_header("Cookie", "%s=%s" % (deck.SESSION_COOKIE, _sid))
try:
    with urllib.request.urlopen(_req, timeout=10) as r:
        _api = json.loads(r.read())
except urllib.error.URLError as e:
    _api = {"error": str(e)}
check((_api.get("costs") or {}).get("status") == "ready"
      and [p["project"] for p in _api["costs"]["projects"]] == ["lcars-fleet", "atelier"],
      "/api/state rend le cout des projets (vu: %r)" % (_api.get("costs") or _api,))

# ─── 6. LA PAGE, EXECUTEE ───────────────────────────────────────────────────────────────────────
_src = open(DECK, encoding="utf-8").read()
_page = re.search(r'PAGE = r"""(.*?)"""', _src, re.S)
check(_page is not None, "la page du deck est trouvable dans le source")
try:
    _page.group(1) % {"host": "h", "who": "w", "csrf": "c"}
    _renders = True
except Exception:  # noqa: BLE001
    _renders = False
check(_renders, "la page authentifiee se rend (aucun pour-cent nu ajoute)")
_js = "\n".join(re.findall(r"<script>(.*?)</script>", _page.group(1), re.S)).replace("%%", "%")

HOSTILE = "<img src=x onerror=alert(1)>"
HOSTILE_ROLE = "<script>alert(2)</script>"
HOSTILE_MODEL = "<b onmouseover=alert(3)>m</b>"

_view = lambda p: deck.cost_project_view(p)  # noqa: E731
# « vieux » vient d'un runtime d'avant les tokens : ses tokens sont inconnus.
_old_project = project("vieux", 1.0, at="2026-12-01T22:00:00Z", stale=True,
                       by_role={"engineer": 0.75, "architect": 0.25}, by_issue={"452": 0.75})
for _k in ("tokens", "tokens_by_role", "tokens_by_issue", "unticketed_tokens"):
    del _old_project[_k]
COSTS = deck.merge_costs([("ready", {"generated_at": "2026-12-02T07:00:00.123456Z", "projects": [
    _view(project("petit", 3.0)),
    _view(project("lcars-fleet", 42.0, uncosted_sessions=2, skipped=1)),
    _view(project(HOSTILE, 10.0, by_role={HOSTILE_ROLE: 10.0},
                  by_model={HOSTILE_MODEL: {"input": 5, "output": 6}})),
    _view(_old_project)]})])

_harness = r"""
const created = [];
const htmlWrites = [];
const mk = (tag) => {
  const e = { tag, dataset: {}, style: {}, hidden: false, kids: [], className: '', _text: '', _html: '',
    classList: { toggle() {}, add() {}, remove() {} },
    querySelectorAll: () => [], addEventListener() {}, focus() {}, remove() {}, removeChild() {},
    appendChild(c) { e.kids.push(c); return c; },
    replaceChildren(...c) { e.kids = c; } };
  Object.defineProperty(e, 'textContent', { get() { return e._text; },
    set(v) { e._text = String(v); e.kids = []; } });
  Object.defineProperty(e, 'innerHTML', { get() { return e._html; },
    set(v) { e._html = String(v); if (v) htmlWrites.push(String(v)); e.kids = []; } });
  return e;
};
const byId = {};
globalThis.document = {
  getElementById: (id) => (byId[id] ||= mk('#' + id)),
  createElement: (t) => { created.push(String(t).toLowerCase()); return mk(String(t).toLowerCase()); },
  createTextNode: (t) => ({ nodeValue: String(t) }),
  querySelectorAll: () => [], title: '', execCommand: () => true };
document.getElementById('who')._text = 'zoe';
globalThis.window = globalThis;
let reloads = 0;
globalThis.location = { protocol: 'http:', host: 'container:20999', reload() { reloads++; } };
globalThis.CSS = { escape: (s) => s };
globalThis.ResizeObserver = class { observe() {} disconnect() {} };
globalThis.addEventListener = () => {};
globalThis.setInterval = () => 0;
let nextState = null;
let fetches = 0;
globalThis.fetch = () => { fetches++; return (nextState === null ? new Promise(() => {})
  : Promise.resolve({ ok: true, json: async () => nextState })); };
globalThis.WebSocket = class { constructor() { this.readyState = 1; } send() {} close() {} };
globalThis.WebSocket.OPEN = 1;
globalThis.Terminal = class { constructor() { this.cols = 80; this.rows = 24; }
  loadAddon() {} open() {} focus() {} dispose() {} write() {} onData() {} onResize() {}
  onSelectionChange() {} getSelection() { return ''; } };
globalThis.FitAddon = { FitAddon: class { activate() {} fit() {} dispose() {} } };

__PAGE__

let builds = 0;
const realBuild = build;
build = (s) => { builds++; return realBuild(s); };

const texts = (n) => {
  if (!n) return [];
  if (n.nodeValue !== undefined) return [n.nodeValue];
  return [n._text, n._html].filter(Boolean).concat(...(n.kids || []).map(texts));
};
const find = (n, pred) => {
  if (!n || !n.kids) return [];
  return (pred(n) ? [n] : []).concat(...n.kids.map((k) => find(k, pred)));
};
// Les lignes du tableau des projets : le texte de chaque cellule.
const costRows = (n) => find(n, (x) => x.className === 'cost-row').map((tr) => tr.kids.map((c) => c._text));
const rowOf = (n, name) => find(n, (x) => x.className === 'cost-row' && x.dataset.project === name)[0];
const details = (n) => find(n, (x) => x.className === 'costs-detail');
// Les lignes du detail ouvert : [cle, valeur].
const detailRows = (n) => find(n, (x) => x.tag === 'tr' && x.kids.length === 2 && x.kids[0].tag === 'th')
  .map((tr) => [tr.kids[0]._text, tr.kids[1]._text]);
const H = (extra) => Object.assign({ human: 'zoe', uid: 1001, fleet: true, fleet_status: 'live',
  claude: 'present', pods: [], projection_status: 'live', projection: {}, usage: null,
  probes_status: 'live', probes: [] }, extra);
const S = (costs, humans) => ({ hostname: 'machine-c', admin: false, humans: humans || [H()],
  deposit: { max_bytes: 1 }, costs });
const COSTS = __COSTS__;
const out = {};

// 1 + 3 + 6 : le tableau, la base dite, les remarques, les noms hostiles.
created.length = 0; htmlWrites.length = 0;
const sp = statusPanel(S(COSTS));
out.rows = costRows(sp);
out.texts = texts(sp);
out.details0 = details(sp).length;

// 2 : un clic sur la ligne ouvre le detail, SUR PLACE.
rowOf(sp, 'lcars-fleet').onclick();
out.d1 = details(sp).map(texts);
out.d1rows = details(sp).map(detailRows);
out.rowsOpen = costRows(sp);
// Le detail du projet hostile : ses noms de role et de modele sont du texte.
rowOf(sp, __HOSTILE__).onclick();
out.dHostile = details(sp).map(texts);
// Le detail d'un projet sans tokens connus (un runtime d'avant les tokens).
rowOf(sp, 'vieux').onclick();
out.dOld = details(sp).map(detailRows);
rowOf(sp, __HOSTILE__).onclick();
out.created = [...new Set(created)].sort();
out.htmlWrites = htmlWrites.slice();
// Un second clic sur la ligne ouverte la referme.
rowOf(sp, __HOSTILE__).onclick();
out.dClosed = details(sp).length;

// 4 : une fleet muette, ou pas encore calculee : la page entiere reste, le tableau se dit absent.
out.states = {};
for (const st of ['pending', 'off', 'denied', 'unknown', 'deaf', 'unsupported', 'none', undefined]) {
  const c = st === undefined ? undefined : { status: st, currency: 'USD', basis: 'api_equivalent',
                                             day_basis: 'UTC', generated_at: null, projects: [] };
  const p = statusPanel(S(c));
  out.states[String(st)] = { texts: texts(p), rows: costRows(p).length };
}
out.empty = texts(statusPanel(S(Object.assign({}, COSTS, { projects: [] }))));
// Un report « ready » sur une base que la page ne sait pas dire n'est pas affiche sous une fausse
// etiquette.
out.foreign = texts(statusPanel(S(Object.assign({}, COSTS, { basis: 'invoice' }))));

// 2 : le detail ouvert survit aux reconstructions de la page par `tick`.
(async () => {
  try {
    costOpen = null;
    nextState = S(COSTS);
    await tick();
    const panel = document.getElementById('panel');
    out.t1 = { builds, details: details(panel).length };
    rowOf(panel, 'lcars-fleet').onclick();
    out.t2 = { details: details(panel).length };
    // Une signature qui change (un pod nait) : la page est RECONSTRUITE, le detail reste ouvert.
    nextState = S(COSTS, [H({ pods: [{ pod_id: 'p-1', role: 'engineer', phase: 'monitoring',
                                       project: 'lcars-fleet', fleet_rank: null, issue: 452 }] })]);
    await tick();
    out.t3 = { builds, details: details(panel).map(texts) };
    // Le cout seul bouge : la page Statut se redessine, et montre le nouveau total, detail ouvert.
    const moved = JSON.parse(JSON.stringify(COSTS));
    moved.projects.find((p) => p.project === 'lcars-fleet').total_usd = 50;
    nextState = Object.assign({}, nextState, { costs: moved });
    await tick();
    out.t4 = { builds, details: details(panel).length, rows: costRows(panel) };
    out.reloads = reloads;
  } catch (e) { out.err = String(e && e.stack || e); }
  console.log(JSON.stringify(out));
})();
"""

if shutil.which("node"):
    _dir = tempfile.mkdtemp(prefix="lcsc-js.")
    _drive = os.path.join(_dir, "drive.js")
    with open(_drive, "w", encoding="utf-8") as fh:
        fh.write(_harness.replace("__HOSTILE__", json.dumps(HOSTILE))
                 .replace("__COSTS__", json.dumps(COSTS))
                 .replace("__PAGE__", _js))
    _r = subprocess.run(["node", _drive], capture_output=True, text=True)
    check(_r.returncode == 0, "la page s'execute dans node : %s"
          % (_r.stderr.strip().splitlines() or [""])[-1])
    try:
        _o = json.loads(_r.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        _o = {"err": "aucune sortie : %r" % _r.stdout[-300:]}
    check("err" not in _o, "le pilote de la page n'a pas leve : %s" % _o.get("err", ""))

    # 1 — une ligne par projet, triee par total decroissant, avec ses colonnes.
    rows = _o.get("rows", [])
    check([r[0][2:] for r in rows] == ["lcars-fleet", HOSTILE, "petit", "vieux"],
          "une ligne par projet, du total le plus haut au plus bas (vu: %r)" % [r[0] for r in rows])
    _lf = rows[0] if rows else []
    check(_lf[1:6] == ["42.00 $", "12,3 M", "21.00 $", "10.50 $", "4"],
          "la ligne : nom, total, tokens (12 345 000 -> « 12,3 M »), 7 jours, aujourd'hui, sessions "
          "(vu: %r)" % (_lf,))
    _all = " ".join(_o.get("texts", []))
    for head in ("projet", "total", "tokens", "7 jours", "aujourd'hui", "sessions"):
        check(head in _o.get("texts", []), "le tableau a sa colonne « %s »" % head)
    _old_row = next((r for r in rows if r[0].endswith("vieux")), [])
    check(_old_row[1:4] == ["1.00 $", "—", "0.50 $"],
          "un projet sans tokens connus -> « — » dans la colonne tokens (vu: %r)" % (_old_row,))
    _note = [x for x in _o.get("texts", []) if "dollars seulement" in x]
    check(len(_note) == 1 and "7 jours" in _note[0] and "aujourd'hui" in _note[0]
          and "par jour" in _note[0] and "ne datent que les dollars" in _note[0],
          "UNE ligne dit que « par jour », « 7 jours » et « aujourd'hui » restent en dollars "
          "(vu: %r)" % _note)
    check(_o.get("details0") == 0, "aucun detail n'est ouvert d'emblee")

    # 3 — le montant dit ce qu'il est.
    check("equivalent API" in _all and "pas une facture" in _all and "jours UTC" in _all,
          "la page dit : equivalent API, pas une facture, jours UTC")
    check("2026-12-02 07:00:00 UTC" in _all, "et l'heure de l'agregat (vu dans: %r)"
          % [t for t in _o.get("texts", []) if "Agregat" in t])
    check("2 session(s) sans cout" in (_lf[6] if len(_lf) > 6 else "")
          and "1 releve(s) ecarte(s)" in (_lf[6] if len(_lf) > 6 else ""),
          "sessions sans cout et releves ecartes sont signales sur la ligne (vu: %r)" % (_lf[6:],))
    _petit = next((r for r in rows if r[0].endswith("petit")), [])
    check(_petit[6:] == [""], "un projet sans session sans cout ni releve ecarte n'en dit rien (vu: %r)"
          % (_petit[6:],))
    _vieux = next((r for r in rows if r[0].endswith("vieux")), [])
    check("passe precedente" in (_vieux[6] if len(_vieux) > 6 else ""),
          "une entree gardee d'une passe precedente est dite (vu: %r)" % (_vieux[6:],))

    # 2 — le detail, depuis la ligne, sans recharger.
    _d1 = " ".join((_o.get("d1") or [[]])[0])
    check(len(_o.get("d1") or []) == 1, "un clic sur la ligne ouvre UN detail (vu: %d)" % len(_o.get("d1") or []))
    for grp, want in (("par humain", "zoe@beta"), ("par role", "engineer"), ("par ticket", "#452"),
                      ("par modele (tokens)", "claude-opus"), ("par jour (UTC)", "2026-12-02")):
        check(grp in _d1 and want in _d1, "le detail montre la repartition %s (%s)" % (grp, want))
    check("sans ticket" in _d1 and "1.50 $" in _d1, "le cout hors ticket est dit a part (unticketed_usd)")

    # Les tokens a cote des dollars, par role et par ticket ; « par jour » reste en dollars.
    _rows1 = dict((_o.get("d1rows") or [[]])[0])
    for k, want, why in (
            ("engineer", "40.50 $ · 2,50 G tok (hors cache lu 1,50 G)", "un role, en G"),
            ("architect", "1.50 $ · —", "un role sans tokens connus"),
            ("#452", "40.50 $ · 16 k tok (hors cache lu 13 k)", "un ticket, en k"),
            ("sans ticket", "1.50 $ · 10 tok (hors cache lu 8)", "sans ticket, sous mille")):
        check(_rows1.get(k) == want, "detail, %s : « %s » (vu: %r)" % (why, want, _rows1.get(k)))
    check(_rows1.get("2026-12-02") == "10.50 $" and _rows1.get("2026-11-01") == "21.00 $",
          "par jour : des dollars seulement (vu: %r)" % {k: v for k, v in _rows1.items() if k[:2] == "20"})
    _rows_old = dict((_o.get("dOld") or [[]])[0])
    check(_rows_old.get("engineer") == "0.75 $ · —",
          "un projet sans tokens : « — » par role (vu: %r)" % _rows_old.get("engineer"))
    check(_rows_old.get("#452") == "0.75 $ · —",
          "un projet sans tokens : « — » par ticket (vu: %r)" % _rows_old.get("#452"))
    check("sortie 3" in _d1 and "cache lu 50" in _d1, "par modele : des tokens, pas des montants")
    check("dont 2 sans cout" in _d1 and "1 releve(s) ecarte(s)" in _d1,
          "le detail redit les sessions sans cout et les releves ecartes")
    check(any(r[0].startswith("▾ lcars-fleet") for r in _o.get("rowsOpen", [])),
          "la ligne ouverte le marque")
    check(_o.get("dClosed") == 0, "un second clic referme le detail")

    # 6 — les noms hostiles sont du TEXTE.
    _dh = " ".join((_o.get("dHostile") or [[]])[0])
    check(any(r[0] == "▸ " + HOSTILE for r in rows), "le nom de projet hostile s'affiche tel quel")
    check(HOSTILE_ROLE in _dh and HOSTILE_MODEL in _dh,
          "les noms de role et de modele hostiles s'affichent tels quels, en texte")
    check(not any(t in _o.get("created", []) for t in ("img", "script", "b", "iframe", "a", "button",
                                                         "input", "form")),
          "aucun element n'est cree des noms, ni aucun geste (vu: %r)" % _o.get("created"))
    check(not any("<img" in w or "<script" in w or "alert(" in w for w in _o.get("htmlWrites", [])),
          "aucune ecriture HTML ne porte un nom hostile")

    # 4 — une fleet muette ne casse pas la page.
    _states = _o.get("states", {})
    for st, words in (("pending", "PAS ENCORE CALCULES"), ("off", "eteinte"), ("denied", "refuse"),
                      ("unknown", "pas repondu"), ("deaf", "lisible"), ("unsupported", "ne sert pas"),
                      ("none", "aucune fleet"), ("undefined", "INDISPONIBLES")):
        t = _states.get(st, {}).get("texts", [])
        j = " ".join(t)
        check(words in j and _states[st]["rows"] == 0 and "hostname" in t and "machine-c" in t
              and "humain zoe (uid 1001)" in t and "aucune probe" in t,
              "couts '%s' : le tableau se dit absent (« %s »), le reste de la page est la" % (st, words))
        check("aucun projet" not in j, "couts '%s' : jamais « aucun projet »" % st)
    check("INDISPONIBLES" in " ".join(_states.get("deaf", {}).get("texts", []))
          and "INDISPONIBLES" not in " ".join(_states.get("pending", {}).get("texts", [])),
          "pas encore calcule ne se dit pas indisponible, et inversement")
    check("aucun projet" in _o.get("empty", []), "un agregat calcule sans projet dit « aucun projet »")
    check(any("INDISPONIBLES" in t for t in _o.get("foreign", [])),
          "une base inconnue n'est pas montree sous l'etiquette « equivalent API »")

    # 2 — le detail survit au tick.
    check((_o.get("t1") or {}).get("builds") == 1 and (_o.get("t2") or {}).get("details") == 1,
          "par la page vivante : le tick dessine Statut, un clic ouvre le detail (vu: %r, %r)"
          % (_o.get("t1"), _o.get("t2")))
    _t3 = _o.get("t3") or {}
    check(_t3.get("builds") == 2 and len(_t3.get("details") or []) == 1
          and "par role" in " ".join(_t3["details"][0]),
          "la page reconstruite par le tick garde le detail ouvert (vu: %r)" % (_t3.get("builds"),))
    _t4 = _o.get("t4") or {}
    check(_t4.get("builds") == 2 and _t4.get("details") == 1
          and (_t4.get("rows") or [[None, None]])[0][1] == "50.00 $",
          "le cout seul bouge : Statut se redessine sans reconstruire le rail, detail ouvert (vu: %r)"
          % (_t4,))
    check(_o.get("reloads") == 0, "rien ne recharge la page")
else:
    print("SKIP: node absent — le rendu du cout des projets sur la page Statut N'A PAS ete execute")

for _s in _cleanup:
    _s.shutdown()
    _s.server_close()
shutil.rmtree(ROOT, ignore_errors=True)
shutil.rmtree(_cfg_dir, ignore_errors=True)

sys.exit(0 if ok else 1)
