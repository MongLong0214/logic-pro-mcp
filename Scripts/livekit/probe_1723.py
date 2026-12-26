#!/usr/bin/env python3
"""Measure saved Gain words against Controls and verify two independent trims."""
import argparse
import json
import re
import shutil
import signal
import struct
import subprocess
import time
import traceback
import unicodedata
from contextlib import contextmanager
from pathlib import Path

from recipe_runner import FIXTURE, Live, label_matches

DATA = "Alternatives/000/ProjectData"


def saved(path):
    """Track folder object -> (type, parameter) -> (tick, fraction, unrounded word)."""
    data = (path / DATA).read_bytes()
    pos, seq, folders, sequences = 24, None, set(), {}
    while pos < len(data):
        end = pos + 36 + struct.unpack_from("<I", data, pos + 28)[0]
        if end > len(data):
            raise ValueError("short ProjectData")
        tag, payload = data[pos:pos + 4], data[pos + 36:end]
        if tag == b"qeSM":
            seq = struct.unpack_from("<H", data, pos + 10)[0], payload
        elif tag == b"qSvE" and seq:
            slot, header = seq
            seq = None
            root = header[18:].startswith(b"Track Automation Root Folder\0")
            lanes, reference = {}, False
            for i in range(0, len(payload) - 15, 16):
                kind, fraction, tick, value, number = struct.unpack_from("<HHIIB", payload, i)
                if tick >> 31:
                    if reference and payload[i + 7] == 0x88:
                        folders.add(kind + (fraction << 16))
                    continue
                if kind == 0xf1:
                    break
                reference = root and kind == 0x20
                if 0x50 <= kind & 255 <= 0x5f:
                    lanes.setdefault((kind, number), []).append((tick, fraction, value))
            if len(header) >= 18:
                n = struct.unpack_from("<H", header, 16)[0]
                offset = 222 + n + n % 2
                if offset + 4 <= len(header) and not root:
                    sequences[slot] = struct.unpack_from("<I", header, offset)[0], lanes
        pos = end
    if not folders or not folders <= sequences.keys():
        raise ValueError("missing automation folders")
    result = dict(sequences[s] for s in folders)
    if len(result) != len(folders):
        raise ValueError("ambiguous track objects")
    return result


def edit(it, source, name, edits):
    target = it.copy.parent / (name + ".logicx")
    it.pinned_document = str(target)
    reply, refused = it.call("project.offline_edit", dict(source=str(source), destination=str(target),
                                                         confirmed=True, edits=edits))
    if refused or reply.get("state") != "A" or [r["round"] for r in reply["rounds"]] != [1, 2]:
        raise RuntimeError(f"{name} {reply.get('error')} {reply.get('hint')}")
    it.note(file=name, saved={str(obj): {str(k): v for k, v in lanes.items()}
                              for obj, lanes in saved(target).items() if lanes})
    return target, reply


def close_pinned(it, path):
    if (it.pinned_document != str(path) or it.osa("get path of every document") != str(path)
            or it.osa("get count of documents") != "1"):
        raise RuntimeError("refusing close without the sole pinned copy")
    it.osa(f'close (every document whose path is {json.dumps(str(path), ensure_ascii=False)}) saving no')
    if it.osa("get count of documents") != "0":
        raise RuntimeError("document remained open")


@contextmanager
def opened(it, path):
    it.pinned_document = str(path)
    subprocess.run(["open", "-b", "com.apple.logic10", str(path)], check=True, timeout=20)
    it.bring("com.apple.logic10")
    it.ready()
    try:
        if it.read_document_count() != 1 or it.read_playing() or it.read_recording():
            raise RuntimeError("expected a single stopped project")
        yield
    except Exception as exc:
        it.note(error=failure(exc), traceback=traceback.format_exc())
        try:
            seen = snapshot(it, windows(it))
            it.note(failed_windows=seen)
        except Exception as diagnostic:
            seen = failure(diagnostic)
        raise RuntimeError(f"{failure(exc)} windows={seen}") from exc
    finally:
        it.window()
        close_pinned(it, path)
        it.pinned_document = it.held = None


