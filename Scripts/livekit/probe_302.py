#!/usr/bin/env python3
"""Run once per Desktop locale under the Logic lock, with no documents open."""
import argparse
from datetime import datetime, timezone
import base64
import hashlib
import traceback
from collections import Counter
from contextlib import contextmanager
import json
import re
import queue
from pathlib import Path
import shutil
import signal
import struct
import subprocess
import tempfile
import time

from recipe_runner import FIXTURE, Live


def control_notes(path):
    """Resize just the fixture's four-note event record, on the closed copy."""
    data = bytearray(path.read_bytes())
    offset, hits, placements, headers = 24, [], [], []
    while offset + 36 <= len(data):
        size, = struct.unpack_from("<I", data, offset + 28)
        if data[offset:offset+4] == b"qSvE" and size == 144 and data[offset+36] == 0x90:
            hits.append(offset)
        payload = offset + 36
        if data[offset:offset+4] == b"qeSM" and data[offset+10:offset+12] == b"$\0":
            headers.append(payload)
        if (data[offset:offset+4] == b"qSvE" and size == 96 and data[payload] == 32
                and data[payload+32:payload+36] == b"$\0\0\0"):
            placements.append(payload)
        offset += 36 + size
    if offset != len(data) or len(hits) != 1:
        raise RuntimeError("unrecognized fixture")
    header, = headers
    placement, = placements
    if data[header+16:header+18] != b"\x0b\0" or data[hits[0]+10:hits[0]+12] != b"$\0":
        raise RuntimeError("unrecognized placement")
    data[header+18:header+29] = b"Lane302Test"
    struct.pack_into("<I", data, placement + 4, 34560 + 7680)
    struct.pack_into("<I", data, header + 30 + 224, 7680)
    start = hits[0] + 36
    source = data[start:start+128]
    if [source[i+12] for i in range(0, 128, 32)] != [60, 62, 64, 65] or data[start+128] != 0xf1:
        raise RuntimeError("different fixture notes")
    events = bytearray()
    for i in range(500):
        line = source[:32]
        if line[11] != 100 or line[23] != 0x89:
            raise RuntimeError("different fixture note layout")
        # Coincident pairs, with overlap at the next onset of the same pitch.
        tick, pitch, length = i * 6, 48 + i % 24, 300
        struct.pack_into("<I", line, 4, 38400 + tick)
        struct.pack_into("<I", line, 28, length)
        line[12] = pitch
        events.extend(line * 2)
    data[start:start+128] = events
    struct.pack_into("<I", data, start-8, len(events) + 16)
    struct.pack_into("<I", data, 16, len(data) - 24)
    path.write_bytes(data)
    # Read the serialized control back separately. Do not take the expected
    # multiset from any MCP response or from the note generation loop.
    saved = path.read_bytes()
    payload_size, = struct.unpack_from("<I", saved, start - 8)
    if payload_size != 32016 or saved[start + 32000] != 0xf1:
        raise RuntimeError("invalid control record")
    expected = Counter()
    for at in range(start, start + payload_size - 16, 32):
        tick, = struct.unpack_from("<I", saved, at + 4)
        duration, = struct.unpack_from("<I", saved, at + 28)
        expected[tick - 38400, duration, saved[at+12], saved[at+11], 1 + (saved[at] & 15)] += 1
    if len(expected) != 500 or set(expected.values()) != {2}:
        raise RuntimeError("duplicate occurrence control failed")
    return expected


def lane_links(it, win, region):
    # Follow both paths independently. AXParent failure and a different
    # parent both looked like an empty lane list in the first capture.
    lane = it.get(region, "AXParent")
    if lane is None:
        return {"parent_link": "no_lane"}
    status, parent = it.ax.f["AXUIElementCopyAttributeValue"](lane, "AXParent", None)
    root = it.content_area(win)
    lanes = it.get(root, "AXChildren") if root is not None else None
    forward = [i for i, node in enumerate(lanes or []) if node == lane]
    items = [i for i, node in enumerate(lanes or []) if region in (it.get(node, "AXChildren") or [])]
    headers = it.headers(win)
    header = headers[forward[0]] if len(forward) == 1 and forward[0] < len(headers) else None
    return dict(parent_status=status,
                parent_link="unread" if status or parent is None or root is None else
                            "same" if parent == root else "different",
                parent_role=it.get(parent, "AXRole") if parent is not None else None,
                forward_indices=forward if lanes is not None else None,
                item_indices=items if lanes is not None else None,
                root_window=root is not None and it.get(root, "AXWindow") == win,
                header_selected=it.get(header, "AXSelected") if header is not None else None)


