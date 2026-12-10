#!/usr/bin/env python3
"""#1571 re-verify: set one mono strip to Binaural and one stereo strip to Stereo Pan through the
knob's context menu, then read logic://mixer's pan_mode with the given binary.

    python3 Scripts/observations/probe_1571_pan_mode.py <LogicProMCP binary>

Needs Logic with a disposable copy of the R11 qualification fixture frontmost and its Mixer shown
(six strips: two mono audio, two stereo instruments, the stereo output, the master). It changes the pan
mode of two strips of that project; close it without saving.
"""
import json, os, subprocess, sys, time
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "verify"))
from live import cfbridge as cb, mcp

pid = int(subprocess.run(["pgrep", "-x", "Logic Pro"], capture_output=True, text=True).stdout.split()[0])
ax = cb.AX(pid)
ATTRS = ["AXRole", "AXSubrole", "AXDescription", "AXHelp", "AXTitle", "AXValue", "AXValueDescription",
         "AXMinValue", "AXMaxValue", "AXIdentifier", "AXRoleDescription"]


def attrs(el):
    out = {}
    for a in ATTRS:
        r = ax.value(el, a)
        out[a] = r["value"] if r["status"] == 0 else f"<{r['status']}>"
    return out


def kids(el):
    return ax.elements(el, "AXChildren")["elements"] or []


def walk(el, depth, acc):
    if depth > 24:
        return
    role = ax.value(el, "AXRole")["value"]
    if role == "AXSlider":
        ch = kids(el)
        if any(ax.value(c, "AXRole")["value"] == "AXStaticText" for c in ch):
            acc.append(el)
        return
    for c in kids(el):
        walk(c, depth + 1, acc)


def sliders():
    acc = []
    for w in ax.elements(ax.app, "AXWindows")["elements"] or []:
        walk(w, 0, acc)
    return acc


def describe(el):
    d = attrs(el)
    names = ax.elements(el, "AXActionNames")
    d["actions"] = cb.to_python(ax.copy(el, "AXActionNames")[1]) if True else None
    d["children"] = [attrs(c) for c in kids(el)]
    # strip name: walk up to find the layout item and its text
    p = el
    for _ in range(3):
        r = ax.copy(p, "AXParent")[1]
        if not r:
            break
        p = r
    d["ancestor3"] = attrs(p)
    return d


def menu_items():
    # a context menu shows as an AXMenu child of the app or of the element
    found = []
    def find(el, depth):
        if depth > 4:
            return
        for c in kids(el):
            r = ax.value(c, "AXRole")["value"]
            if r == "AXMenuBar":
                continue
            if r == "AXMenu":
                found.append(c)
            elif depth < 3:
                find(c, depth + 1)
    find(ax.app, 0)
    return found


import ctypes
cg = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
class P(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
cg.CGEventCreateMouseEvent.restype = ctypes.c_void_p
cg.CGEventCreateMouseEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint32, P, ctypes.c_uint32]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]
def rightclick(el):
    pos = ax.value(el, "AXPosition")["value"]; size = ax.value(el, "AXSize")["value"]
    pt = P(pos["x"] + size["w"] / 2, pos["y"] + size["h"] / 2) if isinstance(pos, dict) and isinstance(size, dict) else None
    if pt is None:
        return ("nopos", pos, size)
    for t in (3, 4):  # kCGEventRightMouseDown/Up
        e = cg.CGEventCreateMouseEvent(None, t, pt, 1); cg.CGEventPost(0, e); cg.CFRelease(e); time.sleep(0.05)
    return (pt.x, pt.y)

def layout_of(el):
    p = el
    for _ in range(8):
        r = ax.copy(p, "AXParent")[1]
        if not r:
            return None
        p = r
        if ax.value(p, "AXRole")["value"] == "AXLayoutItem":
            return p
    return None


def subtree(el, depth=0, out=None):
    out = [] if out is None else out
    a = attrs(el)
    if True:
        out.append({"depth": depth, **{k: v for k, v in a.items() if not str(v).startswith("<-252")}})
    if depth < 6:
        for c in kids(el):
            subtree(c, depth + 1, out)
    return out


def choose(el, item):
    rightclick(el); time.sleep(0.8)
    menus = menu_items()
    if not menus:
        sys.exit("no context menu opened")
    items = kids(menus[0])
    # Locale-free shape check: a mono strip offers 2 modes (+ separator), a stereo strip 3.
    options = [i for i in items if ax.value(i, "AXTitle")["value"]]
    if len(options) != (2 if item == 1 else 3):
        ax.perform(menus[0], "AXCancel")
        sys.exit(f"unexpected pan menu on this strip: {[ax.value(i, 'AXTitle')['value'] for i in options]}")
    title = ax.value(items[item], "AXTitle")["value"]
    return title, ax.perform(items[item], "AXPress")




def setmodes():
    m = sliders()[-5:]
    binaural = choose(m[1], 1); time.sleep(1.5)
    m = sliders()[-4:]
    stereo = choose(m[1], 0); time.sleep(1.5)
    return {"binaural": binaural, "stereo": stereo}


if __name__ == "__main__":
    result = {"modes": setmodes()}
    server = mcp.Server(sys.argv[1])
    server.start()
    body = {}
    for _ in range(20):
        server.tool("logic_system", "refresh_cache"); time.sleep(3)
        body = (server.resource("logic://mixer") or {}).get("body") or {}
        if body.get("strips"):
            break
    server.stop()
    result["strips"] = [{k: s.get(k) for k in ("name", "pan", "pan_mode")} for s in body.get("strips") or []]
    print(json.dumps(result, ensure_ascii=False, indent=1))
    ax.close()
    # Fail unless both presses succeeded and the six strips read back the intended modes
    # (the v3.20.3 binary, which reports no pan_mode, fails here by design).
    pressed = [result["modes"][k][1] for k in ("binaural", "stereo")]
    modes = [(s.get("pan_mode") or {}).get("mode") for s in result["strips"]]
    expected = ["pan_balance", "binaural", "stereo_pan", "pan_balance", "pan_balance", None]
    if len(result["strips"]) != 6 or pressed != [0, 0] or modes != expected:
        sys.exit(f"mismatch: presses {pressed}, modes {modes}, expected {expected}")
