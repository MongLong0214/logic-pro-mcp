#!/usr/bin/env python3
"""Compare the same 20 seconds of MIDI pulses with and without two saved volume points."""
import array
import math
import re
import shutil
import struct
import wave
import time
from concurrent.futures import ThreadPoolExecutor

from probe_1723 import DATA, edit, failure, mixer_strips, only, opened, run, saved, seek, snapshot
from recipe_runner import census_menus, label_matches

# QualFixtureR11's MIDI region belongs to Inst 2 (ivnE 232). One beat is 960 ticks.
TRACK = 232
ORIGIN = 38400
START, END = 38400 + 15 * 1920, 38400 + 20 * 1920
VOLUME = (0x50, 7)


def pulse_file(path, bars):
    # An identical percussion test impulse every quarter second at 120 bpm.
    events = b"\x00\x90\x24\x64\x83\x60\x80\x24\x00" * (8 * bars) + b"\x00\xff\x2f\x00"
    path.write_bytes(b"MThd" + struct.pack(">IHHH", 6, 0, 1, 960) + b"MTrk" + struct.pack(">I", len(events)) + events)


def check_source(path):
    data = (path / DATA).read_bytes()
    tempos, notes, pos = [], [], 24
    while pos + 36 <= len(data):
        end = pos + 36 + struct.unpack_from("<I", data, pos + 28)[0]
        if data[pos:pos + 4] == b"qSvE":
            payload = data[pos + 36:end]
            if payload.startswith(b"\x60\0\0\0"):
                tempos.extend(struct.unpack_from("<I", payload, i + 16)[0] for i in range(0, len(payload)-31, 16)
                              if payload[i] == 0x60 and payload[i + 7] < 128)
            ticks = [struct.unpack_from("<I", payload, i + 4)[0] for i in range(0, len(payload)-15, 16)
                     if payload[i] == 0x90 and payload[i + 7] < 128 and payload[i + 12] == 36]
            if ticks:
                notes.append(ticks)
        pos = end
    if tempos != [1200000] or sorted(notes, key=len) != [list(range(38400, 38400 + n*480, 480)) for n in (8, 72)]:
        raise ValueError(f"unexpected MIDI / tempo {list(map(len, notes))} {tempos}")


def read_pair(it, path):
    reply, refused = it.call("project.offline_read", {"path": str(path)})
    if refused:
        raise ValueError("offline_read refused")
    row, = [r for r in reply["project"]["automation"] if r["source"] == "track" and r["track_object"] == TRACK]
    lane, = [v for v in row["lanes"] if v["parameter"] == "volume"]
    points = [(p["tick"], p.get("tick_fraction", 0), p["raw"], p["value"]) for p in lane["points"]]
    if (row["channel"] != "Inst 2" or not row["target_ref"] or lane["unit"] != "dB"
            or lane["point_count"] != 3 or points != [(ORIGIN, 0, 90, 0), (START, 0, 90, 0), (END, 0, 0, "-inf")]):
        raise ValueError(row)


def fade_reading(reference, faded):
    def bounds(values):
        return [round(min(values), 5), round(max(values), 5)]
    ratios = [b/a for a, b in zip(reference, faded)] if min(reference) >= 32 else []
    return dict(reference_rms=bounds(reference),
                first_audible_seconds=next((i/40 for i, rms in enumerate(faded) if rms >= 32), None),
                early_ratio=bounds(ratios[:600]) if ratios else None,
                mid_ratio=round(ratios[700], 5) if ratios else None,
                late_ratio=round(ratios[780], 5) if ratios else None,
                tail_ratio=bounds(ratios[600:]) if ratios else None,
                flat_tail_pairs=sum(a == b for a, b in zip(ratios[600:], ratios[601:])) if ratios else None)


def envelope(reference, faded):
    """Compare 25 ms windows of sustained output. Reject silence, steps and early attenuation."""
    if len(reference) != 800 or len(faded) != 800 or min(reference) < 32:
        return False
    ratios = [b/a for a, b in zip(reference, faded)]
    tail = ratios[600:]
    return (all(.94 <= x <= 1.06 for x in ratios[:600]) and .85 <= tail[0] <= 1.06
            and 0 <= tail[-1] < .06 and all(0 < a-b < .02 for a, b in zip(tail, tail[1:])))


