#!/usr/bin/env python3
"""Read-only timing probe for `logic://transport/state` (#1565).

Starts ONE fresh server process, sends `initialize` and `notifications/initialized`, then reads
`logic://transport/state` N times in sequence and times each call. It sends no tool call, so it
cannot change Logic. For every read it prints the wall time, `source`, `error`, and, from a build
that carries it, the reply's `read_timing`: the phases the read reached, what held the
Accessibility channel while it waited, and the control-bar census counters. The server's own
`read_timing`, `ax_actor_held` and `poller_cycle` stderr lines are printed at the end.

A read that got a JSON-RPC error, no reply at all, or a server that disconnected is printed and
recorded as such (`jsonrpc_error`, `no_reply`, `disconnected`); the `--json` record is still
written with everything read so far, and the script then exits 1. A failed `initialize` exits 1
before any read. Replies from earlier instrumented builds (a dict-shaped `ax_walks`) are read too. A read that answered with an `operation_timeout` body is a reading, not a failure.

    python3 Scripts/observations/probe_transport_read_timing.py <path to LogicProMCP> [--reads 8] [--gap 3]
        [--json out.json]

Re-runs docs/observations/2026-12-01-issue-1565-first-read-phase-timing-*.json. Standard library
only; Python 3.8 or later.
"""
import argparse
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time

URI = "logic://transport/state"
SERVER_LINES = ("read_timing", "ax_actor_held", "poller_cycle")


def _walk_rows(walks):
    """`ax_walks` as rows. Builds after review round 1 send a list of passes; earlier instrumented
    builds sent a dict keyed by walk name. Anything else yields no rows."""
    if isinstance(walks, list):
        return [w for w in walks if isinstance(w, dict)]
    if isinstance(walks, dict):
        return [dict(w, name=name) for name, w in walks.items() if isinstance(w, dict)]
    return []


def phase_summary(timing):
    """`name@ms` for each phase, then each wait for the Accessibility channel and what ran during
    it, then each census pass. Reads both the current reply shape and the earlier instrumented one,
    and never raises: a shape it does not know is reported, not fatal."""
    if not isinstance(timing, dict):
        return "(no read_timing in this build)"
    try:
        parts = [f"{p[0]}@{p[1]}" for p in timing.get("phases") or [] if isinstance(p, list) and len(p) == 2]
        text = " ".join(parts)
        for wait in timing.get("ax_waits") or []:
            if not isinstance(wait, dict):
                continue
            got = "got the channel" if wait.get("acquired") else "still waiting"
            text += f" | wait {wait.get('operation')}: {wait.get('waited_ms')} ms, {got}"
            for b in wait.get("blockers") or []:
                state = "finished" if b.get("completed") else "still running"
                text += f"; ran: {b.get('owner')}:{b.get('operation')} {b.get('overlap_ms')} ms of it ({state})"
            if wait.get("unattributed_ms"):
                text += f"; {wait.get('unattributed_ms')} ms not observed running any operation"
            for sus in wait.get("suspended") or []:
                text += f"; suspended inside: {sus.get('owner')}:{sus.get('operation')}"
        held = timing.get("ax_actor_holder_at_wait")      # earlier instrumented builds
        if isinstance(held, dict):
            text += f" | (earlier build) first holder seen at wait: {held.get('owner')}:{held.get('operation')}"
        for walk in _walk_rows(timing.get("ax_walks")):
            steps = walk.get("steps", walk.get("reads"))  # `reads` in the first instrumented builds
            text += (f" | {walk.get('name')}: {steps} steps"
                     + (f" in {walk.get('duration_ms')} ms" if "duration_ms" in walk else "")
                     + f", slowest gap {walk.get('max_gap_ms')} ms")
        return text
    except Exception as exc:  # noqa: BLE001 - a diagnostic printer must not lose the record
        return f"(read_timing in a shape this script does not know: {exc!r})"


class Disconnected(Exception):
    pass


