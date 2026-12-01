#!/usr/bin/env python3
"""Self-test for probe_cache_labels.py (#1565 review, PROBE-ERROR).

Runs the probe against a fake stdio server in each failure mode and checks that the failure is
recorded in the row it belongs to and that the probe exits 1; a normal server exits 0. Standard
library only.

    python3 Scripts/observations/test_probe_cache_labels.py
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROBE = os.path.join(HERE, "probe_cache_labels.py")

FAKE_SERVER = r'''#!/usr/bin/env python3
import json, os, sys
mode = os.environ["FAKE_MODE"]
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    if mode == "null-frame":
        sys.stdout.write("null\n")
        sys.stdout.flush()
    if msg.get("method") == "initialize":
        if mode == "init-error":
            out = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32603, "message": "boom"}}
        else:
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"serverInfo": {"name": "fake", "version": "0"}}}
    else:
        uri = msg["params"]["uri"]
        if mode == "read-error":
            out = {"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32603, "message": "read failed"}}
        elif mode == "no-reply" and uri == "logic://tracks":
            continue
        elif mode == "malformed":
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"contents": []}}
        elif mode == "typed-failure":
            body = {"error": "operation_timeout", "hint": "deadline"}
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"contents": [{"text": json.dumps(body)}]}}
        else:
            if uri == "logic://tracks":
                body = {"source": "ax_live", "fetched_at": "x", "cache_age_sec": 0.1, "data": []}
            else:
                body = {"cache": {"transport_age_sec": None}}
            out = {"jsonrpc": "2.0", "id": msg["id"], "result": {"contents": [{"text": json.dumps(body)}]}}
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()
'''


def run(mode, workdir):
    server = os.path.join(workdir, "fake_server.py")
    with open(server, "w") as handle:
        handle.write(FAKE_SERVER)
    os.chmod(server, 0o755)
    out = os.path.join(workdir, mode + ".jsonl")
    env = dict(os.environ, FAKE_MODE=mode, PROBE_REPLY_TIMEOUT_S="1")
    proc = subprocess.run([sys.executable, "-I", PROBE, server, out, "0", "0"],
                          env=env, capture_output=True, text=True, timeout=120)
    rows = [json.loads(line) for line in open(out)] if os.path.exists(out) else []
    return proc.returncode, rows


def main():
    problems = []
    with tempfile.TemporaryDirectory() as workdir:
        code, rows = run("ok", workdir)
        if code != 0 or any("failure" in row for row in rows) or len(rows) != 11:
            problems.append(f"ok: exit {code}, rows {rows}")
        code, rows = run("init-error", workdir)
        if code != 1 or not rows or rows[0].get("label") != "initialize" or "failure" not in rows[0]:
            problems.append(f"init-error: exit {code}, rows {rows}")
        for mode in ("read-error", "malformed", "typed-failure"):
            code, rows = run(mode, workdir)
            if code != 1 or len(rows) != 11 or not all("failure" in row for row in rows):
                problems.append(f"{mode}: exit {code}, rows {rows}")
            if any("track_count" in row or "cache" in row for row in rows):
                problems.append(f"{mode}: a failed read was recorded as data: {rows}")
        # The typed failure is recorded as the server's typed error and hint, not as a generic
        # malformed result.
        code, rows = run("typed-failure", workdir)
        expected = {"typed_error": "operation_timeout", "hint": "deadline"}
        if not rows or not all(row.get("failure") == expected for row in rows):
            problems.append(f"typed-failure: failure not recorded as the typed error: {rows}")
        # A JSON `null` frame before every reply is skipped; the replies still count.
        code, rows = run("null-frame", workdir)
        if code != 0 or len(rows) != 11 or any("failure" in row for row in rows):
            problems.append(f"null-frame: exit {code}, rows {rows}")
        code, rows = run("no-reply", workdir)
        tracks = [row for row in rows if row.get("uri") == "logic://tracks"]
        if code != 1 or not tracks or not all("no reply" in str(row.get("failure")) for row in tracks):
            problems.append(f"no-reply: exit {code}, rows {rows}")
    for problem in problems:
        print("FAIL", problem)
    print("probe_cache_labels self-test:", "FAIL" if problems else "PASS")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
