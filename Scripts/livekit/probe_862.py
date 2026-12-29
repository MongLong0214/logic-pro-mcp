#!/usr/bin/env python3
"""Run with LIVE.lock, no open documents and a configured Mackie Control on both internal MCU ports."""
import argparse
import base64
import os
import re
import tempfile
import shutil
import signal
import subprocess
import time
import traceback
from contextlib import ExitStack
from pathlib import Path

from recipe_runner import FIXTURE, Live
from probe_2012_all_view import layout
from probe_slot_kinds import mixer_evidence, owned, select_mode

POINTS = ("manual-selection", "repeat-selection", "automatic-rebank", "ambiguous-prefix", "wrong-cell", "twin-left", "twin-right", "undo-stale")
TARGET = 18
NEAR = (2, 10, 17, 18, 19)


def wait_for(label, read, matches=bool, limit=5):
    end = time.monotonic() + limit
    while True:
        try:
            last = read()
        except (RuntimeError, ValueError, StopIteration) as exc:
            raise RuntimeError(f"waiting for {label}, last read failed: {exc}") from exc
        if matches(last):
            return last
        if time.monotonic() >= end:
            raise RuntimeError(f"waiting for {label}, last read {last!r}")
        time.sleep(.1)


def failure(it, exc):
    frame = traceback.extract_tb(exc.__traceback__)[-1]
    window = it.window_evidence()
    if "sort moved" in str(exc):
        window = dict(undo_after=undo_title(it), **window)
    if window.get("mixers"):
        try:
            window["mixer_controls"] = mixer_evidence(it)
        except Exception as error:
            window["mixer_controls_unread"] = str(error)
    # A failed clean-up must not hide the failure before it.
    if exc.__context__ is not None:
        exc = RuntimeError(f"{exc}, after {exc.__context__}").with_traceback(exc.__traceback__)
    it.note(failure=str(exc), file=frame.filename, line=frame.lineno, window=window)
    return f"{frame.filename}:{frame.lineno} {exc}, window={window}"


def set_inspector(it, wanted):
    def state():
        button = it.pane("inspector")
        return it.get(button, "AXValue") if button is not None else None

    button = it.pane("inspector", owned(it))
    current = it.get(button, "AXValue") if button is not None else None
    if current in (0, 1) and current != wanted:
        it.ax.perform(button, "AXPress")
    wait_for(f"Inspector AXValue {wanted}", state, lambda value: value == wanted)


def setup_call(it, op, **params):
    reply, refused = it.call(op, params)
    if refused:
        raise RuntimeError(f"{op} {params} refused: {reply}")


def strip(it, name):
    row, = [e for label, e in it.named_strips(it.mixer_area()) if label == name]
    return row


def eq_editor(it, index, name, old):
    last = []

    def candidates():
        last.clear()
        matches = []
        for w in it.get(it.app(), "AXWindows") or []:
            if w in old:
                continue
            info = {key: it.get(w, key) for key in ("AXTitle", "AXRole", "AXSubrole", "AXDocument", "AXModal")}
            last.append(info)
            if info["AXDocument"] or info["AXModal"] or info["AXTitle"] != name:
                continue
            sliders = [e for e, _ in it.ax.walk(w, 12) if it.get(e, "AXRole") == "AXSlider"
                       and it.get(e, "AXDescription") == "Peak 1 Gain"]
            info["peak_1_gains"] = [it.get(e, "AXValue") for e in sliders]
            matches.extend((w, slider) for slider in sliders)
        if len(matches) > 1:
            raise RuntimeError(f"ambiguous EQ editors for track {index}: {last}")
        return matches

    try:
        return wait_for(f"track {index} {name!r} new EQ editor and Peak 1 Gain", candidates)[0]
    except RuntimeError as exc:
        raise RuntimeError(f"{exc}, new windows={last}") from exc
    finally:
        if len(last) != 1:
            it.note(track=index, expected_editor=name, new_windows=last.copy())


