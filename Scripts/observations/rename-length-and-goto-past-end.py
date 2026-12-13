#!/usr/bin/env python3
"""#1692 reverify harness: track rename length cap and goto past the project end.

Drives a LogicProMCP binary as an MCP client over stdio against the Logic project in front, which
must be a disposable copy of QualFixtureR11 (128 bars). Run inside the Aqua tmux, under
logic-run.sh. Writes one JSON object to <out.json>.

  python3 Scripts/observations/rename-length-and-goto-past-end.py <LogicProMCP> <out.json>

Append --rename-only <absolute-disposable-project-path> to probe both limits without
moving the playhead. This mode uses the uniquely selected track and checks live readback.
The caller owns the copy and must discard it without saving.

Default mode: track 1 is renamed to names at the server's cap (255 Latin characters; 170 Hangul and a
238-character mixed name, each 510 UTF-8 bytes) and read back; the original name is restored.
Goto: bars 129, 130, 9999 and 99999 are requested and the playhead readback is recorded.
"""
import json
import subprocess
import sys
import time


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


def require_project(project):
    actual = subprocess.check_output(["osascript", "-e", """
        tell application id "com.apple.logic10"
            if (count of documents) is not 1 then error "expected a single disposable project"
            return path of front document
        end tell
    """], timeout=10, text=True).rstrip("\n/")
    if not project.startswith("/") or actual != project.rstrip("/"):
        raise RuntimeError("disposable project is not frontmost")


def live_target(m, index=None, expected=None):
    for attempt in range(4):
        if attempt:
            time.sleep(0.6)
        m.call("logic_system", "refresh_cache")
        data = m.read("logic://tracks")
        if not isinstance(data, dict):
            continue
        rows = data.get("data")
        if (data.get("source") == "ax_live" and data.get("readable") is True
                and isinstance(rows, list) and rows and all(isinstance(row, dict) for row in rows)):
            selected = [i for i, row in enumerate(rows) if row.get("isSelected") is True]
            if len(selected) != 1 or not all(type(row.get("isSelected")) is bool for row in rows):
                print("Selection unavailable", selected, len(rows), file=sys.stderr)
                continue
            if index is not None and selected != [index]:
                raise RuntimeError("fixture selection changed")
            name = rows[selected[0]].get("name")
            if name and (expected is None or name == expected):
                return selected[0], name
        print("Track read", attempt, data.get("source"), data.get("reason"),
              data.get("readable"), len(rows) if isinstance(rows, list) else None, file=sys.stderr)
    return None


def probe_names(m, verify):
    verify()
    target = live_target(m)
    if not target or not isinstance(target[1], str):
        raise RuntimeError("could not select a unique fixture track")
    index, original = target
    cases = [
        ("latin255", "d" * 255, True),
        ("latin256", "d" * 256, False),
        ("hangul170", "가" * 170, True),
        ("bytes511", "가" * 170 + "x", False),
        ("han170", "漢" * 170, True),
        ("han171", "漢" * 171, False),
        ("mixed238", "한글abc漢字" * 34, True),
    ]
    rows = []
    current = original
    try:
        for label, name, accepted in cases:
            verify()
            body = m.call("logic_tracks", "rename", {"index": index, "name": name})
            expected = name if accepted else current
            verify()
            observed = live_target(m, index, expected)
            if accepted:
                valid = body.get("state") == "A" and body.get("verified") is True and body.get("observed") == name
            else:
                valid = (body.get("state") == "C" and body.get("error") == "invalid_params"
                         and body.get("write_attempted") is not True)
            rows.append({"label": label, "characters": len(name), "bytes": len(name.encode()),
                         "state": body.get("state"), "error": body.get("error"),
                         "receipt_matches": valid, "track_matches": observed == (index, expected)})
            if not valid or observed != (index, expected):
                break
            current = expected
    finally:
        verify()
        if live_target(m, index) is None:
            raise RuntimeError("cannot confirm selection for restoration")
        verify()
        restore = m.call("logic_tracks", "rename", {"index": index, "name": original})
        verify()
        restored = (restore.get("verified") is True and restore.get("observed") == original
                    and live_target(m, index, original) == target)
    return {"index": index, "rename": rows, "restored": restored,
            "passed": restored and len(rows) == len(cases)
            and all(row["receipt_matches"] and row["track_matches"] for row in rows)}


def main():
    import argparse
    parser = argparse.ArgumentParser()
    parser.add_argument("binary")
    parser.add_argument("output")
    parser.add_argument("--rename-only", metavar="PROJECT")
    args = parser.parse_args()
    if args.rename_only:
        require_project(args.rename_only)
        m = MCP(args.binary)
        try:
            result = probe_names(m, lambda: require_project(args.rename_only))
        finally:
            m.close()
        with open(args.output, "w", encoding="utf-8") as handle:
            json.dump(result, handle, indent=1)
        return 0 if result["passed"] else 1
    return legacy(args.binary, args.output)


def legacy(BIN, OUT):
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


if __name__ == "__main__":
    sys.exit(main())