def owner_reading(it, win, region):
    lane = it.get(region, "AXParent")
    if lane is None:
        return {"parent": None}
    content = it.get(lane, "AXParent")
    members = it.get(lane, "AXSelectedChildren")
    children = it.get(lane, "AXChildren")
    lanes = it.get(content, "AXChildren") if content is not None else None
    return dict(parent=it.get(lane, "AXDescription"), role=it.get(lane, "AXRole"),
                selected_count=None if members is None else len(members),
                sole_member=None if members is None else list(members) == [region],
                ordinals=None if children is None else [i for i, child in enumerate(children) if child == region],
                lane_indices=None if lanes is None else [i for i, child in enumerate(lanes) if child == lane],
                same_window=content is not None and it.get(content, "AXWindow") == win)


def window_reading(it):
    win = it.window()
    reading = {"window": it.get(win, "AXTitle"), "tables": [], "event_controls": [], "regions": []}
    matches = []
    reading["rail"] = [it.get(h, "AXDescription") for h in it.headers()]
    reading["lanes"] = []
    reading["scrollbars"] = []
    stack = [(win, 0, False)]
    while stack:
        node, depth, pane = stack.pop()
        role = it.get(node, "AXRole")
        desc = it.get(node, "AXDescription")
        event = bool(desc and it.L.matches(desc, "eventListTab"))
        pane = pane or (role == "AXGroup" and event)
        if role == "AXLayoutArea":
            reading["lanes"].append([desc, [it.get(c, "AXDescription") for c in it.ax.children(node)
                                             if it.get(c, "AXRole") == "AXLayoutItem"]])
        if role == "AXScrollBar":
            reading["scrollbars"].append([it.get(node, "AXOrientation"), it.get(node, "AXEnabled"),
                                          it.get(node, "AXValue")])
        if role in ("AXTable", "AXOutline"):
            rows = it.get(node, "AXRows")
            visible = it.get(node, "AXVisibleRows")
            headers = [it.get(c, "AXTitle") or it.get(c, "AXDescription")
                       for c in it.ax.children(it.get(node, "AXHeader"))] if it.get(node, "AXHeader") else []
            samples = []
            for row in list(visible or [])[:3]:
                samples.append([[str(it.get(field, "AXDescription") or it.get(field, "AXValueDescription")
                                     or it.get(field, "AXValue")) for field in it.ax.children(cell)]
                                for cell in it.ax.children(row)])
            reading["tables"].append(dict(role=role, depth=depth, event=pane, headers=headers, sample=samples,
                                           rows=None if rows is None else len(rows), visible=len(visible or [])))
            if role == "AXTable" and pane and rows is not None:
                matches.append((node, len(rows)))
            continue
        if event or (pane and role in ("AXStaticText", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXTextField")):
            reading["event_controls"].append([role, desc, it.get(node, "AXTitle"), str(it.get(node, "AXValue"))])
        if depth < 32 and role not in ("AXRow", "AXCell", "AXMenu"):
            stack.extend((child, depth + 1, pane) for child in it.ax.children(node))
    regions = list(it.regions())
    reading["regions"] = [(it.get(r, "AXDescription"), bool(it.get(r, "AXSelected")), it.get(r, "AXHelp"))
                          for r in regions]
    reading["owners"] = []
    for region, (_, selected, _) in zip(regions, reading["regions"]):
        if selected:
            reading["owners"].append({**owner_reading(it, win, region), **lane_links(it, win, region)})
    with (it.copy.parent / "window.jsonl").open("a") as log:
        print(json.dumps(reading, ensure_ascii=False, default=str), file=log)
    return matches, reading


def summary(reading):
    counts = [(t["rows"], t["visible"], t["depth"], t["event"]) for t in reading["tables"]]
    selected = [n for n, on, _ in reading["regions"] if on]
    headers = [t["headers"] for t in reading["tables"] if t["event"]]
    return f"tables(total,visible,depth,event)={counts} selected={selected} owners={reading['owners']} headers={headers} rail={reading['rail']}"


def event_table(it, count):
    deadline = time.monotonic() + 6
    while True:
        tables, reading = window_reading(it)
        matches = [node for node, size in tables if size == count]
        if len(matches) == 1:
            return matches[0]
        if time.monotonic() >= deadline:
            raise RuntimeError(f"expected {count} Event rows, {summary(reading)}")
        time.sleep(.25)


def digest(notes, origin):
    lines = sorted(",".join(map(str, note)) for note in notes.elements())
    data = (f"960|{origin}|" + ";".join(lines)).encode()
    return base64.b64encode(hashlib.sha256(data).digest()).decode()


def agrees(answer, expected, origin):
    if (answer.get("canonical_notes_complete") is True and answer.get("event_list_owner_proven") is True
            and answer.get("region_ref") and answer.get("notes")):
        fields = ("start_ticks", "duration_ticks", "pitch", "velocity", "channel")
        rows = [tuple(row[k] for k in fields) for row in answer["notes"]]
        # Both fixtures are chronological and identical occurrences are adjacent.
        return (answer.get("ppq") == 960 and answer.get("origin_ticks_from_bar_one") == origin
                and rows == list(expected.elements()))
    return False


def candidate_agrees(answer, expected, origin):
    return (answer.get("canonical_notes_complete") is False and "notes" not in answer
            and answer.get("qualification_sha256") == digest(expected, origin))


def proven(it, answer, expected, origin):
    if getattr(it, "qualifying", False) is not True:
        return agrees(answer, expected, origin)
    host = (answer.get("logic_version"), answer.get("logic_build"), answer.get("logic_ui_locale"))
    if (not candidate_agrees(answer, expected, origin) or not answer.get("region_ref")
            or answer.get("event_list_owner_proven") is not True or not all(host)
            or host != getattr(it, "candidate_host", host)):
        return False
    it.candidate_host = host
    return True


def publish(host, proofs, dest):
    version, build, locale = host
    if locale not in ("en-US", "ko-KR"):
        raise ValueError("qualification requires English and Korean Desktop runs")
    receipt = dict(version=version, build=build, measurement="desktop-event-list")
    old = json.loads(dest.read_text()) if dest.exists() else {}
    runs = old.get("runs", {}) if all(old.get(k) == v for k, v in receipt.items()) else {}
    runs[locale] = dict(measuredAt=datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), proofs=sorted(proofs))
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=dest.parent, delete=False) as f:
        json.dump(dict(receipt, runs=runs), f)
    Path(f.name).replace(dest)
    print(dest, "measured", sorted(runs))


