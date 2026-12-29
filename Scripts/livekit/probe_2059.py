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


def checked(it, op, params=None):
    reply, refused = it.call(op, params)
    # The measured SMF import predates state letters. Its AX delta is checked below.
    ok = reply.get("state") == "A"
    if op == "tracks.record_sequence" and "state" not in reply:
        ok = reply.get("success") and reply.get("verified")
    require(not refused and ok, (op, params, reply))
    return reply


def goto(it, bar, beat=1):
    checked(it, "transport.goto_position", {"position": f"{bar}.{beat}.1.1"})
    check_position(it, bar, beat)


def check_position(it, bar, beat):
    seen = it.read_bar(), it.position_part("beatSliderLabel")
    require(seen == (bar, beat), ("playhead", seen, bar, beat))


def create(it, track, bar):
    before = regions(it)
    checked(it, "edit.create_region", dict(track=track, track_name=it.read_tracks()[track], start_bar=bar))
    rows = regions(it)
    require(len(rows) == len(before) + 1 and all(row in rows for row in before)
            and locations(rows).count((track, bar)) == 1, ("create", track, bar, rows))
    require(span(rows[locations(rows).index((track, bar))]) == (track, bar, 1, bar+1, 1), rows)


def span(row):
    # AXHelp omits beat one. Reject extra divisions/ticks instead of rounding to a bar.
    track, _, help_text = row
    pos = r"(\d+)\s*(?:bars?|마디|mesures?)(?:\s*(\d+)\s*(?:beats?|개의 비트|temps))?"
    match = re.match(r"(?:Region starts at|리전은|La région commence à)\s*" + pos
                     + r"\s*(?:and ends at|에서 시작하여|et se termine à)\s*" + pos
                     + r"\s*(?:에서 끝납니다)?(?=[.,]|$)", help_text)
    require(match, ("unreadable span", row))
    return (track, *(int(v or 1) for v in match.groups()))


def expect_spans(it, *expected):
    rows = regions(it)
    it.note(ax_regions=rows)
    require(sorted(map(span, rows)) == sorted(expected), ("expected", expected, "observed", rows))
    return rows


def locations(rows):
    return [span(row)[:2] for row in rows]


ORIGINAL = (3, 1, 1, 2, 1)


def far_region(it):
    # quantwide2: import extends the fixture from bar 1 through bar 180.
    # Keep only the final bar so the entire unselected region is off screen.
    original, = expect_spans(it, ORIGINAL)
    track = len(it.headers())
    checked(it, "tracks.record_sequence", {"bar": 180, "tempo": 120, "notes": "60,130,200;62,640,200"})
    rows = expect_spans(it, ORIGINAL, (track, 1, 1, 181, 1))
    require(original in rows and len(it.headers()) == track + 1, rows)
    goto(it, 180)
    select_exact(it, rows, [locations(rows).index((track, 1))])
    check_position(it, 180, 1)
    checked(it, "edit.split")
    far = (track, 180, 1, 181, 1)
    rows = expect_spans(it, ORIGINAL, (track, 1, 1, 180, 1), far)
    select_exact(it, rows, [locations(rows).index((track, 1))])
    checked(it, "edit.delete")
    require(original in expect_spans(it, ORIGINAL, far), "fixture changed")
    return track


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
    goto(it, 1)
    scroll = it.get(it.content_area(it.window()), "AXParent")
    for bar in it.ax.children(scroll):
        if it.get(bar, "AXRole") == "AXScrollBar" and it.get(bar, "AXEnabled"):
            it.ax.set(bar, "AXValue", 0.0)
    time.sleep(.5)