def run(points, measure):
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    passed, reason = [], ""
    points = [*points, "cleanup"]

    def timeout(*_):
        raise TimeoutError("probe timed out")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(450)
    try:
        out.mkdir(parents=True)
        it = Live(args.binary, out, False)
        work = out / "copies"
        it.copy = work / "Source.logicx"
        try:
            if not it.read_logic_running() or it.osa("get count of documents") != "0":
                raise RuntimeError("requires Logic running without documents")
            shutil.copytree(FIXTURE, it.copy)
            it.start()
            measure(it, passed)
        finally:
            signal.alarm(100)
            try:
                if it.server:
                    it.server.stdin.close()
                    it.server.wait(15)
            finally:
                it.record.close()
                if work.exists():
                    if it.osa("get count of documents") != "0":
                        if not it.pinned_document or Path(it.pinned_document).parent != work:
                            raise RuntimeError("cannot establish copy ownership")
                        close_pinned(it, Path(it.pinned_document))
                    shutil.rmtree(work)
                    passed.append("cleanup")
    except Exception as exc:
        reason = failure(exc)
    finally:
        signal.alarm(0)
    for point in points:
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


def seek(it, bar, beat=2):
    it.window()
    it.call("transport.goto_position", {"position": f"{bar}.{beat}.1.1"})  # AX below proves the position
    time.sleep(.5)
    group, = [e for e, _ in it.ax.walk(it.window(), 8) if it.get(e, "AXRole") == "AXGroup"
              and it.L.matches(it.get(e, "AXDescription"), "playheadPositionGroupLabel")]
    for key, wanted in [("barSliderLabel", bar), ("beatSliderLabel", beat)]:
        value, = [it.get(e, "AXValue") for e, _ in it.ax.walk(group, 8) if it.get(e, "AXRole") == "AXSlider"
                  and it.L.matches(it.get(e, "AXDescription"), key)]
        if value != wanted:
            raise RuntimeError(f"{key} {value} expected {wanted}")


def failure(exc):
    frames = traceback.extract_tb(exc.__traceback__)
    where = " > ".join(f"{Path(f.filename).name}:{f.lineno}" for f in frames[-3:])
    return f"{where} {type(exc).__name__} {' '.join(str(exc).split())}"


def only(matches, label, seen):
    if len(matches) != 1:
        raise RuntimeError(f"{label}: {len(matches)} matches, saw {seen}")
    return matches[0]


def norm(text):
    return unicodedata.normalize("NFC", str(text or "")).strip()


def gain_opener(slots, track):
    # R11 already has Gain on Audio 2. AX child order can be reversed.
    expected = ["Gain", "Compressor", ("Channel EQ", "Gain")[track]]
    ordered = sorted(slots, key=lambda slot: slot[0])
    if len({y for y, _, _ in ordered}) != 3 or [name for _, name, _ in ordered] != expected:
        raise RuntimeError(f"Audio {track + 1} inserts: {[(y, n) for y, n, _ in ordered]}")
    return ordered[0][2]


def windows(it):
    items = it.get(it.app(), "AXWindows")
    if not items:
        raise RuntimeError("no readable AXWindows")
    return list(items)


def snapshot(it, items):
    return [[it.get(w, k) for k in ("AXTitle", "AXSubrole", "AXDocument", "AXModal")] for w in items]


def mixer_strips(it, window):
    roots = it.ax.children(window)
    pane = only([e for e in roots if it.get(e, "AXRole") == "AXGroup"
                 and label_matches(it.get(e, "AXDescription") or "", it.labels["mixerNamedElement"])],
                "Mixer pane", [it.get(e, "AXDescription") for e in roots])
    areas = it.ax.children(pane)
    area = only([e for e in areas if it.get(e, "AXRole") == "AXLayoutArea"],
                "Mixer layout", [it.get(e, "AXRole") for e in areas])
    return [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]


def retry_gain(it, before):
    return (before == [it.window()] and not it.overlays()
            and all(it.get(it.pane(k), "AXValue") == 0 for k in ("play", "record"))
            and windows(it) == before)


def gain_button(it, name, track):
    strips = mixer_strips(it, it.window())
    labels = [[it.get(e, "AXDescription"), it.strip(e)["name"]] for e in strips]
    it.note(target=name, strips=labels)
    strip = only([e for e, (desc, field) in zip(strips, labels) if norm(field or desc) == name],
                 f"strip {name}", labels)
    slots, groups = [], []
    for group in it.ax.children(strip):
        if it.get(group, "AXRole") != "AXGroup":
            continue
        children = it.ax.children(group)
        label = norm(it.get(group, "AXDescription"))
        frame = it.ax.frame(group)
        descriptions = [it.get(e, "AXDescription") for e in children]
        groups.append([label, frame, descriptions, [it.get(e, "AXEnabled") for e in children]])
        buttons = [e for e in children if it.L.matches(it.get(e, "AXDescription"), "pluginSlotOpenControl")]
        if buttons:
            if not frame:
                raise RuntimeError(f"missing insert frame {label} {descriptions}")
            slots.append((frame[1], label, only(buttons, f"{label} opener", descriptions)))
    it.note(strip=name, groups=groups, strip_enabled=it.get(strip, "AXEnabled"),
            switches=[[it.get(e, k) for k in ("AXDescription", "AXValue", "AXEnabled")]
                      for e in it.ax.children(strip) if it.get(e, "AXRole") == "AXCheckBox"])
    return gain_opener(slots, track)


