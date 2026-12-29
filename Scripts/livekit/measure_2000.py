#!/usr/bin/env python3
"""Under LIVE.lock, with Logic running and no documents open. Use an empty output path."""
import argparse
from contextlib import contextmanager
from functools import lru_cache
import json
from pathlib import Path
import shutil
import signal
import subprocess
import time

from probe_2000 import browser, pane, prepare_tracks, skip_tables, snapshot
from probe_2001 import diagnose
from recipe_runner import FIXTURE, Live

PATCH = "Vintage Upright"
A, B = 2, 3


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


@contextmanager
def project(it, number):
    # Closing without saving discards every load, including each intermediate
    # patch. Do not trust Undo to restore the Browser selection.
    require(it.osa("get count of documents") == "0", "Logic must have no documents open")
    it.copy = it.out / f"Trial{number}.logicx"
    it.pinned_document = str(it.copy)
    it.held = None
    shutil.copytree(FIXTURE, it.copy)
    try:
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], timeout=20, check=True)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        if not it.server:
            it.start()
        prepare_tracks(it)
        require(it.read_tracks()[A:B+1] == ["Probe A", "Probe B"], "unexpected fixture order")
        it.call("tracks.select", dict(index=A))
        pane(it, "library", True)
        for _ in range(40):
            if it.read_library_visible() and len(it.get(browser(it)[2], "AXRows") or []) >= 200:
                break
            time.sleep(.1)
        else:
            raise RuntimeError("Browser did not show a populated patch table")
        initial = snapshot(it)
        require(initial["selected"] == [A] and initial["strip"] == A and not initial["filters"]
                and not initial["search"], initial)
        # Opening the Browser can fold the Mixer filters. Do not rely on a
        # second server selection to prime a disposable, already verified A.
        panel, _, table = browser(it)
        toggle, = [c for c in it.ax.children(panel) if it.get(c, "AXIdentifier") == "replaceOnSelectionButton"]
        expected = initial["settings"].copy()
        for patch in (["Studio Grand", PATCH] if initial["rows"] == [PATCH] else [PATCH]):
            rows = it.get(table, "AXRows")
            position = next(i for i, row in enumerate(rows) if row_name(it, row) == patch)
            state = snapshot(it)
            require(state["selected"] == [A] and state["strip"] == A and state["settings"] == expected
                    and it.get(toggle, "AXValue") == 1, state)
            require(not select(it, position, patch), "could not select " + patch)
            expected[A] = patch
            for _ in range(30):
                time.sleep(.15)
                state = snapshot(it)
                if state["settings"] == expected and state["rows"] == [patch]:
                    break
            else:
                raise RuntimeError(f"failed to prime {patch}: {state}")
        mixer, = it.project_mixers(it.window())
        strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
        require(state["names"] == initial["names"] and state["names"].count("Probe B") == 1
                and state["names"][B] == "Probe B" and it.strip(strips[B])["name"] == "Probe B", state)
        require(not it.ax.set(mixer, "AXSelectedChildren", [strips[B]]), "cannot select Probe B")
        time.sleep(.6)
        start = snapshot(it)
        expected = initial["settings"].copy()
        expected[A] = PATCH
        require(start["settings"] == expected and expected[B] == "Studio Grand"
                and start["rows"] == [PATCH] and start["selected"] == [B] and start["strip"] == B
                and not start["search"] and not start["filters"], start)
        yield start
    except Exception as error:
        diagnose(it, error)
        raise
    finally:
        it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
        require(it.osa("get count of documents") == "0", "could not confirm project closure")
        shutil.rmtree(it.copy)


def row_name(it, row):
    return next((it.get(k, "AXValue") for cell in it.ax.children(row) for k in it.ax.children(cell)
                 if it.get(k, "AXRole") == "AXStaticText" and it.get(k, "AXValue")), None)


