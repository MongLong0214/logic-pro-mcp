#!/usr/bin/env python3
"""What Trim is in the automation menu of a Mixer strip (#2048). The server only sets the mode to start from; the menu,
its marks and the strip's own text are read without it. Run inside logic-run.sh; the fixture is a disposable copy."""
import time

from probe_299 import require, run

TRACK = 2
MODES = ["read", "touch", "latch"]


def group(it):
    element, _, _ = it.target_strip(TRACK, it.mixer_area())
    found = [k for k in it.ax.children(element) if it.get(k, "AXRole") == "AXGroup"
             and any(it.L.matches(it.get(b, "AXDescription"), "automationModeContext") for b in it.ax.children(k))]
    require(len(found) == 1, ("automation group", len(found)))
    return found[0]


def shown(it):
    held = group(it)
    return dict(group=it.get(held, "AXDescription"),
                parts=[[it.get(k, a) for a in ("AXRole", "AXDescription", "AXTitle", "AXValue")] for k in it.ax.children(held)])


def popups(it):
    """Logic's windows at the pop-up menu layer."""
    import Quartz as Q
    pid, level = it.L.logic_pid(), Q.CGWindowLevelForKey(Q.kCGPopUpMenuWindowLevelKey)
    return [w["kCGWindowBounds"] for w in Q.CGWindowListCopyWindowInfo(Q.kCGWindowListOptionOnScreenOnly, Q.kCGNullWindowID)
            if w["kCGWindowOwnerPID"] == pid and w["kCGWindowLayer"] == level]


def menu(it):
    """The open menu. A Mixer that was just shown does not list it among its children, so it is found by its place."""
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api, [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    for w in popups(it):
        error, element = api["AXUIElementCopyElementAtPosition"](it.app(), w["X"] + w["Width"] / 2, w["Y"] + w["Height"] / 2, None)
        while error == 0 and element is not None:
            if it.get(element, "AXRole") == "AXMenu":
                return element
            element = it.get(element, "AXParent")
    return None


def opened(it, then):
    """Open the strip's automation menu, hand its items to `then`, and leave it closed."""
    button, = [k for k in it.ax.children(group(it)) if it.get(k, "AXRole") == "AXButton"]
    it.bring(it.L.LOGIC_BUNDLE)
    it.ax.perform(button, "AXPress")
    end = time.monotonic() + 3
    root = None
    while root is None and time.monotonic() < end:
        time.sleep(.1)
        root = menu(it)
    try:
        require(root is not None, ("no automation menu", popups(it)))
        items = [(e, [it.get(e, a) for a in ("AXTitle", "AXMenuItemMarkChar", "AXEnabled")]) for e in it.ax.children(root)]
        then(items)
    finally:
        if popups(it) and root is not None:
            it.ax.perform(root, "AXCancel")
            time.sleep(.5)
        if popups(it):
            import Quartz as Q
            for down in (True, False):
                Q.CGEventPostToPid(it.L.logic_pid(), Q.CGEventCreateKeyboardEvent(None, 53, down))
            time.sleep(.5)
    require(not popups(it), ("the menu stayed open", popups(it)))
    return [row for _, row in items if row[0]]


def press_trim(it):
    def then(items):
        trim, = [e for e, row in items if it.L.matches(row[0] or "", "automationModeTrim") or row[0] == "Trim"]
        it.ax.perform(trim, "AXPress")
        time.sleep(.5)
    opened(it, then)


def measure(it, check):
    for mode in MODES:
        reply, refused = it.call("tracks.set_automation", {"index": TRACK, "mode": mode})
        require(not refused and reply.get("state") == "A", reply)
        rows = [("before", shown(it), opened(it, lambda _: None))]
        for when in ("after Trim", "after Trim again"):
            press_trim(it)
            rows.append((when, shown(it), opened(it, lambda _: None)))
        for when, strip, menu in rows:
            it.note(mode=mode, when=when, strip=strip, menu=menu)
            print(mode, "|", when, "|", strip, "|", menu, flush=True)
        check(mode, rows[0][1] == rows[2][1] and rows[0][2] == rows[2][2], rows)


if __name__ == "__main__":
    raise SystemExit(run(MODES, measure, timeout=240, surface=False))
