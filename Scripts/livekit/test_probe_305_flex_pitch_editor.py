import pathlib
import unittest
from collections import Counter
from unittest.mock import patch

import probe_305_flex_pitch_editor as probe


class ObservationTests(unittest.TestCase):
    def test_filename_alone_never_identifies_a_saved_copy(self):
        path = pathlib.Path("/Fixtures/Audio A.logicx")
        self.assertTrue(probe.project_url("file:///Fixtures/Audio%20A.logicx/", path))
        for url in (None, "file:///Elsewhere/Audio%20A.logicx", "file://host/Fixtures/Audio%20A.logicx",
                    "file:///Fixtures/Audio%20A.logicx?another"):
            self.assertFalse(probe.project_url(url, path))

    def test_no_value_is_distinct_from_a_readable_empty_array(self):
        self.assertIsNone(probe.children_result({"status": -25212, "elements": None}))
        self.assertEqual(probe.children_result({"status": 0, "elements": []}), [])
        for status in (0, -25204):
            with self.assertRaises(RuntimeError):
                probe.children_result({"status": status, "elements": None})

    def test_duplicate_editor_or_region_is_ambiguous(self):
        for matches in ([], [1, 2]):
            with self.assertRaises(RuntimeError):
                probe.only(matches, "audio region")


class Fixture:
    app = "application"
    project = pathlib.Path("/Fixtures/Mono.logicx")
    name = "오디오 1"

    def __init__(self):
        self.nodes = dict(arrange=["rail", "contents"], rail=["h1", "h2", "h3", "h4"],
                          contents=["lane"], lane=["source"], edit_window=["mode", "show", "detail"],
                          detail=["clip"], clip=["left", "right"])
        self.pass_number = 0
        self.reads = Counter()
        self.swap = False
        self.editor_selected = True
        self.start = 12

    @staticmethod
    def same(a, b):
        return a == b

    def copy(self, item, key):
        return 0, next(k for k, nodes in self.nodes.items() if item in nodes)

    def elements(self, item, key):
        if key == "AXWindows":
            return {"status": 0, "elements": ["arrange", "edit_window"]}
        if key == "AXSelectedChildren":
            return {"status": 0, "elements": ["h1"] if item == "rail" else self.nodes[item]}
        self.reads[item, key] += 1
        if item == "edit_window":
            self.pass_number += 1
        empty = "left" if self.swap and self.pass_number == 2 else "right"
        if item == empty:
            return {"status": -25212, "elements": None}
        return {"status": 0, "elements": self.nodes.get(item, [])}

    def value(self, item, key):
        self.reads[item, key] += 1
        roles = dict(arrange="AXWindow", edit_window="AXWindow", rail="AXGroup", contents="AXGroup",
                     lane="AXLayoutArea", detail="AXLayoutArea", mode="AXPopUpButton",
                     show="AXCheckBox", left="AXHandle", right="AXHandle")
        names = dict(rail="트랙 헤더", contents="트랙 콘텐츠", h1="track-one", lane="track-one",
                     detail="track-one", clip=self.name, source=self.name, strip=self.name, twin=self.name)
        start = 12 if item == "source" else self.start
        help_text = f"리전은 {start} 마디 에서 시작하여 13 마디 에서 끝납니다., 오디오 리전."
        data = {"AXRole": roles.get(item, "AXLayoutItem"), "AXDescription": names.get(item, item),
                "AXDocument": self.project.as_uri(), "AXMain": item == "edit_window",
                "AXSelected": True if item == "source" else self.editor_selected,
                "AXValue": "Flex Pitch" if item == "mode" else 1, "AXEnabled": True,
                "AXHelp": "Flex 보기/가리기" if item == "show" else help_text}
        return {"status": 0, "value": data[key]}


class EditorTests(unittest.TestCase):
    def setUp(self):
        self.ax = Fixture()

    def capture(self):
        with patch.object(probe, "attribute_names", return_value=["AXRole"]):
            return probe.observe(self.ax, self.ax.project, self.ax.name)

    def test_same_named_mixer_strip_does_not_hide_the_region(self):
        self.ax.nodes["arrange"].append("strip")
        result = self.capture()["editor"]
        self.assertEqual(result["region_child_roles"], ["AXHandle", "AXHandle"])
        self.assertFalse(result["region_identity_proven"])

    def test_one_read_per_capture(self):
        self.capture()
        for key in (("clip", "AXChildren"), ("mode", "AXValue"), ("show", "AXValue")):
            with self.subTest(key=key):
                self.assertEqual(self.ax.reads[key], 2)

    def test_swapped_child_statuses_with_equal_totals(self):
        self.ax.swap = True
        with self.assertRaisesRegex(RuntimeError, "Changing editor"):
            self.capture()

    def test_reordered_siblings_with_equal_values(self):
        self.ax.nodes["clip"] = ["left", "right"]
        original = self.ax.elements

        def read(item, key):
            if item == "clip" and self.ax.pass_number == 2:
                self.ax.nodes[item] = ["right", "left"]
            return original(item, key)

        self.ax.elements = read
        with self.assertRaisesRegex(RuntimeError, "Changing editor"):
            self.capture()

    def test_unselected_editor_region(self):
        self.ax.editor_selected = False
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_different_region_positions(self):
        self.ax.start = 8
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_duplicate_selected_editor_regions(self):
        self.ax.nodes["detail"].append("twin")
        with self.assertRaises(RuntimeError):
            self.capture()


if __name__ == "__main__":
    unittest.main()
