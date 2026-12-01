#!/usr/bin/env python3
"""Self-test for probe_transport_read_timing.py (#1565 review R1565-05).

Runs the probe against a fake stdio server in three modes and checks what the reporter would see:
a JSON-RPC error and a missing reply are printed, recorded in the JSON, and exit 1; a normal reply
exits 0. Standard library only.

    python3 Scripts/observations/test_probe_transport_read_timing.py
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROBE = os.path.join(HERE, "probe_transport_read_timing.py")

FAKE_SERVER = r'''#!/usr/bin/env python3
import json, os, sys
mode = os.environ["FAKE_MODE"]
for line in sys.stdin:
    msg = json.loads(line)
    if msg.get("method") == "initialize":
        if mode == "init-error":
            out = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32603, "message": "boom"}}
        else:
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"serverInfo": {"name": "fake", "version": "0"}}}
    elif msg.get("method") == "resources/read":
        if mode == "silent":
            continue
        if mode == "error":
            out = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32602, "message": "fake read error"}}
        else:
            body = {"source": "ax_live", "read_timing": {"phases": [["read_start", 0]], "ax_waits": [
                {"operation": "transport.get_state", "waited_ms": 5.0, "acquired": True, "blockers": []}]}}
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"contents": [{"text": json.dumps(body)}]}}
    else:
        continue
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
'''

failures = []


def case(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else f": {detail}"))
    if not ok:
        failures.append(name)


def run(mode, tmp):
    server = os.path.join(tmp, "fake-server")
    with open(server, "w") as f:
        f.write(FAKE_SERVER)
    os.chmod(server, 0o755)
    out = os.path.join(tmp, f"{mode}.json")
    env = dict(os.environ, FAKE_MODE=mode, PROBE_REPLY_TIMEOUT_S="1")
    proc = subprocess.run([sys.executable, PROBE, server, "--reads", "1", "--gap", "0", "--json", out],
                          capture_output=True, text=True, env=env, timeout=60)
    record = json.load(open(out)) if os.path.exists(out) else {}
    return proc, record


with tempfile.TemporaryDirectory() as tmp:
    proc, record = run("error", tmp)
    case("a JSON-RPC error exits 1", proc.returncode == 1, proc.returncode)
    case("a JSON-RPC error is printed", "JSON-RPC ERROR" in proc.stdout and "fake read error" in proc.stdout,
         proc.stdout)
    case("a JSON-RPC error is recorded", record.get("reads", [{}])[0].get("jsonrpc_error", {}).get("message")
         == "fake read error", record)

    proc, record = run("silent", tmp)
    case("a missing reply exits 1", proc.returncode == 1, proc.returncode)
    case("a missing reply is printed", "NO REPLY" in proc.stdout, proc.stdout)
    case("a missing reply is recorded", "no_reply" in record.get("reads", [{}])[0], record)

    proc, record = run("init-error", tmp)
    case("a failed initialize exits 1 with no read", proc.returncode == 1 and record.get("reads") == [],
         (proc.returncode, record))

    proc, record = run("ok", tmp)
    case("a normal reply exits 0", proc.returncode == 0, (proc.returncode, proc.stdout, proc.stderr))
    case("a normal reply prints its wait", "wait transport.get_state: 5.0 ms, got the channel" in proc.stdout,
         proc.stdout)
    case("a normal reply records no failure", record.get("failures") == [], record)

sys.exit(1 if failures else 0)
