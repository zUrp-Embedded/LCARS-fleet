#!/usr/bin/env python3
# regression test — MCP stdio bridge (bin/fleet_mcp_stdio_bridge.py), central STUBBED (AF_UNIX
#         socket).
#
# Covers (SHIM test, central stubbed on a local AF_UNIX socket): the MCP stdio handshake
# (initialize/tools/list), tools/call forwarded to central over the per-pod socket, identity
# NON-injection (arguments are forwarded AS-IS — no `_lcars_*` key, even with LCARS_POD_ID in the env),
# JSON-RPC -32601 on an unknown method, and JSON-RPC -32000 when the socket is unreachable (no silent
# crash).
# Does NOT cover (= supervised e2e gates): the real central fleet_mcp (Elixir round-trip), execution in
# a real bwrap pod. Nor any tool SCHEMA: since F-C138 the bridge holds no catalogue, so there is nothing
# schema-shaped here to test — see the Elixir side (test/fleet/mcp/pod_socket_test.exs).
# Run: python3 runtime/test/bin/fleet_mcp_stdio_bridge_test.py  (exit 0 = pass).
import collections
import importlib.util
import json
import os
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import types

BRIDGE = os.path.join(
    os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
    "bin", "fleet_mcp_stdio_bridge.py",
)
received = []
# Test E: the first call is held until central has received the second one.
second_seen = threading.Event()

# Central stubbed on a local AF_UNIX socket (standing in for Fleet.MCP.PodSocketAcceptor). The bridge
# does connect→one line→one line→close PER call, so each connection is one handler. Newline-framed (like
# `{:packet, :line}` on the Elixir side): read ONE line (readline → up to the `\n`), answer ONE line
# (`json + "\n"`). The response is the full JSON-RPC envelope with `result` (the bridge extracts the
# `result` field). `_echo_args` echoes the forwarded arguments back → that is what proves NO identity was
# injected into them.


class Stub(socketserver.StreamRequestHandler):
    def handle(self):
        line = self.rfile.readline()
        if not line:
            return
        body = json.loads(line.decode())
        received.append(body)
        # F-C138 — central is now the source of tools/list (role filtering, server-side) and the bridge
        # FORWARDS it (like tools/call), so we stub a DISTINCT tools/list response to prove the relay.
        # tools/call returns the echo instead (identity non-injection, the heart of R9).
        if body.get("method") == "tools/list":
            result = {"tools": [
                {"name": "get_work_item", "inputSchema": {"type": "object", "properties": {}}},
                {"name": "submit_result", "inputSchema": {"type": "object", "properties": {}}},
            ]}
        elif body.get("params", {}).get("name") == "slow_tool":
            # Central WORKING but slow (a mutation whose composed git/forge ops take a while): the
            # answer comes AFTER the connect timeout, under the read timeout — Test D.
            time.sleep(4)
            result = {"done": True, "task": {"id": "SLOW-OK"}}
        elif body.get("params", {}).get("name") == "held_tool":
            # A long call (`ci_trial` waiting for its run): it answers only once the SECOND call has
            # reached central — a sequential bridge never sends that one, and the wait runs out.
            saw = second_seen.wait(6)
            # Still in flight a while after the second call: its answer has time to go out first.
            time.sleep(1)
            result = {"task": {"id": "HELD"}, "saw_second": saw}
        elif body.get("params", {}).get("name") == "second_tool":
            second_seen.set()
            result = {"task": {"id": "SECOND"}}
        elif body.get("params", {}).get("name") == "big_tool":
            # Test F: large answers released together, so the bridge writes them at the same time.
            fill = body["params"]["arguments"]["fill"]
            big_barrier.wait(10)
            result = {"task": {"id": "BIG"}, "fill": fill * BIG_LEN}
        else:
            result = {"done": False, "task": {"id": "T1"},
                      "_echo_args": body.get("params", {}).get("arguments")}
        resp = {"jsonrpc": "2.0", "id": body.get("id"), "result": result}
        self.wfile.write((json.dumps(resp) + "\n").encode())
        self.wfile.flush()


# AF_UNIX paths are capped at ~108 bytes — a short tmp dir is plenty.
SOCK_DIR = tempfile.mkdtemp(prefix="lcars-mcp-bridge-")
SOCK_PATH = os.path.join(SOCK_DIR, "central.sock")

# Test F's burst: as many calls at once as central serves for one pod (its per-pod cap).
BIG_N = 8


