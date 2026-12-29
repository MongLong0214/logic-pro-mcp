#!/usr/bin/env python3
"""Stopped 60-track subscription measurement. Run with no other documents."""
import json
import time

from probe_2001 import run
from probe_2053 import read
from probe_2053_regions import populate
from recipe_runner import Live, checkbox, level_db, wait_for
from session_fixture import set_mixer


class Listening(Live):
    def __init__(self, *args):
        super().__init__(*args)
        self.notices = []

    def receive(self, request, limit=90):
        end = time.monotonic() + limit
        while request not in self.pending:
            message = json.loads(self.lines.get(timeout=max(.1, end - time.monotonic())))
            if "id" in message:
                self.pending[message["id"]] = message
            elif message.get("method") == "notifications/resources/updated":
                self.notices.append(message["params"]["uri"])
        return self.pending.pop(request)


def fader(it):
    entries = list(it.named_strips(it.mixer_area()))
    names = [name for name, _ in entries]
    tracks = it.read_tracks()
    for name, strip in entries:
        if not name or names.count(name) != 1 or name not in tracks:
            continue
        children = it.ax.children(strip)
        sliders = [e for e, kind in zip(children, it.slot_kinds(children))
                   if it.get(e, "AXRole") == "AXSlider" and kind != "sendLevel"]
        if sliders and it.get(sliders[0], "AXValueDescription"):
            return name, sliders[0]
    raise RuntimeError("no unique track strip with a fader")


def move_fader(it):
    name, slider = fader(it)

    def level():
        return level_db(it.get(slider, "AXValueDescription"))

    before = level()
    it.ax.perform(slider, "AXIncrement" if before == "-∞" else "AXDecrement")
    after = wait_for(level, lambda v: v != before, 2)
    if after is None or before == after:
        raise RuntimeError(f"fader did not move: {name} {before}")
    it.note(fader=name, before=before, after=after)
    return name, after


def measure(it, check):
    populate(it, 60)
    set_mixer(it, True)
    it.call("system.refresh_cache")
    time.sleep(5)
    if checkbox(it.get(it.pane("play"), "AXValue")) or it.read_recording():
        raise RuntimeError("transport moving")
    for path in ("transport/state", "project/info", "tracks", "mixer"):
        reply = it.send("resources/subscribe", {"uri": "logic://" + path})
        if "result" not in reply:
            raise RuntimeError(reply)
    ages = []

    def sample(seconds):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            health = read(it, "system/health")
            age = health["cache"]["transport_age_sec"]
            if age is not None:
                ages.append(age)
            time.sleep(.6)
        read(it, "system/health")

    sample(180)
    check("quiet", not it.notices and not it.read_playing(), list(it.notices))
    check("idle", max(ages, default=0) >= 10, max(ages, default=None))
    it.notices.clear()
    move_fader(it)
    sample(50)
    check("mixer", it.notices.count("logic://mixer") == 1, it.notices)


if __name__ == "__main__":
    run(measure, "quiet", "idle", "mixer", live=Listening)
