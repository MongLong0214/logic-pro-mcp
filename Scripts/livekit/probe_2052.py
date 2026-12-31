#!/usr/bin/env python3
"""#2052: every claim of the doctor against this Mac, read by other means. Run inside logic-run.sh.

--parts names a subset of closed,empty,project,edit,peers. The server runs from copies in the output folder, so that
it carries its own name (a development build has a gate in front) and so that its file can be replaced and deleted.
Nothing here changes a permission. This Mac has granted them all, so `permissions {request: true}` must show no question.
"""
import argparse
import ctypes
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
import time
import traceback

from recipe_runner import FIXTURE, Live

LOGIC = "com.apple.logic10"
PARTS = ["closed", "empty", "project", "edit", "peers"]
ALERTS = ("UserNotificationCenter", "universalAccessAuthWarn", "CoreServicesUIAgent", "System Settings", "SecurityAgent")


def shell(*args, limit=20):
    return subprocess.run(args, capture_output=True, text=True, timeout=limit).stdout.strip()


def system_events(script):
    return shell("osascript", "-e", 'tell application "System Events" to ' + script)


def logic_pid():
    return shell("pgrep", "-x", "Logic Pro")


def until(test, seconds, what):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = test()
        if value:
            return value
        time.sleep(.2)
    raise RuntimeError("not reached: " + what)


def screen_owners():
    import Quartz
    rows = Quartz.CGWindowListCopyWindowInfo(Quartz.kCGWindowListOptionOnScreenOnly, 0) or []
    return [(r.get("kCGWindowOwnerName"), r.get("kCGWindowNumber")) for r in rows]