def compare_take(it, results, name, recording, other, before):
    ref = other.get("region_ref")
    seq = recording.get("sequence_ref")
    if not ref or not seq:
        raise RuntimeError(f"region binding={bool(ref)} sequence binding={bool(seq)} "
                           f"{recording.get('sequence_ref_unavailable')} {other.get('canonical_notes_unavailable')}")
    params = {"region_ref": ref, "sequence_ref": seq}
    def check(key, live, velocity, verdict):
        answer, refused = observed_call(it, "midi.read_region_events", params)
        expected = Counter([(0, 480, 83, velocity, 1), (960, 480, 86, 92, 1)])
        bound = not refused and answer.get("region_ref") == ref and raw_events(answer) == live
        if "qualification_sha256" in answer:
            results["candidate-" + key] = (bound and candidate_agrees(answer, expected, 0)
                                           and answer.get("qualification_comparison") == verdict,
                                           str(answer.get("qualification_comparison")))
        field = "qualification_comparison" if getattr(it, "qualifying", False) is True else "sequence_comparison"
        results[key] = (bound and proven(it, answer, expected, 0) and answer.get(field) == verdict,
                        f"{answer.get('canonical_notes_unavailable')} sequence_comparison={answer.get('sequence_comparison')}")
    if Counter((p, v, ch) for _, _, p, v, ch in before.elements()) != Counter([(83, 91, 1), (86, 92, 1)]):
        raise RuntimeError(f"unexpected live take {before}")
    with checking(it, results, "authored-match"):
        check("authored-match", before, 91, "match")
    # Manual UI edit outside MCP. Copy the raw slider encoding of 92 from the other row.
    table = event_table(it, 2)
    sliders = {}
    for row in it.get(table, "AXRows"):
        cells = it.ax.children(row)
        sliders[int(it.get(it.ax.children(cells[5])[0], "AXValue"))] = it.ax.children(cells[6])[0]
    value = it.get(sliders[86], "AXValue")
    if (value is None or it.get(sliders[83], "AXValue") == value
            or [it.get(r, "AXDescription") for r in it.regions() if it.get(r, "AXSelected")] != [name]
            or it.get(sliders[83], "AXValueDescription") != "91"
            or it.get(sliders[86], "AXValueDescription") != "92"):
        raise RuntimeError("velocity sliders unreadable")
    status = it.ax.set(sliders[83], "AXValue", value)
    time.sleep(.5)
    edited = live_events(it, 2)
    wanted = Counter((pos, length, pitch, 92, ch) for pos, length, pitch, _, ch in before.elements())
    if status != 0 or edited != wanted:
        raise RuntimeError(f"velocity write AX status={status}, observed={edited}")
    it.save_rail(force=True)
    select(it, name)
    if live_events(it, 2) != wanted:
        raise RuntimeError("velocity did not persist")
    check("manual-velocity-mismatch", edited, 92, "sequence_mismatch")


class ProbeDeadline(TimeoutError):
    """Only the whole-probe alarm stops independent checks."""


def location(exc):
    frames = traceback.extract_tb(exc.__traceback__)
    frame = next((f for f in reversed(frames) if f.filename == __file__), frames[-1])
    return f"{Path(frame.filename).name}:{frame.lineno} {type(exc).__name__} {exc}"


