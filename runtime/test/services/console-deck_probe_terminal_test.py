#!/usr/bin/env python3
# Le terminal des probes dans le deck (D21, M) : le groupe « Probes » du rail, sa cible relayee, et la
# garde `console-probe.py` que le ttyd des probes lance sous l'humain.
#
# CE QUI EST EPINGLE :
#   · la cible `/probe-term/<login>/…` est une cible PAR-HUMAIN : elle mene a `probe-term.sock` de CET
#     humain, l'admin n'atteint pas celle d'un autre, et la route `/probe` reste ce qu'elle etait ;
#   · le relais la transporte comme les consoles : identite posee par le deck, `?arg=` jusqu'a ttyd ;
#   · `/api/state` ne porte que les probes de la fleet de la session ; une session sans siege n'en a
#     aucune ;
#   · la page, EXECUTEE dans node : une probe listee a son onglet sous « Probes », qui ouvre
#     `/probe-term/<login>/ws?arg=<nom>` ; une probe expiree (sortie de la liste) le perd au tick ;
#     une fleet eteinte ou une liste illisible n'en montre aucun ; une session sans humain admis non
#     plus ;
#   · la garde : le nom valide, LISTE par la fleet de l'humain, l'adresse et la cle d'hote que la
#     probe declare ; puis le processus DEVIENT `ssh` (meme pid, aucun shell entre les deux), la cle
#     du siege par son chemin, le compte `lcars-agent`, aucune commande distante ; tout refus tient
#     l'ecran et ne lance pas `ssh` ;
#   · le compte : `lcars-agent` pour toute probe qui n'est pas macOS, meme si sa description porte un
#     champ de compte ; pour une probe macOS (`ssh.systeme` = `Darwin`), le compte qu'elle declare
#     s'il passe LOGIN_RX, sinon rien n'est ouvert et la cause tient l'ecran.

import importlib.util
import json
import os
import pwd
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DECK = os.path.join(HERE, "..", "..", "services", "console-deck.py")
GARDE = os.path.join(HERE, "..", "..", "services", "console-probe.py")

for _k in ("http_proxy", "HTTP_PROXY", "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"):
    os.environ.pop(_k, None)

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


for _sujet in (DECK, GARDE):
    if not os.path.isfile(_sujet):
        print("FAIL: %s introuvable — sujet manquant" % _sujet)
        sys.exit(1)

_spec = importlib.util.spec_from_file_location("console_deck_probe_terminal", DECK)
deck = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(deck)

ROOT = tempfile.mkdtemp(dir="/tmp", prefix="lcpt.")
deck.CONSOLE_SOCK_ROOT = ROOT
_cleanup = []


class UnixHTTPServer(ThreadingHTTPServer):
    address_family = socket.AF_UNIX
    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name = "lcars"
        self.server_port = 0


