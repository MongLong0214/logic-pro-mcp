#!/usr/bin/env python3
"""Run under LIVE.lock with the debug server and the published 32-track session."""
import argparse
import os
import re
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

from probe_862 import failure, wait_for
from probe_slot_kinds import owned, select_mode
from recipe_runner import Live, label_matches


def membership(it):
    area = it.mixer_area()
    rows = list(it.named_strips(area))
    children = it.get(area, "AXSelectedChildren")
    if children is None or not rows:
        raise RuntimeError("unreadable Mixer membership")
    selected = [i for i, (_, row) in enumerate(rows) if row in children]
    if len(selected) != len(children):
        raise RuntimeError("selected child outside Mixer census")
    return it.read_tracks_selected(), selected, [name for name, _ in rows]


def check(it, index):
    before, previous, labels = membership(it)
    name = it.read_tracks()[index]
    mark = len(it.read_surface_out())
    reply, refused = it.call("tracks.select", {"index": index})
    time.sleep(.25)
    after, selected, current = membership(it)
    presses = [m for m in it.read_surface_out()[mark:] if re.fullmatch("MCU:901[89A-F]7F", m)]
    seen = dict(before=before, after=after, mixer_before=previous, mixer_after=selected,
                labels=current, target_name=name, presses=presses, reply=reply)
    it.note(target=index, **seen)
    if (reply.get("state") == "B" or current != labels or len(previous) != 1
            or len(before) != 1 or len(selected) != 1 or len(after) != 1):
        return False, seen
    unchanged = before == after and previous == selected
    if index == 6:  # secondary header sharing strip 5
        ok = refused and not presses and unchanged
    elif refused:
        ok = unchanged and (not presses or reply.get("selection_restored") is True)
    else:
        ok = (after == [index] and len(selected) == 1 and current[selected[0]] == name
              and reply.get("state") == "A" and ((unchanged and not presses) or
                   presses == [f"MCU:90{24 + selected[0] % 8:02X}7F"]))
    return ok, seen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--project", type=Path, default=Path.home() / ".hermes/cache/logic-cto/astra/session-cache/Session.logicx")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="mcu-select-", dir=args.out.resolve()))
    it = Live(args.binary, out, False)
    it.L = SimpleNamespace(**vars(it.L))
    it.L.matches = lambda text, key: bool(text) and label_matches(text, it.labels[key])
    it.copy = out / "Select.logicx"
    opened = False
    results = {}

    def stop(number, frame):
        raise TimeoutError(f"signal {number}")

    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    signal.alarm(530)
    try:
        if it.osa("get count of documents") != "0":
            raise RuntimeError("close existing documents first")
        shutil.copytree(args.project, it.copy)
        it.listen()
        opened = True
        subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
        it.bring("com.apple.logic10")
        it.pinned_document = str(it.copy)
        it.ready()
        os.environ["LOGIC_MCP_DEBUG_ONLY_CHANNEL"] = "MCU"
        try:
            it.start()
        finally:
            os.environ.pop("LOGIC_MCP_DEBUG_ONLY_CHANNEL", None)
        it.ax.perform(owned(it), "AXRaise")
        with it.mixer_for_read():
            select_mode(it, "mixerPresentationTracks")
            names = it.read_tracks()
            if len(names) != 30:
                raise RuntimeError(f"expected 30 visible headers, saw {names}")
            area = it.mixer_area()
            it.ax.set(area, "AXSelectedChildren", [next(it.named_strips(area))[1]])
            wait_for("first header selected", it.read_tracks_selected, lambda v: v == [0])
            it.call("mixer.bank", {"direction": "left"})
            wait_for("MCU monitor", lambda: (out / "listen.log").read_text(),
                     lambda log: "connected LogicProMCP-MCU-Internal" in log)
            for index in range(len(names)):
                owned(it)
                results[f"header-{index}"] = check(it, index)
            banks = {seen["mixer_after"][0] // 8 for i, (ok, seen) in enumerate(results.values())
                     if ok and seen["presses"] and seen["after"] == [i] and seen["before"] != [i]}
            routed = (out / "server.stderr").read_text().count("atlas-channel track.select MCU")
            results["four-banks"] = (routed == len(names) and banks == set(range(4)),
                                     dict(verified_banks=sorted(banks), mcu_calls=routed))
    except Exception as exc:
        results["run"] = False, failure(it, exc)
    finally:
        signal.alarm(0)
        for process in (it.server, it.listener):
            if process:
                process.terminate()
                try:
                    process.wait(5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        try:
            if opened:
                if it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy:
                    it.osa("close front document saving no")
                wait_for("zero open documents", it.read_document_count, lambda n: n == 0)
            if it.copy.exists():
                shutil.rmtree(it.copy)
        except Exception as exc:
            results["cleanup"] = False, failure(it, exc)
        it.record.close()
    for point, (ok, seen) in results.items():
        print(f"PASS {point}" if ok else f"FAIL {point} {str(seen).replace(chr(10), ' ')}")
    passed = sum(ok for ok, _ in results.values())
    print(f"RESULT {passed}/{len(results)}")
    return int(passed != len(results))


if __name__ == "__main__":
    raise SystemExit(main())