def diagnostic(it, exc):
    detail = location(exc)
    try:
        return detail + " " + summary(window_reading(it)[1])
    except ProbeDeadline:
        raise
    except Exception as secondary:
        return detail + f" window unavailable {secondary}"


@contextmanager
def checking(it, results, *points):
    try:
        yield
    except ProbeDeadline:
        raise
    except Exception as exc:
        problem = diagnostic(it, exc)
        for key in points:
            if results.get(key) is None:
                results[key] = (False, problem)


def list_tabs(it):
    # Avoid walking Event rows just to read the active tab.
    pending = [(it.window(), 0)]
    tabs = []
    while pending:
        node, depth = pending.pop()
        role = it.get(node, "AXRole")
        if role == "AXRadioButton" and not it.get(node, "AXTitle") and it.L.matches(
                it.get(node, "AXDescription"), "eventListTab"):
            tabs.append(node)
        if depth < 20 and role not in ("AXTable", "AXOutline", "AXRow", "AXCell", "AXMenu"):
            pending.extend((child, depth + 1) for child in it.ax.children(node))
    if len(tabs) != 1:
        return None, None
    siblings = it.ax.children(it.get(tabs[0], "AXParent"))
    active = [node for node in siblings if it.get(node, "AXRole") == "AXRadioButton" and it.get(node, "AXValue") == 1]
    return tabs[0], active[0] if len(active) == 1 else None


def selected_regions(it):
    selected = []
    for region in it.regions():
        flag = it.get(region, "AXSelected")
        if not isinstance(flag, bool):
            raise RuntimeError(f"unreadable Arrange AXSelected {flag!r}")
        if flag:
            selected.append(region)
    return selected


def paging_needed(it, table):
    rows = it.get(table, "AXRows")
    visible = it.get(table, "AXVisibleRows")
    return rows is not None and visible is not None and len(rows) == 1000 and 0 < len(visible) < len(rows)


def ordinary_read(answer):
    return answer.get("verified") is False and answer.get("sequence_comparison") != "match"


def exact_read(it, ref, expected):
    if not ref:
        return False, "missing control reference"
    answer, failed = observed_call(it, "midi.read_region_events", {"region_ref": ref})
    return (not failed and answer.get("region_ref") == ref and ordinary_read(answer)
            and proven(it, answer, expected, 7680),
            f"{answer.get('reason')} sequence_comparison={answer.get('sequence_comparison')} notes={len(answer.get('notes', []))}")


def view(it):
    win = it.window()
    table = event_table(it, 1000)
    selection = it.get(table, "AXSelectedRows")
    visible = it.get(table, "AXVisibleRows")
    focus = it.get(it.app(), "AXFocusedUIElement")
    if selection is None or not visible:
        raise RuntimeError("unreadable row selection, visible rows or focus")
    return (win, it.read_regions(), selected_regions(it), it.read_tracks_selected(),
            table, list(selection), list(visible), focus, list_tabs(it))


def focus_control_header(it, win, links):
    # Only the independently identified header is a setup target. A different
    # workspace is a contradiction, never an invitation to change selection.
    indices = links.get("forward_indices")
    if (links["parent_link"] != "unread" or not links["root_window"]
            or links["header_selected"] != 0 or not indices or len(indices) != 1
            or indices != links["item_indices"]):
        return False
    index = indices[0]
    headers = it.headers(win)
    names = it.read_tracks()
    if (len(headers) != len(names) or index >= len(names) or names[index] != "Lane302Owner"
            or names.count("Lane302Owner") != 1):
        return False
    rail = it.get(headers[index], "AXParent")
    if (rail is None or it.get(rail, "AXWindow") != win
            or not it.L.matches(it.get(rail, "AXDescription"), "trackHeadersDescription")
            or [h for h in it.ax.children(rail) if it.get(h, "AXRole") == "AXLayoutItem"] != headers
            or it.window() != win or it.headers(win) != headers):
        return False
    status = it.ax.set(rail, "AXSelectedChildren", [headers[index]])
    time.sleep(.5)
    selected = it.read_tracks_selected()
    it.note(control_header=index, status=status, selected=selected)
    return status == 0 and selected == [index]


def select(it, name):
    it.steps([{"regions": "none"}], {})
    region, = [r for r in it.regions() if it.get(r, "AXDescription") == name]
    it.ax.set(region, "AXSelected", True)
    time.sleep(.5)
    if selected_regions(it) != [region]:
        raise RuntimeError("region selection failed")
    if name == "Lane302Test":
        win = it.window()
        links = lane_links(it, win, region)
        it.note(control_region_selected=links)
        if focus_control_header(it, win, links):
            if it.window() != win:
                raise RuntimeError("window changed after control header selection")
            region, = [r for r in it.regions() if it.get(r, "AXDescription") == name]
            if not selected_regions(it) and it.get(region, "AXSelected") is False:
                it.ax.set(region, "AXSelected", True)
                time.sleep(.5)
            if selected_regions(it) != [region]:
                raise RuntimeError("control region changed after header selection")
            it.note(control_header_selected=lane_links(it, win, region))
    return it.get(region, "AXHelp") or ""


