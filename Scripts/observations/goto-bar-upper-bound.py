#!/usr/bin/env python3
"""#1692 reverify harness: the highest bar goto_position reaches on Logic 13.

Drives a LogicProMCP binary as an MCP client over stdio against the Logic project in front, which
must be a disposable copy of QualFixtureR11. Run inside the Aqua tmux, under logic-run.sh. Sets the
tempo to 240, extends the project with a one-note record_sequence at bar 50000, then requests bars
around the 12-hour project end and records the playhead readback. Writes one JSON object to <out.json>.

  python3 Scripts/observations/goto-bar-upper-bound.py <LogicProMCP> <out.json>
"""
import json
import subprocess
import sys
import time

BIN, OUT = sys.argv[1:3]
EXTEND = "50000"
PROBES = (21601, 21602, 43200, 43201, 43202, 99999)


class MCP:
    def __init__(self, binary):
        self.p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.n = 0
        self.rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                "clientInfo": {"name": "lpm-1692-reverify", "version": "1"}})
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")

    def rpc(self, method, params):
        self.n += 1
        self.p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params}) + "\n")
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError("server closed")
            msg = json.loads(line)
            if msg.get("id") == self.n:
                return msg

    def call(self, tool, command, params=None):
        r = self.rpc("tools/call", {"name": tool, "arguments": {"command": command, "params": params or {}}})
        text = "".join(c.get("text", "") for c in r.get("result", {}).get("content", []))
        try:
            return json.loads(text)
        except ValueError:
            return {"raw": text[:400]}

    def read(self, uri):
        r = self.rpc("resources/read", {"uri": uri})
        try:
            return json.loads(r["result"]["contents"][0]["text"])
        except (KeyError, IndexError, ValueError):
            return {}

    def close(self):
        try:
            self.p.stdin.close()
            self.p.wait(timeout=10)
        except Exception:
            self.p.kill()


def track_name(m, index):
    data = m.read("logic://tracks")
    rows = data.get("data", data.get("tracks", data)) if isinstance(data, dict) else data
    try:
        return rows[index].get("name")
    except (IndexError, AttributeError, TypeError):
        return None



result = {"extend": [], "goto": []}
m = MCP(BIN)
try:
    m.call("logic_transport", "stop")
    tempo = m.call("logic_transport", "set_tempo", {"tempo": 240.0})
    result["tempo"] = str(tempo)[:300]
    if tempo.get("state") != "A" or tempo.get("observed") != 240:
        raise SystemExit("setup failed: tempo 240 not reached: %s" % result["tempo"])
    for eb in [int(x) for x in EXTEND.split(",")]:
        body = m.call("logic_tracks", "record_sequence", {"bar": eb, "notes": "60,0,200"})
        result["extend"].append({"bar": eb, "state": body.get("state"), "reason": body.get("reason") or body.get("error") or body.get("hint"), "raw": str(body)[:600]})
        if body.get("success") is not True or body.get("end_bar") != eb + 1:
            raise SystemExit("setup failed: record_sequence bar %d did not import: %s" % (eb, str(body)[:300]))
        for b in PROBES:
            body = m.call("logic_transport", "goto_position", {"bar": b})
            time.sleep(0.3)
            result["goto"].append({"phase": "after_extend_%d" % eb, "bar": b, "state": body.get("state"),
                                   "reason": body.get("reason") or body.get("error"), "observed": body.get("observed")})
    m.call("logic_transport", "goto_position", {"bar": 1})
finally:
    m.close()
with open(OUT, "w", encoding="utf-8") as handle:
    json.dump(result, handle, ensure_ascii=False, indent=1)
print(json.dumps(result, ensure_ascii=False))
