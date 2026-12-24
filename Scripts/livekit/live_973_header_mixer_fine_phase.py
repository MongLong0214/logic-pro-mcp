#!/usr/bin/env python3
"""Live measurement for #973: set_volume and set_pan land on the step of the header slider that was asked for.

Usage:  LPM_EVIDENCE_ROOT=/abs/path/outside/repo \
        python3 live_973_header_mixer_fine_phase.py <worktree> <full-40-char-head-sha>

Needs a disposable project open with playback stopped and track 0's automation off. Every call steers by
`target_ref`, every receipt is kept whole, and volume and pan are put back to where they started.

The product is the only reader of the header slider: System Events cannot address Logic's Track Headers
list (see live_543), so observed_raw is the product reading its own write, not an independent witness.
"""

import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evidence as E  # noqa: E402

WT = sys.argv[1] if len(sys.argv) > 1 else ""
HEAD = sys.argv[2] if len(sys.argv) > 2 else ""
if not WT or not HEAD:
    sys.exit(__doc__)

E.REPO = WT
E.BIN = f"{WT}/.build/release/LogicProMCP"
missing = E.have_tools()
if missing:
    sys.exit(f"cannot run: missing {missing}")

#: Logic 13's fader steps in tenths of a dB above -∞: position n (0...233) shows entry n (LB-107).
BANDS = [(-950, 50), (-600, 20), (-420, 10), (-300, 5), (-180, 2), (-60, 1), (61, 0)]
LEVELS = ["-∞"] + [f"{t / 10:.1f}" for (start, step), (end, _) in zip(BANDS, BANDS[1:]) for t in range(start, end, step)]

COVERS = ["Sources/LogicProMCP/Channels/AccessibilityChannel+Mixer.swift",
          "Sources/LogicProMCP/Channels/AccessibilityChannel+SliderSteps.swift"]
VOL, PAN = "set_volume", "set_pan"

# Steps from the slider's low end: the level itself for volume, for pan the centre is step 64 of 0...127.
STEPS = [
    (VOL, 147), (VOL, 151), (VOL, 98), (VOL, 40), (VOL, 20),
    (VOL, 5), (VOL, 200), (VOL, 229), (VOL, 120), (VOL, 173),
    (PAN, 71), (PAN, 57), (PAN, 0), (PAN, 127), (PAN, 33),
    (PAN, 99), (PAN, 65), (PAN, 63), (PAN, 90), (PAN, 64),
]
# Beside a rail: ten steps do not fit there, single ones do.
RAIL = [(VOL, 2, 3), (VOL, 231, 233), (PAN, 125, 127)]

MUTATION = ("AccessibilityChannel+SliderSteps.swift: return `.nearest` where `coarse` turns false, so no single "
            "step runs and a target between two tens is not reached")


def request(control, step):
    if control == VOL:
        return {"level_db": LEVELS[step]}
    return {"value": (step - 64) / (64 if step < 64 else 63)}


def landed(control, step, body):
    """State A on exactly that step."""
    if body.get("state") != "A":
        return False
    if control == VOL:
        return body.get("level_db") == LEVELS[step] and body.get("observed_raw") == step
    return (body.get("observed_raw") is not None and body.get("observed_raw") == body.get("target_raw")
            and abs(body.get("observed", 9) - request(PAN, step)["value"]) < 1e-6)


ev = E.Evidence(HEAD, os.environ["LPM_EVIDENCE_ROOT"])
d = E.Driver()

win = E.logic_window()
ev.check("973/precondition-logic-window", bool(win), "Logic's Tracks window is on screen",
         f"window={win!r}", None)
if not win:
    d.close()
    print(json.dumps(ev.write(), indent=1)); sys.exit(1)

d.tool("logic_tracks", "select", {"index": 0})
# Polled, because the first read after the server starts can precede the poller: measured on 12.3 it
# was `no_live_track_read_yet` with no rows, and 1.5 s later rows with no `track_ref` at all.
ref = None
for _ in range(20):
    rows = (d.resource("logic://tracks") or {}).get("data") or []
    ref = (rows[0] or {}).get("track_ref") if rows else None
    if ref:
        break
    time.sleep(1)
ev.check("973/precondition-track-0-by-reference", bool(ref),
         "track 0 has a target_ref, so no write depends on header order", f"target_ref={ref!r}", None)
if not ref:
    d.close()
    print(json.dumps(ev.write(), indent=1)); sys.exit(1)