def live_events(it, count):
    table = event_table(it, count)
    all_rows = list(it.get(table, "AXRows"))
    original = it.get(table, "AXSelectedRows")
    if original is None:
        raise RuntimeError("unreadable selection")
    found = Counter()
    try:
        visible = list(it.get(table, "AXVisibleRows") or [])
        for index, row in enumerate(all_rows):
            if row not in visible:
                if it.ax.set(table, "AXSelectedRows", [row]) != 0:
                    raise RuntimeError(f"cannot expose row {index}")
                deadline = time.monotonic() + 2
                while True:
                    time.sleep(.08)
                    visible = list(it.get(table, "AXVisibleRows") or [])
                    if row in visible:
                        break
                    if time.monotonic() >= deadline:
                        raise RuntimeError(f"row {index} did not become visible")
            if it.get(row, "AXIndex") != index:
                raise RuntimeError("AX row drift")
            cells = it.ax.children(row)
            position, status, channel, number, value, length = [it.ax.children(c)[0] for c in cells[2:]]
            if it.get(status, "AXDescription") not in ("Note", "노트"):
                raise RuntimeError("non-note row")
            found[(it.get(position, "AXDescription").strip(), it.get(length, "AXDescription").strip(),
                   int(it.get(number, "AXValue")), int(it.get(value, "AXValueDescription")),
                   int(it.get(channel, "AXValue")))] += 1
    finally:
        if list(it.get(table, "AXRows") or []) == all_rows:
            it.ax.set(table, "AXSelectedRows", original)
    return found


def raw_events(answer):
    return Counter((r["Position"]["value_description"].strip(), r["Length/Info"]["value_description"].strip(),
                    r["Num"]["slider_value"], int(r["Val"]["value_description"]), r["Ch"]["slider_value"])
                   for r in answer.get("raw_rows", []))


def distinguish_owner(it):
    # An import can leave a second Studio Grand header even after relocation.
    # Give the control lane its own title before import on the disposable copy.
    original = it.read_tracks()
    control, = [r for r in it.regions() if it.get(r, "AXDescription") == "Lane302Test"]
    lane = it.get(control, "AXParent")
    title = it.get(lane, "AXDescription")
    headers = [it.get(h, "AXDescription") for h in it.headers()]
    if not title or headers.count(title) != 1 or len(headers) != len(original):
        raise RuntimeError(f"cannot identify control lane {title} in {headers}")
    index = headers.index(title)
    if index == 2 or not original[index] or "Lane302Owner" in original:
        raise RuntimeError(f"unexpected control lane {index} in {original}")
    expected = original.copy()
    expected[index] = "Lane302Owner"
    reply, refused = it.call("tracks.rename", {"index": index, "name": expected[index]})
    if refused or it.settle("tracks", lambda names: names == expected) != expected:
        raise RuntimeError(f"control track rename failed {reply} rail={it.read_tracks()}")
    it.save_rail(force=True)


def fit_empty_selection(it):
    # Zoom to Fit covers regions only. The project can still extend past them.
    slider = it.arrange_control("AXSlider", "horizontalZoomSlider")
    minimum = it.get(slider, "AXMinValue")
    if minimum is None or it.ax.set(slider, "AXValue", minimum) != 0:
        raise RuntimeError("cannot zoom out to the whole project")
    time.sleep(.5)
    if it.get(slider, "AXValue") != minimum:
        raise RuntimeError(f"horizontal zoom did not settle at {minimum}")


def mixer_snapshot(it, stage):
    seen = it.window_evidence()
    controls = []
    for mixer in it.project_mixers(it.window()):
        parent = it.get(mixer, "AXParent")
        for sibling in it.ax.children(parent):
            if it.get(sibling, "AXRole") != "AXGroup":
                continue
            for node, _ in it.ax.walk(sibling, 4):
                role = it.get(node, "AXRole")
                if role in ("AXRadioButton", "AXCheckBox", "AXMenuButton"):
                    controls.append([role, it.get(node, "AXDescription"), it.get(node, "AXTitle"),
                                     it.get(node, "AXValue")])
    with (it.copy.parent / "window.jsonl").open("a") as log:
        print(json.dumps(dict(stage=stage, evidence=seen, toolbar=controls), default=str, ensure_ascii=False), file=log)
    return controls


def prepare_mixer(it):
    from probe_slot_kinds import select_mode
    deadline = time.monotonic() + 6
    while len(list(it.project_mixers(it.window()))) != 1:
        if time.monotonic() >= deadline:
            raise RuntimeError("expected one project Mixer")
        time.sleep(.15)
    mixer_snapshot(it, "opened")
    select_mode(it, "mixerPresentationTracks")
    mixer_snapshot(it, "tracks")