class Probe:
    def __init__(self, binary, out):
        self.out, self.results = out, {}
        real = Path(binary + "-gated")
        self.source = real if real.exists() else Path(binary)
        self.bin = self.copy("main")
        self.version = shell(str(self.bin), "--version").split()[-1]
        time.sleep(3)      # macOS looks at a new executable once; that must not fall into a measurement
        self.it = Live(str(self.bin), out, False)

    def copy(self, name):
        target = self.out / name / "LogicProMCP"
        target.parent.mkdir()
        shutil.copy2(self.source, target)
        shell(str(target), "--version")
        return target

    def check(self, name, ok, detail=""):
        self.results[name] = bool(ok)
        print(("PASS " if ok else "FAIL ") + name + ("" if ok else " " + " ".join(str(detail).split())[:900]), flush=True)

    # The doctor as a user runs it, and from inside a server.
    def cli(self, *args):
        began = time.monotonic()
        run = subprocess.run([str(self.bin), "doctor", *args], capture_output=True, text=True, timeout=20)
        seconds = time.monotonic() - began
        self.it.note(cli=args, exit=run.returncode, seconds=round(seconds, 2), text=run.stdout, stderr=run.stderr[-600:])
        print(f"--- terminal: doctor {' '.join(args)} ({seconds:.1f} s, exit {run.returncode})\n"
              f"{run.stdout.split('https://')[0].strip()}\n", flush=True)
        return run.stdout, seconds

    def ask(self, report=False):
        began = time.monotonic()
        body, refused = self.it.call("system.doctor", {"report": True} if report else {})
        seconds = time.monotonic() - began
        text = body.get("text") or json.dumps(body)
        print(f"--- server: doctor {'report' if report else ''} ({seconds:.1f} s)\n{text.split('https://')[0].strip()}\n", flush=True)
        return ("" if refused else text), seconds

    @staticmethod
    def rows(text):
        return dict(re.findall(r"^- (.+?) — (.*)$", text, re.M))

    def facts(self, text, name):
        """What the report says of the Mac, each line read a second way."""
        rows, wrong = self.rows(text), []

        def same(key, said, real):
            if said != real:
                wrong.append((key, "said", said, "real", real))
        head = re.search(r"Doctor (\S+), macOS (\S+) \((\S+)\), Logic (\S+) \((\S+)\), (\S+)", text)
        app = next(p for p in (Path("/Applications/Logic Pro.app"), Path("/Applications/Logic Pro X.app")) if p.exists())
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        system = shell("sw_vers", "-productVersion")
        real = (self.version, system if system.count(".") == 2 else system + ".0", shell("sw_vers", "-buildVersion"),
                info.get("CFBundleShortVersionString"), info.get("CFBundleVersion"), "desktop")
        same("versions", head and head.groups(), real)
        ax = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        ax.AXIsProcessTrusted.restype = ctypes.c_bool
        same("Accessibility", rows.get("Accessibility"), "granted" if ax.AXIsProcessTrusted() else "not_granted")
        import Quartz
        same("PostEvent", rows.get("PostEvent"), "granted" if Quartz.CGPreflightPostEventAccess() else "not_granted")
        if logic_pid():
            ok = subprocess.run(["osascript", "-e", 'tell application id "com.apple.logic10" to return id'],
                                capture_output=True, text=True, timeout=10).returncode == 0
            same("Automation Logic", rows.get("Automation Logic"), "granted" if ok else "not_granted")
            same("Frontmost", rows.get("Frontmost"), "Logic" if self.it.front() == LOGIC else "another app")
            same("Interface language", rows.get("Logic interface language"), self.it.locale())
        else:
            same("Automation Logic", rows.get("Automation Logic"), "not_verifiable")
        if shell("pgrep", "-x", "System Events"):
            same("Automation System Events", rows.get("Automation System Events"), "granted")
        source = shell("defaults", "read", "com.apple.HIToolbox", "AppleSelectedInputSources")
        layout = "Korean 2-Set" if "2SetKorean" in source else "ABC" if re.search(r'"KeyboardLayout Name" = ABC;', source) else None
        if layout and logic_pid():       # read only while Logic answers
            same("Input source", rows.get("Input source"), layout)
        same("private text", [w for w in ("/Users/", "Probe", ".logicx") if w in text.split("https://")[0]], [])
        for client, path in (("Claude Code", ".claude.json"), ("Cursor", ".cursor/mcp.json")):
            file = Path.home() / path
            entries = json.loads(file.read_text()).get("mcpServers", {}) if file.exists() else {}
            ours = [v for v in entries.values() if Path(str(v.get("command"))).name == "LogicProMCP"]
            same(client, rows.get(client) == "not checked", not ours)
        self.check(name, not wrong, wrong)

    # parts
    def quit(self):
        subprocess.run(["osascript", "-e", f'tell application id "{LOGIC}" to quit saving no'], capture_output=True, timeout=60)
        until(lambda: not logic_pid(), 40, "Logic quits")

    def launch(self):
        subprocess.run(["open", "-b", LOGIC], check=True, timeout=30)
        until(logic_pid, 60, "Logic runs")

    def closed(self):
        self.quit()
        text, seconds = self.cli()
        self.check("closed: terminal", "Logic Pro isn’t running." in text and "Open Logic Pro" in text and seconds < 10, (seconds, text))
        report, _ = self.cli("--report")
        self.facts(report, "closed: report")
        self.it.start()
        try:
            text, seconds = self.ask()
            self.check("closed: server", "Logic Pro isn’t running." in text and seconds < 10, (seconds, text))
            self.permissions("closed")
            self.check("closed: Logic stays closed", not logic_pid(), "Logic was started")
        finally:
            self.end(self.it)

    def permissions(self, name):
        plain, _ = self.it.call("system.permissions")
        before = screen_owners()
        asked, refused = self.it.call("system.permissions", {"request": True})
        time.sleep(1)
        new = [w for w in screen_owners() if w not in before and w[0] in ALERTS]
        keys = ("accessibility", "automation_logic_pro", "automation_system_events", "post_event", "summary")
        self.check(f"{name}: request with nothing to ask", not refused and not new and plain.get("accessibility") == "granted"
                   and all(asked.get(k) == plain.get(k) for k in keys), (plain, asked, new))
        bad, refused = self.it.call("system.permissions", {"request": "yes"})
        self.check(f"{name}: request only as true or false", refused, bad)

    def end(self, live):
        if live.server:
            live.server.stdin.close()
            try:
                live.server.wait(15)
            except subprocess.TimeoutExpired:
                live.server.kill()
            live.server = None

    def empty(self):
        self.launch()
        until(lambda: system_events('tell process "Logic Pro" to count windows') not in ("", "0"), 60, "Logic's first window")
        time.sleep(2)
        windows = system_events('tell process "Logic Pro" to get name of every window')
        print("windows after the start:", windows, flush=True)
        text, _ = self.cli()
        self.check("empty: the project chooser", "Logic is open without a project." in text, (windows, text))
        for _ in range(4):
            if system_events('tell process "Logic Pro" to count windows') == "0":
                break
            system_events('tell process "Logic Pro" to click (first button of window 1 whose subrole is "AXCloseButton")')
            time.sleep(1)
        text, _ = self.cli()
        self.check("empty: no window", "Logic is open without a project." in text and "Open one" in text, text)
        report, _ = self.cli("--report")
        self.facts(report, "empty: report")

    def open(self):
        project = self.out / "Probe.logicx"
        if not project.exists():
            shutil.copytree(FIXTURE, project)
        self.it.copy, self.it.pinned_document = project, str(project)
        subprocess.run(["open", "-b", LOGIC, str(project)], check=True, timeout=30)
        until(logic_pid, 60, "Logic runs")
        self.it.bring(LOGIC)
        self.it.ready(120)
        time.sleep(3)

    def project(self):
        self.open()
        self.it.start()
        text, seconds = self.ask()
        self.check("project: server", "The setup is fine" in text and seconds < 10, (seconds, text))
        report, _ = self.ask(True)
        self.facts(report, "project: report")
        rows = self.rows(report)
        self.check("project: controls read", all(rows.get(k, "").startswith(("readable", "answered")) for k in
                   ("Application", "Windows", "Playback", "Track headers")) and self.it.read_tracks(), rows)
        text, _ = self.cli()
        self.check("project: terminal", "Logic answered" in text and "isn’t" not in text, text)
        self.permissions("project")
        self.it.bring("com.apple.finder")
        report, _ = self.ask(True)
        self.facts(report, "project: another app in front")
        self.check("project: no false all clear behind another app", report and "The setup is fine" not in report, report)
        self.it.bring(LOGIC)

    def edit(self):
        """A dialog in front of the project; probe_2069 has the text field."""
        if not self.it.server:
            self.open()
            self.it.start()
        self.it.bring(LOGIC)
        system_events('keystroke "s" using {command down, shift down}')
        time.sleep(2)
        try:
            text, _ = self.ask()
            self.check("edit: a dialog is named", "A dialog is open in Logic." in text, text)
        finally:
            system_events("key code 53")
            time.sleep(1.5)
        text, _ = self.ask()
        self.check("edit: and gone after it", "The setup is fine" in text, text)

    def peer_line(self):
        report, _ = self.ask(True)
        return next((line for line in report.splitlines() if line.startswith("- Peer")), "")

    def peers(self):
        """A second server: idle, in use with the ports, replaced on the disk, deleted."""
        self.end(self.it)
        if self.it.copy is None:
            self.open()
        self.it.bring(LOGIC)
        out = self.out / "peer.out"
        out.mkdir()
        other = Live(str(self.copy("peer")), out, False)
        other.copy, other.pinned_document = self.it.copy, self.it.pinned_document
        file = Path(other.binary)
        other.start()
        try:
            self.it.start()
            text, _ = self.ask()
            line = self.peer_line()
            self.check("peers: an idle server is no cause", "The setup is fine" in text and line.endswith(", idle")
                       and "MIDI lease false" in line, (text, line))
            self.replace(file)
            text, _ = self.ask()
            self.check("peers: an idle one that was replaced neither", "The setup is fine" in text, text)
            self.end(self.it)
            other.call("project.inspect_session", {"domains": ["tracks"], "allow_ui_navigation": False})
            other.call("midi.send_cc", {"controller": 119, "value": 0, "channel": 16})   # makes the ports
            lease = Path(shell("getconf", "DARWIN_USER_TEMP_DIR"), "logic-pro-mcp-virtual-midi-group-ownership.lock")
            holder = json.loads(lease.read_text())
            self.it.start()
            text, _ = self.ask()
            line = self.peer_line()
            self.check("peers: the holder of the ports", holder["pid"] == other.server.pid and "MIDI lease true" in line
                       and not line.endswith("idle"), (holder, other.server.pid, line))
            self.check("peers: an old server in use is the cause", "An old server is still running." in text
                       and "holds the MIDI ports" in text, text)
            file.unlink()
            text, _ = self.ask()
            self.check("peers: its file is gone", "A running server’s file is missing." in text, text)
            text, _ = self.cli()
            self.check("peers: also from the terminal", "file is missing" in text, text)
        finally:
            self.end(other)
        self.replace(Path(self.it.binary))
        text, _ = self.ask()
        self.check("peers: this server is the old one", "An old server is still running." in text, text)

    def replace(self, file):
        fresh = file.with_name("fresh")
        shutil.copyfile(self.source, fresh)
        fresh.chmod(0o755)
        os.replace(fresh, file)
        shell(str(file), "--version")
        time.sleep(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--parts", default=",".join(PARTS))
    options = parser.parse_args()
    out = options.out.resolve()
    out.mkdir(parents=True)
    probe = Probe(options.binary, out)
    try:
        for part in options.parts.split(","):
            try:
                getattr(probe, part)()
            except Exception:
                probe.check(f"{part}: ran", False, traceback.format_exc()[-800:])
    finally:
        probe.end(probe.it)
        if logic_pid():
            shell("osascript", "-e", 'tell application id "com.apple.logic10" to close every document saving no', limit=40)
        shutil.rmtree(out / "Probe.logicx", ignore_errors=True)
    passed = sum(probe.results.values())
    print(f"RESULT {passed}/{len(probe.results)}", flush=True)
    return int(passed != len(probe.results))


if __name__ == "__main__":
    sys.exit(main())
