#!/usr/bin/env bats
# bats tests for `lcars probe` — the human's half of the probes (`Fleet.Probe`): `probe list`,
# `probe <verbe> <nom>` and `probe enroll`, through the human's control socket and nothing else.
#
# The socket is a DOUBLE: a python3 HTTP server on an AF_UNIX socket at LCARS_API_SOCK, which answers
# as `Fleet.API.ControlRouter` does (the route's own ExUnit suite pins the runtime side:
# runtime/test/fleet/api/control_router_probes_test.exs) and writes every request it receives to
# a journal, so a refusal can be shown to have sent nothing. curl is the real one.
#
# The double knows three probes: `pi-bench` (alive, one order waiting from an architect, one
# result), `pi-vieux` (expired) and `pi-pleine` (queue full); any other name is unknown. A file
# `<journal>.vide` makes it serve an empty list. `POST /api/probes/enroll` issues the code `0427`,
# expiring 15 minutes after the double's clock; a file `<journal>.plein` makes it refuse with
# `no_code_free`.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../bin/lcars"
  TMP="$(mktemp -d)"
  export HOME="$TMP"
  export LCARS_API_SOCK="$TMP/api.sock"
  JOURNAL="$TMP/requetes.jsonl"
  : > "$JOURNAL"

  cat > "$TMP/double.py" <<'PY'
import http.server
import json
import os
import socketserver
import sys
import time

sock, journal = sys.argv[1], sys.argv[2]
now = int(time.time() * 1000)
with open(journal + ".debut", "w") as f:
    f.write(str(now // 1000))

LISTE = {
    "count": 1,
    "probes": [{
        "name": "pi-bench",
        "description": {"hostname": "pi-bench"},
        "seen_at_ms": now - 12000,
        "expires_at_ms": now + 138000,
        "pending": [{"id": "a1b2c3d4e5f60718", "verb": "restart", "args": {},
                     "queued_at_ms": now - 5000, "delivered_at_ms": None,
                     "ordered_by": "lcars-fleet-architect-0d"}],
        "results": [{"id": "0f0e0d0c0b0a0908", "verb": "status", "args": {}, "ok": True,
                     "sortie": "up", "received_at_ms": now - 12000, "ordered_by": "human"}],
    }],
}

REFUS = {
    "pi-vieux": (410, "probe_expired", "cette probe est muette depuis plus de 150 s"),
    "pi-pleine": (429, "queue_full", "cette probe a deja 16 ordres en attente"),
}


class Porte(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def repondre(self, status, corps):
        raw = json.dumps(corps).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def noter(self, corps):
        with open(journal, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path, "body": corps}) + "\n")

    def do_GET(self):
        self.noter(None)
        if self.path == "/api/probes" and os.path.exists(journal + ".vide"):
            self.repondre(200, {"count": 0, "probes": []})
        elif self.path == "/api/probes":
            self.repondre(200, LISTE)
        else:
            self.repondre(404, {"error": "not found"})

    def do_POST(self):
        n = int(self.headers.get("content-length") or 0)
        corps = json.loads(self.rfile.read(n) or b"null")
        self.noter(corps)
        if self.path == "/api/probes/enroll":
            if os.path.exists(journal + ".plein"):
                return self.repondre(503, {"error": "no_code_free",
                                           "why": "tous les codes d'enregistrement sont pris"})
            return self.repondre(201, {"code": "0427", "issued_at_ms": now,
                                       "expires_at_ms": now + 900000, "ttl_s": 900})
        parts = self.path.split("/")
        if len(parts) != 5 or parts[:3] != ["", "api", "probes"] or parts[4] != "orders":
            return self.repondre(404, {"error": "not found"})
        nom = parts[3]
        if nom in REFUS:
            status, cause, why = REFUS[nom]
            return self.repondre(status, {"error": cause, "why": why})
        if nom != "pi-bench":
            return self.repondre(404, {"error": "unknown_probe",
                                       "why": "aucune probe de ce nom n'a appele cette fleet"})
        self.repondre(201, {"id": "feedc0de12345678", "verb": corps.get("verb"),
                            "args": corps.get("args", {}), "probe": nom, "ordered_by": "human"})


class Serveur(socketserver.UnixStreamServer):
    def get_request(self):
        req, _ = super().get_request()
        return req, ("double", 0)


if os.path.exists(sock):
    os.unlink(sock)
Serveur(sock, Porte).serve_forever()
PY

  python3 "$TMP/double.py" "$LCARS_API_SOCK" "$JOURNAL" &
  DOUBLE_PID=$!
  for _ in $(seq 1 100); do
    [[ -S "$LCARS_API_SOCK" ]] && break
    sleep 0.05
  done
  [[ -S "$LCARS_API_SOCK" ]] || { echo "le double du socket de controle n'a pas monte" >&2; return 1; }
}