def import_windows(it):
    # Match the chooser observations used by currentImportChooser while it is polling.
    app = it.app()
    focused = it.get(app, "AXFocusedWindow")
    def describe(node):
        return {key: it.get(node, key) for key in ("AXRole", "AXSubrole", "AXIdentifier", "AXTitle",
                                                   "AXDescription", "AXModal", "AXMain")}
    windows = []
    for window in it.get(app, "AXWindows") or []:
        sheets = list(it.get(window, "AXSheets") or [])
        sheets.extend(c for c in it.ax.children(window) if it.get(c, "AXRole") == "AXSheet" and c not in sheets)
        windows.append(dict(describe(window), focused=window == focused, sheets=[describe(x) for x in sheets]))
    return dict(front=it.front(), windows=windows)


def observed_call(it, op, params=None):
    tool, command = op.split(".")
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_" + tool,
                                      "arguments": {"command": command, "params": params or {}}})
    recording = op == "tracks.record_sequence"
    # Permit delivery of a 90-second operation's timeout and restoration evidence.
    end = start + (90 if recording else 120)
    it.note(submitted=op, request=request)
    last = None
    while True:
        remaining = end - time.monotonic()
        if remaining <= 0:
            it.note(unanswered=op, request=request, server_exit=it.server.poll(), last_window=last)
            raise RuntimeError(f"{op} request {request} no reply after {time.monotonic()-start:.1f}s "
                               f"server_exit={it.server.poll()} last_window={last}")
        try:
            message = it.receive(request, limit=min(.5, remaining) if recording else remaining)
            break
        except queue.Empty:
            if recording:
                try:
                    current = import_windows(it)
                except ProbeDeadline:
                    raise
                except Exception as exc:
                    current = {"unreadable": location(exc)}
                if current != last:
                    it.note(during=op, seconds=round(time.monotonic()-start, 2), window=current)
                    last = current
    if "error" in message:
        it.note(call=op, rpc_error=message["error"])
        raise RuntimeError(f"{op} {message['error']}")
    return it.record_reply(op, params, front, start, message["result"])


def record_take(it):
    # fit_rail hides the Mixer. Both setup commands need the project strips
    # for exclusive selection, so keep the pane open until relocation ends.
    with it.mixer_for_read():
        try:
            prepare_mixer(it)
            distinguish_owner(it)
            # Saving proves the document on disk. Refresh the server's project
            # identity before it commits the recording intent on a cold start.
            it.call("system.refresh_cache")
            it.window()
            recording, failed = observed_call(it, "tracks.record_sequence", {
                "bar": 1, "tempo": 120, "target_track": 2, "target_expected_name": it.read_tracks()[2],
                "notes": "83,0,250,91;86,500,250,92"})
            if failed or recording.get("verified") is not True:
                detail = recording.get("detail", "")
                try:
                    detail = json.loads(detail)
                except (TypeError, ValueError):
                    detail = {}
                raise RuntimeError(f"record_sequence {recording.get('error')} {detail.get('error')} "
                                   f"missing={recording.get('missing_element')} see records.jsonl")
            return recording
        except ProbeDeadline:
            raise
        except Exception as exc:
            try:
                toolbar = mixer_snapshot(it, "setup_failed")
            except ProbeDeadline:
                raise
            except Exception as secondary:
                toolbar = location(secondary)
            raise RuntimeError(f"{location(exc)} toolbar={toolbar}") from exc


def open_events(it, name):
    it.fit_notes()
    select(it, name)
    button = it.pane("listEditors")
    if it.get(button, "AXValue") == 0:
        it.ax.perform(button, "AXPress")
        time.sleep(1)
    event, active = it.event_tabs()
    if event is None:
        raise RuntimeError("missing Event tab")
    if event != active:
        it.ax.perform(event, "AXPress")
        time.sleep(1)
    it.save_rail(force=True)
    select(it, name)


def measure_take(it, results):
    recording = record_take(it)
    second, = [n for n in it.read_region_names() if n != "Lane302Test"]
    open_events(it, second)
    second_live = None
    with checking(it, results, "second-owner", "authored-match", "manual-velocity-mismatch"):
        second_live = live_events(it, 2)
    other, refused = observed_call(it, "midi.read_selected_region_events")
    if second_live is not None:
        with checking(it, results, "second-owner"):
            results["second-owner"] = (not refused and other.get("event_list_region_path") == second
                                       and raw_events(other) == second_live, str(other.get("reason")))
    ref, seq = other.get("region_ref"), recording.get("sequence_ref")
    with checking(it, results, "unknown-sequence"):
        if refused or not ref or not seq:
            raise RuntimeError("missing take or recording reference")
        wrong = seq[:-1] + ("1" if seq.endswith("0") else "0")
        foreign, failed = observed_call(it, "midi.read_region_events", {"region_ref": ref, "sequence_ref": wrong})
        results["unknown-sequence"] = (failed and foreign.get("reason") == "wrong_sequence_region",
                                       str(foreign.get("reason")))
    if second_live is not None:
        with checking(it, results, "authored-match", "manual-velocity-mismatch"):
            compare_take(it, results, second, recording, other, second_live)
    return recording, other


