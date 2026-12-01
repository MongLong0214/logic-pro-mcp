#!/usr/bin/env python3
"""Read-only probe for #1565 cache labels and empty ages.

Starts ONE fresh server process and, with no tool call, reads logic://system/health, then
logic://tracks; waits IDLE seconds (default 45); reads logic://tracks twice, then six more times
GAP seconds apart (default 7); and reads logic://system/health again. Prints one JSON line per read
with the tracks `source`, `fetched_at` and `cache_age_sec`, or the health `cache` section, and
writes the same lines to OUT.

A failed initialize, a missing reply, a JSON-RPC error, a result that does not parse and a typed
read failure (a body with `error`) are recorded in that read's row as `failure` and make the probe
exit 1; a run where every read answered exits 0.

    python3 Scripts/observations/probe_cache_labels.py <path to LogicProMCP> <out.jsonl> [IDLE] [GAP]

Re-runs docs/observations/2026-12-01-issue-1565-cache-labels-and-empty-ages.json; its self-test
is test_probe_cache_labels.py. Standard library only.
"""
import json
import os
import queue
import subprocess
import sys
import threading
import time

REPLY_TIMEOUT_S = 60
USAGE = "usage: probe_cache_labels.py <path to LogicProMCP> <out.jsonl> [IDLE] [GAP]"


def main(argv):
    proc_box = []
    try:
        return _run(argv, proc_box)
    finally:
        for proc in proc_box:
            if proc.poll() is None:
                proc.kill()


def _run(argv, proc_box):
    if len(argv) < 3:
        print(USAGE, file=sys.stderr)
        return 2
    binary, out_path = argv[1], argv[2]
    idle = float(argv[3]) if len(argv) > 3 else 45.0
    gap = float(argv[4]) if len(argv) > 4 else 7.0
    timeout_s = float(os.environ.get("PROBE_REPLY_TIMEOUT_S", REPLY_TIMEOUT_S))
    env = dict(os.environ, LOG_LEVEL="info")
    with open(out_path + ".server.stderr", "w") as server_stderr:
        proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=server_stderr, env=env)
    proc_box.append(proc)
    replies = queue.Queue()

    def pump():
        for line in proc.stdout:
            try:
                frame = json.loads(line)
            except ValueError:
                frame = None
            # Every frame goes through; `call` decides what is a reply.
            replies.put(frame)

    threading.Thread(target=pump, daemon=True).start()
    pending = {}
    next_id = [0]

    def send(message):
        proc.stdin.write((json.dumps(message) + "\n").encode())
        proc.stdin.flush()

    def call(method, params):
        next_id[0] += 1
        request_id = next_id[0]
        sent = time.monotonic()
        try:
            send({"jsonrpc": "2.0", "id": request_id, "method": method, "params": params})
        except (BrokenPipeError, OSError) as exc:
            return None, time.monotonic() - sent, f"server closed its input ({exc.__class__.__name__})"
        while time.monotonic() - sent < timeout_s:
            if request_id in pending:
                return pending.pop(request_id), time.monotonic() - sent, None
            try:
                message = replies.get(timeout=0.25)
            except queue.Empty:
                if proc.poll() is not None and replies.empty():
                    return None, time.monotonic() - sent, f"server exited with code {proc.returncode}"
                continue
            # A frame that is not an object, or whose id is not a plain int or string, is not a
            # reply to anything this probe sent; it is skipped, never indexed.
            if not isinstance(message, dict):
                continue
            frame_id = message.get("id")
            if isinstance(frame_id, bool) or not isinstance(frame_id, (int, str)):
                continue
            pending[frame_id] = message
        return None, time.monotonic() - sent, f"no reply within {timeout_s:.0f} s"

    failures = 0
    with open(out_path, "w") as out:
        def emit(row):
            nonlocal failures
            if "failure" in row:
                failures += 1
            line = json.dumps(row)
            out.write(line + "\n")
            out.flush()
            print(line, flush=True)

        init, _, problem = call("initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                                               "clientInfo": {"name": "probe-cache-labels", "version": "1"}})
        if problem or init is None or "error" in init or not isinstance(init.get("result"), dict):
            emit({"label": "initialize",
                  "failure": problem or (init or {}).get("error") or "malformed result"})
            proc.kill()
            return 1
        send({"jsonrpc": "2.0", "method": "notifications/initialized"})

        def read(uri, label):
            message, elapsed, problem = call("resources/read", {"uri": uri})
            row = {"label": label, "uri": uri, "elapsed_s": round(elapsed, 3),
                   "wall": time.strftime("%H:%M:%S")}
            if problem:
                row["failure"] = problem
            elif "error" in message:
                row["failure"] = {"jsonrpc_error": message["error"]}
            elif not isinstance(message.get("result"), dict):
                row["failure"] = "malformed result: no result object"
            else:
                body = None
                try:
                    body = json.loads(message["result"]["contents"][0]["text"])
                    if not isinstance(body, dict):
                        raise ValueError("body is not an object")
                except (KeyError, IndexError, TypeError, ValueError) as exc:
                    row["failure"] = f"malformed result: {exc}"
                    body = None
                if body is not None and "error" in body:
                    row["failure"] = {"typed_error": body.get("error"), "hint": body.get("hint")}
                elif body is not None and uri == "logic://tracks":
                    for key in ("source", "fetched_at", "cache_age_sec", "readable", "reason"):
                        row[key] = body.get(key)
                    data = body.get("data")
                    if isinstance(data, list):
                        row["track_count"] = len(data)
                    else:
                        row["failure"] = "malformed result: tracks data is not a list"
                elif body is not None:
                    if isinstance(body.get("cache"), dict):
                        row["cache"] = body["cache"]
                    else:
                        row["failure"] = "malformed result: health has no cache section"
            emit(row)

        read("logic://system/health", "health_cold")
        read("logic://tracks", "tracks_1")
        time.sleep(idle)
        read("logic://tracks", "tracks_after_idle_1")
        read("logic://tracks", "tracks_after_idle_2")
        for k in range(6):
            time.sleep(gap)
            read("logic://tracks", "tracks_spaced_%d" % (k + 1))
        read("logic://system/health", "health_end")
    try:
        proc.stdin.close()
    except OSError:
        pass
    proc.terminate()
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