def ready_gain(it, name, track, limit=50):
    # The Tracks window can be ready while a channel strip is still loading.
    start = time.monotonic()
    while True:
        button = gain_button(it, name, track)
        role, enabled = (it.get(button, key) for key in ("AXRole", "AXEnabled"))
        elapsed = time.monotonic() - start
        it.note(gain_wait=elapsed, role=role, enabled=enabled)
        if role == "AXButton" and enabled == 1:
            return button
        if role != "AXButton" or elapsed >= limit:
            raise RuntimeError(f"Gain opener disabled or unreadable after {elapsed:.1f}s: {role} enabled={enabled}")
        time.sleep(1)


def select_gain_track(it, track, name):
    if it.read_tracks_selected() != [track]:
        it.call("tracks.select", {"index": track})
    selected = it.settle("tracks_selected", lambda rows: rows == [track])
    headers = list(map(norm, it.read_tracks()))
    if selected != [track] or headers.count(name) != 1 or headers[track] != name:
        raise RuntimeError(f"Gain selection {selected}, headers {headers}, expected {track} {name}")


def open_gain(it, track, bar):
    if not it.read_mixer_visible():
        it.call("navigate.toggle_view", dict(view="mixer", visible=True))
        if not it.settle("mixer_visible", bool):
            raise RuntimeError("Mixer did not appear")
    tracks = it.read_tracks()
    it.note(headers=tracks, windows=snapshot(it, windows(it)))
    name = norm(tracks[track])
    if not name or sum(norm(t) == name for t in tracks) != 1:
        raise RuntimeError(f"uncertain header {track}: {tracks}")
    def readiness(stage):
        header = it.headers()[track]
        it.note(stage=stage, selected=it.read_tracks_selected(),
                header=[[it.get(e, k) for k in ("AXRole", "AXDescription", "AXEnabled", "AXValue")]
                        for e in it.ax.children(header)],
                mixer=it.get(it.pane("mixer"), "AXValue"),
                strips_enabled=[[it.get(s, "AXDescription"), it.get(s, "AXEnabled")]
                                for s in mixer_strips(it, it.window())])

    readiness("before selection")
    select_gain_track(it, track, name)
    readiness("after selection")
    # Visit the saved lane before opening Controls, as in the working calibration capture.
    seek(it, bar)
    readiness("after seek")
    before = windows(it)
    for attempt in (1, 2):
        button = ready_gain(it, name, track)
        if attempt == 2:
            if not retry_gain(it, before):
                raise RuntimeError(f"unsafe Gain retry {snapshot(it, windows(it))}")
            it.note(focus_gain=it.ax.set(button, "AXFocused", True))
            time.sleep(.25)
        attributes = {key: it.get(button, key) for key in
                      ("AXRole", "AXDescription", "AXHelp", "AXEnabled", "AXFocused", "AXValue")}
        it.note(attempt=attempt, opener=attributes, frame=it.ax.frame(button),
                frontmost=it.get(it.app(), "AXFrontmost"), before=snapshot(it, windows(it)))
        it.window()
        if (it.read_tracks_selected() != [track] or windows(it) != before
                or attributes["AXEnabled"] != 1 or attributes["AXRole"] != "AXButton"):
            raise RuntimeError(f"Gain opener changed or disabled {attributes}")
        status = it.ax.perform(button, "AXPress")
        it.note(open_gain=status, focused=it.get(button, "AXFocused"))
        deadline = time.monotonic() + 6
        while True:
            current = windows(it)
            new = [w for w in current if w not in before]
            if ((new and all(norm(it.get(w, "AXTitle")) for w in new))
                    or time.monotonic() >= deadline):
                break
            time.sleep(.2)
        seen = snapshot(it, current)
        it.note(after_open=seen, opener_focused=it.get(button, "AXFocused"))
        if new or current != before or attempt == 2:
            break
    if any(it.get(w, "AXDocument") or it.get(w, "AXModal") for w in new):
        raise RuntimeError(f"unexpected project or modal window {seen}")
    editor = only(new, "Gain editor", seen)
    title = norm(it.get(editor, "AXTitle"))
    if title != name and not (name in title and "Gain" in title):
        raise RuntimeError(f"unexpected editor for {name}: {seen}")
    return name, editor