def single(it, large):
    if large:
        last = len(it.headers()) - 1
        checked(it, "tracks.select", {"index": last})
        require(it.read_tracks_selected() == [last], "last track not selected")
        for n in range(len(it.headers()), 31):
            checked(it, "tracks.create_instrument")
            require(len(it.headers()) == n + 1, ("track count", len(it.headers())))
    else:
        far_track = far_region(it)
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
        require(len(rows) == 1 and span(rows[0]) == ORIGINAL, rows)
        require(len(headers) == 31 and any(not visible(f) for f in headers), headers)
    else:
        require(len(rows) == 2 and not visible(frames[locations(rows).index((far_track, 180))]), frames)
    it.stage = "edit.quantize"
    reply = checked(it, "edit.quantize", {"grid": "1/16"})
    after = grid(it)
    require(before != after and it.L.matches(after, "quantizeGridSixteenthNote"), (before, after, reply))
    require(selection(it, "after", rows)[2] == flags, "selection changed")
    it.stage = "undo"
    undo, refused = it.call("edit.undo")
    # Grid-only undo is outside the server's scene census (R9-181).
    require((not refused and undo.get("state") == "A") or
            (undo.get("state") == "B" and undo.get("reason") == "noop_unobservable"
             and undo.get("press_returned") is True), undo)
    restored = grid(it)
    require(restored == before, (restored, before))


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
            checked(it, "edit.quantize", {"grid": value})
        seen = grid(it)
        require(it.L.matches(seen, "quantizeGrid" + label + "Note") if label else it.L.matches(seen, "automationModeOff"), seen)
        before[locations(rows)[i]] = seen
    select_exact(it, rows, indices)
    it.stage = "edit.quantize"
    reply, refused = it.call("edit.quantize", {"grid": "1/16"})
    flags = selection(it, "restored", rows)[2]
    require(not refused and reply.get("state") == "A"
            and flags == [i in indices for i in range(len(rows))], ("selection", flags, reply))
    reported = {(r["track"], r["start_bar"]): r for r in reply.get("regions", [])}
    for i in indices:
        select_exact(it, rows, [i])
        seen = grid(it)
        key = locations(rows)[i]
        require(it.L.matches(seen, "quantizeGridSixteenthNote") and reported[key]["before"] == before[key]
                and reported[key]["after"] == seen, (key, seen, reported))
    select_exact(it, rows, [control])
    require(grid(it) == untouched, "unselected grid changed")
    select_exact(it, rows, indices)
    require(len(reply["regions"]) == len(reported) == 3
            and reply.get("region_selection") == "restored", reply)


def paste(it):
    create(it, 2, 4)
    rows = regions(it)
    require(sorted(locations(rows)) == [(2, 4), (3, 1)], rows)
    checked(it, "edit.select_all")
    require(all(selection(it, "copy", rows)[2]), rows)
    old = it.read_clipboard()
    checked(it, "edit.copy")
    copied = it.read_clipboard()
    require(copied != old, "clipboard unchanged")
    goto(it, 17)
    require(it.read_clipboard() == copied, "clipboard replaced")
    it.stage = "edit.paste"
    reply = checked(it, "edit.paste")
    after = expect_spans(it, ORIGINAL, (2, 4, 1, 5, 1), (2, 20, 1, 21, 1), (3, 17, 1, 18, 1))
    require(all(row in after for row in rows) and reply.get("placement") == "verified", (after, reply))
    require(sorted((t, n) for t, n, _ in after) == sorted((t, n) for t, n, _ in rows * 2), after)
    it.stage = "undo"
    checked(it, "edit.undo")
    restored = regions(it)
    require(sorted(restored) == sorted(rows), restored)


def placement(it, command):
    rows = expect_spans(it, ORIGINAL)
    halves = [(3, 1, 1, 1, 3), (3, 1, 3, 2, 1)]
    if command == "duplicate":
        expected = [ORIGINAL, (3, 2, 1, 3, 1)]
    else:
        goto(it, 1, 3)
        expected = halves
        if command == "join":
            select_exact(it, rows, [0])
            check_position(it, 1, 3)
            checked(it, "edit.split")
            rows = expect_spans(it, *halves)
            expected = [ORIGINAL]
    select_exact(it, rows, range(len(rows)))
    if command == "split":
        check_position(it, 1, 3)
    it.stage = "edit." + command
    reply = checked(it, it.stage, {"scope": "selection"} if command == "duplicate" else None)
    after = expect_spans(it, *expected)
    require(reply.get("placement") == "verified", reply)
    if command == "duplicate":
        require(rows[0] in after, ("original changed", after))


CASES = {"31_tracks": lambda it: single(it, True), "bar_180": lambda it: single(it, False),
         "multiple": multiple, "paste": paste, "duplicate": lambda it: placement(it, "duplicate"),
         "split": lambda it: placement(it, "split"), "join": lambda it: placement(it, "join")}


def measure(it, check):
    """Check each case on a separate fixture copy."""
    for i, (name, case) in enumerate(CASES.items()):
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
            it.stage = "preparation"
            expect_spans(it, ORIGINAL)
            case(it)
            check(name, True, "")
        except TimeoutError:
            raise
        except Exception as error:
            check(name, False, f"{it.stage} {error!r}")


if __name__ == "__main__":
    run(measure, *CASES)
