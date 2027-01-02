#!/usr/bin/env python3
"""Measure AXSelected and Repeat Once on a disposable fixture. See measurements.json for both readings."""
from collections import Counter
import json
import time

from probe_1516 import focus, regions, require, selection
from probe_2001 import run
from probe_2059 import create, locations


def measure(it, check):
    """Run under LIVE.lock with no documents open."""
    create(it, 2, 4)
    rows = regions(it)
    require(sorted(locations(rows)) == [(2, 4), (3, 1)], rows)
    observations = dict(original=rows, toggles=[])
    try:
        it.call("tracks.select", {"index": 2})
        focus(it)
        for track in (3, 2, 3):
            for wanted in (False, True):
                _, items, flags = selection(it, "before toggle", rows)
                for i, row in enumerate(rows):
                    if (row[0] == track) != wanted or flags[i] == wanted:
                        continue
                    before = it.read_tracks_selected()
                    status = it.ax.set(items[i], "AXSelected", True)
                    time.sleep(.5)
                    _, items, flags = selection(it, "after toggle", rows)
                    after = it.read_tracks_selected()
                    observations["toggles"].append(dict(track=track, selected=flags[i], status=status,
                                                        before=before, after=after))
                    require(flags[i] == wanted, observations)
            require(flags == [r[0] == track for r in rows], flags)
        cross = [t for t in observations["toggles"] if t["selected"] and t["before"]
                 and t["track"] not in t["before"]]
        require(cross, observations)
        observations["selection_moves_tracks"] = any(t["before"] != t["after"] for t in cross)
        check("track_selection", True, "")
    except TimeoutError:
        raise
    except Exception as error:
        check("track_selection", False, repr(error))
    finally:
        (it.out / "measurements.json").write_text(json.dumps(observations, ensure_ascii=False, indent=2))

    it.call("edit.select_all")
    require(all(selection(it, "Repeat selection", rows)[2]), rows)
    it.call("edit.duplicate", {"scope": "selection"})
    time.sleep(.5)
    after = regions(it)
    new = list((Counter(after) - Counter(rows)).elements())
    observations.update(after=after, repeated=new, repeated_starts=locations(new),
                        original_starts=locations(rows))
    (it.out / "measurements.json").write_text(json.dumps(observations, ensure_ascii=False, indent=2))
    check("repeat_once", len(after) == 4 and len(new) == 2, observations)

    # Where does Paste put a region when another track is selected than the one it was copied from?
    it.call("edit.undo")
    time.sleep(.5)
    require(sorted(regions(it)) == sorted(rows), "Undo did not take the repeat back")
    for selected in (2, 1):
        _, items, flags = selection(it, "before copy", rows)
        for i, row in enumerate(rows):
            if flags[i] != (row[0] == 3):
                it.ax.set(items[i], "AXSelected", True)
                time.sleep(.4)
        it.call("edit.copy")
        it.call("tracks.select", {"index": selected})
        it.call("transport.goto_position", {"bar": 30})
        focus(it)
        it.call("edit.paste")
        time.sleep(.5)
        pasted = list((Counter(regions(it)) - Counter(rows)).elements())
        observations.setdefault("pastes", []).append(dict(copied_from=3, selected_track=selected, pasted=locations(pasted)))
        (it.out / "measurements.json").write_text(json.dumps(observations, ensure_ascii=False, indent=2))
        it.call("edit.undo")
        time.sleep(.5)
    check("paste_track", all(len(p["pasted"]) == 1 for p in observations["pastes"]), observations["pastes"])


if __name__ == "__main__":
    run(measure, "track_selection", "repeat_once", "paste_track")
