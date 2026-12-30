#!/usr/bin/env python3
# tests of services/privileged-executor.py — the converger's verdict reaches its caller, whatever its output
#
# WHY THIS FILE EXISTS. On beta (2026-09-26 -> 10-03) the converger played a zip with `sh` and wrote
# binary bytes; the executor read its output as strict UTF-8, raised, and dropped the request without
# a verdict. The reconciler saw no answer and asked again on its next tick: 718 full convergences a
# day, each re-downloading the archives. A verdict must come back whatever the converger prints.
import importlib.util
import os
import socket
import stat
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

ok = True


def check(cond, label):
    global ok
    print(("PASS: " if cond else "FAIL: ") + label)
    if not cond:
        ok = False


HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "..", "services", "privileged-executor.py")
if not os.path.isfile(SRC):
    print("FAIL: privileged-executor.py introuvable (%s) — sujet manquant" % SRC)
    sys.exit(1)

HEAD = "eb50ce2c04ee13ac270ab8971844a4c5736728b0"
WORK = tempfile.mkdtemp(prefix="lcars-privexec-")


class Forge(BaseHTTPRequestHandler):
    """The protected branch's head, as the forge answers it."""

    def do_GET(self):
        body = ('{"commit":{"id":"%s"}}' % HEAD).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


forge = HTTPServer(("127.0.0.1", 0), Forge)
threading.Thread(target=forge.serve_forever, daemon=True).start()

spec = importlib.util.spec_from_file_location("privexec", SRC)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.FORGE_BASE_URL = "http://127.0.0.1:%d" % forge.server_port


def converger(rc):
    """A converger that writes the byte 0xba (not UTF-8) on both streams, then exits `rc`."""
    path = os.path.join(WORK, "converge-%d" % rc)
    with open(path, "w") as fh:
        fh.write("#!/bin/sh\nprintf 'PK\\003\\004 \\272\\n'\nprintf '\\272\\n' >&2\nexit %d\n" % rc)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
    return path


def verdict():
    """One request through the real handler, as the reconciler sends it: the line that comes back."""
    caller, door = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    t = threading.Thread(target=mod._guarded, args=(door,))
    t.start()
    caller.settimeout(20)
    line = caller.makefile("r", encoding="utf-8").readline().rstrip("\n")
    t.join(20)
    caller.close()
    return line


mod.CONVERGE_BIN = converger(3)
got = verdict()
check(got == "FAIL:converger_failed:3",
      "a converger that prints non-UTF-8 and fails: its code comes back (%r)" % got)

mod.CONVERGE_BIN = converger(0)
got = verdict()
check(got == "OK:%s" % HEAD,
      "a converger that prints non-UTF-8 and succeeds: the applied head comes back (%r)" % got)


# ─── WHAT A REFUSED CONVERGENCE LEAVES IN THE JOURNAL ───────────────────────────────────────────
#
# WHY. On 2026-11-24 rust failed four times with rc 3 and the journal showed only
# `egress engineer <- crates.io …`: the converger writes its egress lines on stdout AFTER the loop,
# even when a manifest failed, and the executor kept the last stdout line. The cause — rustup-init's
# `error:` and the converger's `A ECHOUE`, both on stderr — was lost, and was read again by replaying
# the converger as root.

JOURNAL = []


def journaled(fn):
    """`fn()` with every line the executor logs captured; the captured text comes back with its result."""
    del JOURNAL[:]
    real = mod.log
    mod.log = lambda msg: JOURNAL.append(msg)
    try:
        res = fn()
    finally:
        mod.log = real
    return res, "\n".join(JOURNAL)


def script(name, body):
    path = os.path.join(WORK, name)
    with open(path, "w") as fh:
        fh.write("#!/bin/sh\n" + body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC)
    return path