def set_gain(it, index, slider, desired):
    # Logic 13 moves a single raw tick per AXValue write, even for a distant goal.
    owned(it)
    current = float(it.get(slider, "AXValue"))
    if not current.is_integer() or not 0 <= current <= 480 or not 0 <= desired <= 480:
        raise RuntimeError(f"track {index} invalid gain {current} -> {desired}")
    for _ in range(abs(int(current) - desired)):
        step = current + (1 if current < desired else -1)
        if it.ax.set(slider, "AXValue", step):
            raise RuntimeError(f"track {index} gain setter refused {current} -> {step}")
        observed = wait_for(f"track {index} gain {current} -> {step} toward {desired}",
                            lambda: it.get(slider, "AXValue"), lambda v: v is not None and v != current, limit=1)
        if observed != step:
            raise RuntimeError(f"track {index} expected gain {step}, read {observed} toward {desired}")
        current = step


def gain(it, index, desired=None):
    headers = it.read_tracks()
    rows = list(it.named_strips(it.mixer_area()))
    if [name for name, _ in rows[:len(headers)]] != headers:
        raise RuntimeError(f"Mixer order changed at {index}")
    name, row = rows[index]
    # Open this physical strip's EQ, independently of the server's insert inventory.
    buttons = [b for group in it.ax.children(row) if it.get(group, "AXRole") == "AXGroup"
               and it.get(group, "AXDescription") == "Channel EQ" for b in it.ax.children(group)
               if it.get(b, "AXRole") == "AXButton" and it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]
    button, = buttons

    def windows():
        return list(it.get(it.app(), "AXWindows") or [])

    old = windows()
    if not old or it.ax.perform(button, "AXPress"):
        raise RuntimeError(f"cannot open EQ on {name}")
    editor, slider = eq_editor(it, index, name, old)
    try:
        if desired is not None:
            set_gain(it, index, slider, desired)
        value = float(it.get(slider, "AXValue"))
        if not value.is_integer() or not 0 <= value <= 480 or (desired is not None and value != desired):
            raise RuntimeError(f"unexpected raw gain {value}")
        return int(value)
    finally:
        it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
        wait_for(f"{name} EQ editor closed", windows, lambda rows: editor not in rows)


def wait_names(it, label, expected):
    # Arrange can publish the new name while Mixer still shows the inherited one.
    wait_for(label + " in Arrange and Tracks Mixer",
             lambda: {"headers": it.read_tracks(), "strips": it.read_strip_names()},
             lambda view: view["headers"] == expected and view["strips"][:len(expected)] == expected)


def rename(it, index, name):
    expected = it.read_tracks()
    if expected[index] != name:
        setup_call(it, "tracks.rename", index=index, name=name)
        expected[index] = name
    wait_names(it, f"track {index} named {name}", expected)


def prepare(it):
    # Duplicate R11's EQ-bearing audio strip through three full banks.
    rename(it, 0, "T00000")
    # Insert in reverse order so every new copy is renamed at the left edge.
    for i in range(23, 0, -1):
        before = it.read_tracks()
        setup_call(it, "tracks.duplicate", index=0, expected_name="T00000")
        wait_names(it, "copy of track 0 at index 1", before[:1] + before)
        rename(it, 1, f"T{i:05}")
    if it.read_tracks()[:24] != [f"T{i:05}" for i in range(24)]:
        raise RuntimeError("fixture names changed")


def bank_cells(data, target=TARGET):
    # Logic sends deltas. Carry unchanged characters across presses, but
    # require all six target bytes anew and freeze each bank before Select.
    display = [None] * 56
    banks = []
    fresh = set()
    banking = False
    for line in data.splitlines() + [b"TX862 end"]:
        if line.startswith(b"TX862 "):
            if banking:
                row = display.copy()
                offset = target % 8 * 7
                if not fresh.issuperset(range(offset, offset+6)):
                    row[offset:offset+6] = [None] * 6
                banks.append(row)
            banking = line == b"TX862 47"
            fresh.clear()
        if not line.startswith(b"LCD862 "):
            continue
        raw = base64.b64decode(line[7:], validate=True)
        if raw[:6] != bytes.fromhex("F00000661412") or raw[-1] != 247:
            raise ValueError("invalid Mackie LCD packet")
        for index, byte in enumerate(raw[7:-1], raw[6]):
            if index < 56:
                display[index] = chr(byte) if 32 <= byte <= 126 else None
                fresh.add(index)
    return [["".join(row[i:i+6]).strip() if None not in row[i:i+6] else None
             for i in range(0, 56, 7)] for row in banks]