teardown() {
  kill "$DOUBLE_PID" 2>/dev/null || true
  wait "$DOUBLE_PID" 2>/dev/null || true
  rm -rf "$TMP"
}

# The requests the double received, one JSON object per line.
requetes() { cat "$JOURNAL"; }
nb_requetes() { wc -l < "$JOURNAL" | tr -d ' '; }

@test "probe list: each probe, its waiting order with its giver, its result" {
  run "$SCRIPT" probe list
  [ "$status" -eq 0 ]
  [[ "$output" == *"pi-bench"* ]]
  [[ "$output" == *"1 ordre(s) en attente"* ]]
  [[ "$output" == *"a1b2c3d4e5f60718"*"restart"*"en attente"*"par lcars-fleet-architect-0d"* ]]
  [[ "$output" == *"0f0e0d0c0b0a0908"*"status"*"ok"*"par human"* ]]
  [[ "$(requetes)" == *'"method": "GET", "path": "/api/probes"'* ]]
}

@test "probe <verbe> <nom>: the order is deposited through the control socket, its id shown" {
  run "$SCRIPT" probe restart pi-bench
  [ "$status" -eq 0 ]
  [[ "$output" == *"feedc0de12345678"* ]]
  [[ "$output" == *"donneur : human"* ]]
  [ "$(nb_requetes)" -eq 1 ]
  [[ "$(requetes)" == *'"method": "POST", "path": "/api/probes/pi-bench/orders", "body": {"verb": "restart"}'* ]]
}

@test "probe: each of the five verbs leaves as itself" {
  for verbe in start stop restart status update; do
    run "$SCRIPT" probe "$verbe" pi-bench
    [ "$status" -eq 0 ]
  done
  [ "$(nb_requetes)" -eq 5 ]
  for verbe in start stop restart status update; do
    [[ "$(requetes)" == *"\"body\": {\"verb\": \"$verbe\"}"* ]]
  done
}

@test "probe update --args: the object leaves with the order" {
  run "$SCRIPT" probe update pi-bench --args '{"ref":"main"}'
  [ "$status" -eq 0 ]
  [[ "$(requetes)" == *'"body": {"verb": "update", "args": {"ref": "main"}}'* ]]
}

@test "probe --args that is not JSON: refused before the fleet, nothing sent" {
  run "$SCRIPT" probe update pi-bench --args 'pas du json'
  [ "$status" -ne 0 ]
  [[ "$output" == *"--args n'est pas du JSON"* ]]
  [ "$(nb_requetes)" -eq 0 ]
}

@test "probe: an unknown name exits non-zero and names the cause" {
  run "$SCRIPT" probe restart fantome
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown_probe"* ]]
  [[ "$output" == *"rien n'est depose"* ]]
}