class CentralServer(socketserver.ThreadingUnixStreamServer):
    # Like the real central, the listen queue covers a burst up to the per-pod cap: socketserver's
    # default of 5 does not, and Linux then refuses the bridge's connect at once (EAGAIN) whenever
    # this stub is late to accept. Kept at the cap, below the real queue: a stub more tolerant than
    # central would hide its next defect.
    request_queue_size = BIG_N
    daemon_threads = True


srv = CentralServer(SOCK_PATH, Stub)
threading.Thread(target=srv.serve_forever, daemon=True).start()

BIG_LEN = 1 << 20
big_barrier = threading.Barrier(BIG_N)


# Central refusing a connection beyond its per-pod cap (Fleet.MCP.PodSocketAcceptor): one error frame,
# written at once, then the socket is closed WITHOUT the request being read.
REFUSAL = {"jsonrpc": "2.0", "id": None, "error": {
    "code": -32000,
    "message": "central refused the connection: per-pod connection cap reached (8 concurrent "
               "connections already served for this pod)",
    "data": {"reason": "per_pod_connection_cap", "cap": 8}}}


class RefusingStub(socketserver.BaseRequestHandler):
    def handle(self):
        self.request.sendall((json.dumps(REFUSAL) + "\n").encode())
        self.request.close()


REFUSE_PATH = os.path.join(SOCK_DIR, "refusing.sock")
refusing = CentralServer(REFUSE_PATH, RefusingStub)
threading.Thread(target=refusing.serve_forever, daemon=True).start()

ok = True


def check(cond, label):
    global ok
    print(("PASS" if cond else "FAIL") + ": " + label)
    ok = ok and bool(cond)


def run_bridge(env_extra, reqs):
    env = dict(os.environ)
    env.update(env_extra)
    p = subprocess.Popen(["python3", BRIDGE], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=env, text=True)
    inp = "".join(json.dumps(r) + "\n" for r in reqs)
    out, _err = p.communicate(inp, timeout=20)
    resps = [json.loads(l) for l in out.splitlines() if l.strip().startswith("{")]
    return {r.get("id"): r for r in resps if "id" in r}


def run_bridge_raw(env_extra, reqs, timeout=20):
    # Raw stdout lines, in the order the bridge wrote them.
    env = dict(os.environ)
    env.update(env_extra)
    p = subprocess.Popen(["python3", BRIDGE], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE, env=env, text=True)
    inp = "".join(json.dumps(r) + "\n" for r in reqs)
    out, _err = p.communicate(inp, timeout=timeout)
    return out.splitlines()


print("--- Test A: handshake + tools + forward over the socket (tools-only mode) ---")
# LCARS_POD_ID IS set in the env, but the bridge no longer reads it: it MUST NOT show up in the
# forwarded args (identity comes from the channel, central-side — never from the wire again).
base = {"LCARS_FLEET_MCP_SOCKET": SOCK_PATH, "LCARS_POD_ID": "test-pod-42"}
by_id = run_bridge(base, [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
    {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
     "params": {"name": "get_work_item", "arguments": {"foo": "bar"}}},
])
init = by_id.get(1, {}).get("result", {})
check(init.get("protocolVersion") == "2024-11-05", "initialize -> protocolVersion 2024-11-05")
check("tools" in init.get("capabilities", {}), "initialize -> capabilities.tools")
check("experimental" not in init.get("capabilities", {}), "initialize -> no experimental capability")
tools = sorted(t["name"] for t in by_id.get(2, {}).get("result", {}).get("tools", []))
# F-C138 — tools/list is FORWARDED to central (no local catalogue): the bridge relays central's list
# as-is, and central did RECEIVE the tools/list method.
check(tools == ["get_work_item", "submit_result"], f"tools/list FORWARDED, central's tools relayed -> {tools}")
check(any(r.get("method") == "tools/list" for r in received), "central received method=tools/list (forward, no local catalogue)")
check(by_id.get(3, {}).get("result", {}).get("task", {}).get("id") == "T1", "tools/call -> central's result returned")
check(received and received[-1].get("method") == "tools/call", "central received method=tools/call")
# Identity NON-injection: the arguments reach central EXACTLY as claude sent them, with no `_lcars_*`
# key added (even with LCARS_POD_ID in the env). That is the heart of the R9 fix.
fwd_args = received[-1].get("params", {}).get("arguments", {}) if received else {}
lcars_keys = sorted(k for k in fwd_args if k.startswith("_lcars_"))
check(lcars_keys == [], f"NO _lcars_* identity injected (forwarded args: {sorted(fwd_args)})")
check(fwd_args == {"foo": "bar"}, f"arguments forwarded AS-IS ({fwd_args})")

