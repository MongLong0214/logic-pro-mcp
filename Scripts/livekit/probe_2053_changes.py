#!/usr/bin/env python3
"""Compare the project mark and Mixer with direct readings at 30 and 60 tracks."""
import json
import time

from probe_2001 import run
from probe_2053 import read
from probe_2053_regions import populate
from probe_2054 import move_fader
from probe_2057 import stop_server
from probe_970 import document
from probe_slot_kinds import owned
from recipe_runner import Live, level_db, wait_for
from session_fixture import set_mixer


def save(it):
    owned(it)
    it.osa(f"save (first document whose path is {json.dumps(str(it.copy))})")
    if wait_for(lambda: document(it), lambda dirty: not dirty, 5) is not False:
        raise RuntimeError("modified did not clear")


def rename(it, count):
    owned(it)
    index, = it.read_tracks_selected()
    name = f"Manual {count}"
    expected = list(it.read_tracks())
    if expected[index] == name:
        raise RuntimeError("rename would be a no-op")
    expected[index] = name
    out = it.out / f"writer-{count}"
    out.mkdir()
    writer = Live(it.binary, out, False)
    writer.copy, writer.pinned_document = it.copy, it.pinned_document
    try:
        writer.start()
        owned(it)
        if it.read_tracks_selected() != [index]:
            raise RuntimeError("selection moved")
        writer.call("tracks.rename", dict(index=index, name=name))
        if wait_for(it.read_tracks, lambda rows: rows == expected, 3) != expected:
            raise RuntimeError("rename not observed on the original rail")
    finally:
        try:
            stop_server(writer)
        finally:
            writer.record.close()


def sample(it, count, uri):
    time.sleep(6)
    before = it.front(), it.read_tracks_selected()
    start = time.monotonic()
    reply = read(it, uri)
    elapsed = time.monotonic() - start
    after = it.front(), it.read_tracks_selected()
    it.note(tracks=count, uri=uri, wait_seconds=elapsed, age=reply.get("cache_age_sec"),
            before=before, after=after)
    return reply, before == after


def measure(it, check):
    for count in (30, 60):
        populate(it, count)
        try:
            save(it)
        except Exception as exc:
            it.note(initial_save_error=repr(exc))
        for point, action, expected in [("edited", lambda: rename(it, count), True),
                                        ("saved", lambda: save(it), False)]:
            try:
                if expected and document(it):
                    raise RuntimeError("could not establish a clean starting point")
                action()
                reply, stable = sample(it, count, "project/info")
                actual = document(it)
                mark = reply["data"].get("unsavedChanges")
                check(f"{count}-{point}", stable and mark is actual is expected, [mark, actual, stable])
            except Exception as exc:
                check(f"{count}-{point}", False, repr(exc))
        try:
            set_mixer(it, True)
            it.call("system.refresh_cache")
            name, level = move_fader(it)
            reply, stable = sample(it, count, "mixer")
            row, = [s for s in reply["strips"] if s.get("name") == name]
            check(f"{count}-level", stable and level_db(row["level_db"]) == level,
                  [name, level, row.get("level_db"), stable, reply.get("cache_age_sec")])
        except Exception as exc:
            check(f"{count}-level", False, repr(exc))


if __name__ == "__main__":
    run(measure, *(f"{n}-{p}" for n in (30, 60) for p in ("edited", "saved", "level")))