def cross_region_rejection(it, answer, recording, take_ref):
    ref, seq = answer.get("region_ref"), recording.get("sequence_ref")
    if not ref or not take_ref or ref == take_ref or not seq:
        return False, "missing distinct control, take or recording reference"
    foreign, failed = observed_call(it, "midi.read_region_events", {"region_ref": ref, "sequence_ref": seq})
    return failed and foreign.get("reason") == "wrong_sequence_region", str(foreign.get("reason"))


CONTROL = ("wrong-owner", "wrong-sequence", "selected-owner", "relative-ticks",
           "1000-overlapping-duplicates", "ordinary-read", "exact-reference", "ui-restored", "privacy", "build-locale")


def measure(it, expected, results):
    it.apart = False
    with checking(it, results, *CONTROL, "second-owner", "unknown-sequence", "authored-match", "manual-velocity-mismatch"):
        it.fit_rail()
        it.learn()
        try:
            recording, other = measure_take(it, results)
            region_count = 2
        except ProbeDeadline:
            raise
        except Exception as exc:
            problem = diagnostic(it, exc)
            for key in ("second-owner", "authored-match", "manual-velocity-mismatch", "wrong-owner", "unknown-sequence", "wrong-sequence"):
                if results.get(key) is None:
                    results[key] = (False, problem)
            # Never retry the import. The original control still has its own target.
            recording, other = {}, {}
            it.fit_rail()
            names = it.read_region_names()
            if names.count("Lane302Test") != 1 or len(names) not in (1, 2):
                raise RuntimeError(f"unexpected control population {names}")
            region_count = len(names)
            open_events(it, "Lane302Test")
        measure_control(it, expected, results, recording, other, region_count)
    with checking(it, results, "empty-selection"):
        measure_empty(it, results)


def measure_control(it, expected, results, recording, other, region_count):
    name = "Lane302Test"
    help_text = select(it, name)
    origin = re.search(r"(?:Region starts at|리전은)\s*3\s*(?:bars?\s+and ends at|마디\s*에서 시작하여)", help_text)
    live = None
    with checking(it, results, "selected-owner", "1000-overlapping-duplicates"):
        live = live_events(it, 1000)
    if results.get("wrong-owner") is None:
        with checking(it, results, "wrong-owner"):
            if not other.get("region_ref"):
                raise RuntimeError("missing take reference")
            wrong, failed = observed_call(it, "midi.read_region_events", {"region_ref": other["region_ref"]})
            results["wrong-owner"] = (failed and wrong.get("reason") in ("wrong_region", "stale_region_ref"),
                                      str(wrong.get("reason")))

    paged = False
    with checking(it, results, "1000-overlapping-duplicates"):
        paged = paging_needed(it, event_table(it, 1000))
    before = after = None
    with checking(it, results, "ui-restored"):
        before = view(it)
        if len(before[2]) != 1 or len(before[1]) != region_count:
            raise RuntimeError("fixture selection not unique")

    answer = None
    with checking(it, results, *(point for point in CONTROL if point != "ui-restored")):
        answer, error = observed_call(it, "midi.read_selected_region_events")
    with checking(it, results, "ui-restored"):
        after = view(it)
    if answer is None:
        if results.get("ui-restored") is None:
            results["ui-restored"] = (before[7] is not None and before == after, "selection, viewport, tab or focus changed")
        return
    detail = f"{answer.get('reason')} {answer.get('canonical_notes_unavailable', '')}"
    with checking(it, results, "ordinary-read", "relative-ticks", "1000-overlapping-duplicates"):
        consistent = not error and proven(it, answer, expected, 7680)
        results["ordinary-read"] = (consistent and ordinary_read(answer),
                                    f"{detail} sequence_comparison={answer.get('sequence_comparison')}")
        results["relative-ticks"] = (consistent and bool(origin), detail if origin else "live bar-three origin missing")
        if live is not None and results.get("1000-overlapping-duplicates") is None:
            ordered = (paged and consistent and raw_events(answer) == live and sum(live.values()) == 1000
                       and any(key[0] == "3 1 1 1" for key in live))
            results["1000-overlapping-duplicates"] = (ordered, f"paged={paged} notes={len(answer.get('notes', []))} {detail}")
    if live is not None:
        with checking(it, results, "selected-owner"):
            results["selected-owner"] = (not error and answer.get("event_list_owner_proven") is True
                                         and answer.get("event_list_region_path") == name and raw_events(answer) == live, detail)
        if "qualification_sha256" in answer:
            with checking(it, results, "candidate-1000"):
                results["candidate-1000"] = (not error and candidate_agrees(answer, expected, 7680)
                                             and raw_events(answer) == live and sum(live.values()) == 1000, detail)
    with checking(it, results, "privacy"):
        payload = json.dumps(answer)
        results["privacy"] = (not error and str(it.copy) not in payload and str(Path.home()) not in payload, detail)
    with checking(it, results, "build-locale"):
        from Foundation import NSBundle
        locale = it.locale()
        app, = it.AppKit.NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10")
        bundle = NSBundle.bundleWithURL_(app.bundleURL())
        results["build-locale"] = (answer.get("logic_ui_locale") == locale
                                   and answer.get("logic_build") == bundle.objectForInfoDictionaryKey_("CFBundleVersion")
                                   and answer.get("logic_version") == bundle.objectForInfoDictionaryKey_("CFBundleShortVersionString"),
                                   f"{locale}, {detail}")
    if results.get("wrong-sequence") is None:
        with checking(it, results, "wrong-sequence"):
            results["wrong-sequence"] = cross_region_rejection(it, answer, recording, other.get("region_ref"))
    with checking(it, results, "exact-reference"):
        results["exact-reference"] = exact_read(it, answer.get("region_ref"), expected)
    if results.get("ui-restored") is None:
        with checking(it, results, "ui-restored"):
            results["ui-restored"] = (before[7] is not None and before == after == view(it),
                                      "selection, viewport, tab or focus changed")