@test "probe: an expired probe and a full queue exit non-zero, each with its cause" {
  run "$SCRIPT" probe status pi-vieux
  [ "$status" -ne 0 ]
  [[ "$output" == *"probe_expired"* ]]

  run "$SCRIPT" probe status pi-pleine
  [ "$status" -ne 0 ]
  [[ "$output" == *"queue_full"* ]]
}

@test "probe: a name outside the probe rule is refused before the fleet, nothing sent" {
  for nom in "Pi_Bench" "../admin" "$(printf 'x%.0s' $(seq 1 33))"; do
    run "$SCRIPT" probe restart "$nom"
    [ "$status" -ne 0 ]
    [[ "$output" == *"n'est le nom d'aucune probe"* ]]
  done
  [ "$(nb_requetes)" -eq 0 ]
}

@test "probe: a verb outside the five, or none, is refused and sends nothing" {
  for verbe in reboot say enrol; do
    run "$SCRIPT" probe "$verbe" pi-bench
    [ "$status" -ne 0 ]
    [[ "$output" == *"verbe inconnu"* ]]
  done
  run "$SCRIPT" probe
  [ "$status" -ne 0 ]
  [[ "$output" == *"verbe requis"* ]]
  run "$SCRIPT" probe restart
  [ "$status" -ne 0 ]
  [[ "$output" == *"nom de probe requis"* ]]
  [ "$(nb_requetes)" -eq 0 ]
}

@test "probe: a fleet that does not answer exits non-zero and says so" {
  export LCARS_API_SOCK="$TMP/absent.sock"
  run "$SCRIPT" probe list
  [ "$status" -ne 0 ]
  [[ "$output" == *"la fleet ne repond pas"*"$TMP/absent.sock"* ]]

  run "$SCRIPT" probe restart pi-bench
  [ "$status" -ne 0 ]
  [[ "$output" == *"la fleet ne repond pas"* ]]
}

@test "probe list: an empty fleet says so, and exits 0" {
  touch "$JOURNAL.vide"
  run "$SCRIPT" probe list
  [ "$status" -eq 0 ]
  [[ "$output" == *"aucune probe vivante"* ]]
}

@test "probe enroll: the code and its expiry, 15 minutes later, from the control socket" {
  run "$SCRIPT" probe enroll
  [ "$status" -eq 0 ]
  [[ "$output" == *"code d'enregistrement : 0427"* ]]
  [[ "$output" == *"(15 min), usage unique"* ]]
  [ "$(nb_requetes)" -eq 1 ]
  [[ "$(requetes)" == *'"method": "POST", "path": "/api/probes/enroll"'* ]]
}

@test "probe enroll: the expiry shown is the one the fleet answered" {
  run "$SCRIPT" probe enroll
  [ "$status" -eq 0 ]
  heure="$(sed -n "s/.*valable jusqu'a \([0-9:]*\) .*/\1/p" <<< "$output")"
  # The double answers `now + 900000` ms, `now` taken when it started (written to `.debut`, in
  # seconds): the time shown is that instant plus 15 minutes, in local time, to the second.
  debut="$(cat "$JOURNAL.debut")"
  attendue="$(date -d "@$(( debut + 900 ))" +%H:%M:%S)"
  [ "$heure" = "$attendue" ]
}

@test "probe enroll: a refusal exits non-zero and names its cause; arguments are refused" {
  touch "$JOURNAL.plein"
  run "$SCRIPT" probe enroll
  [ "$status" -ne 0 ]
  [[ "$output" == *"no_code_free"* ]]

  : > "$JOURNAL"
  run "$SCRIPT" probe enroll pi-bench
  [ "$status" -ne 0 ]
  [[ "$output" == *"aucun argument"* ]]
  [ "$(nb_requetes)" -eq 0 ]
}

@test "the help names the command" {
  run "$SCRIPT" help
  [[ "$output" == *"lcars probe enroll"* ]]
  [[ "$output" == *"lcars probe list"* ]]
  [[ "$output" == *"probe start|stop|restart|status|update <nom>"* ]]
}
