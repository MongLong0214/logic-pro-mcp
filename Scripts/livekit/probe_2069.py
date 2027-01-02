#!/usr/bin/env python3
"""#2069: one click on a track's name leaves the focus in its name field. The read of the reporter,
inspect_session without navigation, has to answer then and leave the field alone; with typed text it refuses and
says where the focus is, without a name. Run inside logic-run.sh, in English and in Japanese."""
import time

from probe_299 import require, run

READ = dict(domains=["tracks"], allow_ui_navigation=False)


def focus(it):
    field = it.get(it.app(), "AXFocusedUIElement")
    if field is None:
        return None, None
    return it.get(field, "AXRole"), it.get(field, "AXValue")


def click_name(it, index):
    import Quartz as Q
    header = it.headers()[index]
    name = next(e for e, _ in it.ax.walk(header, 4) if it.get(e, "AXRole") == "AXTextField")
    x, y, w, h = it.ax.frame(name)
    it.note(name_field=(x, y, w, h))
    require(it.front() == it.L.LOGIC_BUNDLE, "Logic is not in front")
    point = (x + min(20, w / 2), y + h / 2)

    def click():
        for kind in (Q.kCGEventMouseMoved, Q.kCGEventLeftMouseDown, Q.kCGEventLeftMouseUp):
            Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateMouseEvent(None, kind, point, Q.kCGMouseButtonLeft))
            time.sleep(.08)

    # Which way opens the field depends on what had the focus before; the state is the same, and the line says which it was.
    for way, act in (("one click", click), ("a click on the selected track", click),
                     ("AXFocused", lambda: it.ax.set(name, "AXFocused", True))):
        act()
        end = time.monotonic() + 1.5
        while time.monotonic() < end:
            role, value = focus(it)
            if role == "AXTextField":
                print("the name field opened by", way, flush=True)
                return value
            time.sleep(.1)
        print(way, "left the focus on", focus(it), "selected", it.read_tracks_selected(), flush=True)
    raise RuntimeError(("no name field took the focus", focus(it)))


def measure(it, check):
    names = it.read_tracks()
    it.bring(it.L.LOGIC_BUNDLE)
    value = click_name(it, 1)
    require(value == names[1], (value, names))
    body, refused = it.call("project.inspect_session", READ)
    print("empty field:", {k: body.get(k) for k in ("error", "hint", "navigation_performed", "write_attempted")}, flush=True)
    check("a field without typed text is read past", not refused and not body.get("error"), body)
    check("the field keeps the focus", focus(it) == ("AXTextField", names[1]), focus(it))
    text, _ = it.call("system.doctor")
    print("doctor:", text.get("text"), flush=True)
    check("the doctor names the text field", "A text field in Logic has the keyboard." in text.get("text", ""), text)
    # Typed text stays Logic's: the read refuses, says where, and the text is still there.
    import Quartz as Q
    for down in (True, False):
        event = Q.CGEventCreateKeyboardEvent(None, 40, down)
        Q.CGEventKeyboardSetUnicodeString(event, 1, "k")
        Q.CGEventPost(Q.kCGHIDEventTap, event)
    time.sleep(.5)
    typed = focus(it)
    require(typed[0] == "AXTextField" and typed[1] != names[1], typed)
    body, refused = it.call("project.inspect_session", READ)
    hint = body.get("hint", "")
    print("typed text:", hint, flush=True)
    check("typed text refuses and names the place", refused and "text field in a Logic track or channel strip" in hint
          and not any(n in hint for n in names), body)
    check("the typed text stays", focus(it) == typed, (focus(it), typed))
    for down in (True, False):
        Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateKeyboardEvent(None, 53, down))
    time.sleep(.5)
    check("nothing was renamed", it.read_tracks() == names, it.read_tracks())


if __name__ == "__main__":
    raise SystemExit(run(["a field without typed text is read past", "the field keeps the focus",
                          "the doctor names the text field", "typed text refuses and names the place",
                          "the typed text stays", "nothing was renamed"], measure, timeout=240))
