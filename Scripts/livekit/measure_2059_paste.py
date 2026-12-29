#!/usr/bin/env python3
"""Where does Paste put regions that were copied from two tracks, when another track is selected?"""
from collections import Counter
import json
import time

from probe_1516 import focus, regions, require, selection
from probe_2001 import run
from probe_2059 import create, locations


def measure(it, check):
    create(it, 2, 4)
    rows = regions(it)
    require(sorted(locations(rows)) == [(2, 4), (3, 1)], rows)
    seen = []
    for selected in (3, 2, 1, 0):
        it.call("tracks.select", {"index": 2})
        focus(it)
        it.call("edit.select_all")
        require(all(selection(it, "copy", rows)[2]), "not all selected")
        it.call("edit.copy")
        it.call("tracks.select", {"index": selected})
        it.call("transport.goto_position", {"bar": 30})
        focus(it)
        names = it.read_tracks()
        reply, refused = it.call("edit.paste")
        time.sleep(.6)
        added = list((Counter(regions(it)) - Counter(rows)).elements())
        seen.append(dict(copied_from=[2, 3], selected_track=selected, pasted=locations(added), tracks_before=len(names),
                         tracks_after=len(it.read_tracks()), state=reply.get("state"), refused=refused))
        (it.out / "measurements.json").write_text(json.dumps(seen, ensure_ascii=False, indent=2))
        it.call("edit.undo")
        time.sleep(.6)
        require(sorted(regions(it)) == sorted(rows), "Undo did not take the paste back")
    check("paste_two_tracks", all(len(s["pasted"]) == 2 for s in seen), seen)


if __name__ == "__main__":
    run(measure, "paste_two_tracks")