def measure_empty(it, results):
    it.steps([{"regions": "none"}], {})
    fit_empty_selection(it)
    if selected_regions(it):
        raise RuntimeError("selection did not clear")
    refused, failed = observed_call(it, "midi.read_selected_region_events")
    results["empty-selection"] = (failed and refused.get("reason") == "no_region_selected"
                                  and not selected_regions(it),
                                  f"{refused.get('reason')} {refused.get('selection_gap')}")


def document_count():
    result = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell application "Logic Pro" to get count of documents'],
                            capture_output=True, check=True, text=True, timeout=15)
    return int(result.stdout.strip() or "0")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--qualify", action="store_true", help="verify candidate fingerprints and record this Desktop locale")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, mode=0o700, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="probe-302-", dir=out))
    it = Live(args.binary, out, False)
    it.qualifying = args.qualify
    it.copy = out / "Observation.logicx"
    it.pinned_document = str(it.copy)
    results = dict.fromkeys(("second-owner", "authored-match", "manual-velocity-mismatch", "unknown-sequence",
                             *CONTROL, "empty-selection", "cleanup"))
    if args.qualify:
        results.update(dict.fromkeys(("candidate-authored-match", "candidate-manual-velocity-mismatch", "candidate-1000")))
    problem = "not reached"

    def timeout(*_):
        raise ProbeDeadline("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(500)
    opened = False
    try:
        if document_count():
            raise RuntimeError("a document is already open")
        shutil.copytree(FIXTURE, it.copy)
        expected = control_notes(it.copy / "Alternatives/000/ProjectData")
        opened = True
        subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
        it.bring("com.apple.logic10")
        it.ready()
        it.start()
        it.call("navigate.capture_markers")
        measure(it, expected, results)
    except Exception as exc:
        problem = diagnostic(it, exc) if opened and not isinstance(exc, TimeoutError) else location(exc)
    finally:
        signal.alarm(90)
        try:
            if it.server:
                try:
                    it.server.stdin.close()
                except BrokenPipeError:
                    pass
                try:
                    it.server.wait(12)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(3)
            if opened:
                subprocess.run(["osascript", "-e", 'tell application "Logic Pro" to close (every document whose path is '
                                + json.dumps(str(it.copy)) + ') saving no'], check=True, timeout=20)
                if document_count() != 0:
                    raise RuntimeError("could not confirm closure")
            if it.copy.exists():
                shutil.rmtree(it.copy)
            results["cleanup"] = (True, "")
        except Exception as exc:
            results["cleanup"] = (False, location(exc))
        it.record.close()
        signal.alarm(0)
    passed = 0
    for key, value in results.items():
        ok, why = value or (False, problem)
        passed += int(ok)
        print(f"PASS {key}" if ok else f"FAIL {key} " + " ".join(why.split())[:500])
    print(f"RESULT {passed}/{len(results)}")
    if args.qualify and passed == len(results):
        publish(it.candidate_host, results, Path.home() / "Library/Application Support/LogicProMCP/event-list.json")
    return int(passed != len(results))


if __name__ == "__main__":
    raise SystemExit(main())