def gain_values(it, track, bars):
    name, editor = open_gain(it, track, bars[0])

    def elements(role):
        return [e for e, _ in it.ax.walk(editor, 14) if it.get(e, "AXRole") == role]

    def controls():
        return [[it.get(e, k) for k in ("AXRole", "AXTitle", "AXDescription", "AXValue", "AXValueDescription")]
                for e, _ in it.ax.walk(editor, 14) if it.get(e, "AXRole") in
                ("AXMenuButton", "AXPopUpButton", "AXButton", "AXMenuItem", "AXStaticText", "AXSlider")]

    try:
        deadline = time.monotonic() + 4
        while not elements("AXTable"):
            switches = [e for e, _ in it.ax.walk(editor, 8)
                        if it.L.matches(it.get(e, "AXDescription"), "pluginWindowViewSwitcher")]
            if switches or time.monotonic() >= deadline:
                switch = only(switches, "View switcher", controls())
                status = it.ax.perform(switch, "AXShowMenu")
                time.sleep(.5)
                items = elements("AXMenuItem")
                titles = [it.get(e, "AXTitle") for e in items]
                it.note(show_menu=status, items=titles)
                item = only([e for e in items if it.L.matches(it.get(e, "AXTitle"), "pluginWindowControlsViewMenuItem")],
                            "Controls menu item", titles)
                it.note(controls_press=it.ax.perform(item, "AXPress"))
                time.sleep(1)
                break
            time.sleep(.2)
        it.note(editor=snapshot(it, [editor]), controls=controls())
        values = []
        # Prime from a different point. A freshly opened editor can show the static value.
        seek(it, bars[0] + 1)
        for bar in bars:
            seek(it, bar)
            rows = [[e for e, _ in it.ax.walk(row, 6)] for row in elements("AXRow")]
            labels = [[norm(it.get(e, "AXValue")).rstrip(":") for e in r
                       if it.get(e, "AXRole") == "AXStaticText"] for r in rows]
            row = only([r for r, names in zip(rows, labels) if "Gain" in names], "Gain row", labels)
            displays = [it.get(e, "AXValueDescription") for e in row if it.get(e, "AXRole") == "AXSlider"]
            display = only(sorted(set(filter(None, displays))), "Gain dB display", displays)
            it.note(track=name, bar=bar, gain=display, sliders=[
                [it.get(e, k) for k in ("AXMinValue", "AXValue", "AXMaxValue")]
                for e in row if it.get(e, "AXRole") == "AXSlider"])
            match = re.fullmatch(r"([+-]?\d+(?:[.,]\d+)?)\s*dB", display)
            if not match:
                raise ValueError(display)
            values.append(round(10 * float(match[1].replace(",", "."))))
        return values
    except Exception as exc:
        try:
            observed = controls()
        except Exception as diagnostic:
            observed = [failure(diagnostic)]
        it.note(editor_error=failure(exc), traceback=traceback.format_exc(), controls=observed)
        raise RuntimeError(f"{failure(exc)} editor={observed[:16]}") from exc
    finally:
        close = it.get(editor, "AXCloseButton")
        if close is not None:
            it.ax.perform(close, "AXPress")
        time.sleep(.5)


def stable(lane, samples, readings):
    expected = [(38400 + b * 3840, 0, min(2**31 - 1, int(v * 2**31))) for b, v in enumerate(samples, 1)]
    return (lane == expected and len(readings) == 2 * len(samples) and readings[:len(samples)] == readings[len(samples):]
            and all(a < b for a, b in zip(readings, readings[1:len(samples)])))


def verify_lane(lane, words, controls, expected):
    if ((lane["plugin"], lane["slot"], lane["parameter_number"], lane["parameter"], lane["unit"])
            != ("Gain", 1, 4, "Gain", "dB") or controls != expected
            or not len(controls) == len(words) == lane["point_count"] == len(lane["points"])):
        raise ValueError(f"Gain lane {lane} AX tenths {controls} expected {expected}")
    for point, (tick, fraction, raw), db in zip(lane["points"], words, controls):
        if ((point["tick"], point.get("tick_fraction", 0)) != (tick, fraction)
                or point["bar"] != 1 + (tick - 38400) / 3840
                or abs(point["raw"] - raw / 2**31) > .0000005 or point["value"] != db / 10):
            raise ValueError(f"offline_read {point} vs saved {tick, fraction, raw} AX {db/10} dB")


