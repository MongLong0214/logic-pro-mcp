#!/usr/bin/env python3
"""Compare the same 20 seconds of MIDI pulses with and without two saved volume points."""
import array
import hashlib
import math
import queue
import re
import subprocess
import struct
import wave
import time
from concurrent.futures import ThreadPoolExecutor

from probe_1723 import DATA, edit, failure, mixer_strips, only, opened, run, saved, seek, snapshot
from recipe_runner import logic_major, census_menus, label_matches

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
    anchor = lane["start_point"]
    if (row["channel"] != "Inst 2" or not row["target_ref"] or lane["unit"] != "dB"
            or (anchor["tick"], anchor.get("tick_fraction", 0), anchor["raw"], anchor["value"]) != (ORIGIN, 0, 90, 0)
            or lane["points"][0].get("interpolation") != "line"
            or lane["point_count"] != 2 or points != [(START, 0, 90, 0), (END, 0, 0, "-inf")]):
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


def envelope(reference, faded, raw, reading=None, *, continuous=False):
    """Check consecutive 25 ms windows against the saved fader steps."""
    levels = [(value / raw[0])**2 for value in raw]
    limit = 1.1 * max(a-b for a, b in zip(levels, levels[1:]))
    ratios = [b/a if a else None for a, b in zip(reference, faded)]
    if reading is not None:
        reading.update(ratios=ratios, max_drop=limit)

    def fail(i, reason):
        if reading is not None:
            start = max(0, i-2)
            reading["failure"] = f"{reason} at window {i}, ratios from {start}: {ratios[start:i+2]}"
        return False

    if len(reference) != 800 or len(faded) != 800:
        return fail(min(len(ratios), 800), f"expected 800 windows, got {len(reference)}/{len(faded)}")
    low = high = reference[0]
    drops = 0
    run = 1
    for i, ratio in enumerate(ratios):
        low, high = min(low, reference[i]), max(high, reference[i])
        if low < 32 or high > 1.2 * low:
            return fail(i, f"reference RMS range {low}..{high}")
        if i < 600:
            if not .94 <= ratio <= 1.06:
                return fail(i, "early level outside 0.94..1.06")
        elif i == 600:
            if not .85 <= ratio <= 1.06:
                return fail(i, "fade start outside 0.85..1.06")
        else:
            drop = ratios[i-1] - ratio
            step = 1 / reference[i]
            if drop < -step:
                return fail(i, f"rise of {-drop}")
            # Under two steps the fade is quieter than the file can tell apart.
            if continuous and drop <= 0 and ratio > 2 * step:
                return fail(i, "plateau or rise between two endpoints")
            if drop > limit:
                return fail(i, f"drop of {drop} exceeds {limit}")
            run = run + 1 if abs(drop) < step and ratio > 2 * step else 1
            if run > 3:
                return fail(i, "four equal windows")
            drops += drop >= step
    if not 0 <= ratios[-1] < .06:
        return fail(799, "end level outside [0, 0.06)")
    if drops < len(raw)-1:
        return fail(799, f"only {drops} decreases for {len(raw)-1} steps")
    return True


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
            started = time.monotonic()
            status, windows = it.ax.f["AXUIElementCopyAttributeValue"](app, "AXWindows", None)
            if status != 0 or windows is None:
                raise RuntimeError(f"unreadable Logic windows during edit (AX {status} after "
                                   f"{time.monotonic() - started:.1f} s)")
            windows = list(windows)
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
            if isinstance(error, queue.Empty) and it.server.poll() is None:
                # Capture the outstanding open/save before run() closes the server.
                try:
                    sample = subprocess.run(["/usr/bin/sample", str(it.server.pid), "1", "-mayDie",
                                             "-file", str(it.out / "offline-timeout.sample.txt")],
                                            timeout=5, capture_output=True)
                    it.note(timeout_edit=name, sample_exit=sample.returncode)
                except (OSError, subprocess.TimeoutExpired) as exc:
                    it.note(timeout_edit=name, sample_error=str(exc))
            raise RuntimeError(f"{failure(error)} last_windows={last_windows} saved_volume={volume}") from error
    if failures or not safe_samples(samples):
        raise RuntimeError(f"{name} unsafe or unreadable mutation samples {failures[:2] or 'no samples'}")
    return result


def check_start_receipt(name, reply):
    added = reply.get("added_points")
    if added != [dict(channel="Inst 2", parameter="volume", tick=ORIGIN, unit="dB", raw=90, value=0)]:
        raise ValueError(f"{name} unexpected start point receipt {added}")


def line_bytes(level, deleted=False):
    def row(tick, word, kind):
        return struct.pack("<HHIIB2xB", 80, 0, tick, word, 7, kind)
    anchor = row(ORIGIN, 90 << 24, 0)
    if deleted:
        return [anchor, row(START, level << 24, 0xa1)]
    return [anchor] + [row(tick, (level << 24) - (level << 24) * (tick-START) // (END-START),
                           0xa1 if tick in (START, END) else 0x40)
                       for tick in range(START, END+1, 15)]