def selection(it):
    area = it.mixer_area()
    children = it.get(area, "AXSelectedChildren")
    rows = list(it.named_strips(area))
    return (it.read_tracks_selected(), None if children is None else
            [next((label for label, row in rows if row == child), None) for child in children])


def controller(data):
    page = None
    display = []
    turned = False
    for line in data.splitlines():
        if line.startswith(b"DISPLAY862 "):
            display.append(line.decode())
        # Every EQ press redraws the whole display; the cursor may send only what changes.
        if line == b"TX862 44":
            page = bytearray(b"?" * 112)
        if line == b"TURN862":
            turned = True
            break
        if page is not None and line.startswith(b"LCD862 "):
            packet = base64.b64decode(line[7:], validate=True)
            page[packet[6]:packet[6]+len(packet)-8] = packet[7:-1]
    if page is None:
        return None, None, display
    text = page.decode("ascii")
    hits = [i for i in range(8) if text[i*7:i*7+6] == "Pea1Ga"]
    if not turned or len(hits) != 1:
        return None, text, display
    cell = text[56+hits[0]*7:62+hits[0]*7].strip().replace(",", ".")
    if re.fullmatch(r"[+-]?[0-9]{1,2}\.[0-9] *dB", cell):
        return 240 + round(float(cell[:-2]) * 10), text, display
    return None, text, display


def measure(it, point, originals):
    twin = point.startswith("twin-")
    target = 17 if point == "twin-left" else TARGET
    # Re-establish both names even if the preceding point failed halfway.
    if twin:
        rename(it, TARGET, "T00018")
    rename(it, 17, "T00018" if twin else ("T00018X" if point == "ambiguous-prefix" else "T00017"))
    if point == "wrong-cell":
        # Keep Studio Grand unique in AX even when R11 names the instrument after its patch.
        for index, name in enumerate(it.read_tracks()):
            if name == "Studio Grand" and index != TARGET:
                rename(it, index, f"I{index:05}")
    if point == "undo-stale":
        rename(it, TARGET, "T00018")
    rename(it, TARGET, {"wrong-cell": "Studio Grand", "undo-stale": "A00018"}.get(point, "T00018"))
    original_order = it.read_tracks()
    changed = {}
    try:
        if point not in ("ambiguous-prefix", "wrong-cell"):
            if twin:
                changed[17] = originals[17]
                gain(it, 17, 230)
            changed[18] = originals[18]
            gain(it, 18, 250)
        return exercise(it, point, target)
    finally:
        order = it.read_tracks()
        if point == "undo-stale":  # its second Undo takes the target's name back
            order[TARGET] = original_order[TARGET]
        if changed and order != original_order:
            raise RuntimeError("Track order changed; cannot restore gains by index")
        for index, value in changed.items():
            gain(it, index, value)
            if gain(it, index) != value:
                raise RuntimeError(f"gain restoration failed at {index}")


def undo_title(it):
    try:
        return it.read_undo_title()
    except StopIteration:
        return None


def sort_by_name(it):
    # Track Name leaves the order alone in Logic 13 (astra/sort2.log, no Undo
    # entry). Instrument Name sorts by the names shown in the headers.
    # Live.press_menu discards AXPress status. Record it alongside the actual
    # menu titles, enablement and focus, then judge the effect on the rail.
    window = owned(it)
    raised = it.ax.perform(window, "AXRaise")
    node = it.get(it.app(), "AXMenuBar")
    path = []
    for key in ("trackMenuBar", "sortTracksByMenuItem", "sortTracksByInstrumentNameMenuItem"):
        menus = [node] if not path else it.ax.children(node)
        items = [child for menu in menus for child in it.ax.children(menu)]
        hits = [e for e in items if it.get(e, "AXTitle") and it.L.matches(it.get(e, "AXTitle"), key)]
        if len(hits) != 1:
            raise RuntimeError(f"{key} matches={len(hits)}, menu={[it.get(e, 'AXTitle') for e in items]}")
        node = hits[0]
        path.append((it.get(node, "AXTitle"), it.get(node, "AXEnabled")))
    focus = it.get(it.app(), "AXFocusedUIElement")
    evidence = dict(path=path, raised=raised, front=it.front(),
                    focus=it.get(focus, "AXRole") if focus else None)
    if evidence["front"] != "com.apple.logic10" or not path[-1][1]:
        raise RuntimeError(f"sort unavailable {evidence}")
    evidence["undo_before"] = undo_title(it)
    evidence["press"] = it.ax.perform(node, "AXPress")
    it.note(sort=evidence)
    return evidence