print("--- Test B: unreachable socket -> JSON-RPC error -32000 (no silent crash) ---")
nogo = {"LCARS_FLEET_MCP_SOCKET": os.path.join(SOCK_DIR, "absente.sock")}
by_idB = run_bridge(nogo, [
    {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "get_work_item", "arguments": {}}},
])
errB = by_idB.get(7, {}).get("error", {})
check(errB.get("code") == -32000, f"missing socket -> error -32000 ({errB.get('code')})")

print("--- Test C: unknown method -> JSON-RPC error -32601 ---")
by_id3 = run_bridge(base, [{"jsonrpc": "2.0", "id": 9, "method": "bogus/method", "params": {}}])
check(by_id3.get(9, {}).get("error", {}).get("code") == -32601, "unknown method -> error -32601")

print("--- Test D: SLOW central (answer after the connect timeout) -> RELAYED, not timed out ---")
# The read timeout must govern the readline stage, NOT the connect timeout: central's answer lands
# after CONNECT_TIMEOUT (2s here, 4s stub delay) but under READ_TIMEOUT (8s). The old single-timeout
# bridge killed the read at the connect bound -> the agent saw an error while central's effect
# completed, and its re-emit duplicated the mutation. Env-shrunk timeouts keep the proof fast.
slow_env = dict(base)
slow_env.update({"LCARS_MCP_CONNECT_TIMEOUT": "2", "LCARS_MCP_READ_TIMEOUT": "8"})
by_idD = run_bridge(slow_env, [
    {"jsonrpc": "2.0", "id": 11, "method": "tools/call",
     "params": {"name": "slow_tool", "arguments": {}}},
])
resD = by_idD.get(11, {}).get("result", {})
check(resD.get("task", {}).get("id") == "SLOW-OK",
      f"slow central answer RELAYED (read timeout governs the readline stage) -> {resD}")

print("--- Test E: a LONG call does not hold back the next one (each answer under its own id) ---")
# The held call answers only after central has received the second call. A sequential bridge sends
# the second only once the first has answered: the held call runs out its wait (saw_second False),
# and its answer comes first.
lines_e = run_bridge_raw(base, [
    {"jsonrpc": "2.0", "id": 21, "method": "tools/call", "params": {"name": "held_tool", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 22, "method": "tools/call", "params": {"name": "second_tool", "arguments": {}}},
])
resps_e = [json.loads(l) for l in lines_e if l.strip()]
ids_e = [r.get("id") for r in resps_e]
by_idE = {r.get("id"): r for r in resps_e}
check(ids_e == [22, 21], f"the second call is answered BEFORE the long one ends (stdout order {ids_e})")
check(by_idE.get(21, {}).get("result", {}).get("saw_second") is True,
      "central received the second call while the first was still in flight")
check(by_idE.get(21, {}).get("result", {}).get("task", {}).get("id") == "HELD"
      and by_idE.get(22, {}).get("result", {}).get("task", {}).get("id") == "SECOND",
      "each answer carries the JSON-RPC id of its own request")

print("--- Test F: concurrent answers stay whole lines on stdout ---")
# 8 answers of 1 MiB each, released together by central: the bridge writes them at the same time.
# Each stdout line must be ONE whole JSON answer, its fill homogeneous and complete. CPython's own
# stdout often keeps one write whole, so this end-to-end run passes even without send()'s lock:
# Test I is the run that proves the lock.
fills = "abcdefgh"[:BIG_N]
lines_f = run_bridge_raw(base, [
    {"jsonrpc": "2.0", "id": 30 + i, "method": "tools/call",
     "params": {"name": "big_tool", "arguments": {"fill": c}}}
    for i, c in enumerate(fills)
], timeout=60)
whole = []
for l in lines_f:
    try:
        whole.append(json.loads(l))
    except ValueError:
        whole.append(None)
check(len(lines_f) == BIG_N and None not in whole,
      f"{BIG_N} answers -> {len(lines_f)} stdout lines, each one a whole JSON line "
      f"({sum(1 for w in whole if w is None)} broken)")
# A call that got an error has no fill to compare: it is told apart from mixed bytes, and ALL the
# errors are shown (grouped). One call refused at connect makes the others fail too, on the barrier:
# a single error picked among them could hide the cause.
errors_f = collections.Counter(
    str(w["error"].get("message")) for w in whole if w is not None and "error" in w)
check(not errors_f, f"none of the {BIG_N} calls got an error" + "".join(
    f" | {n}x {message}" for message, n in errors_f.most_common()))
intact = all(
    w.get("result", {}).get("fill") == fills[w["id"] - 30] * BIG_LEN
    for w in whole if w is not None and "error" not in w
)
check(intact and sorted(w["id"] for w in whole if w) == [30 + i for i in range(BIG_N)],
      "each answer is under its own id, each result intact (no bytes of another answer inside)")

print("--- Test G: central refusing beyond its per-pod cap -> the agent's error NAMES the cap ---")
# Central writes its refusal frame and closes without reading the request: the frame is relayed,
# not the generic « connection closed » error.
by_idG = run_bridge({"LCARS_FLEET_MCP_SOCKET": REFUSE_PATH}, [
    {"jsonrpc": "2.0", "id": 41, "method": "tools/call",
     "params": {"name": "get_work_item", "arguments": {}}},
])
errG = by_idG.get(41, {}).get("error", {})
check(errG.get("code") == -32000 and "per-pod connection cap" in errG.get("message", ""),
      f"refused call -> error naming the per-pod cap ({errG.get('message')})")
check("empty response" not in errG.get("message", ""), "not the generic closed-connection error")

# In-process, the bridge module loaded from its file (main() is not run): the two seams the
# subprocess runs cannot force.
spec = importlib.util.spec_from_file_location("fleet_mcp_stdio_bridge", BRIDGE)
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)

