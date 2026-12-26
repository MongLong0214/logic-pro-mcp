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
from pathlib import Path

from recipe_runner import FIXTURE, Live

POINTS = ("manual-selection", "repeat-selection", "automatic-rebank", "ambiguous-prefix", "wrong-cell", "undo-stale")
TARGET = 18
NEAR = (2, 10, 17, 18, 19)


def wait_for(read, limit=5):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        result = read()
        if result:
            return result
        time.sleep(.1)
    raise RuntimeError(f"no settled reading for {read.__name__}")


def strip(it, name):
    row, = [e for e in it.ax.children(it.mixer_area()) if it.get(e, "AXRole") == "AXLayoutItem"
            and it.strip(e)["name"] == name]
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
    editor, = wait_for(lambda: [w for w in windows() if w not in old and not it.get(w, "AXDocument")
                                and not it.get(w, "AXModal")])
    try:
        slider, = wait_for(lambda: [e for e, _ in it.ax.walk(editor, 12) if it.get(e, "AXRole") == "AXSlider"
                                    and it.get(e, "AXDescription") == "Peak 1 Gain"])
        value = float(it.get(slider, "AXValue"))
        if not value.is_integer() or not 0 <= value <= 480:
            raise RuntimeError(f"unexpected raw gain {value}")
        return int(value)
    finally:
        it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
        wait_for(lambda: editor not in windows())


def rename(it, index, name):
    it.call("tracks.rename", dict(index=index, name=name))
    wait_for(lambda: it.read_tracks()[index] == name)


def prepare(it):
    # Duplicate R11's EQ-bearing audio strip through three full banks.
    rename(it, 0, "T00000")
    for i in range(1, 24):
        before = it.read_tracks()
        it.call("tracks.duplicate", dict(index=i-1, expected_name=before[i-1]))
        wait_for(lambda: len(it.read_tracks()) == len(before) + 1)
        if it.read_tracks()[i+1:] != before[i:]:
            raise RuntimeError("duplicate was not placed next to its source")
        rename(it, i, f"T{i:05}")
    if it.read_tracks()[:24] != [f"T{i:05}" for i in range(24)]:
        raise RuntimeError("fixture names changed")


def bank_cells(data):
    # Decode the incoming SysEx independently. A target cell must be fully
    # refreshed after its own press, not assembled from an older bank.
    banks = []
    current = None
    for line in data.splitlines():
        if line.startswith(b"TX862 "):
            current = [None] * 56 if line == b"TX862 47" else None
            if current is not None:
                banks.append(current)
        if current is None or not line.startswith(b"LCD862 "):
            continue
        raw = base64.b64decode(line[7:], validate=True)
        if raw[:6] != bytes.fromhex("F00000661412") or raw[-1] != 247:
            raise ValueError("invalid Mackie LCD packet")
        for index, byte in enumerate(raw[7:-1], raw[6]):
            if index < 56:
                current[index] = chr(byte) if 32 <= byte <= 126 else None
    return [["".join(row[i:i+6]).strip() if None not in row[i:i+6] else None
             for i in range(0, 56, 7)] for row in banks]


def selected(it, names, index):
    children = list(it.get(it.mixer_area(), "AXSelectedChildren") or [])
    return it.read_tracks_selected() == [index] and children == [strip(it, names[index])]


def measure(it, point):
    if point == "ambiguous-prefix":
        rename(it, 17, "T00018X")
    if point == "wrong-cell":
        rename(it, 17, "T00017")
        rename(it, TARGET, "Studio Grand")  # Logic draws StdGrn, not Studio.
    if point == "undo-stale":
        rename(it, TARGET, "T00018")
        rename(it, TARGET, "OLD862")
        it.call("edit.undo")
        wait_for(lambda: it.read_tracks()[TARGET] == "T00018")
    names = it.read_tracks()
    before = {i: gain(it, names[i]) for i in NEAR}
    start = {"manual-selection": 1, "repeat-selection": TARGET, "automatic-rebank": 11,
             "ambiguous-prefix": 0, "wrong-cell": 0, "undo-stale": 0}[point]
    for i in (22, start):
        if it.ax.set(it.mixer_area(), "AXSelectedChildren", [strip(it, names[i])]):
            raise RuntimeError(f"cannot select strip {i}")
        wait_for(lambda: selected(it, names, i))
    time.sleep(.4)
    wanted = before[TARGET] + (1 if before[TARGET] < 480 else -1)
    log = it.out / "midi.txt"
    mark = log.stat().st_size
    incoming = it.out / "server.stderr"
    lcd_mark = incoming.stat().st_size
    old = list(it.get(it.app(), "AXWindows") or [])
    reply, refused = it.call("plugins.set_param_verified", dict(
        track=TARGET, insert=0, plugin="Channel EQ", param="peak_1_gain",
        unit="mcu_raw_ax_value", value=wanted, mode="duplicate_applyback", project_expected_path=str(it.copy)))
    time.sleep(.5)
    wire = [line[4:] for line in log.read_bytes()[mark:].decode().splitlines() if line.startswith("MCU:")]
    pots = [m for m in wire if m.startswith("B01")]
    restored = selected(it, names, start)
    banks = bank_cells(incoming.read_bytes()[lcd_mark:])
    progressed = (wire.count("902F7F") == 2 and len(banks) == 2 and
                  banks[0][2] == names[10] and banks[1][2] and banks[1][2] != banks[0][2] and
                  all(row[0] == names[index] for row, index in zip(banks, (8, 16))))

    for editor in it.get(it.app(), "AXWindows") or []:
        if editor not in old and not it.get(editor, "AXDocument") and not it.get(editor, "AXModal"):
            if any(it.get(e, "AXDescription") == "Peak 1 Gain" for e, _ in it.ax.walk(editor, 12)):
                it.ax.perform(it.get(editor, "AXCloseButton"), "AXPress")
                wait_for(lambda: editor not in (it.get(it.app(), "AXWindows") or []))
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

    def stop(number, frame):
        raise RuntimeError(f"signal {number}")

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
        it.call("mixer.bank", {"direction": "left"})
        wait_for(lambda: "connected LogicProMCP-MCU-Internal" in (out / "listen.log").read_text())
        prepare(it)
        with it.mixer_for_read():
            for point in POINTS:
                results[point] = measure(it, point)
    except Exception as exc:
        for point in POINTS:
            results.setdefault(point, (False, str(exc)))
    finally:
        signal.alarm(0)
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
                wait_for(lambda: it.read_document_count() == 0)
            shutil.rmtree(work)
        except Exception as exc:
            results[POINTS[-1]] = False, f"cleanup failed {exc}"
        it.record.close()
    for point, (ok, seen) in results.items():
        print(f"PASS {point}" if ok else f"FAIL {point} {str(seen).replace(chr(10), ' ')}")
    print(f"RESULT {sum(ok for ok, _ in results.values())}/{len(POINTS)}")


if __name__ == "__main__":
    main()