PROXY_ERR = "error: unknown proxy name: '0123456789abcdef0123456789abcdef'"
ECHOUE = "toolchain-converger: rust A ECHOUE (rc=3) — le marqueur n'est PAS pose"
EGRESS = "toolchain-converger: egress engineer <- crates.io index.crates.io static.crates.io"

# The real shape: progress on stdout, the installer's error then 30 lines of noise on stderr, the
# converger's failure line on stderr, and the egress line LAST on stdout.
mod.CONVERGE_BIN = script("converge-rust", (
    "echo 'toolchain-converger: python applique a %s'\n"
    "echo 'info: downloading installer' >&2\n"
    "echo \"%s\" >&2\n"
    "i=0; while [ $i -lt 30 ]; do echo \"  note: rustup step $i\" >&2; i=$((i+1)); done\n"
    "echo \"%s\" >&2\n"
    "echo '%s'\n"
    "exit 3\n") % (HEAD, PROXY_ERR, ECHOUE, EGRESS))
got, journal = journaled(verdict)
check(got == "FAIL:converger_failed:3",
      "a refused convergence still answers its code alone (%r)" % got)
check(PROXY_ERR in journal,
      "the installer's error, on stderr and not the last line, reaches the journal")
check(ECHOUE in journal, "the converger's `A ECHOUE` line reaches the journal")
check(EGRESS in journal, "the last stdout line is still in the journal")

# A huge output — cargo build logs: megabytes of failure-looking lines on stderr, and a 3 MB line
# last on stdout. What the journal receives for one convergence stays bounded.
mod.CONVERGE_BIN = script("converge-huge", (
    "yes 'error[E0425]: cannot find value in this scope' | head -c 4000000 >&2\n"
    "echo \"%s\" >&2\n"
    "head -c 3000000 /dev/zero | tr '\\000' x\n"
    "echo\n"
    "exit 3\n") % ECHOUE)
got, journal = journaled(verdict)
check(got == "FAIL:converger_failed:3",
      "a refused convergence with megabytes of output answers its code (%r)" % got)
check(len(journal) < 64 * 1024,
      "megabytes of converger output leave a bounded journal (%d bytes)" % len(journal))
check(len(JOURNAL) <= 64,
      "megabytes of converger output leave a bounded number of journal lines (%d)" % len(JOURNAL))
check(ECHOUE in journal, "under a huge output, the last failure line still reaches the journal")

# A token in an installer's output does not reach the journal: the unit may set FORGE_TOKEN, and
# the converger and its installers inherit it.
SECRET = "f00dbabe5ec7e7f00dbabe5ec7e7f00dbabe5ec7"
mod.FORGE_TOKEN = SECRET
mod.CONVERGE_BIN = script("converge-leak", (
    "echo 'error: fetch https://x-access-token:s3cr3tpw@forge.example/o/r.git refused' >&2\n"
    "echo 'error: GET https://dl.example/a.tgz?access_token=abcd1234&x=1 -> 403' >&2\n"
    "echo 'error: Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload' >&2\n"
    "echo 'error: bad credential %s' >&2\n"
    "echo \"%s\" >&2\n"
    "echo 'last line with %s'\n"
    "exit 3\n") % (SECRET, ECHOUE, SECRET))
try:
    got, journal = journaled(verdict)
finally:
    mod.FORGE_TOKEN = ""
check(got == "FAIL:converger_failed:3", "a refused convergence that leaks answers its code (%r)" % got)
check(SECRET not in journal, "FORGE_TOKEN printed by an installer is masked in the journal")
check("s3cr3tpw" not in journal, "the credentials of a URL are masked in the journal")
check("abcd1234" not in journal, "a `token=` query value is masked in the journal")
check("eyJhbGciOiJIUzI1NiJ9" not in journal, "an Authorization header value is masked in the journal")
check("forge.example/o/r.git" in journal and ECHOUE in journal,
      "masking keeps the rest of the line readable")

forge.shutdown()
sys.exit(0 if ok else 1)
