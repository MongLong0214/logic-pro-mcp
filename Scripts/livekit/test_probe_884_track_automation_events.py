import unittest

import probe_884_track_automation_events as probe


class EventTests(unittest.TestCase):
    def test_dedicated_path_must_resolve_only_the_selected_track(self):
        names = ["Audio", "Piano", "Kit", "Keys"]
        probe.owner("Track Automation Root Folder:Keys", names, 3)
        for path, rail, index in [
            ("Keys", names, 3), ("Track Automation Root Folder:Kit", names, 3),
            ("Track Automation Root Folder:Keys", names + ["Keys"], 3),
            ("Track Automation Root Folder:", names, 3), ("", names, 5),
        ]:
            with self.assertRaises(RuntimeError):
                probe.owner(path, rail, index)

    def test_slider_identity_and_values_must_agree(self):
        self.assertEqual(probe.slider("AXSlider", 90, "90"), 90)
        self.assertEqual(probe.slider("AXSlider", 89.0, "89"), 89)
        for role, raw, display in [("AXSlider", 89.25, "89"), ("AXSlider", float("inf"), "89"),
                                   ("AXCell", 90, "90"), ("AXSlider", 90, "89"),
                                   ("AXSlider", True, "1"), ("AXSlider", None, "90")]:
            with self.assertRaises(RuntimeError):
                probe.slider(role, raw, display)

    def test_unavailable_array_never_means_zero_points(self):
        self.assertEqual(probe.array({"status": 0, "elements": []}), [])
        for status in (0, -25212, -25204):
            with self.assertRaises(RuntimeError):
                probe.array({"status": status, "elements": None})

    def test_exact_observed_position_keeps_bar_zero(self):
        self.assertEqual(probe.position("0 4 4 240 "), [0, 4, 4, 240])
        for text in ("1:0:0:0", "1 1 1", None, "x 1 1 1"):
            with self.assertRaises(RuntimeError):
                probe.position(text)


if __name__ == "__main__":
    unittest.main()