def targets(it):
    panel, _, table = browser(it)
    toggle, = [e for e in it.ax.children(panel) if it.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
    require(it.get(toggle, "AXValue") == 1, "Replace on selection unavailable")
    row, = it.get(table, "AXSelectedRows")
    require(row_name(it, row) == PATCH, "retained row changed")
    cells = [c for c in it.ax.children(row) if it.get(c, "AXRole") == "AXCell"]
    require(cells, "no row cells")
    return {"row": row, **{f"cell{i}": c for i, c in enumerate(cells)}, "table": table}


def actions(it, elements):
    offered = []
    for key, element in elements.items():
        status, names = it.ax.f["AXUIElementCopyActionNames"](element, None)
        print("AXActionNames", key, status, list(names or []), flush=True)
        if status:
            print(key, "UNMEASURED AXActionNames", status, flush=True)
            continue
        offered.extend((key, name) for name in names)
    return offered


def select(it, index, expected):
    table = browser(it)[2]
    row = it.get(table, "AXRows")[index]
    require(row_name(it, row) == expected, "row changed")
    return it.ax.set(row, "AXSelected", True)


def search_round_trip(it, count):
    query = "zzprobe2000noresults8x3"
    panel, field, table = browser(it)
    require(it.ax.set(field, "AXValue", query) == 0 and it.ax.perform(field, "AXConfirm") == 0,
            "search not accepted")
    end = time.monotonic() + 4
    while time.monotonic() < end:
        rows = it.get(table, "AXRows")
        chips = [e for e, _ in it.ax.walk(panel, 12)
                 if it.get(e, "AXRole") == "AXButton" and it.get(e, "AXDescription") == query]
        if rows is not None and not rows and len(chips) == 1:
            break
        time.sleep(.1)
    else:
        raise RuntimeError("could not prove empty results")
    require(it.ax.perform(chips[0], "AXPress") == 0, "could not clear search")
    end = time.monotonic() + 4
    while time.monotonic() < end:
        if len(it.get(table, "AXRows") or []) == count and it.get(field, "AXValue") == "":
            return
        time.sleep(.1)
    raise RuntimeError("original results did not return")


def click(it, table, row, index, count):
    import Quartz as Q

    it.bring(it.L.LOGIC_BUNDLE)
    if row not in (it.get(table, "AXVisibleRows") or []):
        scroll = it.get(table, "AXParent")
        bar = it.get(scroll, "AXVerticalScrollBar")
        require(bar is not None, "no Browser scrollbar")
        visible = len(it.get(table, "AXVisibleRows") or [])
        value = (index - visible / 2) / max(1, count - visible)
        require(it.ax.set(bar, "AXValue", max(0., min(1., value))) == 0, "scroll refused")
        time.sleep(.4)
    require(row in (it.get(table, "AXVisibleRows") or []) and row_name(it, row) == PATCH, "row not visible")
    x, y, w, h = it.ax.frame(row)
    a, b, width, height = it.ax.frame(it.get(table, "AXParent"))
    left, top, right, bottom = max(a, x), max(b, y), min(x+w, a+width), min(y+h, b+height)
    require(right > left and bottom > top, "no visible intersection")
    point = ((left+right)/2, (top+bottom)/2)
    api = it.ax.f
    root = api["AXUIElementCreateSystemWide"]()
    status, hit = api["AXUIElementCopyElementAtPosition"](root, *point, None)
    require(status == 0, "hit test unavailable")
    for _ in range(8):
        if hit == row:
            break
        require(hit is not None, "wrong hit")
        hit = it.get(hit, "AXParent")
    require(hit == row and it.get(it.app(), "AXMainWindow") == it.window()
            and it.get(it.app(), "AXFrontmost") == 1, "wrong hit or focus")
    saved = Q.CGEventGetLocation(Q.CGEventCreate(None))
    try:
        for kind in (Q.kCGEventLeftMouseDown, Q.kCGEventLeftMouseUp):
            Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateMouseEvent(None, kind, point, Q.kCGMouseButtonLeft))
    finally:
        Q.CGWarpMouseCursorPosition(saved)
    return point