def strip_mode(labels, groups):
    matches = [desc for desc, children in groups
               if any(label_matches(c or "", labels["automationModeContext"]) for c in children)]
    if len(matches) != 1:
        return None
    words = re.split("[,，、]", matches[0] or "")
    modes = [mode for mode in ("read", "touch", "latch", "write", "off", "trim")
             if any(label_matches(w.strip(), labels["automationMode" + mode.title()]) for w in words)]
    return modes[0] if len(modes) == 1 else None


def automation_modes(it, window):
    # Read only mode groups, using the in-memory labels. Slot classification
    # and hundreds of ledger loads can outlive the entire open/save/close.
    rows = []
    for strip in mixer_strips(it, window):
        name = it.get(strip, "AXDescription")
        groups = [[it.get(g, "AXDescription"), [it.get(c, "AXDescription") for c in it.ax.children(g)]]
                  for g in it.ax.children(strip) if it.get(g, "AXRole") == "AXGroup"]
        rows.append((name, strip_mode(it.labels, groups), groups))
    it.note(automation_strips=rows)
    # R11 has four tracks, Stereo Out and Master.
    modes = tuple(mode for _, mode, _ in rows) if len(rows) == 6 else ()
    return modes, sum(not groups for _, _, groups in rows)


def select_cycle(it):
    # R11's project bounce ends at bar 2. Select both imported regions
    # (bars 1–2 and 2–11) and use Logic's selection-based locators.
    it.window()
    it.call("edit.select_all", {})
    count = it.settle("regions_selected", lambda n: n == 2)
    rows = [[it.get(r, k) for k in ("AXDescription", "AXHelp", "AXSelected")] for r in it.regions()]
    it.note(bounce_regions=rows)
    if count != 2 or len(rows) != 2 or any(row[2] != 1 for row in rows):
        raise RuntimeError(f"expected both MIDI regions selected: {rows}")

    # Use the localized census titles, never a live positional click.
    navigate = census_menus(it.locale()).kids[4]
    command = navigate.kids[3].title  # Set Locators by Selection and Enable Cycle
    def named(items, title):
        titles = [it.get(e, "AXTitle") for e in items]
        return only([e for e, t in zip(items, titles) if t == title], title, titles)

    menu = named(it.ax.children(it.get(it.app(), "AXMenuBar")), navigate.title)
    item = named([e for m in it.ax.children(menu) for e in it.ax.children(m)], command)
    it.window()
    if it.get(item, "AXEnabled") != 1 or it.ax.perform(item, "AXPress") != 0:
        raise RuntimeError(f"cannot set locators with {command}")
    time.sleep(.5)
    it.note(locator_command=command)
    confirm_cycle(it)


def confirm_cycle(it):
    # The view switches and transport live in sibling toolbar groups.
    # Avoid Customize's popover, which repeats the same labels.
    boxes = [[it.get(box, "AXIdentifier"), it.get(box, "AXDescription") or it.get(box, "AXTitle"), it.get(box, "AXValue")]
             for bar in it.ax.children(it.window()) if it.get(bar, "AXRole") == "AXToolbar"
             for group in it.ax.children(bar) if it.get(group, "AXRole") == "AXGroup"
             for box in it.ax.children(group) if it.get(box, "AXRole") == "AXCheckBox"]
    it.note(transport=boxes)
    cycle = only([row for row in boxes if row[0] == "controlBar/cycleButton"], "Cycle", boxes)
    if cycle[2] != 1 or not label_matches(cycle[1] or "", it.labels["transportCycleControl"]):
        raise RuntimeError(f"cycle not confirmed {boxes}")


def trace_faders(it, stopped, faders):
    # 120 bpm, 4/4: inspect the start, first point, midpoint and last
    # half-second, then return to the start without changing the lane.
    stopped()
    for bar, beat in [(1, 1), (8, 3), (9, 4), (10, 4), (1, 1)]:
        seek(it, bar, beat)
        stopped()
        faders(f"seek {bar}.{beat}")