def measure(it, passed):
    channels = ["Audio 1", "Audio 2"]
    markers = it.call("project.offline_read", {"path": str(it.copy)})[0]["project"]["markers"]
    start = 2 + (max(m["tick"] for m in markers) - 38400) // 3840
    bars = list(range(start - 1, start + 7))
    ticks = [38400 + (b - 1) * 3840 for b in bars]
    inserts = [dict(field="plugin_insert", channel=c, slot=i, value=p)
               for c in channels for i, p in enumerate(("Gain", "Compressor"), 1)]
    sections = [dict(field="marker_create", tick=t, value=n)
                for t, n in zip(ticks[1::2], ("Chorus", "Bridge", "Chorus", "End"))]
    source, _ = edit(it, it.copy, "Guitars", inserts + sections)
    samples = [0, .125, .25, .375, .5, .625, .75, .78125, .8125, .875, .9375, 1]
    sample_bars = list(range(2, 2 + len(samples)))
    probe, _ = edit(it, source, "Scale", [dict(field="automation_set", channel=channels[0], slot=1,
                     parameter="Gain", unit="raw", points=[dict(bar=b, value=v) for b, v in zip(sample_bars, samples)])])
    gain = (0x51, 4)
    folders = saved(probe)
    if [obj for obj, lanes in folders.items() if gain in lanes] != [88]:
        raise ValueError(f"expected only Audio 1 Gain: {folders}")
    lane = folders[88][gain]
    with opened(it, probe):
        readings = gain_values(it, 0, sample_bars + sample_bars)
    it.note(raw=samples, tenths=readings)
    if not stable(lane, samples, readings):
        raise ValueError(f"unstable Gain readings {readings}")
    passed.append("curve")
    # Seed from measured raw words, even when the binary still lacks a dB scale.
    indexes = [[5, 6, 7, 8, 9, 7, 8, 6], [9, 8, 6, 7, 5, 6, 7, 8]]
    levels = [[readings[j] for j in order] for order in indexes]
    edits = []
    for channel, order in zip(channels, indexes):
        edits.append(dict(field="automation_set", channel=channel, parameter="Gain", slot=1, unit="raw",
                          points=[dict(tick=t, value=samples[j]) for t, j in zip(ticks, order)]))
        edits.append(dict(field="automation_set", channel=channel, parameter="Threshold", slot=2,
                          points=[dict(tick=t, value=-20) for t in ticks]))
    base, _ = edit(it, source, "Lanes", edits)
    objects = [88, 92]
    old = saved(base)
    for obj, order in zip(objects, indexes):
        if (0x52, 0) not in old[obj] or old[obj][gain] != [(t, 0, lane[j][2]) for t, j in zip(ticks, order)]:
            raise ValueError(f"unexpected seed {old[obj]}")

    def verify(path, expected):
        rows = it.call("project.offline_read", {"path": str(path)})[0]["project"]["automation"]
        data, refs = saved(path), []
        with opened(it, path):
            for i, obj in enumerate(objects):
                row, = [r for r in rows if r["source"] == "track" and r["track_object"] == obj]
                ref = row["target_ref"]
                if row["channel"] != channels[i] or int(ref.rsplit("_", 1)[1]) != obj:
                    raise ValueError(row)
                refs.append(ref)
                report, = [v for v in row["lanes"] if v.get("slot") == 1 and v.get("parameter_number") == 4]
                verify_lane(report, data[obj][gain], gain_values(it, i, bars), expected[i])
        return refs

    refs = verify(base, levels)
    passed.append("two-tracks-two-inserts")
    for mode in ("whole", "Chorus"):
        path, reply = edit(it, base, mode, [dict(field="automation_trim", target_ref=ref, parameter="Gain",
                             slot=1, by=-5, **({"marker": mode} if mode == "Chorus" else {})) for ref in refs])
        changed = saved(path)
        mask = [mode == "whole" or j in (1, 2, 5, 6) for j in range(len(bars))]
        verify(path, [[db - 50 * active for db, active in zip(track, mask)] for track in levels])
        for obj in objects:
            actual = changed[obj][gain]
            if len(actual) != len(ticks) or any(a[:2] != b[:2] or (a != b) != active
                                                for a, b, active in zip(actual, old[obj][gain], mask)):
                raise ValueError(f"{mode} {obj} {actual}")
            changed[obj][gain] = old[obj][gain]
        if changed != old:
            raise ValueError("unrelated automation changed")
        passed.append(mode)
        restored, _ = edit(it, path, mode + "-inverse", reply["inverse_edits"])
        if saved(restored) != old:
            raise ValueError("inverse changed raw points")
        verify(restored, levels)
        passed.append(mode + "-inverse")


if __name__ == "__main__":
    raise SystemExit(run("curve two-tracks-two-inserts whole whole-inverse Chorus Chorus-inverse".split(), measure))