def check_line(path, before, expected):
    observed = saved(path, event_bytes=True)
    if observed != {**before, TRACK: {VOLUME: expected}}:
        rows = observed.get(TRACK, {}).get(VOLUME, [])
        diff = next(((i, a.hex(), b.hex()) for i, (a, b) in enumerate(zip(rows, expected)) if a != b), None)
        raise ValueError(f"{path} saved events {len(rows)}/{len(expected)}, first difference {diff}, "
                         f"other folders changed={any(observed.get(k) != v for k, v in before.items() if k != TRACK)}")


def fade_copy(it, source, before):
    path, reply = monitored_edit(it, source, "Dense", [
        dict(field="automation_fade", channel="Inst 2", parameter="volume",
             from_tick=START, to_tick=END, from_value=0, to_value="-inf")])
    check_source(path)
    check_start_receipt("Dense", reply)
    check_line(path, before, line_bytes(90))
    return path


def bound_inverse(inverse, output, current):
    def ref(path):
        digest = hashlib.sha256((path / DATA).read_bytes()).hexdigest()
        return f"offline_{digest}_{TRACK}"

    if inverse["target_ref"] != ref(output):
        raise ValueError(f"inverse does not identify {output}: {inverse['target_ref']}")
    return inverse if current == output else dict(inverse, target_ref=ref(current))


def measure(it, passed):
    version = it.read_logic_version()
    it.note(version=version, locale=it.locale())
    if logic_major(version) != 13:
        raise RuntimeError(f"Logic {version} is outside the measured Logic 13 offline editor path")
    before = saved(it.copy, event_bytes=True)
    if before[TRACK]:
        raise ValueError("expected empty instrument automation")
    # The first project a freshly started Logic opens keeps its main thread for longer than an AX read
    # waits (S01-cto-884de, right after the change to German: no answer for 6 s, the whole edit). Take
    # that opening before the monitored edits.
    with opened(it, it.copy):
        pass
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
    if saved(source, event_bytes=True) != before:
        raise ValueError("MIDI setup changed automation")
    passed.append("20s-midi")

    def change(src, name, field, expected, **params):
        path, reply = monitored_edit(it, src, name, [dict(field=field, channel="Inst 2", parameter="volume", **params)])
        check_line(path, before, expected)
        return path, reply

    points = [dict(tick=START, value=0), dict(tick=END, value="-inf")]
    expected = line_bytes(90)
    pair, reply = change(source, "Pair", "automation_set", expected, points=points)
    check_start_receipt("Pair", reply)
    passed.append("two-points")
    read_pair(it, pair)
    passed.append("readback")
    modified, change_reply = change(pair, "Change", "automation_change", line_bytes(64), tick=START, value=-6)
    passed.append("modify")
    deleted, delete_reply = change(modified, "Delete", "automation_delete", line_bytes(64, deleted=True), tick=END)
    passed.append("delete")
    restored = deleted
    for label, reply, output, prior in [("UndoDelete", delete_reply, deleted, modified),
                                         ("UndoChange", change_reply, modified, pair)]:
        inverse, = reply["inverse_edits"]
        edit = bound_inverse(inverse, output, restored)
        restored, _ = monitored_edit(it, restored, label, [edit])
        if saved(restored, event_bytes=True) != saved(prior, event_bytes=True):
            raise ValueError(f"{label} did not restore prior automation")
    read_pair(it, restored)
    passed.append("restore")
    dense = fade_copy(it, source, before)
    reference = render(it, source, "Reference")
    score_bounces(it, dense, reference, "Dense", passed)
    score_pair(it, source, pair, passed, reference)


def score_pair(it, source, pair, passed, reference=None):
    check_source(pair)
    points = saved(pair, event_bytes=True)[TRACK][VOLUME]
    if points != line_bytes(90):
        raise ValueError("expected only the start anchor, two nodes and their generated values")
    if reference is None:
        reference = render(it, source, "Reference")
    score_bounces(it, pair, reference, "Pair", passed)


def score_bounces(it, path, reference, name, passed):
    raw = range(90, -1, -1)
    sustained = min(reference) >= 32 and max(reference) <= 1.2 * min(reference)
    faded = render(it, path, name)
    rewound = render(it, path, name + "Rewind", rewind=True)
    reading, comparison = fade_reading(reference, faded), fade_reading(reference, rewound)
    original_ok = envelope(reference, faded, raw, reading, continuous=True)
    rewind_ok = envelope(reference, rewound, raw, comparison, continuous=True)
    it.note(project=name, fade=reading, rewound=comparison)
    if name == "Dense":
        if not original_ok or not rewind_ok:
            raise ValueError(f"automation_fade {reading.get('failure')} rewind {comparison.get('failure')}")
        passed.append("automation-fade")
        return
    passed.append("stopped-read-mode")
    if sustained and all(.94 <= b/a <= 1.06 for take in (faded, rewound)
                         for a, b in zip(reference[:600], take[:600])):
        passed.append("first-15s")
    if not original_ok:
        raise ValueError(f"original {reading['failure']}")
    if not rewind_ok:
        raise ValueError(f"after rewind {comparison['failure']}")
    passed.append("continuous-fade")


if __name__ == "__main__":
    raise SystemExit(run("20s-midi two-points readback modify delete restore stopped-read-mode first-15s automation-fade continuous-fade".split(), measure))