# Waited for before the rail is located or captured, because Logic draws a surface-bank bar on the
# header once it binds this server's MCU ports, and that bar moves the row. Measured on 12.3
# (2026-09-24): the header's pixels changed in the same poll that `isConnected` and
# `registeredAsDevice` turned true, about 4 s after the server started, and changed back when it
# exited. A first capture taken before that differs from every later one with no write involved.
mcu = {}
for _ in range(40):
    state = d.resource("logic://mcu/state") or {}
    mcu = (state.get("data", state) if isinstance(state, dict) else {}).get("connection") or {}
    if mcu.get("isConnected") and mcu.get("registeredAsDevice"):
        break
    time.sleep(0.5)
bound = bool(mcu.get("isConnected") and mcu.get("registeredAsDevice"))
ev.check("973/precondition-the-mcu-surface-is-bound-before-the-first-capture", bound,
         "Logic has bound this server as its control surface, so every capture shows the same header",
         f"isConnected={mcu.get('isConnected')!r} registeredAsDevice={mcu.get('registeredAsDevice')!r}",
         None)
if not bound:
    d.close()
    print(json.dumps(ev.write(), indent=1)); sys.exit(1)

BAND, BAND_SUBJECT = ev.located_band("Tracks header")
ev.check("973/precondition-the-track-header-rail-was-located", BAND is not None and bool(BAND_SUBJECT),
         "the track-header rail, located by the AXDescription it carries",
         f"band={BAND!r} subject={BAND_SUBJECT!r}", None)
if BAND is None:
    d.close()
    print(json.dumps(ev.write(), indent=1)); sys.exit(1)

rec = ev.record_screen(seconds=150)
before = ev.shot("header-before", settle_region=BAND)
readings = []


def write(control, step, case):
    asked = request(control, step)
    body = d.tool("logic_mixer", control, {"target_ref": ref, **asked})
    body = body if isinstance(body, dict) else {"raw": str(body)}
    readings.append({"case": case, "control": control, "requested_step": step, **asked, "receipt": body})
    return body


original = {}
for control, field in ((VOL, "level_db_before"), (PAN, "observed_before")):
    probe = write(control, 173 if control == VOL else 64, "baseline")
    original[control] = probe.get(field)
ev.note("973/original-values", original)

try:
    for control, step in STEPS:
        body = write(control, step, "step")
        ev.check(f"973/{control}-lands-on-step-{step}", landed(control, step, body),
                 f"State A on step {step}, {request(control, step)}",
                 f"state={body.get('state')!r} level_db={body.get('level_db')!r} observed={body.get('observed')!r} "
                 f"observed_raw={body.get('observed_raw')!r}", MUTATION)

    for control, start, step in RAIL:
        first = write(control, start, "rail-start")
        body = write(control, step, "rail")
        ev.check(f"973/{control}-{start}-to-{step}-beside-a-rail",
                 landed(control, start, first) and landed(control, step, body),
                 f"from step {start}, State A on step {step}",
                 f"start_raw={first.get('observed_raw')!r} state={body.get('state')!r} "
                 f"observed_raw={body.get('observed_raw')!r}", MUTATION)

    moved = ev.shot("header-after-writes", settle_region=BAND)
    ev.visual("973/the-header-sliders-moved", before["file"], moved["file"], BAND, subject=BAND_SUBJECT,
              expect_change=True,
              why="the run leaves volume at step 233 and pan at 127 from about 173 and 64, so the header's own "
                  "pixels must differ; this is the witness that does not go through the product's readback")
finally:
    restored = {}
    for control in (VOL, PAN):
        if original.get(control) is not None:
            body = d.tool("logic_mixer", control, {
                "target_ref": ref, ("level_db" if control == VOL else "value"): original[control]})
            restored[control] = body.get("level_db" if control == VOL else "observed") if isinstance(body, dict) else None
ev.restored("973/volume-and-pan-put-back",
            all(restored.get(c) is not None and restored[c] == original[c] for c in (VOL, PAN)),
            f"original={original!r} restored={restored!r}")

ev.visual("973/the-header-is-back", before["file"], ev.shot("header-restored", settle_region=BAND)["file"],
          BAND, subject=BAND_SUBJECT, expect_change=False,
          why="volume and pan were written back to their starting values, so the rail must match its "
              "first capture")
ev.stop_recording(rec)

ev.note("973/readings", readings)
d.close()
out = ev.write()
print(json.dumps(out, indent=1))
sys.exit(0 if E.is_clean(out) else 1)
