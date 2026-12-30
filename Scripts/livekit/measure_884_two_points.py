#!/usr/bin/env python3
"""Compare Logic's Create Volume Fade-Out on Main Output with a saved Volume pair."""
import math
import shutil
import struct
import time

from probe_1723 import DATA, only, opened, run, saved
from probe_884 import (START, END, TRACK, VOLUME, check_source, monitored_edit, pulse_file,
                       render, select_cycle, automation_modes, line_bytes)
from recipe_runner import census_menus


def volume_records(data):
    pos, events, lanes = 24, [], []
    while pos < len(data):
        tag, kind, number, size = struct.unpack_from("<4s10xII6xI4x", data, pos)
        end = pos + 36 + size
        if end > len(data):
            raise ValueError("short ProjectData")
        if tag == b"vEuA" and (kind, number) == VOLUME:
            lanes.append(data[pos:end].hex())
        if tag == b"qSvE":
            for at in range(pos + 36, end - 15, 16):
                row = data[at:at+16]
                if row[:2] == b"\x50\x00" and row[12] == 7 and row[7] < 128:
                    fraction, tick = struct.unpack_from("<HI", row, 2)
                    events.append((tick, fraction, row[11], row.hex()))
        pos = end
    return events, lanes


def main_output(data):
    # R11's active Output 1-2 channel and its environment object share a UUID.
    pos, strips, objects = 24, [], []
    while pos < len(data):
        tag, size = struct.unpack_from("<4s24xI", data, pos)
        body = data[pos+36:pos+36+size]
        if len(body) != size:
            raise ValueError("short ProjectData")
        if (tag == b"OCuA" and len(body) >= 201 and body[24:26] == b"\1\1"
                and body[60:92].split(b"\0")[0] == b" Output 1-2"):
            strips.append(body[-48:-32])
        if tag == b"ivnE" and len(body) > 176:
            objects.append((body[-16:], struct.unpack_from("<I", body, 16)[0]))
        pos += 36 + size
    uid, = strips
    output, = [number for key, number in objects if key == uid and any(uid)]
    return output


def donor_pair(folders, output, events):
    points = folders.get(output, {}).get(VOLUME, [])
    if points != [(tick, fraction, int.from_bytes(bytes.fromhex(row)[8:12], "little"))
                  for tick, fraction, _, row in events]:
        return False
    # A separate project-start anchor may precede the two ends.
    if len(events) == 3 and events[0][:3] == (38400, 0, events[1][2]) and events[1][0] > 38400:
        events = events[1:]
    return len(events) == 2 and events[0][:2] < events[1][:2] and events[0][2] > events[1][2]


def falling(levels):
    drops = [a-b for a, b in zip(levels, levels[1:])]
    return (levels[0] > .85 and levels[-1] < .06 and all(d >= -.001 for d in drops)
            and sum(d > .001 for d in drops) >= 3)


def native(it, path):
    with opened(it, path):
        def guard():
            if (it.front() != "com.apple.logic10" or it.read_document_count() != 1
                    or it.osa("get path of every document") != str(path)
                    or it.get(it.app(), "AXMainWindow") != it.window() or it.overlays()
                    or any(it.get(it.pane(k), "AXValue") != 0 for k in ("play", "record"))):
                raise RuntimeError("lost stopped donor window")

        guard()
        with it.mixer_for_read():
            modes, _ = automation_modes(it, it.window())
            if "read" not in modes or any(m not in ("read", "off") for m in modes):
                raise RuntimeError(f"unsafe automation modes {modes}")
        select_cycle(it)
        mix = census_menus(it.locale()).kids[6]
        create = mix.kids[1]
        command = create.kids[8]
        items = it.ax.children(it.get(it.app(), "AXMenuBar"))
        for title in (mix.title, create.title, command.title):
            titles = [it.get(e, "AXTitle") for e in items]
            item = only([e for e, t in zip(items, titles) if t == title], title, titles)
            items = [child for menu in it.ax.children(item) for child in it.ax.children(menu)]
        guard()
        if it.get(item, "AXEnabled") != 1:
            raise RuntimeError(f"disabled {command.title}")
        print("Logic", command.title, it.ax.perform(item, "AXPress"), flush=True)
        time.sleep(1)
        guard()
        stamp = (path / DATA).stat().st_mtime_ns
        reply, refused = it.call("project.save", {"path": str(path)})
        close = it.get(it.window(), "AXCloseButton")
        if (refused or reply.get("document_path") != str(path) or close is None
                or it.get(close, "AXEdited") != 0 or (path / DATA).stat().st_mtime_ns == stamp):
            raise RuntimeError(f"no clean donor save {reply}")
        guard()


def measure(it, passed):
    first, rest = it.copy.parent / "first.mid", it.copy.parent / "rest.mid"
    pulse_file(first, 1)
    pulse_file(rest, 9)
    source, _ = monitored_edit(it, it.copy, "Tone", [
        dict(field="plugin_insert", channel="Inst 2", value="Test Oscillator"),
        dict(field="import_midi", region="#1", value=str(first)),
        dict(field="import_midi", region="#1", value=str(rest), tick=42240)])
    check_source(source)
    if saved(source)[TRACK] or volume_records((source / DATA).read_bytes())[0]:
        raise ValueError("existing automation")
    pair, _ = monitored_edit(it, source, "Pair", [dict(field="automation_set", channel="Inst 2",
        parameter="volume", points=[dict(tick=START, value=0), dict(tick=END, value="-inf")])])
    if saved(pair, event_bytes=True)[TRACK][VOLUME] != line_bytes(90):
        raise ValueError("comparison pair changed")
    donor = source.with_name("Donor.logicx")
    shutil.copytree(source, donor)
    native(it, donor)
    output = main_output((source / DATA).read_bytes())
    for path in (pair, donor):
        events, lanes = volume_records((path / DATA).read_bytes())
        print(path.stem, len(events), "tick fraction raw bytes", events, "vEuA", lanes, flush=True)
        it.note(project=path.stem, events=events, volume_records=lanes)
    bound = (main_output((donor / DATA).read_bytes()) == output
             and donor_pair(saved(donor), output, events))
    it.note(output_object=output, bound_pair=bound)
    if bound:
        passed.append("saved")
    reference = render(it, source, "Reference")
    if min(reference) < 32:
        raise ValueError("silent reference")
    for path in (pair, donor):
        take = render(it, path, path.stem)
        levels = [round(math.sqrt(sum(x*x for x in take[i:i+20]) /
                                  sum(x*x for x in reference[i:i+20])), 6) for i in range(0, 800, 20)]
        print(path.stem, "relative RMS per 0.5 s from 0 s", levels, flush=True)
        it.note(project=path.stem, half_seconds=levels, falling=falling(levels))
    if not bound or not falling(levels):
        raise ValueError(f"output {output}, bound pair={bound}, donor falling={falling(levels)}")
    passed.append("bounce")


if __name__ == "__main__":
    raise SystemExit(run(["saved", "bounce"], measure))
