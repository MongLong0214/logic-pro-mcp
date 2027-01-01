#!/usr/bin/env python3
"""#2076: the automation mode of a strip whose automation control is out of the Mixer's view.

Logic renews the strip's text only when it draws the control, so the text is no evidence while the control is hidden.
The mark in the automation menu is: this probe opens the menu itself and reads it, without the server, after every
answer. The Mixer's upper edge is dragged and its strips are scrolled as a person does. Run inside logic-run.sh; the fixture is a disposable copy."""
import time

import Quartz as Q

from measure_automation_trim import TRACK, group, opened
from probe_299 import require, run

PLACES = ("visible", "half hidden", "hidden", "scrolled to the side")
MODES = ("touch", "latch", "write", "read")
POINTS = [f"{place}: {mode}" for place in PLACES for mode in MODES]
POINTS += [f"{place}: {what}" for place in PLACES for what in ("already in the mode", "the strip afterwards")]


def send(event):
    Q.CGEventPost(Q.kCGHIDEventTap, event)


def pointer(it, start, end):
    """Drag from one point to the other, with Logic in front."""
    def mouse(kind, at):
        send(Q.CGEventCreateMouseEvent(None, kind, at, 0))
    it.bring(it.L.LOGIC_BUNDLE)
    mouse(Q.kCGEventMouseMoved, start)
    time.sleep(.3)
    mouse(Q.kCGEventLeftMouseDown, start)
    time.sleep(.1)
    try:
        for i in range(1, 16):
            mouse(Q.kCGEventLeftMouseDragged, (start[0] + (end[0] - start[0]) * i / 15, start[1] + (end[1] - start[1]) * i / 15))
            time.sleep(.03)
        time.sleep(.2)
    finally:
        mouse(Q.kCGEventLeftMouseUp, end)
    time.sleep(.6)


def narrow(it):
    """More strips than the window has room for."""
    for _ in range(8):
        reply, refused = it.call("tracks.create_audio")
        require(not refused, reply)
    x, y, wide, high = it.ax.frame(it.window())
    corner = x + wide - 1, y + high - 1
    pointer(it, corner, (corner[0] - 900, corner[1]))


def scroll(it, points):
    x, y, wide, high = it.ax.frame(it.mixer_area())
    it.bring(it.L.LOGIC_BUNDLE)
    send(Q.CGEventCreateMouseEvent(None, Q.kCGEventMouseMoved, (x + wide / 2, y + high / 2), 0))
    time.sleep(.3)
    for _ in range(30):
        send(Q.CGEventCreateScrollWheelEvent(None, Q.kCGScrollEventUnitPixel, 2, 0, points))
        time.sleep(.04)
    time.sleep(1)


def edge(it, height):
    """Put the upper edge of the Mixer's pane at this height of the screen."""
    for _ in range(4):
        x, y, wide, _ = it.ax.frame(it.get(it.mixer_area(), "AXParent"))
        if abs(y - height) < 4:
            return
        pointer(it, (x + wide / 2, y), (x + wide / 2, height))
    raise RuntimeError(("the Mixer's edge did not move", y, height))


def text(it):
    return it.get(group(it), "AXDescription")


def named(it, title):
    return next((m for m in MODES if it.L.matches(title or "", "automationMode" + m.title())), None)


def marked(it):
    """The one mode the menu marks. Trim, Relative and the recording switch stand below the modes."""
    found = [named(it, row[0]) for row in opened(it, lambda _: None) if row[1] and named(it, row[0])]
    require(len(found) == 1, ("marked modes", found))
    return found[0]


def choose(it, mode):
    def then(items):
        item, = [e for e, row in items if named(it, row[0]) == mode]
        it.ax.perform(item, "AXPress")
        time.sleep(.6)
    opened(it, then)


def measure(it, check):
    def verdict(point, ok, detail):
        print("PASS" if ok else "FAIL", point, detail, flush=True)
        if ok:
            check(point, True, "")
        else:
            it.failures[point] = str(detail)[:400]

    def ask(mode):
        began = time.monotonic()
        reply, refused = it.call("tracks.set_automation", {"index": TRACK, "mode": mode})
        row = {k: reply.get(k) for k in ("state", "error", "reason", "mode_before", "observed_mode", "write_attempted", "mode_read_from")}
        return reply, refused, dict(row, seconds=round(time.monotonic() - began, 2), menu=marked(it), text=text(it))

    home = it.ax.frame(it.get(it.mixer_area(), "AXParent"))[1]
    _, y, _, high = it.ax.frame(group(it))
    bar = it.ax.frame(it.mixer_area())[1] - home
    def side():
        narrow(it)
        scroll(it, -60)
        require(it.ax.frame(group(it))[0] < it.ax.frame(it.mixer_area())[0], "the strip is still in view")

    ways = ((lambda: None, lambda: None), (lambda: edge(it, y + high / 2 - bar), lambda: edge(it, home)),
            (lambda: edge(it, y + high + 20 - bar), lambda: edge(it, home)), (side, lambda: scroll(it, 60)))
    for place, (leave, come_back) in zip(PLACES, ways):
        choose(it, "read")
        leave()
        print("==", place, "Mixer", it.ax.frame(it.mixer_area()), "control", it.ax.frame(group(it)), flush=True)
        for mode in MODES:
            reply, refused, row = ask(mode)
            verdict(f"{place}: {mode}", not refused and reply.get("state") == "A" and reply.get("write_attempted") is True
                    and reply.get("observed_mode") == row["menu"] == mode, row)
        # The false success: the mode is changed past the server, and the strip's text still says Read.
        choose(it, "touch")
        reply, refused, row = ask("read")
        ok = not refused and reply.get("state") == "A" and reply.get("write_attempted") is True and row["menu"] == "read"
        reply, refused, again = ask("read")
        verdict(f"{place}: already in the mode", ok and not refused and reply.get("state") == "A"
                and reply.get("write_attempted") is False and again["menu"] == "read", (row, again))
        reply, refused, row = ask("latch")
        come_back()
        words = [w.strip() for w in text(it).replace("，", ",").replace("、", ",").split(",")]
        verdict(f"{place}: the strip afterwards", "latch" in [named(it, w) for w in words], (row, text(it)))


if __name__ == "__main__":
    raise SystemExit(run(POINTS, measure, timeout=560, surface=False))
