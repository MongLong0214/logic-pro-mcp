import pathlib
import tempfile
import unittest
from collections import Counter
from unittest.mock import Mock, patch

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
    name = "오디오 1"

    def __init__(self, project):
        self.project = project
        self.nodes = dict(arrange=["rail", "contents"], rail=["h1", "h2", "h3", "h4"],
                          contents=["lane"], lane=["source"], edit_window=["mode", "show", "detail"],
                          detail=["clip"], clip=["left", "right"])
        self.pass_number = 0
        self.reads = Counter()
        self.swap = False
        self.swap_attributes = False
        self.editor_selected = True
        self.start = 12
        self.help_override = None
        self.ax = Mock()
        self.cf = Mock()
        self.ax.AXUIElementCopyAttributeNames.side_effect = self.copy_names

    def copy_names(self, item, pointer):
        # The bridge converts this synthetic reference to one of two attribute sets.
        special = "left" if self.swap_attributes and self.pass_number == 2 else "right"
        pointer._obj.value = 2 if self.swap_attributes and item == special else 1
        return 0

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
        if self.swap and item == empty:
            return {"status": -25212, "elements": None}
        return {"status": 0, "elements": self.nodes.get(item, [])}

    def value(self, item, key):
        self.reads[item, key] += 1
        roles = dict(arrange="AXWindow", edit_window="AXWindow", rail="AXGroup", contents="AXGroup",
                     lane="AXLayoutArea", replacement="AXLayoutArea", detail="AXLayoutArea", mode="AXPopUpButton",
                     show="AXCheckBox", left="AXHandle", right="AXHandle")
        names = dict(rail="트랙 헤더", contents="트랙 콘텐츠", h1="track-one", lane="track-one", replacement="track-one",
                     detail="track-one", clip=self.name, source=self.name, strip=self.name, twin=self.name)
        start = 12 if item == "source" else self.start
        help_text = self.help_override or f"리전은 {start} 마디 에서 시작하여 13 마디 에서 끝납니다., 오디오 리전."
        data = {"AXRole": roles.get(item, "AXLayoutItem"), "AXDescription": names.get(item, item),
                "AXDocument": self.project.as_uri(), "AXMain": item == "edit_window",
                "AXSelected": True if item == "source" else self.editor_selected,
                "AXValue": "Flex Pitch" if item == "mode" else 1, "AXEnabled": True,
                "AXHelp": "Flex 보기/가리기" if item == "show" else help_text}
        return {"status": 0, "value": data[key]}


class EditorTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.ax = Fixture(pathlib.Path(directory.name).resolve() / "Mono.logicx")
        self.ax.project.mkdir()

    def capture(self):
        names = {1: ["AXRole"], 2: ["AXRole", "AXHelp"]}
        with patch.object(probe.cb, "to_python", side_effect=names.__getitem__):
            return probe.observe(self.ax, self.ax.project, self.ax.name)

    def test_main_window_and_flex_state_require_typed_answers(self):
        for item, key, bad in (("arrange", "AXMain", None), ("arrange", "AXMain", 0),
                               ("edit_window", "AXMain", "false"), ("mode", "AXEnabled", "false"),
                               ("mode", "AXEnabled", 1), ("show", "AXValue", 1.0)):
            with self.subTest(item=item, key=key, bad=bad):
                self.ax = Fixture(self.ax.project)
                original = self.ax.value

                def read(element, attribute):
                    answer = original(element, attribute)
                    if (element, attribute) == (item, key):
                        return {"status": -25212 if bad is None else 0, "value": bad}
                    return answer

                self.ax.value = read
                with self.assertRaises(RuntimeError):
                    self.capture()

    def test_matching_lane_name_cannot_move_the_source_to_track_two(self):
        self.ax.nodes["contents"].insert(0, "replacement")
        with self.assertRaisesRegex(RuntimeError, "source lane"):
            self.capture()

    def test_lost_selection_during_second_control_read(self):
        for target in ("rail", "source", "clip"):
            with self.subTest(target=target):
                self.ax = Fixture(self.ax.project)
                value, elements = self.ax.value, self.ax.elements

                def changed():
                    return self.ax.reads["mode", "AXEnabled"] == 2

                def read(item, key):
                    if changed() and item == target and key == "AXSelected":
                        return {"status": 0, "value": False}
                    return value(item, key)

                def children(item, key):
                    if changed() and item == target and key == "AXSelectedChildren":
                        return {"status": 0, "elements": ["h2"]}
                    return elements(item, key)

                self.ax.value, self.ax.elements = read, children
                with self.assertRaisesRegex(RuntimeError, "Selection changed"):
                    self.capture()

    def test_first_lane_and_header_must_still_be_first_after_control_reads(self):
        for group in ("rail", "contents"):
            with self.subTest(group=group):
                self.ax = Fixture(self.ax.project)
                original = self.ax.elements

                def children(item, key):
                    if (item == group and key == "AXChildren"
                            and self.ax.reads["mode", "AXEnabled"] == 2):
                        return {"status": 0, "elements": ["replacement", *self.ax.nodes[group]]}
                    return original(item, key)

                self.ax.elements = children
                with self.assertRaisesRegex(RuntimeError, "Changing editor"):
                    self.capture()

    def test_late_region_changes_cannot_reuse_the_original_selection(self):
        for region, lane in (("source", "lane"), ("clip", "detail")):
            for change in ("twin", "position", "name", "lane"):
                with self.subTest(region=region, change=change):
                    self.ax = Fixture(self.ax.project)
                    original = self.ax.value

                    def read(item, key):
                        result = original(item, key)
                        if self.ax.reads["mode", "AXEnabled"] == 2:
                            if change == "twin" and (item, key) == ("mode", "AXEnabled"):
                                self.ax.nodes[lane].append("twin")
                            if change == "position" and (item, key) == (region, "AXHelp"):
                                result["value"] = result["value"].replace("12", "11")
                            if change == "name" and (item, key) == (region, "AXDescription"):
                                result["value"] = "Other"
                            if change == "lane" and (item, key) == (lane, "AXDescription"):
                                result["value"] = "track-two"
                        return result

                    self.ax.value = read
                    with self.assertRaises(RuntimeError):
                        self.capture()

    def test_stale_selection_cannot_hide_a_detached_region(self):
        for region, lane in (("source", "lane"), ("clip", "detail")):
            for drift in ("parent", "children", "duplicate"):
                with self.subTest(region=region, drift=drift):
                    self.ax = Fixture(self.ax.project)
                    copy, elements = self.ax.copy, self.ax.elements

                    def changed():
                        return self.ax.reads["mode", "AXEnabled"] == 2

                    def parent(item, key):
                        if changed() and item == region and key == "AXParent" and drift == "parent":
                            return 0, "replacement"
                        return copy(item, key)

                    def children(item, key):
                        if changed() and item == lane and key == "AXChildren" and drift != "parent":
                            return {"status": 0, "elements": [region, region] if drift == "duplicate" else ["twin"]}
                        return elements(item, key)

                    self.ax.copy, self.ax.elements = parent, children
                    with self.assertRaisesRegex(RuntimeError, "Region attachment changed"):
                        self.capture()

    def test_same_path_replacement_during_second_capture_is_rejected(self):
        original = self.ax.elements

        def replace(item, key):
            answer = original(item, key)
            if item == "edit_window" and self.ax.pass_number == 2:
                project = self.ax.project
                project.rename(project.with_name("Original.logicx"))
                project.mkdir()
            return answer

        self.ax.elements = replace
        with self.assertRaisesRegex(RuntimeError, "Project package changed"):
            self.capture()

    def test_same_named_mixer_strip_does_not_hide_the_region(self):
        self.ax.nodes["arrange"].append("strip")
        result = self.capture()["editor"]
        self.assertEqual(result["region_child_roles"], ["AXHandle", "AXHandle"])
        self.assertFalse(result["region_identity_proven"])

    def test_same_label_replacement_source_lane_is_not_stable(self):
        original = self.ax.elements

        def read(item, key):
            if item == "contents" and self.ax.pass_number == 1:
                self.ax.nodes[item] = ["replacement"]
                self.ax.nodes["replacement"] = self.ax.nodes.pop("lane")
            return original(item, key)

        self.ax.elements = read
        with self.assertRaisesRegex(RuntimeError, "Changing editor"):
            self.capture()

    def test_repeated_sibling_cannot_stand_in_for_four_headers(self):
        self.ax.nodes["rail"][-1] = "h2"
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_track_identity_must_survive_the_last_control_read(self):
        for header, label in (("h1", "renamed"), ("h2", "track-one"), ("h3", None)):
            with self.subTest(header=header, label=label):
                self.ax = Fixture(self.ax.project)
                original = self.ax.value

                def read(item, key):
                    if (item, key) == (header, "AXDescription") and self.ax.reads["mode", "AXEnabled"] == 2:
                        return {"status": 0, "value": label}
                    return original(item, key)

                self.ax.value = read
                with self.assertRaises(RuntimeError):
                    self.capture()

    def test_replaced_sibling_cannot_keep_the_old_track_census(self):
        original = self.ax.elements

        def children(item, key):
            if (item, key) == ("rail", "AXChildren") and self.ax.reads["mode", "AXEnabled"] == 2:
                return {"status": 0, "elements": ["h1", "new", "h3", "h4"]}
            return original(item, key)

        self.ax.elements = children
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_unknown_sibling_label_cannot_establish_uniqueness(self):
        original = self.ax.value

        def read(item, key):
            if (item, key) == ("h2", "AXDescription"):
                return {"status": -25212, "value": None}
            return original(item, key)

        self.ax.value = read
        with self.assertRaisesRegex(RuntimeError, "Ambiguous track"):
            self.capture()

    def test_filtered_arrange_nodes_consume_the_traversal_budget(self):
        # The fixture has nine Arrange nodes including the window. AXHandle
        # children require a role read even though the census discards them.
        self.ax.nodes["arrange"].extend(["left"] * (1500 - 9))
        self.assertEqual(self.capture()["stable_observations"], 2)
        self.ax.nodes["arrange"].append("right")
        self.ax.reads.clear()
        with self.assertRaisesRegex(RuntimeError, "Observation budget exceeded"):
            self.capture()
        self.assertEqual(self.ax.reads["right", "AXRole"], 0)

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

    def test_transient_second_contents_group_cannot_hide_a_selected_twin(self):
        self.ax.nodes["arrange"].append("more_tracks")
        self.ax.nodes.update(more_tracks=["other_lane"], other_lane=["twin"])
        original = self.ax.value

        def read(item, key):
            result = original(item, key)
            if item == "more_tracks":
                if key == "AXRole":
                    result["value"] = "AXGroup"
                if key == "AXDescription":
                    if self.ax.reads[item, key] % 2 == 0:
                        return {"status": -25212, "value": None}
                    result["value"] = "트랙 콘텐츠"
            if item == "other_lane":
                if key == "AXRole":
                    result["value"] = "AXLayoutArea"
                if key == "AXDescription":
                    result["value"] = "track-one"
            return result

        self.ax.value = read
        with self.assertRaisesRegex(RuntimeError, "track contents, found 2"):
            self.capture()
        self.assertEqual(self.ax.reads["more_tracks", "AXDescription"], 1)

    def test_unstable_lane_must_not_hide_a_selected_twin(self):
        for lane in ("lane", "detail"):
            with self.subTest(lane=lane):
                self.ax = Fixture(self.ax.project)
                self.ax.nodes[lane].append("twin")
                original = self.ax.value

                def read(item, key):
                    result = original(item, key)
                    if item == lane and key == "AXDescription" and self.ax.reads[item, key] % 2 == 0:
                        return {"status": -25212, "value": None}
                    return result

                self.ax.value = read
                with self.assertRaisesRegex(RuntimeError, "found 2"):
                    self.capture()
                self.assertEqual(self.ax.reads[lane, "AXDescription"], 1)

    def test_equal_prefixes_without_a_position_are_rejected(self):
        for prefix in ("선택됨", "리전은 12 마디 에서 시작하여", "리전은 여기에서 시작하여 거기에서 끝납니다."):
            with self.subTest(prefix=prefix):
                self.ax.help_override = prefix + ", 오디오 리전."
                with self.assertRaises(RuntimeError):
                    self.capture()

    def test_measured_bar_and_beat_format(self):
        self.ax.help_override = "리전은 12 마디 에서 시작하여 13 마디 3 비트 에서 끝납니다., 오디오 리전."
        self.assertTrue(self.capture()["editor"]["matching_position_text"])

    def test_swapped_attribute_sets_with_equal_totals(self):
        self.ax.swap_attributes = True
        with self.assertRaisesRegex(RuntimeError, "Changing editor"):
            self.capture()

    def test_other_region_on_the_same_lane_must_be_unselected(self):
        for lane in ("lane", "detail"):
            for phase in ("opening", "closing", "stable"):
                for flag in (True, None, 0, False):
                    with self.subTest(lane=lane, phase=phase, flag=flag):
                        self.ax = Fixture(self.ax.project)
                        self.ax.nodes[lane].append("other")
                        original = self.ax.value

                        def read(item, key):
                            if (item, key) == ("other", "AXSelected"):
                                closing = self.ax.reads["mode", "AXEnabled"] == self.ax.pass_number
                                active = phase == "stable" or closing == (phase == "closing")
                                return {"status": 0, "value": flag if active else False}
                            return original(item, key)

                        self.ax.value = read
                        if flag is False:
                            self.capture()
                        else:
                            with self.assertRaisesRegex(RuntimeError, "selection"):
                                self.capture()

    def test_duplicate_selected_editor_regions(self):
        self.ax.nodes["detail"].append("twin")
        with self.assertRaises(RuntimeError):
            self.capture()


if __name__ == "__main__":
    unittest.main()
