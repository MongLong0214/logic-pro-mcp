#!/usr/bin/env python3
"""Measure how a 60-track Mixer brings its middle strips into view: its scroll bar, its width buttons, a selection."""
import sys
import time

from probe_1688 import data, edit, fixture_edits, live_fixture, project, require, run, saved_rows
from probe_291 import graph_layout, scroll_mixer, settled


def hit_api():
    import objc
    from Foundation import NSBundle
    from logic_live_ax import HISERVICES
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(HISERVICES), api,
                             [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    return api["AXUIElementCopyElementAtPosition"]


def measure(it, results):
    source = edit(it, it.seed, "Input-60", fixture_edits(saved_rows(data(it.seed)), 60))
    source = live_fixture(it, source, 60)
    hit = hit_api()
    with project(it, source, "bar"):
        area = it.mixer_area()
        pane = it.get(area, "AXParent")
        kind = lambda e: [it.get(e, k) for k in ("AXRole", "AXOrientation", "AXValue", "AXDescription")] + [it.ax.frame(e)]
        it.note(area=it.ax.frame(area), pane=it.ax.frame(pane), pane_children=[kind(e) for e in it.ax.children(pane)],
                bar_attribute=str(it.get(pane, "AXHorizontalScrollBar")), window=it.ax.frame(it.window()))

        def picture(label):
            layout = graph_layout(it)
            x, _, width, _ = it.ax.frame(it.mixer_area())
            generic = lambda text: not text or it.L.matches(text, "outputPopupOutputSubmenuTitle")
            strips = it.strips()
            row = dict(at=label, first=layout[0][1], last=layout[-1][1], selected=[i for i, r in enumerate(layout) if r[2]],
                       tracks=it.read_tracks_selected(),
                       visible=[i for i, (_, (left, _, w, _), _) in enumerate(layout) if x <= left and left + w <= x + width],
                       undrawn=[i for i, s in enumerate(strips) if generic((s["output"] or {}).get("text", ""))])
            it.note(**row)
            print("BAR", row, flush=True)
            return row

        def bars(label):
            x, y, w, h = it.ax.frame(it.mixer_area())
            _, py, _, ph = it.ax.frame(it.get(it.mixer_area(), "AXParent"))
            wx, wy, ww, wh = it.ax.frame(it.window())
            right = min(x + w, wx + ww)
            found, seen = None, []
            for down in range(-22, int(max(py + ph, y + h) - (y + h)) + 4, 3):
                status, e = hit(it.app(), (x + right) / 2, y + h + down, None)
                row = [down, status, kind(e) if status == 0 and e else None]
                if status == 0 and e:
                    if it.get(e, "AXRole") == "AXValueIndicator":
                        e = it.get(e, "AXParent")
                        row.append(kind(e))
                    if it.get(e, "AXRole") == "AXScrollBar" and it.get(e, "AXOrientation") == "AXHorizontalOrientation":
                        found = e
                        row.append(["pane is parent", it.get(e, "AXParent") == pane])
                seen.append(row)
            it.note(bars=label, seen=seen)
            print("HITS", label, seen, flush=True)
            return found

        picture("start")
        bar = bars("start")
        for end in ("mixerScrollToOutputsMenuItem", "mixerTypeFilterAudio"):
            scroll_mixer(it, end)
            start = time.monotonic()
            for wait in (0, .3, .8, 1.5):
                time.sleep(max(0, start + wait - time.monotonic()))
                bar = bars(f"{end} {wait}") or bar
            picture(end)
        if bar is not None:
            home = it.get(bar, "AXValue")
            for value in (.3, .6, home):
                print("SET", value, it.ax.set(bar, "AXValue", value), flush=True)
                time.sleep(.5)
                picture(f"bar {value} reads {it.get(bar, 'AXValue')}")
        results["bar"] = bar is not None or "no bar to be hit"

        groups = [g for g, _ in it.ax.walk(it.get(it.mixer_area(), "AXParent"), 5) if it.get(g, "AXRole") == "AXRadioGroup"]
        it.note(groups=[[kind(b) for b in it.ax.children(g)] for g in groups])
        for group in groups:
            pair = it.ax.children(group)
            if len(pair) != 2:
                continue
            active = [i for i, b in enumerate(pair) if it.get(b, "AXValue") == 1]
            for i in ([1 - active[0], active[0]] if active else []):
                print("WIDTH", i, it.ax.perform(it.ax.children(group)[i], "AXPress"), flush=True)
                time.sleep(1)
                picture(f"width {i} " + str([it.get(b, "AXValue") for b in it.ax.children(group)]))

        held = [r for r, row in enumerate(graph_layout(it)) if row[2]]
        rows = lambda: [e for e in it.ax.children(it.mixer_area()) if it.get(e, "AXRole") == "AXLayoutItem"]
        for i in (30, 45, *held[:1]):
            print("SELECT", i, it.ax.set(it.mixer_area(), "AXSelectedChildren", [rows()[i]]), flush=True)
            time.sleep(.7)
            picture(f"selected {i}")
        results["measured"] = True


if __name__ == "__main__":
    raise SystemExit(run(["bar", "measured"], measure, description=__doc__, timeout_seconds=530))