def render(it, path, name, *, rewind=False):
    directory = it.copy.parent
    with opened(it, path):
        def stopped():
            if any(it.get(it.pane(k), "AXValue") != 0 for k in ("play", "record")) or it.overlays():
                raise RuntimeError("transport active or modal UI")
            with it.mixer_for_read():
                modes, _ = automation_modes(it, it.window())
                it.note(modes=modes)
                if "read" not in modes or any(m not in ("read", "off") for m in modes):
                    raise RuntimeError(f"uncertain automation modes {modes}")
        def faders(stage):
            with it.mixer_for_read():
                position = [it.position_part(key) for key in ("barSliderLabel", "beatSliderLabel")]
                it.note(bounce_stage=stage, project=name, bar_beat=position,
                        windows=snapshot(it, it.get(it.app(), "AXWindows") or []), sliders=[
                    [it.get(s, "AXDescription"), [[it.get(e, k) for k in ("AXDescription", "AXValue", "AXValueDescription")]
                     for e in it.ax.children(s) if it.get(e, "AXRole") == "AXSlider"]]
                    for s in mixer_strips(it, it.window())])
        stopped()
        faders("opened")
        if rewind:
            trace_faders(it, stopped, faders)
        select_cycle(it)
        faders("cycle")
        stopped()
        reply, refused = it.call("project.bounce", dict(path=str(path), output_dir=str(directory), filename=name,
                                 file_type="wav", bit_depth=16, sample_rate=44100, range="cycle", timeout_seconds=75))
        if refused:
            raise RuntimeError(f"bounce refused {reply.get('error')}")
        stopped()
        faders("bounced")
        with wave.open(str(directory / (name + ".wav")), "rb") as stream:
            if stream.getsampwidth() != 2 or stream.getframerate() != 44100 or stream.getnframes() != 882000:
                raise ValueError(stream.getparams())
            levels = []
            for _ in range(800):
                samples = array.array("h", stream.readframes(1102 + _ % 2))
                levels.append(math.sqrt(sum(x*x for x in samples) / len(samples)))
    it.note(bounce=name, rms=levels)
    return levels


def safe_samples(samples):
    return bool(samples) and all(play == record == 0 and not dialog and "read" in modes
                                 and all(mode in ("read", "off") for mode in modes)
                                 for play, record, modes, dialog in samples)


def closing_scan(sample, empty, witnessed, after, count):
    # A close can invalidate the trailing AX children during enumeration.
    # Only discard a truncated scan, never credit it as a complete sample.
    play, record, modes, dialog = sample
    return (witnessed and after == [] and count == "0" and play == record == 0 and not dialog
            and len(modes) == 6 and 0 < empty <= len(modes)
            and modes[-empty:] == (None,) * empty
            and all(mode in ("read", "off") for mode in modes[:-empty]))


