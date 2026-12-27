#!/usr/bin/env python3
"""Run with LIVE.lock, no open documents and a configured Mackie Control on both internal MCU ports."""
import argparse
import base64
import os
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

POINTS = ("manual-selection", "repeat-selection", "automatic-rebank", "ambiguous-prefix", "wrong-cell", "undo-stale")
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
    if window.get("mixers"):
        try:
            window["mixer_controls"] = mixer_evidence(it)
        except Exception as error:
            window["mixer_controls_unread"] = str(error)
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


def gain(it, name):
    # Open this physical strip's EQ, independently of the server's insert inventory.
    buttons = [b for group in it.ax.children(strip(it, name)) if it.get(group, "AXRole") == "AXGroup"
               and it.get(group, "AXDescription") == "Channel EQ" for b in it.ax.children(group)
               if it.get(b, "AXRole") == "AXButton" and it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]
    button, = buttons

    def windows():
        return list(it.get(it.app(), "AXWindows") or [])

    old = windows()
    if not old or it.ax.perform(button, "AXPress"):
        raise RuntimeError(f"cannot open EQ on {name}")
    editor, = wait_for(f"{name} new EQ editor", lambda: [w for w in windows() if w not in old and not it.get(w, "AXDocument")
                                and not it.get(w, "AXModal")])
    try:
        slider, = wait_for(f"{name} Peak 1 Gain slider", lambda: [e for e, _ in it.ax.walk(editor, 12) if it.get(e, "AXRole") == "AXSlider"
                                    and it.get(e, "AXDescription") == "Peak 1 Gain"])
        value = float(it.get(slider, "AXValue"))
        if not value.is_integer() or not 0 <= value <= 480:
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


def bank_cells(data):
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
                if not fresh.issuperset(range(14, 20)):
                    row[14:20] = [None] * 6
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


def measure(it, point):
    # Re-establish both names even if the preceding point failed halfway.
    rename(it, 17, "T00018X" if point == "ambiguous-prefix" else "T00017")
    if point == "wrong-cell":
        # Keep Studio Grand unique in AX even when R11 names the instrument after its patch.
        for index, name in enumerate(it.read_tracks()):
            if name == "Studio Grand" and index != TARGET:
                rename(it, index, f"I{index:05}")
    rename(it, TARGET, "Studio Grand" if point == "wrong-cell" else "T00018")
    if point == "undo-stale":
        expected = it.read_tracks()
        rename(it, TARGET, "OLD862")
        setup_call(it, "edit.undo")
        wait_names(it, "Undo restored track 18 to T00018", expected)
    names = it.read_tracks()
    before = {i: gain(it, names[i]) for i in NEAR}
    start = {"manual-selection": 1, "repeat-selection": TARGET, "automatic-rebank": 11,
             "ambiguous-prefix": 0, "wrong-cell": 0, "undo-stale": 0}[point]
    for i in (22, start):
        if it.ax.set(it.mixer_area(), "AXSelectedChildren", [strip(it, names[i])]):
            raise RuntimeError(f"cannot select strip {i}")
        wait_for(f"Arrange [{i}] and Mixer [{names[i]}]", lambda: selection(it),
                 lambda observed: observed == ([i], [names[i]]))
    time.sleep(.4)
    wanted = before[TARGET] + (1 if before[TARGET] < 480 else -1)
    mark = len(it.read_midi_in(surface=True))
    incoming = it.out / "server.stderr"
    lcd_mark = incoming.stat().st_size
    old = list(it.get(it.app(), "AXWindows") or [])
    reply, refused = it.call("plugins.set_param_verified", dict(
        track=TARGET, insert=0, plugin="Channel EQ", param="peak_1_gain",
        unit="mcu_raw_ax_value", value=wanted, mode="duplicate_applyback", project_expected_path=str(it.copy)))
    time.sleep(.5)
    wire = [line[4:] for line in it.read_midi_in(surface=True)[mark:]]
    pots = [m for m in wire if m.startswith("B01")]
    restored = selection(it) == ([start], [names[start]])
    banks = bank_cells(incoming.read_bytes()[lcd_mark:])
    progressed = (wire.count("902F7F") == 2 and len(banks) == 2 and
                  banks[0][2] == names[10] and banks[1][2] and banks[1][2] != banks[0][2] and
                  all(row[0] == names[index] for row, index in zip(banks, (8, 16))))

    for editor in it.get(it.app(), "AXWindows") or []:
        if editor not in old and not it.get(editor, "AXDocument") and not it.get(editor, "AXModal"):
            if any(it.get(e, "AXDescription") == "Peak 1 Gain" for e, _ in it.ax.walk(editor, 12)):
                it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
                wait_for("server EQ editor closed", lambda: it.get(it.app(), "AXWindows"),
                         lambda rows: rows and editor not in rows)
    after = {i: gain(it, names[i]) for i in NEAR}
    expected = dict(before)
    if point in ("ambiguous-prefix", "wrong-cell", "undo-stale"):
        reason = "ambiguous_strip_name" if point == "ambiguous-prefix" else "strip_name_mismatch"
        ok = (bool(progressed) and refused and reply.get("error") == "target_identity_mismatch"
              and reply.get("hint") == reason and reply.get("write_attempted") is False
              and not pots and not any(m.startswith("902") and m[3] in "01234567" and m.endswith("7F") for m in wire))
        if ok:
            cell = banks[1][2]
            if point == "ambiguous-prefix":
                ok = cell == names[TARGET] == names[17][:6]
            elif point == "wrong-cell":
                ok = cell != names[TARGET][:6] and cell == "StdGrn"
            else:
                ok = cell == "OLD862" and names[TARGET] == "T00018"
    else:
        expected[TARGET] = wanted
        presses = [m for m in wire if m in ("902F7F", "901A7F", "90227F") or m in pots]
        ok = (bool(progressed) and banks[1][2] == names[TARGET] and not refused and reply.get("state") == "A" and
              presses == ["902F7F", "902F7F", "901A7F", "90227F", "B01201" if wanted > before[TARGET] else "B01241"])
    seen = dict(before=before, after=after, selection_restored=restored, midi=wire, lcd=banks, refused=refused, hint=reply.get("hint"))
    if point == "undo-stale" and len(banks) == 2 and banks[1][2] == names[TARGET]:
        seen["setup"] = "Logic refreshed the target name after Undo; stale LCD not reproduced"
    it.note(point=point, **seen)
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
    signal.alarm(460)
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
                          if line.startswith("LCD862 ")])
        prepare(it)
        for point in POINTS:
            try:
                results[point] = measure(it, point)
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