def run(binary, reads, gap, timeout_s=None):
    """Returns the record; never raises for a server that errors, stays silent or disconnects."""
    timeout_s = timeout_s or float(os.environ.get("PROBE_REPLY_TIMEOUT_S", "90"))
    handle, stderr_path = tempfile.mkstemp(prefix="probe-transport-read-", suffix=".stderr")
    os.close(handle)
    rows, failures, version = [], [], None
    with open(stderr_path, "wb") as err:
        proc = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=err)
        replies = queue.Queue()

        def pump():
            for line in proc.stdout:
                try:
                    replies.put((time.monotonic(), json.loads(line)))
                except ValueError:
                    pass
        threading.Thread(target=pump, daemon=True).start()

        def send(message):
            try:
                proc.stdin.write((json.dumps(message) + "\n").encode())
                proc.stdin.flush()
            except (BrokenPipeError, OSError) as exc:
                raise Disconnected(f"server closed its input ({exc.__class__.__name__}); exit code {proc.poll()}")

        def wait_for(request_id):
            deadline = time.monotonic() + timeout_s
            while time.monotonic() < deadline:
                try:
                    at, message = replies.get(timeout=0.25)
                except queue.Empty:
                    if proc.poll() is not None and replies.empty():
                        raise Disconnected(f"server exited with code {proc.returncode} before replying")
                    continue
                if message.get("id") == request_id:
                    return at, message
            return None, None

        started = time.monotonic()
        try:
            send({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
                "protocolVersion": "2025-06-18", "capabilities": {},
                "clientInfo": {"name": "probe-transport-read-timing", "version": "1"}}})
            _, init = wait_for(0)
            if init is None or "error" in init:
                failures.append({"request": "initialize",
                                 "error": (init or {}).get("error") or f"no reply within {timeout_s:.0f} s"})
                print(f"initialize failed: {failures[-1]['error']}", flush=True)
                reads = 0
            version = (((init or {}).get("result") or {}).get("serverInfo") or {}).get("version")
            if reads:
                send({"jsonrpc": "2.0", "method": "notifications/initialized"})
            for n in range(1, reads + 1):
                if n > 1 and gap:
                    time.sleep(gap)
                sent = time.monotonic()
                row = {"n": n, "at_s": round(sent - started, 3)}
                try:
                    send({"jsonrpc": "2.0", "id": n, "method": "resources/read", "params": {"uri": URI}})
                    at, message = wait_for(n)
                except Disconnected as gone:
                    row["disconnected"] = str(gone)
                    rows.append(row)
                    failures.append({"request": f"read {n}", "error": str(gone)})
                    print(f"read {n}: SERVER DISCONNECTED ({gone})", flush=True)
                    break
                row["elapsed_s"] = round((at or time.monotonic()) - sent, 3)
                if message is None:
                    row["no_reply"] = f"no reply within {timeout_s:.0f} s"
                    failures.append({"request": f"read {n}", "error": row["no_reply"]})
                elif "error" in message:
                    row["jsonrpc_error"] = message["error"]
                    failures.append({"request": f"read {n}", "error": message["error"]})
                else:
                    try:
                        body = json.loads(message["result"]["contents"][0]["text"])
                    except (KeyError, IndexError, TypeError, ValueError):
                        body = {}
                    if isinstance(body, dict):
                        # `logic_cpu_percent` is kept for replies from builds before #1672.
                        for key in ("source", "error", "fetched_at", "read_timing",
                                    "logic_cpu_percent",
                                    "logic_cpu_percent_before_read", "logic_cpu_percent_before_read_reason",
                                    "logic_cpu_percent_at_deadline", "logic_cpu_percent_at_deadline_reason",
                                    "likely_causes"):
                            if key in body:
                                row[key] = body[key]
                rows.append(row)
                if "no_reply" in row:
                    print(f"read {n}: NO REPLY ({row['no_reply']})", flush=True)
                    continue
                if "jsonrpc_error" in row:
                    print(f"read {n}: JSON-RPC ERROR {json.dumps(row['jsonrpc_error'])}", flush=True)
                    continue
                print(f"read {n}: {row['elapsed_s']:.3f} s source={row.get('source')} "
                      f"error={row.get('error')} fetched_at={row.get('fetched_at')}", flush=True)
                print(f"  {phase_summary(row.get('read_timing'))}", flush=True)
        except Disconnected as gone:
            failures.append({"request": "initialize", "error": str(gone)})
            print(f"SERVER DISCONNECTED during initialize ({gone})", flush=True)
        finally:
            try:
                proc.stdin.close()
            except (BrokenPipeError, OSError):
                pass
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.terminate()
    with open(stderr_path, errors="replace") as err:
        server_lines = [line.rstrip() for line in err if any(k in line for k in SERVER_LINES)]
    os.remove(stderr_path)
    return {"server_version": version, "uri": URI, "reads": rows, "failures": failures,
            "server_log": server_lines}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("binary", help="path to the LogicProMCP executable")
    parser.add_argument("--reads", type=int, default=8)
    parser.add_argument("--gap", type=float, default=3.0, help="seconds between reads")
    parser.add_argument("--json", help="also write the full record here")
    args = parser.parse_args(argv)
    if not os.access(args.binary, os.X_OK):
        print(f"not an executable: {args.binary}", file=sys.stderr)
        return 2
    record = run(args.binary, args.reads, args.gap)
    print(f"server {record['server_version']}; server log lines:")
    for line in record["server_log"]:
        print(f"  {line}")
    if args.json:
        with open(args.json, "w") as out:
            json.dump(record, out, indent=1)
    if record["failures"]:
        print(f"FAILED: {len(record['failures'])} request(s) got a JSON-RPC error or no reply", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