def monitored_edit(it, source, name, edits):
    # Keep AX on the main thread while Live waits for the two Logic saves.
    samples, failures = [], []
    last_windows = []
    witnessed = None
    app = it.app()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(edit, it, source, name, edits)
        while not pending.done():
            windows = it.get(app, "AXWindows")
            if windows is None:
                raise RuntimeError("unreadable Logic windows during edit")
            if witnessed is not None and witnessed not in windows:
                witnessed = None
            seen = snapshot(it, windows)
            if seen:
                last_windows = seen
            dialog = any(modal or role in ("AXDialog", "AXSystemDialog") or it.get(w, "AXSheets")
                         for w, (_, role, _, modal) in zip(windows, seen))
            if dialog:
                samples.append((None, None, (), True))
                failures.append((seen, "dialog"))
                it.note(edit=name, dialog=seen)
            if any(row[2] for row in seen):
                started = time.monotonic()
                transport = {}
                try:
                    window = it.window()
                    for e, _ in it.ax.walk(window, 4):
                        key = it.get(e, "AXIdentifier")
                        if key in ("controlBar/playButton", "controlBar/recordButton"):
                            transport[key] = it.get(e, "AXValue")
                            if len(transport) == 2:
                                break
                    play, record = transport.get("controlBar/playButton"), transport.get("controlBar/recordButton")
                    modes, empty = automation_modes(it, window)
                    remaining = it.get(app, "AXWindows")
                    after = snapshot(it, remaining) if remaining is not None else None
                    dialog_after = any(modal or role in ("AXDialog", "AXSystemDialog") or it.get(w, "AXSheets")
                                       for w, (_, role, _, modal) in zip(remaining or [], after or []))
                    sample = (play, record, modes, dialog or dialog_after)
                    count = it.osa("get count of documents") if empty and after == [] else None
                    closed = closing_scan(sample, empty, witnessed == window, after, count)
                    it.note(edit=name, sample=sample, windows=seen, after=after, interrupted_by_close=closed,
                            documents=count, when=started, elapsed=time.monotonic()-started)
                    if not closed:
                        samples.append(sample)
                        if not safe_samples([sample]) or after is None:
                            failures.append((seen, sample, after))
                        elif window in remaining:
                            witnessed = window
                except (RuntimeError, StopIteration) as error:
                    count = it.osa("get count of documents")
                    it.note(edit=name, windows=seen, unavailable=failure(error), remaining=count)
                    if count != "0" or transport and any(v != 0 for v in transport.values()):
                        samples.append((None, None, (), False))
                        failures.append((seen, failure(error)))
            time.sleep(.025)
        try:
            result = pending.result()
        except Exception as error:
            try:
                volume = saved(it.copy.parent / (name + ".logicx"))[TRACK].get(VOLUME, [])
            except Exception as unreadable:
                volume = failure(unreadable)
            it.note(failed_edit=name, last_windows=last_windows, saved_volume=volume)
            raise RuntimeError(f"{failure(error)} last_windows={last_windows} saved_volume={volume}") from error
    if failures or not safe_samples(samples):
        raise RuntimeError(f"{name} unsafe or unreadable mutation samples {failures[:2] or 'no samples'}")
    return result


def check_start_receipt(name, reply):
    added = reply.get("added_points")
    if added != [dict(channel="Inst 2", parameter="volume", tick=ORIGIN, unit="dB", raw=90, value=0)]:
        raise ValueError(f"{name} unexpected start point receipt {added}")


# Absolute volume events from Logic's automation-c12-volume-fade-13-0.
# Preserve the half-tick boundary and selection bytes, without assuming they control playback.
C12 = bytes.fromhex("50000080ff9500000000005a07000000"
                    "50000000009600000000005a07000001"
                    "50000000809d00000000003c07000081")


# The separate vEuA payload from the same save. Test it only with its own event times.
C12_VOLUME = bytes.fromhex("0000003c000000000000007f0000005a00000000809d000000000000"
                           "809d00000000000000000000ffffff7f0b00000000000040")


def volume_metadata(data):
    pos, hits = 24, []
    while pos + 36 <= len(data):
        tag, kind, number, size = struct.unpack_from("<4s10xII6xI4x", data, pos)
        if (tag, kind, number) == (b"vEuA", 80, 7):
            if size != len(C12_VOLUME):
                raise ValueError(f"unexpected volume metadata length {size}")
            hits.append(pos + 36)
        pos += 36 + size
    if pos != len(data):
        raise ValueError("truncated ProjectData")
    return hits


def pair_offset(data):
    pos, hits = 24, []
    while pos + 36 <= len(data):
        start = pos + 36
        end = start + struct.unpack_from("<I", data, pos + 28)[0]
        if end > len(data):
            raise ValueError("truncated ProjectData")
        if data[pos:pos+4] == b"qSvE":
            for at in range(start, end - 47, 16):
                if all(data[at+i:at+i+15] == struct.pack("<HHIIBBB", 80, 0, tick, level << 24, 7, 0, 0)
                       and data[at+i+15] in (0, 1, 129)
                       for i, tick, level in [(0, ORIGIN, 90), (16, START, 90), (32, END, 0)]):
                    hits.append(at)
        pos = end
    if pos != len(data) or len(hits) != 1:
        raise ValueError(f"expected one saved volume triple, saw {hits}")
    return hits[0]