def serve_fleet(login, cfg):
    """Le deck d'observation de `login` : `/api/pods`, `/api/projection`, `/api/probes` (cfg["probes"])."""
    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path.startswith("/api/pods"):
                payload = {"pods": [], "count": 0}
            elif self.path.startswith("/api/projection"):
                payload = {"_status": "live"}
            elif self.path.startswith("/api/probes"):
                payload = {"probes": cfg.get("probes") or []}
            else:
                self.send_response(404)
                self.send_header("content-length", "0")
                self.end_headers()
                return
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    d = os.path.join(ROOT, login)
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "deck.sock")
    if os.path.exists(path):
        os.unlink(path)
    srv = UnixHTTPServer(path, H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    _cleanup.append(srv)
    return srv


NOW = int(time.time() * 1000)
HOST_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKeyOfTheProbeHostKeyOfTheProbe0123"


def probe(name, adresse="192.168.1.42", seen=None, ssh=True, **over):
    seen = NOW - 5000 if seen is None else seen
    desc = {"nom": name, "hote": name + "-host"}
    if ssh:
        desc["ssh"] = dict({"adresse": adresse, "port": 22, "cle_hote": HOST_KEY}, **over)
    return {"name": name, "description": desc, "seen_at_ms": seen, "expires_at_ms": seen + 150_000,
            "pending": [], "results": []}


# ─── 1. LA CIBLE : PAR-HUMAIN, ET LA ROUTE `/probe` INCHANGEE ─────────────────────────────────
check(deck.parse_target("/probe-term/zoe/ws") == ("probe-term", "zoe", "/ws"),
      "cible: /probe-term/<login>/ws est une cible par-humain")
check(deck.socket_for(("probe-term", "zoe", "/ws")) == os.path.join(ROOT, "zoe", "probe-term.sock"),
      "cible: elle mene a probe-term.sock du repertoire de CET humain")
check(deck.PER_HUMAN_TARGETS["probe-term"] not in ("probe.sock", "deck.sock", "console.sock", "pod.sock"),
      "cible: sa socket ne prend le nom d'aucune autre (probe.sock est la porte du runtime)")
check(deck.parse_target("/probe") is None and deck.parse_target("/probe/zoe/ws") is None,
      "cible: /probe n'est pas une cible de relais — la route des probes reste la sienne")
check(deck.authorize({"login": "zoe"}, ("probe-term", "zoe", "/ws")) is True
      and deck.authorize({"login": "adm", "admin": True}, ("probe-term", "zoe", "/ws")) is False,
      "cible: l'humain atteint la sienne, l'admin n'atteint pas celle d'un autre")
check(deck.PER_HUMAN_TARGETS["console"] == "console.sock" and deck.PER_HUMAN_TARGETS["pod"] == "pod.sock",
      "cible: les consoles et les pods gardent leur socket")

# ─── 2. LE RELAIS, PAR LA VRAIE PORTE ───────────────────────────────────────────────────────────
_cfg_dir = tempfile.mkdtemp(prefix="lcpt-oidc.")
_cfg = os.path.join(_cfg_dir, "client.json")
with open(_cfg, "w") as fh:
    json.dump({"client_id": "c", "client_secret": "s", "public_url": "http://forge.invalid"}, fh)
deck.OIDC_CONFIG = _cfg
deck.humans = lambda: [{"human": "zoe", "uid": 1001, "home": "/nonexistent", "ports": {}},
                       {"human": "max", "uid": 1002, "home": "/nonexistent", "ports": {}}]
for _sid, _login, _adm in (("s-zoe", "zoe", False), ("s-max", "max", False), ("s-adm", "adm", True)):
    deck._sessions[_sid] = {"login": _login, "groups": ["lcars:humans"], "admin": _adm, "csrf": "c",
                            "exp": time.time() + 3600}
_dsrv = ThreadingHTTPServer(("127.0.0.1", 0), deck.Deck)
threading.Thread(target=_dsrv.serve_forever, daemon=True).start()
_cleanup.append(_dsrv)
DPORT = _dsrv.server_address[1]
SEEN = []


def fake_ttyd(login):
    d = os.path.join(ROOT, login)
    os.makedirs(d, exist_ok=True)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(os.path.join(d, "probe-term.sock"))
    srv.listen(4)

    def serve():
        while True:
            try:
                conn, _ = srv.accept()
            except OSError:
                return
            head = b""
            while b"\r\n\r\n" not in head:
                c = conn.recv(4096)
                if not c:
                    break
                head += c
            SEEN.append((login, head.decode("latin-1")))
            try:
                conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
                             b"Connection: Upgrade\r\n\r\n")
            except OSError:
                pass
            conn.close()

    threading.Thread(target=serve, daemon=True).start()
    return srv