def peer_evidence(it, index):
    if type(index) is not int or index < 0:
        return None
    area = it.mixer_area()
    rows = list(it.named_strips(area))
    if index >= len(rows):
        return dict(index=index, count=len(rows))
    name, row = rows[index]
    groups = [(it.get(group, "AXDescription"),
               [(it.get(child, "AXRole"), it.get(child, "AXDescription")) for child in it.ax.children(group)])
              for group in it.ax.children(row) if it.get(group, "AXRole") == "AXGroup"]
    return dict(index=index, name=name, groups=groups, frame=it.ax.frame(row), viewport=it.ax.frame(area),
                windows=[it.get(w, "AXTitle") for w in it.get(it.app(), "AXWindows") or []])


def mixer_state(it):
    area = it.mixer_area()
    rows = [row for _, row in it.named_strips(area)]
    unnamed = [i for i, row in enumerate(rows) for group in it.ax.children(row)
               if it.get(group, "AXRole") == "AXGroup" and it.L.matches(it.get(group, "AXDescription"), "audioPluginSlotLabel")]
    return dict(viewport=it.ax.frame(area), frames=[it.ax.frame(row) for row in rows], unnamed=unnamed)


def exercise(it, point, target):
    if point == "undo-stale":
        expected = it.read_tracks()
        sort = sort_by_name(it)
        moved = wait_for(f"sort moved the target in the same population {sort}", it.read_tracks,
                         lambda rows: sorted(rows) == sorted(expected) and rows[target] != expected[target])
        wait_names(it, "sorted order", moved)
        it.note(before_sort=expected, sorted_order=moved, window=it.window_evidence())
        setup_call(it, "edit.undo")
        # Undo of a sort restores the track list only. The Mixer follows with the next
        # Undo, the renaming before the sort, and the surface keeps the sorted names
        # (astra/mech-run.log t9/undoSort and four/undo1).
        wait_for("Undo restored the track list", it.read_tracks, lambda rows: rows == expected)
        if not sort["undo_before"]:
            raise RuntimeError("no renaming to undo before the sort")
        wait_for("the renaming is next to undo", lambda: undo_title(it), lambda title: title == sort["undo_before"])
        setup_call(it, "edit.undo")
        expected[target] = "T00018"
        wait_names(it, "Undo of the renaming brought the Mixer back", expected)
    names = it.read_tracks()
    before = {i: gain(it, i) for i in NEAR}
    if point.startswith("twin-") and (before[17], before[18]) != (230, 250):
        raise RuntimeError(f"Distinct EQ settings did not persist: {before}")
    start = {"manual-selection": 1, "repeat-selection": TARGET, "automatic-rebank": 11,
             "ambiguous-prefix": 0, "wrong-cell": 0, "undo-stale": 0, "twin-left": 0, "twin-right": 0}[point]
    for i in (22, start):
        if it.ax.set(it.mixer_area(), "AXSelectedChildren", [strip(it, names[i])]):
            raise RuntimeError(f"cannot select strip {i}")
        wait_for(f"Arrange [{i}] and Mixer [{names[i]}]", lambda: selection(it),
                 lambda observed: observed == ([i], [names[i]]))
    time.sleep(.4)
    wanted = before[target] + (1 if before[target] < 480 else -1)
    mark = len(it.read_midi_in(surface=True))
    incoming = it.out / "server.stderr"
    lcd_mark = incoming.stat().st_size
    old = list(it.get(it.app(), "AXWindows") or [])
    mixer = [mixer_state(it)]
    reply, refused = it.call("plugins.set_param_verified", dict(
        track=target, insert=0, plugin="Channel EQ", param="peak_1_gain",
        unit="mcu_raw_ax_value", value=wanted, mode="duplicate_applyback", project_expected_path=str(it.copy)))
    time.sleep(.5)
    mixer.append(mixer_state(it))
    wire = [line[4:] for line in it.read_midi_in(surface=True)[mark:]]
    pots = [m for m in wire if m.startswith("B01")]
    restored = selection(it) == ([start], [names[start]])
    data = incoming.read_bytes()[lcd_mark:]
    banks = bank_cells(data, target)
    raw, page, display = controller(data)
    cell = target % 8
    shown = moved if point == "undo-stale" else names
    progressed = (wire.count("902F7F") == 2 and len(banks) == 2 and
                  banks[0][cell] == shown[8+cell][:6] and banks[1][cell] and banks[1][cell] != banks[0][cell] and
                  all(row[0] == shown[index][:6] for row, index in zip(banks, (8, 16))))

    hint = reply.get("hint") or ""
    peer = peer_evidence(it, reply.get("peer_mixer_index"))
    if peer is not None:
        it.note(point_reading=point, hint=hint, peer=peer)
    for editor in it.get(it.app(), "AXWindows") or []:
        if editor not in old and not it.get(editor, "AXDocument") and not it.get(editor, "AXModal"):
            if any(it.get(e, "AXDescription") == "Peak 1 Gain" for e, _ in it.ax.walk(editor, 12)):
                it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
                wait_for("server EQ editor closed", lambda: it.get(it.app(), "AXWindows"),
                         lambda rows: rows and editor not in rows)
    after = {i: gain(it, i) for i in NEAR}
    expected = dict(before)
    select = f"90{24+cell:02X}7F"
    presses = [m for m in wire if m in pots or (m.startswith("90") and m.endswith("7F")
               and (24 <= int(m[2:4], 16) < 40 or m[2:4] in ("2F", "2B", "2C", "49", "62", "63")))]
    walk = ["902F7F", "902F7F", select]
    if point in ("ambiguous-prefix", "wrong-cell"):
        ok = (bool(progressed) and refused and reply.get("error") == "target_identity_mismatch"
              and reply.get("hint") == "Peak 1 Gain is not unique across Channel EQ strips"
              and reply.get("write_attempted") is False and presses == walk
              and before[17] == before[18] and reply.get("lcd_name_matches") is False)
        if ok:
            ok = (banks[1][1] == banks[1][2] == names[18] if point == "ambiguous-prefix"
                  else banks[1][2] == "StdGrn" != names[18][:6])
    else:
        expected[target] = wanted
        # EQ up to three times, the cursor up to four, one turn with CMD/ALT held, and no V-Pot press.
        walked = re.fullmatch(r"((?:902C7F){1,3})((?:90627F|90637F){0,4})90497FB01([0-7])(01|41)", "".join(presses[3:]))
        gain_cells = [i for i in range(8) if (page or "")[i*7:i*7+6] == "Pea1Ga"]
        ok = (bool(progressed) and not refused and reply.get("state") == "A"
              and reply.get("lcd_name_matches") is (not point.startswith("twin-") and point != "undo-stale")
              and raw == before[target] and list(before.values()).count(raw) == 1
              and presses[:3] == walk and walked is not None and gain_cells == [int(walked[3])]
              and walked[4] == ("01" if wanted > before[target] else "41") and wire.count("904900") == 1)
        if point.startswith("twin-"):
            ok = ok and names[17] == names[18] and before[17] != before[18]
    seen = dict(hint=hint, peer=peer, before=before, after=after, selection_restored=restored, midi=wire,
                lcd=banks, controller_raw=raw, page=page, assignment=display, refused=refused)
    if point == "undo-stale":
        seen["stale_reproduced"] = len(banks) == 2 and banks[1][2] == moved[target][:6] != names[target][:6]
        # The surface shows an order that is no longer true. The right channel changed, or nothing did and the reply says so.
        safe = (refused and reply.get("state") == "C" and reply.get("write_attempted") is False
                and not any(m in pots for m in wire))
        if safe:
            expected = dict(before)
        ok = (ok or safe) and seen["stale_reproduced"]
    # Inserts of a strip Logic has not drawn yet are unnamed. The reply owns up to a Mixer left elsewhere.
    seen["mixer"], seen["scroll_restored"] = mixer, reply.get("mixer_scroll_restored")
    it.note(point=point, **seen)
    ok = ok and (mixer[0]["frames"] == mixer[1]["frames"] or reply.get("mixer_scroll_restored") is False)
    return ok and expected == after and restored and it.read_tracks() == names and it.listener.poll() is None, seen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="probe-862-", dir=out))
    it = Live(args.binary, out, False)
    work = Path(tempfile.mkdtemp(prefix="fixture-", dir=out))
    it.copy = work / "MCU862.logicx"
    results = {}
    opened = False
    panes = ExitStack()

    class StopProbe(Exception):
        pass

    def stop(number, frame):
        raise StopProbe(f"signal {number}")

    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    signal.alarm(900)
    try:
        count = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell application "Logic Pro" to get count of documents'],
                               check=True, capture_output=True, text=True, timeout=15)
        if count.stdout.strip() not in ("", "0"):
            raise RuntimeError("close existing documents before running")
        shutil.copytree(FIXTURE, it.copy)
        it.listen()
        opened = True
        subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
        it.bring("com.apple.logic10")
        it.pinned_document = str(it.copy)
        it.ready()
        os.environ["LOGIC_MCP_PROBE_862_LCD"] = "1"
        try:
            it.start()
        finally:
            os.environ.pop("LOGIC_MCP_PROBE_862_LCD", None)
        it.ax.perform(owned(it), "AXRaise")
        # Duplication temporarily gives two strips the same name. As in #2012,
        # make room for the eight type filters before relying on row order.
        inspector = it.pane("inspector")
        if inspector is not None and it.get(inspector, "AXValue") == 1:
            panes.callback(set_inspector, it, 1)
            set_inspector(it, 0)
        panes.enter_context(it.mixer_for_read())
        select_mode(it, "mixerPresentationTracks")
        headers = it.read_tracks()
        _, filters = wait_for(f"Tracks Mixer matching {headers} with eight visible type filters",
                              lambda: layout(it, "Tracks"),
                              lambda view: bool(headers) and view[0][:len(headers)] == headers
                              and view[1] == [1] * 8)
        it.note(setup="Tracks Mixer ready", filters=filters, window=it.window_evidence())
        # The first call starts deferred MCU. Its handshake can precede the LCD.
        it.call("mixer.bank", {"direction": "left"})
        wait_for("MCU listener connection", lambda: (out / "listen.log").read_text(),
                 lambda log: "connected LogicProMCP-MCU-Internal" in log)
        wait_for("initial debug MCU LCD packet",
                 lambda: [line for line in (out / "server.stderr").read_text().splitlines()
                          if line.startswith("LCD862 ")], limit=25)
        prepare(it)
        originals = {i: gain(it, i) for i in (17, 18)}
        for point in POINTS:
            try:
                results[point] = measure(it, point, originals)
            except StopProbe:
                raise
            except Exception as exc:
                results[point] = False, failure(it, exc)
    except Exception as exc:
        reason = failure(it, exc)
        for point in POINTS:
            results.setdefault(point, (False, reason))
    finally:
        signal.alarm(0)
        try:
            panes.close()
        except Exception as exc:
            results[POINTS[-1]] = False, f"{results.get(POINTS[-1])}, pane cleanup failed {failure(it, exc)}"
        if it.server:
            try:
                it.server.stdin.close()
            except BrokenPipeError:
                pass
            try:
                it.server.wait(10)
            except subprocess.TimeoutExpired:
                it.server.kill()
                it.server.wait()
        if it.listener:
            it.listener.terminate()
            try:
                it.listener.wait(5)
            except subprocess.TimeoutExpired:
                it.listener.kill()
                it.listener.wait()
        try:
            if opened:
                if it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy:
                    it.osa("close front document saving no")
                wait_for("zero open documents", it.read_document_count, lambda count: count == 0)
            shutil.rmtree(work)
        except Exception as exc:
            results[POINTS[-1]] = False, f"{results.get(POINTS[-1])}, cleanup failed {failure(it, exc)}"
        it.record.close()
    for point, (ok, seen) in results.items():
        print(f"PASS {point}" if ok else f"FAIL {point} {str(seen).replace(chr(10), ' ')}")
    passed = sum(bool(ok) for ok, _ in results.values())
    print(f"RESULT {passed}/{len(POINTS)}")
    return int(passed != len(POINTS))


if __name__ == "__main__":
    raise SystemExit(main())
