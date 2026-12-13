#!/usr/bin/env python3
"""#1692 reverify harness: track rename length cap and goto past the project end.

Drives a LogicProMCP binary as an MCP client over stdio against the Logic project in front, which
must be a disposable copy of QualFixtureR11 (128 bars). Run inside the Aqua tmux, under
logic-run.sh. Writes one JSON object to <out.json>.

  python3 Scripts/observations/rename-length-and-goto-past-end.py <LogicProMCP> <out.json>

Rename: track 1 is renamed to names at the server's cap (255 Latin characters; 170 Hangul and a
238-character mixed name, each 510 UTF-8 bytes) and read back; the original name is restored.
Goto: bars 129, 130, 9999 and 99999 are requested and the playhead readback is recorded.
"""
import json
import subprocess
import sys
import time

BIN, OUT = sys.argv[1:3]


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


result = {"rename": [], "goto": []}
m = MCP(BIN)
try:
    original = track_name(m, 0)
    m.call("logic_tracks", "select", {"index": 0})
    for label, name in [("latin255", "d" * 255), ("hangul170", "가" * 170),
                        ("mixed238", ("한글abc漢字" * 40)[:238])]:
        body = m.call("logic_tracks", "rename", {"index": 0, "name": name})
        time.sleep(0.5)
        observed = body.get("observed")
        result["rename"].append({
            "label": label, "requested_chars": len(name), "requested_utf8": len(name.encode()),
            "state": body.get("state"), "reason": body.get("reason") or body.get("error"),
            "observed_chars": len(observed) if isinstance(observed, str) else None,
            "observed_utf8": len(observed.encode()) if isinstance(observed, str) else None,
            "stored_whole": observed == name,
        })
    if original:
        m.call("logic_tracks", "rename", {"index": 0, "name": original})
    m.call("logic_transport", "stop")
    for bar in (129, 130, 9999, 99999):
        body = m.call("logic_transport", "goto_position", {"bar": bar})
        time.sleep(0.4)
        result["goto"].append({"bar": bar, "state": body.get("state"),
                               "reason": body.get("reason") or body.get("error"),
                               "observed": body.get("observed")})
    m.call("logic_transport", "goto_position", {"bar": 1})
finally:
    m.close()

with open(OUT, "w", encoding="utf-8") as handle:
    json.dump(result, handle, ensure_ascii=False, indent=1)
print(json.dumps(result, ensure_ascii=False))
