"""Offline LB-241 checks against a sheet read independently of the command."""
from types import SimpleNamespace
import unittest

import logic_live_ax
from probe_304 import inspector_menus, marker_question


class MarkerQuestionTests(unittest.TestCase):
    def setUp(self):
        self.nodes = [dict(AXRole="AXStaticText", AXValue=line) for line in
                      logic_live_ax.label("deleteManualFlexMarkers")[1][0].splitlines()]
        self.nodes.extend(dict(AXRole="AXButton", AXDescription=name) for name in ("OK", "Cancel"))
        self.it = SimpleNamespace(L=logic_live_ax, ax=SimpleNamespace(children=lambda sheet: sheet),
                                  get=lambda node, key: node.get(key))

    def test_menu_nested_beside_the_button(self):
        menu = dict(AXRole="AXMenu")
        self.it.ax.walk = lambda pane, depth: [(pane, 0), (dict(AXRole="AXButton"), 4), (menu, 5)]
        self.assertEqual(inspector_menus(self.it, dict(AXRole="AXGroup")), [menu])

    def test_requires_both_lines_and_finds_cancel_by_label(self):
        cancel, texts, buttons = marker_question(self.it, self.nodes)
        self.assertIs(cancel, self.nodes[-1])
        self.assertEqual(texts[0], "Delete Manual Flex Markers?")
        self.assertEqual(buttons, ["OK", "Cancel"])
        self.nodes[1]["AXValue"] = "Delete something else?"
        with self.assertRaises(RuntimeError):
            marker_question(self.it, self.nodes)

    def test_unexpected_action_is_not_the_question(self):
        self.nodes[-2]["AXDescription"] = "Save"
        with self.assertRaises(RuntimeError):
            marker_question(self.it, self.nodes)
