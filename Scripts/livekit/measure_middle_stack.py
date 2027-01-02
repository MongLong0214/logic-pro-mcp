#!/usr/bin/env python3
"""A summing folder of ten tracks from the middle of 60: what the strips read before and after, and the answer."""
from collections import Counter
import time

from probe_1688 import data, edit, fixture_edits, live_fixture, project, require, run, saved_rows


def measure(it, results):
    source = edit(it, it.seed, "Input-60", fixture_edits(saved_rows(data(it.seed)), 60))
    source = live_fixture(it, source, 60)
    with project(it, source, "middle"):
        def strips():
            return [e for e in it.ax.children(it.mixer_area()) if it.get(e, "AXRole") == "AXLayoutItem"]

        def slots(e):
            return [(it.get(k, "AXRole"), it.get(k, "AXDescription"), it.get(k, "AXTitle"), str(it.get(k, "AXValue")))
                    for k in it.ax.children(e)]

        def stack(indices, name):
            params = dict(action="create", kind="summing", indices=indices, name=name)
            front, start = it.front(), time.monotonic()
            answer = it.receive(it.submit("tools/call", {"name": "logic_tracks", "arguments": {
                "command": "stack", "params": params}}), limit=260)["result"]
            reply, refused = it.record_reply("tracks.stack", params, front, start, answer)
            print("SECONDS", round(time.monotonic() - start, 1), flush=True)
            return reply, refused

        elements = strips()
        before = [slots(e) for e in elements]
        names = it.read_tracks()
        reply, refused = stack(list(range(25, 35)), "Middle")
        print("REPLY", refused, {k: v for k, v in reply.items() if k not in ("before", "after", "residual")}, flush=True)
        after = strips()
        if len(after) == len(elements):
            now = [slots(e) for e in after]
            print("REPLACED", [i for i in range(len(after)) if after[i] != elements[i]], flush=True)
            print("CHANGED", [i for i in range(len(after)) if now[i] != before[i]], flush=True)
            print("STRIP raw", before[27], flush=True)
            for i in (0, 10, 20, 27, 34, 45, 58):
                print("STRIP", i, "BEFORE", list((Counter(before[i]) - Counter(now[i])).elements()),
                      "NOW", list((Counter(now[i]) - Counter(before[i])).elements()), flush=True)
        if not refused:
            # The Mixer now holds strips that were drawn in one of its views only.
            again, failed = stack(list(range(40, 50)), "Second")
            print("SECOND", failed, {k: v for k, v in again.items() if k not in ("before", "after", "residual")}, flush=True)
            results["second"] = not failed and again.get("verified") is True or str(again)[:300]
        results["stack"] = not refused and reply.get("verified") is True or str(reply)[:300]
        require(refused or it.read_tracks() != names, "answered without a new row")


if __name__ == "__main__":
    raise SystemExit(run(["stack", "second"], measure, description=__doc__, timeout_seconds=530))