def native_controls(it, source, pair, reference):
    data = (pair / DATA).read_bytes()
    at = pair_offset(data)
    original = data[at:at+48]
    selected = original[:15] + C12[15:16] + original[16:31] + C12[31:32] + original[32:47] + C12[47:]
    results = {}
    prior, current = volume_metadata((source / DATA).read_bytes()), volume_metadata(data)
    it.note(volume_before=prior, volume_after=current,
            volume_payloads=[data[i:i+52].hex() for i in current])
    variants = [("C12", C12), ("Selected", selected)]
    if not prior and len(current) == 1:
        variants.append(("C12Lane", C12))
    else:
        results["C12Lane"] = f"unproven volume record {prior} -> {current}"
    for name, rows in variants:
        path = pair.with_name(name + ".logicx")
        shutil.copytree(pair, path)
        comparison = bytearray(data)
        comparison[at:at+48] = rows
        if name == "C12Lane":
            offset, = current
            comparison[offset:offset+52] = C12_VOLUME
        (path / DATA).write_bytes(comparison)
        expected = saved(pair)
        expected[TRACK][VOLUME] = [(tick, fraction, word) for _, fraction, tick, word, _ in
                                   struct.iter_unpack("<HHIII", rows)]
        if saved(path) != expected:
            raise ValueError(f"{name} changed unexpected automation")
        it.note(control_bytes=name, original=original.hex(), comparison=rows.hex())
        take = render(it, path, name)
        # C12 runs from 0 to 1 s. Compare the interior and the settled level separately.
        indices = (4, 20, 36, 44) if rows == C12 else (604, 700, 780, 799)
        results[name] = {i/40: round(take[i]/reference[i], 5) for i in indices}
        it.note(native_control=name, ratios=results[name])
    return results


def fade_controls(it, source, pair, reference):
    # Separate missing initial level, a special silence endpoint and a held
    # segment. Each control is a fresh copy and none earns acceptance credit.
    controls = [
        ("NoAnchor", pair, dict(field="automation_delete", tick=ORIGIN)),
        ("Finite", pair, dict(field="automation_change", tick=END, value=-6)),
        # Put the endpoint a full second inside the bounce to separate a held
        # segment from a renderer that excludes the event at the right locator.
        ("Inside", pair, dict(field="automation_set", points=[
            dict(tick=START, value=0), dict(tick=END - 1920, value="-inf")])),
        # Same slope as Inside, with a following event so the drop is no longer terminal.
        ("Bracketed", pair, dict(field="automation_add", tick=END - 1920, value="-inf")),
        ("Dense", source, dict(field="automation_fade", from_tick=START, to_tick=END,
                               from_value=0, to_value="-inf")),
    ]
    first, last = (START, 0, 90 << 24), (END, 0, 0)
    readings = {}
    for name, src, edit in controls:
        path, reply = monitored_edit(it, src, name, [dict(edit, channel="Inst 2", parameter="volume")])
        check_source(path)
        points = saved(path)[TRACK][VOLUME]
        if name in ("Dense", "Inside"):
            check_start_receipt(name, reply)
        if name == "Dense":
            valid = (len(points) == 92 and points[0] == (ORIGIN, 0, 90 << 24)
                     and points[1] == first and points[-1] == last
                     and all(word == (90-i) << 24 and
                             abs((tick-START)*65536 + fraction - i*(END-START)*65536/90) <= 1
                             for i, (tick, fraction, word) in enumerate(points[1:])))
        elif name in ("Inside", "Bracketed"):
            inside = [(ORIGIN, 0, 90 << 24), first, (END - 1920, 0, 0)]
            valid = points == (inside if name == "Inside" else inside + [last])
        else:
            expected = ([first, last] if name == "NoAnchor"
                        else [(ORIGIN, 0, 90 << 24), first, (END, 0, 64 << 24)])
            valid = points == expected
        if not valid:
            raise ValueError(f"{name} unexpected saved volume {points}")
        readings[name] = fade_reading(reference, render(it, path, name))
        it.note(control=name, reading=readings[name])
    return readings


