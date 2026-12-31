#!/usr/bin/env python3
"""Measure Scroll To leaves and reversible strip width on the disposable mixed session (English)."""
import sys

from probe_291 import graph_layout, scroll_mixer, settled
from probe_967 import observe, owned, run
from session_fixture import select_mode


def measure(it, check, info):
    select_mode(it, "mixerPresentationAll")
    original = observe(it)

    def sample(label):
        layout = settled(lambda: graph_layout(it))
        state = observe(it)
        if (any(state[key] != original[key] for key in ("tracks", "selected", "regions", "mixer", "mode"))
                or [s["name"] for s in state["strips"]] != [s["name"] for s in original["strips"]]):
            raise RuntimeError("population or selection changed")
        x, _, width, _ = it.ax.frame(it.mixer_area())
        visible = [i for i, (_, (left, _, w, _), _) in enumerate(layout) if x <= left and left + w <= x + width]
        inputs = [i for i, row in enumerate(state["strips"]) if row["input"]]
        it.note(bank=label, visible=visible, inputs=inputs, strip_width=layout[0][1][2])
        return visible, inputs, layout[0][1][2]

    matches = it.L.matches
    labels = {"instruments": ("Instruments", "Software Instruments"), "auxes": ("Auxes", "Aux"),
              "inputs": ("Inputs",)}
    it.L.matches = lambda text, key: text in labels[key] if key in labels else matches(text, key)
    for point in labels:
        try:
            scroll_mixer(it, "mixerTypeFilterAudio")
            home = sample("audio")
            scroll_mixer(it, point)
            bank = sample(point)
            scroll_mixer(it, "mixerTypeFilterAudio")
            back = sample("return")
            check(point, bank[0] != home[0] and back[0] == home[0], (home, bank, back))
        except TimeoutError:
            raise
        except Exception as exc:
            it.note(leaf=point, failure=str(exc))
    it.L.matches = matches

    def buttons():
        owned(it)
        pane = it.get(it.mixer_area(), "AXParent")
        groups = [it.ax.children(g) for g, _ in it.ax.walk(pane, 5)
                  if it.get(g, "AXRole") == "AXRadioGroup" and not it.get(g, "AXDescription")]
        pair, = [g for g in groups if len(g) == 2 and all(it.get(b, "AXRole") == "AXRadioButton" for b in g)]
        return pair

    before = sample("initial width")
    pair = buttons()
    active, = [i for i, b in enumerate(pair) if it.get(b, "AXValue") == 1]
    try:
        it.ax.perform(pair[1-active], "AXPress")
        changed = sample("other width")
    finally:
        it.ax.perform(buttons()[active], "AXPress")
    restored = sample("restored width")
    check("width", changed[2] != before[2] and restored[2] == before[2]
          and it.get(buttons()[active], "AXValue") == 1, (before, changed, restored))


if __name__ == "__main__":
    sys.argv.append("--wide-only")
    raise SystemExit(run([], None, variants=[("wide", ["instruments", "auxes", "inputs", "width"], measure)]))
