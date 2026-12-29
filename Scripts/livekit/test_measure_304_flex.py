"""Offline checks for #304's Region disclosure and popup identification."""
import unittest
from unittest.mock import patch

from measure_304_flex import Flex, Measure
from measure_304_modes import control, current


class FlexMeasurementTests(unittest.TestCase):
    def test_uses_only_region_general_and_restores_its_own_disclosure(self):
        probe = Flex.__new__(Flex)
        button = {"AXRole": "AXButton", "AXDescription": "General", "AXValue": "Collapsed"}
        track = dict(button, AXDescription="Track, Audio 1")
        other = dict(button)
        nodes = [(button, 2), (track, 2), (other, 2)]
        probe.get = lambda e, k: e.get(k)
        self.children = lambda _: [button]
        probe.guard = lambda: None
        probe.borrowed = []
        probe.ax = self

        def perform(e, action):
            self.assertIs(e, button)
            self.assertEqual(action, "AXPress")
            e["AXValue"] = "Expanded" if e["AXValue"] == "Collapsed" else "Collapsed"
            return 0

        self.perform = perform
        with patch.object(Measure, "inspector", return_value=nodes), patch("time.sleep"):
            probe.toggle("General", True)
            probe.toggle("General", True)
            self.assertEqual(probe.borrowed, ["General"])
            probe.toggle(probe.borrowed.pop(), False)
        self.assertEqual(button["AXValue"], "Collapsed")
        self.assertEqual(other["AXValue"], "Collapsed")

    def test_mixed_value_does_not_supply_an_inverse(self):
        row = dict(AXRole="AXButton", AXDescription="Flex & Follow, —", AXTitle=None,
                   AXValue=None, AXValueDescription=None)
        entries = [dict(AXTitle=t, AXMenuItemMarkChar=None) for t in ("A", "B")]
        self.assertEqual(control([row], "flex"), [row])
        self.assertIsNone(current(row, entries))
        entries[1]["AXMenuItemMarkChar"] = "✓"
        self.assertEqual(current(row, entries), "B")