def trial(it, start, elements, way):
    table = elements["table"]
    rows = list(it.get(table, "AXRows"))
    index = rows.index(elements["row"])
    samples = []
    statuses = []

    def observe(status):
        statuses.append(status)
        began = time.monotonic()
        last = None
        while time.monotonic() - began < 3.6:
            time.sleep(.15)
            try:
                state = snapshot(it)
            except (ValueError, RuntimeError, StopIteration, TypeError):
                continue  # Mixer can be rebuilt during the load.
            elapsed = time.monotonic() - began
            if elapsed > 4:
                break
            last = state
            samples.append(dict(seconds=round(elapsed, 3), settings=state["settings"], names=state["names"],
                                selected=state["selected"], strip=state["strip"]))
        require(last is not None, "no complete strip reading within 4 s")
        return last

    def accounted(sample, allowed):
        return (sample["names"] == start["names"] and sample["selected"] == [B]
                and sample["strip"] == B and sample["settings"] in allowed)

    intermediate = None
    unexpected = False
    if isinstance(way, tuple):
        key, action = way
        original = it.overlays()
        try:
            final = observe(it.ax.perform(elements[key], action))
        finally:
            for popup in it.overlays():
                if popup not in original and not isinstance(popup, tuple) and it.get(popup, "AXRole") == "AXMenu":
                    it.ax.perform(popup, "AXCancel")
    elif way == "b_search":
        search_round_trip(it, len(rows))
        final = observe(select(it, index, PATCH))
    elif way == "c_neighbour":
        other = index+1 if index+1 < len(rows) else index-1
        name = row_name(it, rows[other])
        require(name and name not in (PATCH, start["settings"][B]), "indistinct neighbour")
        middle = observe(select(it, other, name))
        intermediate = middle["settings"]
        expected = start["settings"].copy()
        expected[B] = name
        unexpected = any(not accounted(s, (start["settings"], expected)) for s in samples)
        final = middle
        if not unexpected and intermediate == expected:
            boundary = len(samples)
            final = observe(select(it, index, PATCH))
            wanted = expected.copy()
            wanted[B] = PATCH
            unexpected = any(not accounted(s, (expected, wanted)) for s in samples[boundary:])
    elif way == "d_reopen":
        pane(it, "library", False)
        pane(it, "library", True)
        final = observe(select(it, index, PATCH))
    else:
        final = observe(click(it, table, elements["row"], index, len(rows)))

    before, after = start["settings"], final["settings"]
    wanted = before.copy()
    wanted[B] = PATCH
    if unexpected or any(s["names"] != start["names"] or s["settings"][:B]+s["settings"][B+1:] != before[:B]+before[B+1:]
           for s in samples):
        verdict = "LOADS_ELSEWHERE"
    elif after == wanted and (intermediate is None or intermediate[B] == name):
        verdict = "LOADS_B_ONLY"
    elif all(s["settings"] == before for s in samples):
        verdict = "LOADS_NOTHING"
    else:
        verdict = "LOADS_ELSEWHERE"
    detail = dict(names=start["names"], before=before, intermediate=intermediate, after=after, status=statuses)
    it.note(way=way, samples=samples, **detail)
    print(way, verdict, json.dumps(detail, ensure_ascii=False), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    import objc
    from Foundation import NSBundle

    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, False)
    skip_tables(it)
    it.L.label = lru_cache(None)(it.L.label)
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f, [
        ("AXUIElementCopyActionNames", b"i@o^@"), ("AXUIElementCreateSystemWide", b"@"),
        ("AXUIElementCopyElementAtPosition", b"i@ffo^@")])

    def timeout(*_):
        raise SystemExit("measurement deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(395)
    queue = ["b_search", "c_neighbour", "d_reopen", "e_click"]
    baseline = None
    number = 0
    failed = False
    try:
        while queue:
            number += 1
            with project(it, number) as start:
                elements = targets(it)
                if baseline is None:
                    baseline = start
                    queue[:0] = actions(it, elements)
                require(start == baseline, "different starting state")
                way = queue.pop(0)
                try:
                    trial(it, start, elements, way)
                except (RuntimeError, ValueError, IndexError, TypeError) as error:
                    failed = True
                    diagnose(it, error)
                    print(way, "UNMEASURED", str(error), flush=True)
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