def measure(it, passed):
    version = it.read_logic_version()
    it.note(version=version, locale=it.locale())
    if not version.startswith("13."):
        raise RuntimeError(f"Logic {version} is outside the measured Logic 13 offline editor path")
    before = saved(it.copy)
    if before[TRACK]:
        raise ValueError("expected empty instrument automation")
    first, rest = it.copy.parent / "first.mid", it.copy.parent / "rest.mid"
    pulse_file(first, 1)
    pulse_file(rest, 9)
    # Append the test tone after R11's EQ, compressor and ChromaVerb.
    # Inserting it at slot 2 sends the reference through those effects.
    source, _ = monitored_edit(it, it.copy, "Pulses", [
                       dict(field="plugin_insert", channel="Inst 2", value="Test Oscillator"),
                       dict(field="import_midi", region="#1", value=str(first)),
                       dict(field="import_midi", region="#1", value=str(rest), tick=42240)])
    check_source(source)
    if saved(source) != before:
        raise ValueError("MIDI setup changed automation")
    passed.append("20s-midi")

    def change(src, name, field, expected, **params):
        path, reply = monitored_edit(it, src, name, [dict(field=field, channel="Inst 2", parameter="volume", **params)])
        observed = saved(path)
        if observed != {**before, TRACK: {VOLUME: [(t, 0, v << 24) for t, v in expected]}}:
            raise ValueError(f"{name} {observed}")
        return path, reply

    points = [dict(tick=START, value=0), dict(tick=END, value="-inf")]
    expected = [(ORIGIN, 90), (START, 90), (END, 0)]
    pair, reply = change(source, "Pair", "automation_set", expected, points=points)
    check_start_receipt("Pair", reply)
    passed.append("two-points")
    read_pair(it, pair)
    passed.append("readback")
    modified, change_reply = change(pair, "Change", "automation_change", [(ORIGIN, 90), (START, 64), (END, 0)], tick=START, value=-6)
    passed.append("modify")
    deleted, delete_reply = change(modified, "Delete", "automation_delete", [(ORIGIN, 90), (START, 64)], tick=END)
    passed.append("delete")
    restored = deleted
    for label, reply, prior in [("UndoDelete", delete_reply, modified), ("UndoChange", change_reply, pair)]:
        # Snapshot refs expire across Logic saves. Resolve only the same track on the verified undo output.
        inverse, = reply["inverse_edits"]
        if not inverse["target_ref"].endswith(f"_{TRACK}"):
            raise ValueError(inverse)
        rows = it.call("project.offline_read", {"path": str(restored)})[0]["project"]["automation"]
        ref, = [r["target_ref"] for r in rows if r["source"] == "track" and r["track_object"] == TRACK]
        restored, _ = monitored_edit(it, restored, label, [dict(inverse, target_ref=ref)])
        if saved(restored) != saved(prior):
            raise ValueError(f"{label} did not restore prior automation")
    read_pair(it, restored)
    passed.append("restore")
    check_source(pair)
    reference, faded = render(it, source, "Reference"), render(it, pair, "Fade")
    reading = fade_reading(reference, faded)
    it.note(fade=reading)
    rewound = render(it, pair, "Rewind", rewind=True)
    comparison = fade_reading(reference, rewound)
    it.note(rewound=comparison)
    passed.append("stopped-read-mode")
    sustained = min(reference) >= 32 and max(reference) <= 1.2 * min(reference)
    if sustained and all(.94 <= b/a <= 1.06 for take in (faded, rewound)
                         for a, b in zip(reference[:600], take[:600])):
        passed.append("first-15s")
    if not sustained or not all(envelope(reference, take) for take in (faded, rewound)):
        cause = "fade mismatch" if sustained else "reference outside sustained level range"
        controls, native = {}, {}
        if sustained:
            try:
                controls = fade_controls(it, source, pair, reference)
                native = native_controls(it, source, pair, reference)
            except Exception as exc:
                raise RuntimeError(f"{cause}, original {reading}, after rewind {comparison}, control failed {failure(exc)}") from exc
        summary = {name: (r["early_ratio"], r["mid_ratio"], r["late_ratio"]) for name, r in controls.items()}
        raise ValueError(f"{cause}, native {native}, controls (early, 17.5s, 19.5s) {summary}, original {reading}, after rewind {comparison}")
    passed.append("continuous-fade")


if __name__ == "__main__":
    raise SystemExit(run("20s-midi two-points readback modify delete restore stopped-read-mode first-15s continuous-fade".split(), measure))
