"""Measure native track-name readback on a disposable QualFixtureR11 copy.

Run only with the one copy open and one selected track. Discard without saving.
The server supplies fresh AX reads only. All edits go to the native name editor.
"""
import argparse
import ctypes
from datetime import datetime
import json
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
LABELS = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())
CASES = {
    "latin255": "a" * 255, "latin256": "b" * 256,
    "latin510": "c" * 510, "latin511": "d" * 511,
    "latin512": "e" * 512, "latin1024": "f" * 1024,
    "hangul170": "가" * 170, "hangul171": "나" * 171, "hangul255": "다" * 255,
    "han170": "漢" * 170, "han171": "字" * 171, "han255": "語" * 255,
    "mixed510": "한글abc漢字" * 34, "mixed511": "글한abc漢字" * 34 + "x",
    "mixed512": "한글xyz漢字" * 34 + "xy",
    "mixed255": ("漢字abc한글" * 37)[:255],
}


def label(key, locale):
    entry = LABELS["labels"][key]
    derived = entry.get("coverage_derived", {}).get(locale)
    if derived:
        return derived.split(":")[-1]
    if locale == "en-US":
        return entry["canonical"]
    return next(k for k, v in entry["provenance"].items() if v["locale"] == locale)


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

    def tracks(self):
        response = self.rpc("tools/call", {"name": "logic_system", "arguments": {"command": "refresh_cache", "params": {}}})
        if "error" in response or response["result"].get("isError"):
            raise RuntimeError(response)
        response = self.rpc("resources/read", {"uri": "logic://tracks"})
        if "error" in response:
            raise RuntimeError(response["error"])
        return json.loads(response["result"]["contents"][0]["text"])

    def close(self):
        self.p.stdin.close()
        try:
            self.p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
            raise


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
        data = m.tracks()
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


class Editor:
    def __init__(self, project, locale):
        from Scripts.verify.live import cfbridge
        self.project = project
        self.locale = locale
        self.ax = cfbridge.AX(int(subprocess.check_output(["pgrep", "-x", "Logic Pro"])))
        self.window = self.ax.copy(self.ax.app, "AXFocusedWindow")[1]
        self.title = self.ax.value(self.window, "AXTitle")["value"]
        self.verify()
        self.menu = self.item(self.ax.copy(self.ax.app, "AXMenuBar")[1], "editMenuBar")
        self.proof = {"title": self.title, "edit_menu": self.ax.value(self.menu, "AXTitle")["value"]}

    def verify(self):
        require_project(self.project)
        if (self.title != Path(self.project).stem + " - " + label("arrangeWindowTitleSuffix", self.locale)
                or not self.ax.value(self.ax.app, "AXFrontmost")["value"]
                or not self.ax.same(self.window, self.ax.copy(self.ax.app, "AXFocusedWindow")[1])
                or self.ax.value(self.window, "AXTitle")["value"] != self.title):
            raise RuntimeError("fixture window changed")

    def item(self, parent, key):
        wanted = label(key, self.locale)
        matches = [e for e in self.ax.elements(parent, "AXChildren")["elements"]
                   if self.ax.value(e, "AXTitle")["value"] == wanted]
        if len(matches) != 1:
            raise RuntimeError(f"{key}: expected one match, got {len(matches)}")
        return matches[0]

    def write(self, previous, name):
        from Scripts.verify.live.cfbridge import cfstring
        self.verify()
        ax = self.ax
        bar = self.item(ax.copy(ax.app, "AXMenuBar")[1], "trackMenuBar")
        menu, = ax.elements(bar, "AXChildren")["elements"]
        command = self.item(menu, "renameTrackMenuItem")
        self.verify()
        status = ax.perform(command, "AXPress")
        if status:
            raise RuntimeError(f"rename menu AXPress: {status}")
        time.sleep(0.3)
        self.verify()
        editor = ax.copy(ax.app, "AXFocusedUIElement")[1]
        if (not editor or ax.value(editor, "AXRole")["value"] != "AXTextField"
                or ax.value(editor, "AXValue")["value"] != previous
                or not ax.same(self.window, ax.copy(editor, "AXWindow")[1])
                or not ax.same(editor, ax.copy(ax.app, "AXFocusedUIElement")[1])):
            raise RuntimeError("rename editor does not match the selected track")
        setter = ax.ax.AXUIElementSetAttributeValue
        setter.argtypes = [ctypes.c_void_p] * 3
        setter.restype = ctypes.c_int32
        key, text = cfstring("AXValue"), cfstring(name)
        try:
            status = setter(editor, key, text)
        finally:
            ax.cf.CFRelease(key)
            ax.cf.CFRelease(text)
        if status:
            raise RuntimeError(f"AXValue setter: {status}")
        time.sleep(0.3)
        self.verify()
        if ax.same(editor, ax.copy(ax.app, "AXFocusedUIElement")[1]):
            status = ax.perform(editor, "AXConfirm")
            if status:
                raise RuntimeError(f"AXConfirm: {status}")
            time.sleep(0.3)
        if ax.same(editor, ax.copy(ax.app, "AXFocusedUIElement")[1]):
            raise RuntimeError("rename editor did not close")


def measure(m, editor):
    from Scripts.observation_host import host
    info = host()
    info["locale"] = editor.locale
    editor.verify()
    target = live_target(m)
    if target is None:
        raise RuntimeError("no unique live selection")
    index, original = target
    run = dict(host=info, captured_at=datetime.now().astimezone().isoformat(), proof=editor.proof,
               index=index, original=original, readings={})
    current = original
    try:
        for key, name in CASES.items():
            if live_target(m, index, current) != (index, current):
                raise RuntimeError("selected name changed")
            editor.write(current, name)
            editor.verify()
            target = live_target(m, index)
            if not target:
                raise RuntimeError(f"{key}: no live readback")
            _, current = target
            run["readings"][key] = {"requested": name, "observed": current}
            print(key, len(current), len(current.encode()), flush=True)
    finally:
        editor.verify()
        target = live_target(m, index)
        if not target:
            raise RuntimeError("selection unavailable for restoration")
        if target[1] != original:
            editor.write(target[1], original)
        editor.verify()
        if live_target(m, index, original) != (index, original):
            raise RuntimeError("original track name was not restored")
        run["restored"] = original
    return run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary")
    parser.add_argument("output", type=Path)
    parser.add_argument("project")
    parser.add_argument("locale", choices=LABELS["supported_locales"])
    args = parser.parse_args()
    require_project(args.project)
    m = MCP(args.binary)
    try:
        editor = Editor(args.project, args.locale)
        try:
            run = measure(m, editor)
        finally:
            editor.ax.close()
    finally:
        m.close()
    args.output.write_text(json.dumps(run, ensure_ascii=False, indent=2) + "\n")


if __name__ == "__main__":
    main()
