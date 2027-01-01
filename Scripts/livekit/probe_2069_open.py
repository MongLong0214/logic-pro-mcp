#!/usr/bin/env python3
"""#2069: a project that was saved with Logic's Browser shown opens with the keyboard focus in the Browser, in its
empty search field or in its list (both were seen). The server is already running then and has read nothing yet, as
for a person who opens a project. With the focus in the empty field the first read has to answer with the real names
and select has to act. Run inside logic-run.sh."""
import subprocess
import time

from probe_299 import require, run
from probe_2069_search import census, focus, into, is_search, tracks_resource

POINTS = ["the project opens with the focus in the Browser", "the first read names the tracks",
          "select acts right after the opening"]


def show_search_field(it):
    """Show the Browser on a tab that has a search field, and return the field."""
    button = it.pane("browsers")
    require(button is not None, "no Browser button in the control bar")
    if it.get(button, "AXValue") != 1:
        it.ax.perform(button, "AXPress")
        time.sleep(1.5)
    span = it.ax.frame(focus(it)[0])
    require(span, "nothing took the focus when the Browser opened")

    def column():
        return [(e, role, row) for e, role, row in census(it, it.window(), limit=900)
                if row["frame"] and span[0] - 20 <= row["frame"][0] <= span[0] + span[2]]

    for tab in [None] + [e for e, role, _ in column() if role == "AXRadioButton"]:
        if tab is not None:
            it.ax.perform(tab, "AXPress")
            time.sleep(1.5)
        found = [e for e, role, row in column() if is_search(role, row)]
        if len(found) == 1:
            return found[0]
    raise RuntimeError("no tab of the Browser has a search field")


def measure(it, check):
    names = it.read_tracks()
    require(len(names) >= 2, names)
    it.bring(it.L.LOGIC_BUNDLE)
    it.ax.set(show_search_field(it), "AXFocused", True)
    time.sleep(.5)
    saved, refused = it.call("project.save", {"path": str(it.copy)})
    require(not refused, ("the project was not saved", saved))
    it.server.stdin.close()
    it.server.wait(12)
    it.close_own()
    require(it.osa("get count of documents") == "0", "the project did not close")
    it.start()
    time.sleep(4)
    subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
    it.bring(it.L.LOGIC_BUNDLE)
    it.ready()
    time.sleep(2)
    shape = focus(it)[1]
    it.note(focus_after_opening=shape, browser_shown=it.get(it.pane("browsers"), "AXValue"))
    print("focus after the opening:", shape, flush=True)
    check(POINTS[0], it.get(it.pane("browsers"), "AXValue") == 1 and shape[0] in ("AXTextField", "AXTable"), shape)
    into(it, show_search_field(it))
    body = tracks_resource(it)
    rows = body.get("data", [])
    print("logic://tracks:", body.get("source"), body.get("readable"), [r.get("name") for r in rows], flush=True)
    check(POINTS[1], body.get("source") == "ax_live" and body.get("readable") is True
          and [r.get("name") for r in rows] == names and not any(r.get("placeholder") for r in rows), body)
    selected, refused = it.call("tracks.select", {"index": 1})
    print("select:", refused, selected.get("state"), selected.get("error"), "focus", focus(it)[1], flush=True)
    check(POINTS[2], not refused and selected.get("state", "A") == "A" and it.read_tracks_selected() == [1], selected)


if __name__ == "__main__":
    raise SystemExit(run(POINTS, measure, timeout=300, surface=False))