print("--- Test H: the refusal is relayed even when central closed BEFORE the request was sent ---")
# The bridge's send then fails (broken pipe): it must still read the frame central wrote.

class LateSendSocket(socket.socket):
    def connect(self, address):
        super().connect(address)
        # Wait until central has written its frame and closed: the send that follows hits a
        # closed peer.
        time.sleep(0.5)


bridge.SOCKET_PATH = REFUSE_PATH
bridge.socket = types.SimpleNamespace(AF_UNIX=socket.AF_UNIX, SOCK_STREAM=socket.SOCK_STREAM,
                                      socket=LateSendSocket)
try:
    bridge.central_call("tools/call", {"name": "get_work_item", "arguments": {}})
    errH = "no error raised"
except Exception as e:  # noqa: BLE001 — the message is what is checked
    errH = str(e)
finally:
    bridge.socket = socket
check("per-pod connection cap" in errH, f"send after central closed -> the cap is still named ({errH})")

print("--- Test I: send() writes each answer as ONE line, whatever the stdout object does ---")
# A stdout that writes piecewise and yields between pieces: without send()'s own lock, concurrent
# answers interleave inside a line.


class PiecewiseOut:
    def __init__(self):
        self.parts = []

    def write(self, text):
        for i in range(0, len(text), 7):
            self.parts.append(text[i:i + 7])
            time.sleep(0)
        return len(text)

    def flush(self):
        pass


out_i = PiecewiseOut()
real_stdout = sys.stdout
sys.stdout = out_i
try:
    senders = [threading.Thread(target=bridge.send,
                                args=({"jsonrpc": "2.0", "id": 50 + n, "result": {"fill": c * 2000}},))
               for n, c in enumerate("abcdefgh")]
    for t in senders:
        t.start()
    for t in senders:
        t.join()
finally:
    sys.stdout = real_stdout
lines_i = "".join(out_i.parts).splitlines()
parsed_i = []
for l in lines_i:
    try:
        parsed_i.append(json.loads(l))
    except ValueError:
        parsed_i.append(None)
check(len(lines_i) == 8 and None not in parsed_i
      and all(w["result"]["fill"] == "abcdefgh"[w["id"] - 50] * 2000 for w in parsed_i),
      f"8 concurrent send() -> 8 whole JSON lines ({sum(1 for w in parsed_i if w is None)} broken)")

# F-C138 — the old Test D (bridge exposes create_issue+schema in architect mode) and the role-filtering
# anti-regression WERE REMOVED: the bridge hardcodes neither a catalogue nor role filtering any more.
# The create_issue schema (MA-19 invariant: `project` required) and role filtering are served by CENTRAL
# now, covered on the Elixir side by test/fleet/mcp/pod_socket_test.exs (tools/list = base + role tools, deftool as
# the single source) plus the cap-profile schema conformance test.

srv.shutdown()
refusing.shutdown()
for path in (SOCK_PATH, REFUSE_PATH):
    try:
        os.remove(path)
    except OSError:
        pass
os.rmdir(SOCK_DIR)

print("\n=== VERDICT:", "ALL PASS" if ok else "FAILURES", "===")
sys.exit(0 if ok else 1)