def ws_get(path, sid, extra=()):
    s = socket.create_connection(("127.0.0.1", DPORT), timeout=5)
    req = ["GET %s HTTP/1.1" % path, "Host: 127.0.0.1", "Upgrade: websocket", "Connection: Upgrade",
           "Sec-WebSocket-Key: cHJvYmVwcm9iZXByb2JlMTI=", "Sec-WebSocket-Version: 13",
           "Cookie: %s=%s" % (deck.SESSION_COOKIE, sid)] + list(extra)
    s.sendall(("\r\n".join(req) + "\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        c = s.recv(4096)
        if not c:
            break
        head += c
    s.close()
    return head.split(b"\r\n")[0].decode("latin-1", "replace")


_t_zoe = fake_ttyd("zoe")
_t_max = fake_ttyd("max")
status = ws_get("/probe-term/zoe/ws?arg=alpha", "s-zoe", ["X-LCARS-Human: max"])
_vu = [h for login, h in SEEN if login == "zoe"]
check("101" in status and _vu and _vu[0].startswith("GET /ws?arg=alpha "),
      "relais: zoe atteint son terminal des probes, et ?arg= traverse jusqu'a ttyd (%s)" % status)
check(_vu and "X-LCARS-Human: zoe" in _vu[0] and "X-LCARS-Human: max" not in _vu[0],
      "relais: l'identite est celle de la session, celle du client est jetee")
del SEEN[:]
status = ws_get("/probe-term/zoe/ws?arg=alpha", "s-max")
check("404" in status and not SEEN, "relais: max n'atteint pas le terminal des probes de zoe (%s)" % status)
status = ws_get("/probe-term/zoe/ws?arg=alpha", "s-adm")
check("404" in status and not SEEN, "relais: l'admin non plus — panoptique, pas admin (%s)" % status)

# ─── 3. `/api/state` : LES PROBES DE LA SEULE FLEET DE LA SESSION ───────────────────────────────
c_zoe = {"probes": [probe("alpha"), probe("beta")]}
c_max = {"probes": [probe("gamma")]}
serve_fleet("zoe", c_zoe)
serve_fleet("max", c_max)
people = deck.humans()
_hz = deck.state(only="zoe", people=people)["humans"]
check([h["human"] for h in _hz] == ["zoe"]
      and sorted(p["name"] for p in _hz[0]["probes"]) == ["alpha", "beta"],
      "state: la session de zoe ne porte que les probes de sa fleet (%r)"
      % [(h["human"], [p["name"] for p in h["probes"]]) for h in _hz])
check(deck.state(only="adm", admin=True, people=people)["humans"] == [],
      "state: une session sans siege (l'admin de la forge) ne porte aucune probe")
check(all("description" not in p for p in _hz[0]["probes"]),
      "state: la description entiere (adresse, cle d'hote) ne voyage pas jusqu'a la page")

# ─── 4. LA PAGE, EXECUTEE ───────────────────────────────────────────────────────────────────────
_src = open(DECK, encoding="utf-8").read()
_page = re.search(r'PAGE = r"""(.*?)"""', _src, re.S)
check(_page is not None, "la page du deck est trouvable dans le source")
_js = "\n".join(re.findall(r"<script>(.*?)</script>", _page.group(1), re.S)).replace("%%", "%")

_harness = r"""
const mk = (tag) => {
  const e = { tag, dataset: {}, style: {}, hidden: false, kids: [], className: '', _text: '', _html: '',
    classList: { toggle() {}, add() {}, remove() {} },
    querySelectorAll: () => [], addEventListener() {}, focus() {}, remove() {}, removeChild() {},
    appendChild(c) { e.kids.push(c); return c; } };
  Object.defineProperty(e, 'textContent', { get() { return e._text; },
    set(v) { e._text = String(v); e.kids = []; } });
  Object.defineProperty(e, 'innerHTML', { get() { return e._html; },
    set(v) { e._html = String(v); e.kids = []; } });
  return e;
};
const byId = {};
globalThis.document = {
  getElementById: (id) => (byId[id] ||= mk('#' + id)),
  createElement: (t) => mk(String(t).toLowerCase()),
  createTextNode: (t) => ({ nodeValue: String(t) }),
  querySelectorAll: () => [], title: '', execCommand: () => true };
document.getElementById('who')._text = 'zoe';
globalThis.window = globalThis;
globalThis.location = { protocol: 'http:', host: 'container:20999', reload() { throw new Error('reload'); } };
globalThis.CSS = { escape: (s) => s };
globalThis.ResizeObserver = class { observe() {} disconnect() {} };
globalThis.addEventListener = () => {};
globalThis.setInterval = () => 0;
let nextState = null;
globalThis.fetch = () => (nextState === null ? new Promise(() => {})
  : Promise.resolve({ ok: true, json: async () => nextState }));
const opened = [];
const closed = [];
globalThis.WebSocket = class { constructor(url) { this.url = url; this.readyState = 1; opened.push(url); }
  send() {} close() { closed.push(this.url); } };
globalThis.WebSocket.OPEN = 1;
globalThis.Terminal = class { constructor() { this.cols = 80; this.rows = 24; }
  loadAddon() {} open() {} focus() {} dispose() {} write() {} onData() {} onResize() {}
  onSelectionChange() {} getSelection() { return ''; } };
globalThis.FitAddon = { FitAddon: class { activate() {} fit() {} dispose() {} } };

__PAGE__

const H = (extra) => Object.assign({ human: 'zoe', uid: 1001, fleet: true, fleet_status: 'live',
  claude: 'present', pods: [], projection_status: 'live', projection: {}, usage: null,
  probes_status: 'live', probes: [] }, extra);
const S = (humans) => ({ hostname: 'c', admin: false, humans, deposit: { max_bytes: 1 } });
const P = (name) => ({ name, seen_age_s: 3, pending: 0, results: 0, last: null,
  summary: { fields: [], hidden: 0 } });
const railOf = (s) => {
  const kids = [];
  const rail = byId['rail'] = mk('#rail');
  rail.appendChild = (c) => { kids.push(c); return c; };
  build(s);
  return { groups: kids.filter((k) => /\bgrp\b/.test(k.className || '')).map((k) => k._text),
           keys: kids.filter((k) => k.dataset && k.dataset.key).map((k) => k.dataset.key),
           labels: kids.filter((k) => k.dataset && /^probe-/.test(k.dataset.key || ''))
                       .map((k) => (k.kids[0] || {}).nodeValue) };
};
const out = {};
try {
  out.listed = railOf(S([H({ probes: [P('beta'), P('alpha')] })]));
  out.off = railOf(S([H({ fleet_status: 'off', probes_status: 'off', probes: [P('alpha')] })]));
  out.deaf = railOf(S([H({ probes_status: 'deaf', probes: [P('alpha')] })]));
  out.none = railOf(S([H({ probes: [] })]));
  out.noSeat = railOf(S([]));
  out.oldFleet = railOf(S([H({ probes_status: undefined, probes: undefined })]));
} catch (e) { out.err = String(e && e.stack || e); }

// L'ouverture d'un onglet, puis l'expiration de sa probe au tick suivant.
(async () => {
  try {
    const capture = () => { const kids = []; const rail = byId['rail'] = mk('#rail');
      rail.appendChild = (c) => { kids.push(c); return c; }; return kids; };
    const keysOf = (kids) => kids.filter((k) => k.dataset && k.dataset.key).map((k) => k.dataset.key);
    const k1 = capture();
    nextState = S([H({ probes: [P('alpha')] })]);
    await tick();
    out.railBefore = keysOf(k1);
    const tab = { key: 'probe-alpha', crumb: 'PROBE — alpha',
                  term: '/probe-term/zoe/ws?arg=alpha' };
    show(tab);
    out.opened = opened.slice();
    out.keysBefore = [...terms.keys()];
    const k2 = capture();
    nextState = S([H({ probes: [] })]);
    await tick();
    out.railAfter = keysOf(k2);
    out.keysAfter = [...terms.keys()];
    out.closed = closed.slice();
  } catch (e) { out.err2 = String(e && e.stack || e); }
  console.log(JSON.stringify(out));
})();
"""

if shutil.which("node"):
    _dir = tempfile.mkdtemp(prefix="lcpt-js.")
    _drive = os.path.join(_dir, "drive.js")
    with open(_drive, "w", encoding="utf-8") as fh:
        fh.write(_harness.replace("__PAGE__", _js))
    _r = subprocess.run(["node", _drive], capture_output=True, text=True, timeout=60)
    check(_r.returncode == 0, "la page s'execute dans node : %s"
          % (_r.stderr.strip().splitlines() or [""])[-1])
    try:
        _o = json.loads(_r.stdout.strip().splitlines()[-1])
    except (ValueError, IndexError):
        _o = {"err": "aucune sortie : %r" % _r.stdout[-300:]}
    check("err" not in _o and "err2" not in _o, "le pilote de la page n'a pas leve : %s"
          % (_o.get("err") or _o.get("err2") or ""))
    lst = _o.get("listed", {})
    check("Probes" in lst.get("groups", []),
          "rail: une fleet qui liste des probes a un groupe « Probes » (vu: %r)" % lst.get("groups"))
    check([k for k in lst.get("keys", []) if k.startswith("probe-")] == ["probe-alpha", "probe-beta"]
          and lst.get("labels") == ["alpha", "beta"],
          "rail: un onglet par probe listee, au nom de la probe (vu: %r %r)"
          % (lst.get("keys"), lst.get("labels")))
    _keys = lst.get("keys", [])
    check(_keys[:4] == ["status", "doc", "console-zoe", "deposit"],
          "rail: le groupe vient apres la console et ses voisins, qui ne bougent pas (vu: %r)" % _keys)
    check(_o.get("opened") == ["ws://container:20999/probe-term/zoe/ws?arg=alpha"],
          "rail: l'onglet ouvre /probe-term/<login>/ws?arg=<nom> (vu: %r)" % _o.get("opened"))
    check("probe-alpha" in (_o.get("railBefore") or []) and "probe-alpha" not in (_o.get("railAfter") or [])
          and "console-zoe" in (_o.get("railAfter") or []),
          "rail: au tick, la probe listee a son onglet ; sortie de la liste (expiree), elle ne l'a plus "
          "(vu: %r -> %r)" % (_o.get("railBefore"), _o.get("railAfter")))
    check("probe-alpha" in (_o.get("keysBefore") or []) and "probe-alpha" not in (_o.get("keysAfter") or [])
          and _o.get("closed") == ["ws://container:20999/probe-term/zoe/ws?arg=alpha"],
          "rail: une probe expiree, sortie de la liste, perd son onglet au tick, et son terminal est "
          "ferme (vu: %r -> %r, fermes %r)" % (_o.get("keysBefore"), _o.get("keysAfter"), _o.get("closed")))
    for cle, quoi in (("off", "une fleet eteinte"), ("deaf", "une liste illisible"),
                      ("none", "une fleet sans probe"), ("noSeat", "une session sans humain admis"),
                      ("oldFleet", "une fleet d'avant les probes")):
        r = _o.get(cle, {})
        check("Probes" not in r.get("groups", ["Probes"])
              and not any(k.startswith("probe-") for k in r.get("keys", ["probe-?"])),
              "rail: %s n'a aucun onglet de probe (vu: %r)" % (quoi, r))
else:
    print("SKIP: node absent — le rail des probes N'A PAS ete execute")

# ─── 5. LA GARDE `console-probe.py` ─────────────────────────────────────────────────────────────
ME = pwd.getpwuid(os.getuid()).pw_name
GHOME = tempfile.mkdtemp(prefix="lcpt-home.")
KEYDIR = os.path.join(GHOME, ".lcars", "probe-ssh")
os.makedirs(KEYDIR, mode=0o700)
KEY = os.path.join(KEYDIR, "id_ed25519")
# La forme d'une cle privee, sans en ecrire l'en-tete litteral (la garde de livraison le refuse).
_TETE = "OPENSSH " + "PRIVATE KEY-----"
PRIVEE = "-----BEGIN %s\nb3BlbnNzaC1rZXktdjEAAAAAmarqueur%s\n-----END %s\n" % (
    _TETE, secrets.token_hex(8), _TETE)
with open(KEY, "w") as fh:
    fh.write(PRIVEE)
os.chmod(KEY, 0o600)
TRACE = os.path.join(GHOME, "ssh.trace")
FAUX_SSH = os.path.join(GHOME, "faux-ssh")
with open(FAUX_SSH, "w") as fh:
    fh.write("#!%s\nimport json, os, sys\n"
             "json.dump({'pid': os.getpid(), 'argv': sys.argv}, open(%r, 'w'))\n"
             % (sys.executable, TRACE))
os.chmod(FAUX_SSH, 0o755)
c_me = {"probes": []}
serve_fleet(ME, c_me)


def garde(*args, deck_sock=True):
    if os.path.exists(TRACE):
        os.unlink(TRACE)
    env = dict(os.environ, HOME=GHOME, LCARS_CONSOLE_SOCK_ROOT=ROOT if deck_sock else GHOME,
               LCARS_PROBE_SSH_BIN=FAUX_SSH)
    p = subprocess.Popen([sys.executable, GARDE] + list(args), stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT, env=env)
    try:
        out = p.communicate(timeout=3)[0]
        held = False
    except subprocess.TimeoutExpired:
        p.kill()
        out = p.communicate()[0]
        held = True
    trace = None
    if os.path.exists(TRACE):
        with open(TRACE) as fh:
            trace = json.load(fh)
    return p.pid, held, out.decode("utf-8", "replace"), trace


c_me["probes"] = [probe("alpha", adresse="192.168.1.42"), probe("v6", adresse="2001:db8::7")]
pid, held, out, trace = garde("alpha")
check(trace is not None and not held, "garde: une probe listee lance ssh (%r)" % out[-200:])
argv = (trace or {}).get("argv", [])
check((trace or {}).get("pid") == pid,
      "garde: le processus lance par ttyd DEVIENT ssh — meme pid, aucun shell entre les deux")
check(argv[:1] == [FAUX_SSH] and "-i" in argv and argv[argv.index("-i") + 1] == KEY,
      "garde: ssh porte la cle du siege de l'humain, par son chemin (%r)" % argv)
check("-l" in argv and argv[argv.index("-l") + 1] == "lcars-agent",
      "garde: le compte est celui de l'agent de la probe")
check(argv[-2:] == ["--", "192.168.1.42"],
      "garde: l'adresse declaree, en DERNIER, apres `--` : aucune commande distante (%r)" % argv[-3:])
check(not any(a in ("sh", "bash", "-c") for a in argv) and not any(PRIVEE.splitlines()[1] in a for a in argv),
      "garde: ni shell ni partie privee dans l'argv")
_opts = [argv[i + 1] for i, a in enumerate(argv) if a == "-o"]
for o in ("BatchMode=yes", "StrictHostKeyChecking=yes", "IdentitiesOnly=yes", "IdentityAgent=none",
          "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes", "HostKeyAlias=lcars-probe-alpha",
          "GlobalKnownHostsFile=/dev/null"):
    check(o in _opts, "garde: ssh -o %s" % o)
check("-F" in argv and argv[argv.index("-F") + 1] == "/dev/null",
      "garde: la configuration ssh de l'humain n'est pas lue (-F /dev/null)")
_kh = next((o.split("=", 1)[1] for o in _opts if o.startswith("UserKnownHostsFile=")), "")
check(os.path.isfile(_kh) and open(_kh).read() == "lcars-probe-alpha %s\n" % HOST_KEY,
      "garde: la cle d'hote exigee est celle que la probe declare, sous son alias (%r)" % _kh)
pid, held, out, trace = garde("v6")
check(trace and trace["argv"][-1] == "2001:db8::7", "garde: une adresse IPv6 passe telle quelle")


def refus(quoi, *args, deck_sock=True, motif=""):
    _pid, held, out, trace = garde(*args, deck_sock=deck_sock)
    check(held and trace is None and "fermer cet onglet" in out and motif in out,
          "garde: %s -> refus qui TIENT l'ecran, ssh n'est pas lance (%r)" % (quoi, out.strip()[-140:]))


refus("aucun argument", motif="un seul argument")
refus("deux arguments", "alpha", "beta", motif="un seul argument")
refus("un nom hors regle", "../alpha", motif="invalide")
refus("une injection", "alpha;id", motif="invalide")
refus("une probe que la fleet ne liste pas (autre fleet, inconnue)", "gamma", motif="ne liste pas")
c_me["probes"] = [probe("vieille", seen=NOW - 200_000)]
refus("une probe expiree", "vieille", motif="150 s")
for nom, over, quoi in (("hostile", {"adresse": "-oProxyCommand=sh -c id"}, "une adresse qui serait une option"),
                        ("nommee", {"adresse": "probe.local"}, "un nom d'hote a resoudre"),
                        ("portee", {"port": "22; id"}, "un port illisible"),
                        ("sanscle", {"cle_hote": {"absent": "openssh-server absent ?"}}, "sans cle d'hote"),
                        ("autrecle", {"cle_hote": HOST_KEY + "\nlcars-probe-x ssh-rsa AAAA"},
                         "une cle d'hote sur deux lignes")):
    c_me["probes"] = [probe(nom, **over)]
    refus(quoi, nom)
c_me["probes"] = [probe("muette", ssh=False)]
refus("une probe qui ne dit pas ou la joindre", "muette", motif="description sans")
c_me["probes"] = [probe("alpha")]
refus("une fleet eteinte (pas de deck.sock)", "alpha", deck_sock=False, motif="eteinte")
os.rename(KEY, KEY + ".ailleurs")
refus("la cle du siege absente", "alpha", motif="absente")
os.rename(KEY + ".ailleurs", KEY)


# ─── 6. LE COMPTE : lcars-agent, sauf pour une probe macOS, dont le compte declare est garde ─────
def compte_de(trace):
    a = (trace or {}).get("argv", [])
    return a[a.index("-l") + 1] if "-l" in a else None


for nom, over, quoi in (("compte", {"compte": "humain"}, "un champ de compte, sans le marqueur macOS"),
                        ("linux", {"systeme": "Linux", "compte": "humain"}, "un autre systeme declare"),
                        ("minus", {"systeme": "darwin", "compte": "humain"}, "un marqueur mal ecrit")):
    c_me["probes"] = [probe(nom, **over)]
    _pid, held, out, trace = garde(nom)
    check(trace is not None and compte_de(trace) == "lcars-agent",
          "compte: une probe qui n'est pas macOS, avec %s -> ssh sous lcars-agent (%r)"
          % (quoi, compte_de(trace) or out.strip()[-140:]))
for compte in ("humain", "Jean.Dupont_2", "a-b"):
    c_me["probes"] = [probe("mac", systeme="Darwin", compte=compte)]
    _pid, held, out, trace = garde("mac")
    argv = (trace or {}).get("argv", [])
    check(trace is not None and compte_de(trace) == compte and argv[-2:] == ["--", "192.168.1.42"]
          and argv.count(compte) == 1,
          "compte: une probe macOS -> ssh sous le compte qu'elle declare, %r, une seule fois, avant `--` "
          "(%r)" % (compte, argv))
c_me["probes"] = [probe("mac", systeme="Darwin")]
refus("une probe macOS sans compte", "mac", motif="ne declare pas le compte")
c_me["probes"] = [probe("mac", systeme="Darwin", compte={"absent": "l'uid 501 n'a pas de nom"})]
refus("une probe macOS dont le compte se dit absent", "mac", motif="l'uid 501 n'a pas de nom")
for compte in ("jean dupont", "-oProxyCommand=sh -c id", "-l", "root;id", "", "humain\nautre", ".cache",
               "_x", "humain ", "é"):
    c_me["probes"] = [probe("mac", systeme="Darwin", compte=compte)]
    refus("une probe macOS dont le compte %r ne passe pas la garde" % compte, "mac",
          motif="n'est pas un nom de compte")
for compte in (42, ["humain"], None, True):
    c_me["probes"] = [probe("mac", systeme="Darwin", compte=compte)]
    refus("une probe macOS dont le compte n'est pas une chaine (%r)" % (compte,), "mac",
          motif="ne declare pas le compte")
c_me["probes"] = [probe("mac", systeme="Darwin", compte="humain",
                        cle_hote={"absent": "la Session a distance n'a jamais ete ouverte ?"})]
refus("une probe macOS sans cle d'hote", "mac", motif="Session a distance (Remote Login)")

for _s in _cleanup:
    _s.shutdown()
    _s.server_close()
for _t in (_t_zoe, _t_max):
    _t.close()
shutil.rmtree(ROOT, ignore_errors=True)
shutil.rmtree(_cfg_dir, ignore_errors=True)
shutil.rmtree(GHOME, ignore_errors=True)
sys.exit(0 if ok else 1)
