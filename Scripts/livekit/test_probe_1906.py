"""Offline checks for the background probe. No Logic process is required."""
from unittest import TestCase
from unittest.mock import Mock

import logic_live_ax as L
import probe_1906 as probe


class BackgroundTests(TestCase):
    def setUp(self):
        self.it = probe.Background.__new__(probe.Background)
        self.it.L = L
        self.it.point = "transport.play"
        self.it.note = Mock()
        self.it.window = lambda: "window"
        self.tree = {"window": ["toolbar"], "toolbar": ["views", "transport", "position"],
                     "views": ["other"], "transport": ["play"], "position": ["bar"]}
        self.fields = {
            "toolbar": dict(AXRole="AXToolbar"),
            "views": dict(AXRole="AXGroup", AXDescription="Control Bar"),
            "other": dict(AXRole="AXCheckBox", AXDescription="Mixer", AXValue=0),
            "transport": dict(AXRole="AXGroup"),
            "play": dict(AXRole="AXCheckBox", AXIdentifier="controlBar/playButton", AXValue=1),
            "position": dict(AXRole="AXGroup", AXDescription=L.label("playheadPositionGroupLabel")[1][0]),
            "bar": dict(AXRole="AXSlider", AXDescription=L.label("barSliderLabel")[1][0], AXValue=7)}
        self.it.get = lambda node, key: self.fields.get(node, {}).get(key)
        ax = self.it.ax = Mock()
        ax.children = lambda node: self.tree.get(node, [])
        ax.value = self.it.get
        ax.walk = lambda node, depth, level=0: L.AX.walk(ax, node, depth, level)

    def test_transport_and_lcd_in_separate_groups(self):
        self.assertTrue(self.it.button("Play"))
        self.assertEqual(self.it.read_bar(), 7)

    def test_ambiguous_control_logs_both_values(self):
        self.tree["views"].append("play")
        with self.assertRaises(ValueError):
            self.it.button("Play")
        self.assertEqual(len(self.it.note.call_args.kwargs["toolbar"]), 3)

    def test_duplicate_uses_the_editors_numeric_value(self):
        self.assertEqual(probe.OFFLINE["file.region_duplicate"],
                         [dict(field="region_duplicate", region="#1", value=53760)])

    def test_batches_cover_each_point_once(self):
        self.assertCountEqual([point for batch in probe.BATCHES.values() for point in batch],
                              list(probe.OFFLINE) + probe.POINTS)
