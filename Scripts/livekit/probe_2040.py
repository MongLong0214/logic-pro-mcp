#!/usr/bin/env python3
"""setup_control_surface from nothing, in the language Logic runs in (#2040). Run under LIVE.lock without documents.

Logic keeps its control surfaces in one preference file. The probe takes that file away while Logic is closed, so
Logic starts without any device, and puts the same bytes back at the end, again while Logic is closed.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from probe_2001 import run

SURFACES = Path.home() / "Library/Preferences/com.apple.logic.pro.cs"
KEPT = Path.home() / ".hermes/cache/logic-cto/v325/surfaces-before-2040.cs"
PORT = "LogicProMCP-MCU-Internal"


def osa(script):
    return subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=20).stdout.strip()


def running():
    return subprocess.run(["pgrep", "-x", "Logic Pro"], capture_output=True).returncode == 0


def quit_logic():
    osa('tell application id "com.apple.logic10" to quit saving no')
    for _ in range(60):
        if not running():
            return time.sleep(2)
        time.sleep(1)
    raise RuntimeError("Logic did not quit")


def start_logic():
    subprocess.run(["open", "-b", "com.apple.logic10"], check=True, timeout=20)
    time.sleep(8)
    # The project chooser comes a moment after the start and would hold the focus.
    seen = False
    for _ in range(45):
        count = osa('tell application "System Events" to tell process "Logic Pro" to count windows')
        if count == "0" and seen:
            return time.sleep(2)
        if count not in ("", "0"):
            seen = True
            osa('tell application "System Events" to tell process "Logic Pro" to click '
                '(first button of window 1 whose subrole is "AXCloseButton")')
        time.sleep(1)


def setup_window(it):
    found = [w for w in it.get(it.app(), "AXWindows") or []
             if it.L.matches(it.get(w, "AXTitle") or "", "controlSurfaceSetupWindowTitle")]
    return found[0] if found else None


def drawn(it, window):
    return [[depth, *(it.get(e, k) for k in ("AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXValue"))]
            for e, depth in it.ax.walk(window, 14)]


def reading(it, window):
    """What the window itself shows: the value beside each label."""
    shown = {}
    for group, _ in it.ax.walk(window, 14):
        children = it.ax.children(group) or []
        if len(children) < 2:
            continue
        text = str(it.get(children[0], "AXValue") or "").rstrip(" :\u00a0：")
        for key in ("controlSurfaceModelLabel", "controlSurfaceOutputPortLabel", "controlSurfaceInputPortLabel"):
            if text and it.L.matches(text, key):
                shown.setdefault(key, it.get(children[1], "AXValue"))
    return shown


def open_setup(it):
    app_menu = it.ax.children(it.get(it.app(), "AXMenuBar"))[1]
    surfaces, = [e for e, _ in it.ax.walk(app_menu, 3)
                 if it.L.matches(it.get(e, "AXTitle") or "", "controlSurfacesMenuItem")]
    for item in [e for e, _ in it.ax.walk(surfaces, 3)
                 if it.L.matches(it.get(e, "AXTitle") or "", "controlSurfaceSetupMenuItem")]:
        before = it.get(it.app(), "AXWindows") or []
        it.ax.perform(item, "AXPress")
        time.sleep(1)
        if (window := setup_window(it)) is not None:
            return window
        for other in it.get(it.app(), "AXWindows") or []:
            if other not in before:
                it.ax.perform(it.get(other, "AXCloseButton"), "AXPress")
                time.sleep(.5)
    raise RuntimeError("the setup window did not open")


def close(it, window):
    it.ax.perform(it.get(window, "AXCloseButton"), "AXPress")
    time.sleep(.6)


def measure(it, check):
    window = open_setup(it)
    empty = reading(it, window)
    it.note(before=empty, tree=drawn(it, window))
    close(it, window)
    if empty.get("controlSurfaceModelLabel") == "Mackie Control":
        raise RuntimeError(f"a surface is installed already: {empty}")
    reply, refused = it.call("system.setup_control_surface", {"consent": "true"})
    left = setup_window(it)
    if left is not None:
        it.note(left_open=drawn(it, left))
        close(it, left)
    check("installed", not refused and reply.get("state") == "A" and reply.get("write_source") == "device_installed"
          and reply.get("mcu_effect_observed") is True and left is None, reply)
    window = open_setup(it)
    shown = reading(it, window)
    it.note(after=shown, tree=drawn(it, window))
    close(it, window)
    check("window", shown == dict(controlSurfaceModelLabel="Mackie Control", controlSurfaceOutputPortLabel=PORT,
                                  controlSurfaceInputPortLabel=PORT), shown)
    reply, refused = it.call("system.setup_control_surface", {"consent": "true"})
    check("again", not refused and reply.get("state") == "A" and reply.get("write_source") == "existing_binding_verify",
          reply)


if __name__ == "__main__":
    if osa('tell application id "com.apple.logic10" to get count of documents') != "0":
        raise SystemExit("need Logic running without open documents")
    if not KEPT.exists():
        shutil.copy2(SURFACES, KEPT)
    kept = SURFACES.read_bytes()
    quit_logic()
    code = 1
    try:
        SURFACES.unlink()
        start_logic()
        try:
            run(measure, "installed", "window", "again")
        except SystemExit as end:
            code = end.code
    finally:
        quit_logic()
        fresh = SURFACES.with_name(SURFACES.name + ".back")
        fresh.write_bytes(kept)
        os.replace(fresh, SURFACES)
        print("surfaces put back", SURFACES.read_bytes() == kept, flush=True)
        start_logic()
    sys.exit(code)
