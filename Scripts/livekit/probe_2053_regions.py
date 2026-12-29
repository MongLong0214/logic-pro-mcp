#!/usr/bin/env python3
"""Run on English Logic without documents. Check region coverage and a manual reorder."""
import time

from probe_2001 import run
from probe_2053 import read
from probe_slot_kinds import owned
from recipe_runner import wait_for
from session_fixture import set_mixer, select_track


def populate(it, count):
    set_mixer(it, False)
    it.vertical_zoom(0.0)
    names = it.read_tracks()
    source = "Manual 30" if "Manual 30" in names else next(n for n in names if n and names.count(n) == 1)
    select_track(it, source, rail_only=True)
    for n in range(len(names), count):
        owned(it)
        it.press_menu(["trackMenuBar", "trackOtherMenuItem", "newTrackWithDuplicateSettingsMenuItem"])
        if wait_for(lambda: len(it.headers()), lambda v: v == n + 1, 4) != n + 1:
            raise RuntimeError(f"track creation stopped at {n}")
    if len(it.headers()) != count:
        raise RuntimeError("wrong track count")


def geometry(it):
    headers = it.headers()
    viewport = it.get(it.get(headers[0], "AXParent"), "AXParent")
    _, top, _, height = it.ax.frame(viewport)
    frames = [it.ax.frame(h) for h in headers]
    visible = [i for i, (_, y, _, h) in enumerate(frames) if top <= y and y + h <= top + height]
    return frames, visible


def move(it):
    from probe_862 import sort_by_name
    before = it.read_tracks()
    sort_by_name(it)
    after = wait_for(it.read_tracks, lambda v: v != before and sorted(v) == sorted(before), 5)
    if not after or after == before or sorted(after) != sorted(before):
        raise RuntimeError("no reorder observed")
    index = next(i for i, name in enumerate(after) if name != before[i])
    time.sleep(6)
    result = read(it, f"tracks/{index}")
    return (result.get("name") == it.read_tracks()[index] == after[index] and result.get("readable") is True
            and "fetched_at" in result), [after[index], result]


def measure(it, check):
    populate(it, 30)
    time.sleep(1)
    frames, visible = geometry(it)
    rows = [[] for _ in frames]
    for region in it.regions():
        _, y, _, h = it.ax.frame(region)
        i, = [i for i, (_, top, _, height) in enumerate(frames) if top <= y+h/2 < top+height]
        rows[i].append(it.get(region, "AXDescription"))
    for point, count in [("one", 1), ("empty", 0)]:
        try:
            i = next(i for i in visible if len(rows[i]) == count)
            answer = read(it, f"tracks/{i}/regions")
            ok = (len(visible) == 30 and isinstance(answer, list) and len(answer) == count
                  and all(r["trackIndex"] == i and r["name"] and r["name"] in rows[i][0] for r in answer))
            check(point, ok, [visible, rows[i], answer])
        except Exception as exc:
            check(point, False, repr(exc))
    try:
        it.vertical_zoom(.7)
        time.sleep(.5)
        frames, visible = geometry(it)
        i = next(i for i in range(30) if i not in visible and not rows[i])
        answer = read(it, f"tracks/{i}/regions")
        check("outside", isinstance(answer, dict) and answer.get("state") == "C"
              and answer.get("reason") == "track_may_be_out_of_view", [visible, answer])
    except Exception as exc:
        check("outside", False, repr(exc))
    finally:
        it.vertical_zoom(0.0)
    time.sleep(.5)
    check("moved", *move(it))


if __name__ == "__main__":
    run(measure, "one", "empty", "outside", "moved")
