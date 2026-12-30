#!/usr/bin/env python3
"""Measure retained-row actions on fresh fixture copies, under LIVE.lock."""
import argparse
from functools import lru_cache
from pathlib import Path
import signal
import subprocess
import time

from measure_2000 import B, PATCH, Live, browser, project, require, row_name, select, skip_tables, snapshot, targets


def attempt(it, start, way):
    elements = targets(it)
    table, row = elements["table"], elements["row"]
    rows = list(it.get(table, "AXRows"))
    index = rows.index(row)
    panel, field, _ = browser(it)
    statuses = []

    def observe(step, seconds):
        end = time.monotonic() + seconds
        last = None
        while time.monotonic() < end:
            time.sleep(.12)
            try:
                state = snapshot(it)
            except (RuntimeError, ValueError, TypeError, StopIteration):
                continue
            require(state["names"] == start["names"] and state["strip"] == B and state["selected"] == [B], state)
            values = state["settings"]
            if values != last:
                print(way, step, "Settings", values, flush=True)
                it.note(way=way, step=step, observed=state)
                last = values
            require(values[B] in (before[B], PATCH), f"unexpected intermediate Setting on B: {values}")
            require(values[:B]+values[B+1:] == before[:B]+before[B+1:], "LOADS_ELSEWHERE")
        require(last is not None, "unreadable Setting")
        return last

    before = start["settings"]
    print(way, "before", before, flush=True)
    if way == "clear":
        statuses.append(it.ax.set(table, "AXSelectedRows", []))
        observe("cleared", .5)
        selected = it.get(table, "AXSelectedRows")
        print("AXSelectedRows empty", selected is not None and not selected, flush=True)
        statuses.append(select(it, index, PATCH))
    elif way == "search":
        query = "8-Bit Grit"
        require(not it.ax.set(field, "AXValue", query) and not it.ax.perform(field, "AXConfirm"), "search failed")
        try:
            for _ in range(30):
                time.sleep(.1)
                current = it.get(table, "AXRows")
                if current is not None and 2 < len(current) < len(rows):
                    names = [row_name(it, r) for r in current[1:-1]]
                    print("search", len(current), names[:4], "retained hits", names.count(PATCH), flush=True)
                    chips = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXButton"
                             and it.get(e, "AXDescription") == query]
                    if (len(chips) == 1 and all(names) and PATCH not in names
                            and len(it.get(table, "AXRows") or []) == len(current)):
                        break
                    if PATCH in names or not all(names):
                        raise RuntimeError("retained or unreadable row after search")
            else:
                raise RuntimeError("no proof row left")
            observe("absent", .4)
        finally:
            chip, = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXButton"
                     and it.get(e, "AXDescription") == query]
            require(not it.ax.perform(chip, "AXPress"), "chip removal failed")
        for _ in range(40):
            time.sleep(.1)
            current = it.get(table, "AXRows")
            if current and len(current) == len(rows) and row_name(it, current[index]) == PATCH:
                break
        else:
            raise RuntimeError("row did not return")
        observe("returned", .4)
        statuses.append(select(it, index, PATCH))
    elif way in ("replace", "preview_current"):
        toggle, = [e for e in it.ax.children(panel) if it.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
        try:
            statuses.append(it.ax.perform(toggle, "AXPress"))
            observe("off", .5)
            require(it.get(toggle, "AXValue") == 0, "not off")
            if way == "preview_current":
                current, = [i for i, r in enumerate(rows) if row_name(it, r) == before[B]]
                require(it.get(toggle, "AXValue") == 0 and snapshot(it)["selected"] == [B], "preview unsafe")
                statuses.append(select(it, current, before[B]))
                require(observe("preview", .6) == before, "preview changed Setting")
                require(list(it.get(table, "AXSelectedRows") or []) == [rows[current]], "preview not selected")
        finally:
            if it.get(toggle, "AXValue") == 0:
                statuses.append(it.ax.perform(toggle, "AXPress"))
            time.sleep(.2)
            require(it.get(toggle, "AXValue") == 1, "Replace not restored")
        require(observe("on", 1) == before, "switch changed Setting")
        statuses.append(select(it, index, PATCH))
    else:
        key, action = way
        statuses.append(it.ax.perform(elements[key], action))
    after = observe("after", 3.6)
    print(way, "LOADS_B_ONLY" if after[B] == PATCH else "LOADS_NOTHING" if after == before else "UNEXPECTED",
          statuses, after, flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, False)
    skip_tables(it)
    it.L.label = lru_cache(None)(it.L.label)
    def timeout(*_):
        raise SystemExit("measurement deadline")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(395)
    failed = False
    try:
        for number, way in enumerate(["preview_current", "search", "clear", *((key, action) for key in ("row", "cell0")
                                      for action in ("AXPress", "AXConfirm", "AXOpen")), "replace"], 1):
            try:
                with project(it, number) as start:
                    attempt(it, start, way)
            except Exception as error:
                print(way, "UNMEASURED", repr(error), flush=True)
                failed = True
    finally:
        signal.alarm(15)
        if it.server:
            it.server.stdin.close()
            try:
                it.server.wait(10)
            except subprocess.TimeoutExpired:
                it.server.kill()
                it.server.wait(3)
        it.record.close()
        signal.alarm(0)
    raise SystemExit(int(failed))


if __name__ == "__main__":
    main()
