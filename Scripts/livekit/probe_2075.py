#!/usr/bin/env python3
"""#2075: the tracks are read while the Mixer is shown in the main window. Run inside logic-run.sh, in Japanese first.

Every reading is taken twice: before and after the project's tempo mode was set once. On macOS 26.3 that is what makes
Logic replace elements while a program walks through its windows (LB-251); macOS 27.3.1 seems to do it from the start."""
from probe_299 import require, run

CASES = [(domains, navigate) for domains in (["tracks"], ["tracks", "strips"]) for navigate in (False, True)]


def name(when, domains, navigate):
    return f"{when}: {'+'.join(domains)}{' with navigation' if navigate else ''}"


WHEN = ("fresh", "tempo mode set")
POINTS = [name(w, d, n) for w in WHEN for d, n in CASES] + [f"{w}: regions" for w in WHEN]


def held(it):
    """How many of the rail's rows still answer after a walk through the window that holds them."""
    rows = it.headers()
    before = [it.get(r, "AXRole") for r in rows]
    count = sum(1 for _ in it.ax.walk(it.window(), 32))
    after = [it.get(r, "AXRole") for r in rows]
    again = it.headers()
    same = sum(a == b for a, b in zip(rows, again))
    print(f"walk of {count} elements: {sum(b is not None for b in before)}/{len(rows)} answered before, "
          f"{sum(a is not None for a in after)} after, {same} the same elements when fetched again", flush=True)


def measure(it, check):
    names = it.read_tracks()
    require(it.mixer_area() is not None, "the Mixer is not shown")
    for when in WHEN:
        if when != "fresh":
            reply, refused = it.call("project.tempo_mode", {"mode": "adapt", "confirmed": True})
            print("tempo mode:", refused, reply.get("state"), reply.get("error"), flush=True)
        it.bring(it.L.LOGIC_BUNDLE)
        held(it)
        for domains, navigate in CASES:
            body, refused = it.call("project.inspect_session", dict(domains=domains, allow_ui_navigation=navigate))
            tracks = body.get("tracks") or {}
            shown = (body.get("presentation_observation") or {}).get("mixer_visible")
            state = {k: tracks.get(k) for k in ("coverage", "reasons", "read_failure")}
            print(name(when, domains, navigate), state, "mixer", shown, flush=True)
            it.failures.pop(name(when, domains, navigate), None)
            ok = not refused and [r.get("name") for r in tracks.get("rows", [])] == names and shown is True
            if ok:
                check(name(when, domains, navigate), True, "")
            else:
                it.failures[name(when, domains, navigate)] = str((state, body.get("error"), body.get("hint")))[:300]
        body, refused = it.call("project.get_regions")
        regions = body.get("value") if "value" in body else body.get("regions")
        print(f"{when}: regions", refused, None if regions is None else len(regions), "seen", len(it.regions()), flush=True)
        if not refused and regions and len(regions) == len(it.regions()):
            check(f"{when}: regions", True, "")
        else:
            it.failures[f"{when}: regions"] = str(body)[:300]


if __name__ == "__main__":
    raise SystemExit(run(POINTS, measure, timeout=400))
