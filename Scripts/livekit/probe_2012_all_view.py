#!/usr/bin/env python3
"""Run under LIVE.lock with a stopped disposable project already frontmost.
Leave Mixer open, stacks expanded and exactly one matching track/strip selected.
Repeat in Tracks and All, with List Editors closed and open (scroll Event List
off zero). Use a fresh output directory each time. No setup, pane or mode writes.
Only inspect_session drives Logic. Its temporary selection can affect regions.
"""
import argparse
import json
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from recipe_runner import Live
from probe_slot_kinds import modes, owned


def measure(it):
    import objc
    from Foundation import NSBundle

    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    window = owned(it)
    if it.front() != it.L.LOGIC_BUNDLE or it.get(it.app(), "AXMainWindow") != window:
        raise RuntimeError("expected the specified project frontmost")
    mixer, = it.project_mixers(window)
    headers = it.headers()
    pane = it.pane("listEditors")
    if pane is None:
        raise RuntimeError("List Editors state unavailable")

    def strips():
        return [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]

    def axes():
        # Mirror mixerViewportPosition. Native bars can be absent from AXChildren.
        x, y, w, h = it.ax.frame(mixer)
        a, b, c, d = it.ax.frame(window)
        left, top, right, bottom = max(a, x), max(b, y), min(a+c, x+w), min(b+d, y+h)
        for px, py in [((left+right)/2, bottom-7), (right-7, (top+bottom)/2)]:
            status, hit = api["AXUIElementCopyElementAtPosition"](it.app(), px, py, None)
            for _ in range(5):
                if status or hit is None or hit == window:
                    break
                if it.get(hit, "AXRole") == "AXScrollBar":
                    yield hit
                    break
                hit = it.get(hit, "AXParent")

    def bars():
        return [e for e, _ in it.ax.walk(window, 32) if it.get(e, "AXRole") == "AXScrollBar"]

    def sample(controls, full=False):
        rows = strips()
        selected = it.get(mixer, "AXSelectedChildren") or []
        frame = it.ax.frame
        return dict(headers=[i for i, e in enumerate(headers) if it.get(e, "AXSelected") == 1],
                    child=[rows.index(e) if e in rows else -1 for e in selected],
                    selected_frames=[frame(e) for e in selected],
                    viewport=frame(mixer), first=frame(rows[0]) if rows else None,
                    axes=[(frame(e), it.get(e, "AXValue")) for e in axes()],
                    scroll=[(frame(e), it.get(e, "AXValue"), it.get(e, "AXEnabled")) for e in controls],
                    frames=[frame(e) for e in rows] if full else None)

    with ThreadPoolExecutor(max_workers=1) as pool, (it.out / "viewport.jsonl").open("w") as log:
        for run in range(2):
            owned(it)
            controls = bars()
            before = sample(controls, True)
            mode = modes(it)[0]
            lists = it.get(pane, "AXValue")
            focus = it.get(it.app(), "AXFocusedUIElement")
            if len(before["headers"]) != 1 or len(before["child"]) != 1 or -1 in before["child"]:
                raise RuntimeError("singleton selection required")
            start = time.monotonic()

            def emit(**fields):
                print(json.dumps(dict(run=run, seconds=time.monotonic()-start, **fields)), file=log, flush=True)

            emit(before=before, mode=mode, lists=lists)
            call = pool.submit(it.call, "project.inspect_session", {"allow_ui_navigation": True})
            while not call.done():
                emit(sample=sample(controls))
                time.sleep(.025)
            reply, refused = call.result()
            time.sleep(.3)
            owned(it)
            final_controls = bars()
            after = sample(final_controls, True)
            restored = (controls == final_controls and before == after and mode == modes(it)[0] and lists == it.get(pane, "AXValue")
                        and focus == it.get(it.app(), "AXFocusedUIElement") and headers == it.headers())
            rows = (reply.get("strips") or {}).get("rows", [])
            summary = dict(restored=restored, refused=refused, count=len(rows),
                           refs=sum(bool(r.get("mixer_strip_ref")) for r in rows),
                           effects=reply.get("ui_effects"), error=reply.get("error"))
            emit(after=after, **summary)
            print(json.dumps(summary))
            if not restored:
                raise RuntimeError("changed state, stopping before another inspection")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    args.out.mkdir(parents=True)
    it = Live(args.binary, args.out, False)
    it.copy = args.project.resolve(strict=True)
    it.pinned_document = str(it.copy)
    try:
        it.start()
        measure(it)
    finally:
        if it.server:
            it.server.stdin.close()
            it.server.wait(15)
        it.record.close()


if __name__ == "__main__":
    main()
