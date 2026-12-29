#!/usr/bin/env python3
"""Run under LIVE.lock with no documents open. All placement and grid readings come from AX."""
import json
import re
import shutil
import subprocess
import time

from probe_1516 import regions, require, select_exact, selection
from probe_2001 import run
from recipe_runner import FIXTURE


def create(it, track, bar):
    it.call("edit.create_region", dict(track=track, track_name=it.read_tracks()[track], start_bar=bar))
    rows = regions(it)
    require((track, bar) in locations(rows), rows)


def locations(rows):
    return [(track, int(re.search(r"\d+", help_text)[0])) for track, _, help_text in rows]


def grid(it):
    inspector = it.inside(12, "AXGroup", "mixerInspectorContext")
    require(inspector is not None, "show Inspector")
    for key in ("regionHelpKeyword", "quantizeModePopupValue", None):
        buttons = [it.get(e, "AXDescription") or "" for e, _ in it.ax.walk(inspector, 14)
                   if it.get(e, "AXRole") == "AXButton"]
        values = [v.strip() for title in buttons for label, sep, v in [title.partition(", ")]
                  if sep and it.L.matches(label, "quantizeModePopupValue")]
        if values:
            value, = values
            return value
        require(key, buttons)
        names = {name.casefold() for name in it.L.label(key)[1]}
        candidates = [e for e, _ in it.ax.walk(inspector, 14) if it.get(e, "AXRole") == "AXButton"
                      and (it.get(e, "AXDescription") or "").casefold() in names]
        if key == "regionHelpKeyword" and any(it.L.matches(t, "quantizeModePopupValue") for t in buttons):
            continue
        button, = candidates
        it.ax.perform(button, "AXPress")
        time.sleep(.4)


def at_start(it):
    it.call("transport.goto_position", {"position": "1.1.1.1"})
    require(it.read_bar() == 1, "playhead did not return")
    scroll = it.get(it.content_area(it.window()), "AXParent")
    for bar in it.ax.children(scroll):
        if it.get(bar, "AXRole") == "AXScrollBar" and it.get(bar, "AXEnabled"):
            it.ax.set(bar, "AXValue", 0.0)
    time.sleep(.5)


def single(it, large):
    if large:
        it.call("tracks.select", {"index": len(it.headers()) - 1})
        for n in range(len(it.headers()), 31):
            it.call("tracks.create_instrument")
            require(len(it.headers()) == n + 1, ("track count", len(it.headers())))
    else:
        create(it, 2, 100)
    at_start(it)
    rows = regions(it)
    index, = [i for i, (_, bar) in enumerate(locations(rows)) if bar == 1]
    select_exact(it, rows, [index])
    before = grid(it)
    _, items, flags = selection(it, "before", rows)
    x, y, w, h = window = it.ax.frame(it.window())
    headers = [it.ax.frame(e) for e in it.headers()]
    frames = [it.ax.frame(e) for e in items]
    it.note(window=window, headers=headers, frames=frames, grid=before)

    def visible(frame):
        a, b, c, d = frame
        return c > 0 and d > 0 and a < x+w and b < y+h and a+c > x and b+d > y

    require(visible(frames[index]) and flags == [i == index for i in range(len(rows))], frames)
    if large:
        require(len(headers) == 31 and any(not visible(f) for f in headers), headers)
    else:
        require(len(rows) == 2 and not visible(frames[locations(rows).index((2, 100))]), frames)
    reply, refused = it.call("edit.quantize", {"grid": "1/16"})
    after = grid(it)
    require(before != after and it.L.matches(after, "quantizeGridSixteenthNote"), (before, after, reply))
    require(selection(it, "after", rows)[2] == flags, "selection changed")
    it.call("edit.undo")
    restored = grid(it)
    require(restored == before and not refused and reply.get("state") == "A", (restored, reply))


def multiple(it):
    create(it, 2, 4)
    create(it, 2, 7)
    create(it, 2, 9)
    rows = regions(it)
    control = locations(rows).index((2, 9))
    select_exact(it, rows, [control])
    untouched = grid(it)
    wanted = [(3, 1), (2, 4), (2, 7)]
    indices = [locations(rows).index(key) for key in wanted]
    before = {}
    for i, value, label in zip(indices, ("1/4", "1/8", None), ("Quarter", "Eighth", None)):
        select_exact(it, rows, [i])
        if value:
            it.call("edit.quantize", {"grid": value})
        seen = grid(it)
        require(it.L.matches(seen, "quantizeGrid" + label + "Note") if label else it.L.matches(seen, "automationModeOff"), seen)
        before[locations(rows)[i]] = seen
    select_exact(it, rows, indices)
    reply, refused = it.call("edit.quantize", {"grid": "1/16"})
    require(selection(it, "restored", rows)[2] == [i in indices for i in range(len(rows))], rows)
    reported = {(r["track"], r["start_bar"]): r for r in reply.get("regions", [])}
    for i in indices:
        select_exact(it, rows, [i])
        seen = grid(it)
        key = locations(rows)[i]
        require(it.L.matches(seen, "quantizeGridSixteenthNote") and reported[key]["before"] == before[key]
                and reported[key]["after"] == seen, (key, seen, reported))
    select_exact(it, rows, [control])
    require(grid(it) == untouched, "unselected grid changed")
    require(not refused and reply.get("state") == "A" and len(reported) == 3
            and reply.get("region_selection") == "restored", reply)


def paste(it):
    create(it, 2, 4)
    rows = regions(it)
    require(sorted(locations(rows)) == [(2, 4), (3, 1)], rows)
    it.call("edit.select_all")
    require(all(selection(it, "copy", rows)[2]), rows)
    copied, refused = it.call("edit.copy")
    require(not refused and copied.get("state") == "A", copied)
    it.call("transport.goto_position", {"position": "17.1.1.1"})
    require(it.read_bar() == 17 and it.position_part("beatSliderLabel") == 1, "playhead")
    reply, refused = it.call("edit.paste")
    after = regions(it)
    it.note(originals=rows, pasted=after)
    require(sorted(locations(after)) == [(2, 4), (2, 20), (3, 1), (3, 17)]
            and all(row in after for row in rows), after)
    it.call("edit.undo")
    restored = regions(it)
    require(sorted(restored) == sorted(rows), restored)
    require(not refused and reply.get("state") == "A" and reply.get("placement") == "verified", reply)


def measure(it, check):
    """Check each case on a separate fixture copy."""
    cases = {"31_tracks": lambda it: single(it, True), "bar_100": lambda it: single(it, False),
             "multiple": multiple, "paste": paste}
    for i, (name, case) in enumerate(cases.items()):
        if i:
            it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
            require(it.osa("get count of documents") == "0", "fixture still open")
            shutil.rmtree(it.copy)
            it.copy = it.out / (name + ".logicx")
            shutil.copytree(FIXTURE, it.copy)
            it.pinned_document = str(it.copy)
            subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=20)
            it.bring(it.L.LOGIC_BUNDLE)
            it.ready()
        try:
            case(it)
            check(name, True, "")
        except TimeoutError:
            raise
        except Exception as error:
            check(name, False, repr(error))


if __name__ == "__main__":
    run(measure, "31_tracks", "bar_100", "multiple", "paste")
