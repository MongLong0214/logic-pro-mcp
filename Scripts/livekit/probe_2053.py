#!/usr/bin/env python3
"""Control bar readings on a disposable project. Run separately in English, Korean and French."""
import json

from probe_2001 import run
from probe_2036 import tempo_sliders
from recipe_runner import checkbox


def read(it, uri):
    reply = it.send("resources/read", {"uri": "logic://" + uri})
    return json.loads(reply["result"]["contents"][0]["text"])


def cycle(it):
    return [checkbox(it.get(e, "AXValue")) for e, _ in it.ax.walk(it.window(), 6)
            if it.get(e, "AXIdentifier") == "controlBar/cycleButton"]


def measure(it, check):
    original = {}
    initial = tempo_sliders(it), cycle(it)
    start = None
    try:
        it.customize_autopunch(None, options={"Tempo": False, "Cycle": False}, original=original)
        hidden = tempo_sliders(it), cycle(it)
        try:
            reply = read(it, "transport/state")
            state = reply["data"]["state"]
            check("hidden", reply.get("source") == "ax_live" and "isPlaying" in state and hidden == ([], [])
                  and not {"tempo", "isCycleEnabled", "observedCycleEnabled"} & state.keys(), [hidden, reply])
        except Exception as exc:
            check("hidden", False, repr(exc))
        it.customize_autopunch(None, options={"Tempo": True, "Cycle": True})
        slider, = tempo_sliders(it)
        start = float(slider[1])
        it.call("transport.set_tempo", {"bpm": 97})
        sliders, boxes = tempo_sliders(it), cycle(it)
        reply = read(it, "transport/state")
        state = reply["data"]["state"]
        live = reply.get("source") == "ax_live"
        check("tempo", live and len(sliders) == 1 and float(sliders[0][1]) == state.get("tempo") == 97, [sliders, reply])
        check("cycle", live and len(boxes) == 1 and boxes[0] is state.get("isCycleEnabled"), [boxes, reply])
    finally:
        try:
            if start is not None:
                it.call("transport.set_tempo", {"bpm": start})
        finally:
            if original:
                it.customize_autopunch(None, options=original)
                after = tempo_sliders(it), cycle(it)
                check("restored", after == initial, [initial, after])


if __name__ == "__main__":
    run(measure, "hidden", "tempo", "cycle", "restored")
