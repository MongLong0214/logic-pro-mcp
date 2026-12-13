"""Offline Chord Track fixtures. No application or UI access."""
import pathlib
import unittest

import probe_1588_chord_track as probe


class Fixture:
    app = "app"
    project = pathlib.Path("/example/chord.logicx")

    def __init__(self, english=False, statuses=(-25212,) * 4, mixed=False):
        self.statuses = iter(statuses)
        self.samples = 0
        self.mixed = mixed
        self.nested = False
        self.aggregates = dict(rail=["h3"], area=["selected-midi"], arrangement=["selected-midi"],
                               peer=["peer-audio"] if mixed else [])
        self.labels = dict(rail="Tracks header", tracks="Tracks contents", lane="Chord Track",
                           button="Create Chord") if english else dict(
            rail="트랙 헤더", tracks="트랙 콘텐츠", lane="코드 트랙", button="코드 생성")

    def same(self, a, b):
        return a == b

    def copy(self, element, key):
        return 0, "area"

    def value(self, element, key):
        roles = dict(window="AXWindow", rail="AXGroup", tracks="AXGroup", lane="AXLayoutArea",
                     button="AXButton", area="AXLayoutArea", peer="AXLayoutArea",
                     arrangement="AXLayoutArea")
        attrs = {"AXRole": roles.get(element, "AXLayoutItem"),
                 "AXDescription": self.labels.get(element, "h4" if element == "area" else element),
                 "AXDocument": self.project.as_uri(), "AXMain": True, "AXEnabled": True,
                 "AXSelected": element in ("selected-midi", "peer-audio"),
                 "AXHelp": "MIDI region" if element == "selected-midi" else "Audio region"}
        return {"status": 0, "value": attrs[key]}

    def elements(self, element, key):
        status = 0
        if element == "lane":
            self.samples += 1
            status = next(self.statuses)
        children = dict(app=["window"], window=["tracks", "rail", "lane", "button"],
                        tracks=["area", "peer"], area=["selected-midi"], peer=["peer-audio"] if self.mixed else [],
                        rail=["h1", "h2", "h3", "h4"])
        if self.nested:
            children["tracks"] = ["arrangement"]
            children["arrangement"] = ["area", "peer"]
        if key == "AXSelectedChildren":
            children = self.aggregates
        return {"status": status, "elements": None if status else children.get(element, [])}


class ChordTrackTests(unittest.TestCase):
    def test_measured_header_labels_and_unavailable_children(self):
        for english in (True, False):
            with self.subTest(english=english):
                ax = Fixture(english)
                result = probe.measure(ax, ax.project)
                self.assertEqual(result["first"], result["second"])
                self.assertEqual(ax.samples, 2)
                self.assertEqual(result["first"]["children_status"], -25212)
                self.assertIsNone(result["first"]["child_roles"])

    def test_readable_empty_children(self):
        ax = Fixture(statuses=(0,) * 4)
        self.assertEqual(probe.measure(ax, ax.project)["first"]["child_roles"], [])

    def test_alternating_status_is_not_stable(self):
        ax = Fixture(statuses=(0, -25212) * 2)
        with self.assertRaisesRegex(RuntimeError, r"0.*-25212"):
            probe.measure(ax, ax.project)

    def test_traversal_failure_keeps_status(self):
        ax = Fixture(statuses=(-25204,))
        with self.assertRaisesRegex(RuntimeError, "-25204"):
            probe.measure(ax, ax.project)

    def test_nested_selection_uses_the_outer_arrangement(self):
        ax = Fixture()
        ax.nested = True
        ax.aggregates.pop("area")
        self.assertEqual(probe.measure(ax, ax.project)["first"]["region_owner"], 4)

    def test_offscreen_peer_selection_is_not_exclusive(self):
        ax = Fixture()
        ax.aggregates["peer"] = ["offscreen-audio"]
        with self.assertRaises(RuntimeError):
            probe.measure(ax, ax.project)

    def test_aggregate_identity_is_required_even_at_the_same_count(self):
        for nested in (False, True):
            with self.subTest(nested=nested):
                ax = Fixture()
                ax.nested = nested
                ax.aggregates["arrangement" if nested else "area"] = ["unrelated-midi"]
                with self.assertRaises(RuntimeError):
                    probe.measure(ax, ax.project)

    def test_mixed_selection_is_not_one_region(self):
        ax = Fixture(mixed=True)
        with self.assertRaisesRegex(RuntimeError, "selected region"):
            probe.measure(ax, ax.project)


if __name__ == "__main__":
    unittest.main()
