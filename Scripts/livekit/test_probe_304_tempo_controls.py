"""Tempo probe guard checks on a synthetic pair of windows."""
from contextlib import nullcontext
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import probe_304_tempo_controls as probe
from live import exclusive


class Fixture:
    app = "application"
    project = Path("/Fixtures/Tempo.logicx")

    def __init__(self, hazard=None, after_action=False, drop_controls_at=None):
        self.hazard = hazard
        self.after_action = after_action
        self.drop_controls_at = drop_controls_at
        self.arrange_sheet_queries = 0
        self.actions = []
        self.tempo = 120
        self.reads = 0
        self.tree = dict(arrange=["container"], container=[], tempo_window=["grid", "label"],
                         grid=["tempo_row"], tempo_row=["p", "v", "t"], p=["position_text"],
                         v=["segments"], t=["timecode_text"], segments=list(range(7)))

    def exposed(self):
        return self.reads >= 2 and (not self.after_action or bool(self.actions))

    @staticmethod
    def same(a, b):
        return a == b

    def elements(self, item, key):
        if key == "AXWindows":
            return {"status": 0, "elements": ["arrange", "tempo_window"]}
        if key == "AXSheets":
            if item == "arrange":
                self.arrange_sheet_queries += 1
                if self.arrange_sheet_queries == self.drop_controls_at:
                    self.tree["segments"] = []
            return {"status": -25205, "elements": None}
        if key == "AXRows":
            self.reads += 1
        if item == "container" and self.exposed():
            if self.hazard == "sheet":
                return {"status": 0, "elements": ["dialog_sheet"]}
            if self.hazard == "unreadable":
                return {"status": -25204, "elements": None}
        return {"status": 0, "elements": self.tree.get(item, [])}

    def value(self, item, key):
        roles = dict(arrange="AXWindow", tempo_window="AXWindow", container="AXGroup",
                     dialog_sheet="AXSheet", grid="AXTable", tempo_row="AXRow", p="AXCell",
                     v="AXCell", t="AXCell", segments="AXGroup")
        desc = dict(label="Number of Items", position_text="1 1 1 1", segments=str(self.tempo),
                    timecode_text="01:00:00:00.00")
        attrs = {"AXRole": roles.get(item, "AXSlider" if isinstance(item, int) else "AXStaticText"),
                 "AXFrontmost": True, "AXDocument": self.project.as_uri(), "AXValue": "1 item",
                 "AXModal": item == "arrange" and self.hazard == "modal" and self.exposed(),
                 "AXSubrole": None, "AXDescription": desc.get(item, f"Segment {item}")}
        return {"status": 0, "value": attrs[key]}

    def perform(self, item, action):
        self.actions.append((item, action))
        self.tempo += -1 if action == "AXDecrement" else 1
        return 0


class TempoGuardTests(unittest.TestCase):
    def run_probe(self, ax, granted=True):
        args = ["probe", str(ax.project), "--disposable", "3"]
        claim = patch.object(exclusive, "claim", return_value=nullcontext(True)) if granted else nullcontext()
        with patch.object(sys, "argv", args), patch.object(probe.time, "sleep"), claim:
            return probe.measure(ax, ax.project)

    def test_clear_pair_allows_the_single_round_trip(self):
        ax = Fixture()
        self.assertTrue(self.run_probe(ax)["restored"])
        self.assertEqual(ax.actions, [(3, "AXDecrement"), (3, "AXIncrement")])

    def test_arrange_changed_after_discovery(self):
        for hazard in ("sheet", "modal", "unreadable"):
            with self.subTest(hazard=hazard):
                ax = Fixture(hazard)
                with self.assertRaises(RuntimeError):
                    self.run_probe(ax)
                self.assertEqual(ax.actions, [])

    def test_sheet_between_actions_stops_the_inverse(self):
        ax = Fixture("sheet", after_action=True)
        with self.assertRaises(RuntimeError):
            self.run_probe(ax)
        self.assertEqual(ax.actions, [(3, "AXDecrement")])

    def test_controls_lost_in_the_final_traversal_are_not_dispatched(self):
        # The third and seventh Arrange sheet queries open the forward and inverse final traversals.
        for drop_at, actions in ((3, []), (7, [(3, "AXDecrement")])):
            with self.subTest(drop_at=drop_at):
                ax = Fixture(drop_controls_at=drop_at)
                with self.assertRaises(RuntimeError):
                    self.run_probe(ax)
                self.assertEqual(ax.actions, actions)

    def test_without_a_live_lane_there_is_no_action(self):
        ax = Fixture()
        with patch.dict(os.environ, {"LPM_LIVE_LOCK": ""}):
            with self.assertRaises(RuntimeError):
                self.run_probe(ax, granted=False)
        self.assertEqual(ax.actions, [])


if __name__ == "__main__":
    unittest.main()
