#!/usr/bin/env python3
"""Run under LIVE.lock with no open documents and a debug binary for the OSC trace."""
import argparse
import plistlib
import re
import sys
import time
from pathlib import Path

from measure_306_candidates import remove_candidate
from probe_1921 import editor, owned
from probe_299 import call, independent, require, run, trace
from probe_306 import measure as audio_unit


def installed():
    for root in (Path("/Library"), Path.home() / "Library"):
        for path in root.glob("Audio/Plug-Ins/Components/iZ*.component/Contents/Info.plist"):
            for unit in plistlib.loads(path.read_bytes()).get("AudioComponents", []):
                maker, _, name = unit.get("name", "").partition(": ")
                if maker == "iZotope" and name and unit.get("type") in ("aufx", "aumf"):
                    yield name


def evidence(lines, start, plugin, rows, pages, proof):
    """Check the reported positions against incoming names and the actual boundary presses."""
    page, focus = 1, None
    names, moves = {}, []
    for i, line in enumerate(lines):
        fields = line.split(maxsplit=3)
        if len(fields) < 3:
            continue
        _, direction, address = fields[:3]
        value = fields[3].strip() if len(fields) == 4 else ""
        if direction == "T":
            if i >= start and address in ("/3/page+", "/3/page-"):
                moves.append([address[-1], None])
            continue
        if address == "/3/pluginname":
            focus = value.lstrip("*").split(" (")[0]
        if address == "/3/page#":
            page = int(float(value))
            if i >= start and moves:
                moves[-1][1] = page
        slot = re.fullmatch(r"/3/parname(\d+)", address)
        if i >= start and slot and focus == plugin and value not in ("", "-"):
            names[page, int(slot[1])] = value
    require(pages and rows and max((p for p, _ in names), default=0) == pages, ("page count", pages, moves))
    offset = rows[-1]["position"] - 16 if proof == "clamped_overlap" else 16 * (pages - 1)
    if proof == "clamped_overlap":
        shared = 16 * (pages - 1) - offset
        require(0 < shared < 16 and names.get((pages, 16))
                and any((pages, slot) in names for slot in range(1, shared + 1)), ("overlap", shared))
        for slot in range(1, shared + 1):
            require(names.get((pages, slot)) == names.get((pages-1, slot+16-shared)), ("overlap", slot))
    elif proof == "silent_forward_confirmed_by_round_trip":
        boundary = [["+", None], ["+", None], ["-", pages-1], ["+", pages]]
        require(any(moves[i:i+4] == boundary for i in range(len(moves))), ("boundary", moves))
    else:
        require(proof == "measured_layout", ("end unproved", proof))
    observed = {(offset if p == pages else (p-1)*16) + s: name for (p, s), name in names.items()}
    require(sorted(observed.items()) == [(r["position"], r["param"]) for r in rows],
            ("trace rows", len(observed), "reported", len(rows)))


def controls(it, table):
    owned(it)
    result = []
    element = table()
    for row in it.get(element, "AXRows") or it.ax.children(element):
        if it.get(row, "AXRole") != "AXRow":
            continue
        labels, values = [], []
        for child, _ in it.ax.walk(row, 8):
            role = it.get(child, "AXRole")
            if role == "AXStaticText":
                labels.append(str(it.get(child, "AXValue") or "").strip().rstrip(":"))
            if role in ("AXSlider", "AXCheckBox", "AXPopUpButton", "AXRadioButton"):
                values.append((role, it.get(child, "AXValue")))
        result.append((labels, values))
    require(result, "empty Controls table")
    it.note(controls=result)
    return result


def change_and_restore(it, table, ref, row):
    before = controls(it, table)
    key = "probe-2066-deep"
    change = dict(param=row["param"], position=row["position"], expected_before=row["control"],
                  unit="osc_control", value=1 if row["control"] < .5 else 0)
    try:
        it.call("plugins.apply_parameters_verified", dict(target_ref=ref, confirmed=True,
                idempotency_key=key, changes=[change]))
        time.sleep(.4)
        after = controls(it, table)
    finally:
        owned(it)
        it.call("plugins.undo_parameters_verified", dict(target_ref=ref, idempotency_key=key))
    time.sleep(.4)
    restored = controls(it, table)
    require(restored == before, "Controls did not return to baseline")
    require([r[0] for r in before] == [r[0] for r in after], "Controls layout changed")
    changed = [i for i, (a, b) in enumerate(zip(before, after)) if a != b]
    require(len(changed) == 1, ("changed Controls rows", changed))
    index = changed[0]
    require(index + 1 == row["position"] or row["param"] in before[index][0],
            ("unmatched Controls row", index + 1, before[index], row))
    require(all(v is not None for sample in (before, after) for _, v in sample[index][1]), "unread control")
    print("Controls", row["position"], before[index], "->", after[index], "->", restored[index])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--plugins", help="comma-separated effect names, e.g. Phat_FX,Step_FX")
    options = parser.parse_args()
    sys.argv[1:] = ["--binary", options.binary, "--out", options.out]
    units = set(installed())
    defaults = ["Phat FX", "Step FX", "Delay Designer", *sorted(units)]
    plugins = list(dict.fromkeys(n.strip().replace("_", " ") for n in options.plugins.split(",") if n.strip())) if options.plugins else defaults
    if not plugins:
        parser.error("provide at least one effect")
    points = [f"read {name}" for name in plugins]

    def measure(it, check):
        # Live.call normally waits only 90 seconds. These three commands have 300.
        send = it.send
        it.send = lambda method, params, limit=310: send(method, params, limit)
        attempted = False
        for plugin in plugins:
            point = f"read {plugin}"

            def inspect(table, slot):
                nonlocal attempted
                owned(it)
                it.call("system.refresh_cache")
                inventory = call(it, "plugins.get_inventory", track=0)
                ref, = [r["plugin_insert_ref"] for r in inventory["plugins"]
                        if r.get("occupied") and r.get("name") == slot and r.get("read_status") == "ok"]
                start = len(trace(it))
                then = time.monotonic()
                reply, _ = it.call("plugins.get_parameters_verified", dict(target_ref=ref))
                seconds = time.monotonic() - then
                rows, pages, proof = reply.get("parameters", []), reply.get("pages_read"), reply.get("end_proof")
                print(f"{plugin} rows={len(rows)} pages={pages} seconds={seconds:.2f} end={proof or reply.get('unread_reason')}")
                evidence(trace(it), start, slot, rows, pages, proof)
                if not attempted and len(rows) > 128:
                    attempted = True
                    points.append("deep change and undo")
                    with independent(it, points[-1]):
                        row = next(r for r in rows if r["position"] > 128 and r.get("control") is not None)
                        change_and_restore(it, table, ref, row)
                        check(points[-1], True, "")
                require(reply.get("complete"), reply.get("unread_reason"))

            with independent(it, point):
                if plugin in units:
                    audio_unit(it, set(), {}, maker="iZotope", plugin=plugin, inspect=inspect, remove=remove_candidate)
                else:
                    with editor(it, plugin) as window:
                        def table():
                            result, = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXTable"]
                            return result
                        inspect(table, plugin)
                check(point, True, "")
        if not attempted:
            print("No plug-in with more than 128 confirmed rows found.")

    return run(points, measure)


if __name__ == "__main__":
    sys.exit(main())
