#!/usr/bin/env python3
"""set_tempo in the language Logic runs in: every value lands, read from the control bar without the server."""
from probe_2001 import run

VALUES = (97, 97.5, 97.125, 88.8, 100)


def tempo_sliders(it):
    window = it.window()
    return [(it.get(e, "AXDescription"), it.get(e, "AXValue")) for e, _ in it.ax.walk(window, 12)
            if it.get(e, "AXRole") == "AXSlider"
            and it.L.matches(it.get(e, "AXDescription") or "", "tempoSliderLabel")]


def measure(it, check):
    """set_tempo in every interface language (#2036)."""
    before = tempo_sliders(it)
    if len(before) != 1:
        raise RuntimeError(f"need one tempo slider, saw {before}")
    start = float(before[0][1])
    windows = it.overlays()
    for value in (*VALUES, start):
        reply, refused = it.call("transport.set_tempo", {"bpm": value})
        seen = tempo_sliders(it)
        ok = (not refused and reply.get("state") == "A" and len(seen) == 1
              and abs(float(seen[0][1]) - value) < 0.0005 and it.overlays() == windows)
        name = "restored" if value == start else str(value)
        check(name, ok, [reply.get("state"), reply.get("error"), reply.get("hint"), seen, it.overlays()])


if __name__ == "__main__":
    raise SystemExit(run(measure, *map(str, VALUES), "restored"))
