import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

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


class DedicatedList:
    app = "application"
    positions = ["0 4 4 240", "1 1 1 1", "1 4 4 240", "2 1 1 1"]
    titles = ["L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info"]

    def __init__(self, project, name="Keys"):
        self.name = name
        self.rename = self.change_mute = self.bad_flag = self.empty = False
        self.path_override = None
        self.project = project
        self.document = {}
        self.description_backed = False
        self.epoch = 0
        self.ax = Mock()
        self.cf = Mock()
        self.ax.AXUIElementIsAttributeSettable.return_value = 0
        self.headers = ["h1", "h2", "h3", "h4"]
        self.nodes = dict(arrange=["rail"], rail=self.headers, event_window=["event_path", "grid"],
                          titles=[f"title{i}" for i in range(8)])
        self.roles = dict(arrange="AXWindow", event_window="AXWindow", event_path="AXStaticText",
                          rail="AXGroup", grid="AXTable", mute_flag="AXCheckBox")
        self.desc = dict(rail="Tracks header", parameter_box="Automation Parameter", mode_box="Automation Mode")
        self.values = dict(parameter_box="Volume", mode_box="Read", mute_flag=1)
        for index, header in enumerate(self.headers):
            self.roles[header] = "AXLayoutItem"
            field = header + "_field"
            self.roles[field] = "AXTextField"
            self.nodes[header] = [field]
            self.values[field] = header
            self.desc[header] = f"Track ‘{header}’"
            row = f"r{index}"
            cells = [f"{row}c{i}" for i in range(8)]
            self.roles[row] = "AXRow"
            self.nodes[row] = cells
            for i, cell in enumerate(cells):
                self.roles[cell] = "AXCell"
                if i < 2:
                    continue
                field = cell + "_value"
                self.nodes[cell] = [field]
                self.roles[field] = ["AXGroup", "AXCell", "AXSlider", "AXSlider", "AXSlider", "AXCell"][i - 2]
                self.desc[field] = [self.positions[index], "Fader", "", "", "", "Volume"][i - 2]
                self.values[field] = [None, None, 1, 7, 90, None][i - 2]
        self.nodes["h4"] += ["parameter_box", "mode_box"]

    @staticmethod
    def same(left, right):
        return left == right

    def elements(self, item, key):
        nodes = self.nodes.get(item, [])
        if key == "AXWindows":
            nodes = ["arrange", "event_window"]
        if key == "AXRows":
            nodes = [] if self.empty else ["r0", "r1", "r2", "r3"]
            self.epoch += 1
        if key == "AXSelectedChildren":
            nodes = ["h4"]
        if item == "r0c1" and self.change_mute and self.epoch == 2:
            nodes = ["mute_flag"]
        if item == "r0c0" and self.bad_flag:
            return {"status": -25204, "elements": None}
        return {"status": 0, "elements": nodes}

    def copy(self, item, key):
        return 0, "titles"

    def value(self, item, key):
        name = "Bass" if self.rename and self.epoch else self.name
        self.desc["h4"] = f"4개의 ‘{name}’ 트랙"
        if self.description_backed:
            self.desc["h4_field"] = name
            self.values["h4_field"] = 0
        else:
            self.values["h4_field"] = name
        self.values["event_path"] = "Track Automation Root Folder:" + (self.path_override or name)
        title = "Track Automation Root Folder:" + name if item == "event_window" else None
        if item.startswith("title") and item[-1].isdigit():
            title = self.titles[int(item[-1])]
        attrs = {"AXRole": self.roles.get(item, "AXButton"), "AXDocument": self.document.get(item, self.project).as_uri(),
                 "AXTitle": title, "AXDescription": self.desc.get(item), "AXSelected": item == "h4",
                 "AXHelp": "Region Path" if item == "event_path" else None, "AXValue": self.values.get(item),
                 "AXValueDescription": str(self.values.get(item))}
        return {"status": 0, "value": attrs[key]}


class ListTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        project = Path(directory.name) / "Copy.logicx"
        project.mkdir()
        self.ax = DedicatedList(project)

    def capture(self, path=None, **options):
        with patch.object(probe.cb, "cfstring", return_value=1):
            return probe.observe(self.ax, path or self.ax.project, **options)

    def test_full_name_and_project_alias_are_accepted(self):
        self.ax.name = "Sam’s Keys"
        result = self.capture()
        self.assertEqual(len(result["first"]["events"]), 4)
        self.assertNotIn(self.ax.name, str(result))

    def test_project_symlink_resolves_to_the_same_package(self):
        alias = self.ax.project.with_name("Working.logicx")
        alias.symlink_to(self.ax.project, target_is_directory=True)
        self.ax.document["arrange"] = alias
        self.assertEqual(len(self.capture()["first"]["events"]), 4)
        self.assertEqual(len(self.capture(alias)["first"]["events"]), 4)

    def test_broken_document_alias_cannot_claim_the_project(self):
        alias = self.ax.project.with_name("Broken.logicx")
        alias.symlink_to("missing/../Copy.logicx", target_is_directory=True)
        self.assertFalse(alias.exists())
        for window in ("arrange", "event_window"):
            with self.subTest(window=window):
                self.ax.document = {window: alias}
                with self.assertRaisesRegex(RuntimeError, "Unexpected project"):
                    self.capture()

    def test_another_existing_project_is_rejected(self):
        other = self.ax.project.with_name("Other.logicx")
        other.mkdir()
        self.ax.document["event_window"] = other
        with self.assertRaisesRegex(RuntimeError, "Unexpected project"):
            self.capture()

    def test_zero_is_a_valid_description_backed_name(self):
        self.ax.description_backed = True
        self.ax.name = "0"
        self.assertEqual(len(self.capture()["first"]["events"]), 4)

    def test_zero_named_sibling_does_not_hide_the_selected_track(self):
        self.ax.desc["h2"] = "Track ‘0’"
        self.ax.desc["h2_field"] = "0"
        self.ax.values["h2_field"] = 0
        self.assertEqual(len(self.capture()["first"]["events"]), 4)

    def test_literal_zero_in_value_needs_corroboration(self):
        self.ax.name = "0"
        self.assertEqual(len(self.capture()["first"]["events"]), 4)
        self.ax.values["h2_field"] = "0"
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_embedded_quoted_zero_must_not_hide_a_duplicate(self):
        self.ax.name = 'Keys "0"'
        self.ax.desc["h2"] = '2개의 ‘Keys "0"’ 트랙'
        self.ax.values["h2_field"] = "0"
        with self.assertRaisesRegex(RuntimeError, "track name field"):
            self.capture()

    def test_zero_placeholder_in_a_distinct_sibling_needs_its_own_name(self):
        self.ax.values["h2_field"] = "0"
        with self.assertRaisesRegex(RuntimeError, "track name field"):
            self.capture()

    def test_only_a_single_complete_quoted_zero_can_corroborate_a_placeholder(self):
        self.ax.values["h2_field"] = "0"
        for label in ("Track ‘Keys ‘0’’", "Track ‘0’ ‘Keys’", "Track ‘Keys’ ‘0’", 'Track “Keys "0"”',
                      "Track ‘0’ Keys’", "Track ‘0”", "Track ‘ 0 ’", 'Track "0" and "Keys"'):
            with self.subTest(label=label):
                self.ax.desc["h2"] = label
                with self.assertRaisesRegex(RuntimeError, "track name field"):
                    self.capture()
        for label in ("2개의 ‘0’ 트랙", "Track ‘0’", 'Track "0"', "Track '0'", "Track “0”"):
            with self.subTest(label=label):
                self.ax.desc["h2"] = label
                self.assertEqual(len(self.capture()["first"]["events"]), 4)

    def test_real_embedded_quotation_is_retained_in_the_field(self):
        self.ax.name = 'Keys "0"'
        self.ax.description_backed = True
        self.assertEqual(len(self.capture()["first"]["events"]), 4)
        self.ax.desc["h2_field"] = self.ax.name
        self.ax.desc["h2"] = '2개의 ‘Keys "0"’ 트랙'
        self.ax.values["h2_field"] = 0
        with self.assertRaisesRegex(RuntimeError, "Unbound automation path"):
            self.capture()

    def test_numeric_placeholder_does_not_supply_a_name(self):
        self.ax.values["h2_field"] = 0
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_truncated_display_name_is_not_a_path_match(self):
        self.ax.name = "Sam’s Keys"
        self.ax.path_override = "Sam"
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_changing_matching_name_and_path_are_rejected(self):
        self.ax.rename = True
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_mute_change_on_a_sibling_row_is_detected(self):
        self.ax.change_mute = True
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_populated_checkbox_requires_a_readable_binary_value(self):
        self.ax.nodes["r0c1"] = ["mute_flag"]
        for raw in (None, 2, "1", 0.5):
            with self.subTest(raw=raw):
                self.ax.values["mute_flag"] = raw
                with self.assertRaises(RuntimeError):
                    self.capture(allow_unknown_flags=True)
        for raw in (0, 1, True, False):
            with self.subTest(raw=raw):
                self.ax.values["mute_flag"] = raw
                self.assertEqual(self.capture()["first"]["events"][0]["mute"]["AXValue"], raw)

    def test_diagnostic_mode_cannot_hide_an_unsupported_populated_flag(self):
        self.ax.nodes["r0c1"] = ["mute_flag"]
        self.ax.roles["mute_flag"] = "AXButton"
        with self.assertRaisesRegex(RuntimeError, "Unreadable event checkbox"):
            self.capture(allow_unknown_flags=True)
        self.ax.roles["mute_flag"] = "AXCheckBox"
        original = self.ax.value

        def value(item, key):
            if (item, key) == ("mute_flag", "AXValue"):
                return {"status": -25212, "value": 1}
            return original(item, key)

        self.ax.value = value
        with self.assertRaisesRegex(RuntimeError, "Unreadable event checkbox"):
            self.capture(allow_unknown_flags=True)

    def test_flags_cannot_share_a_cell_or_control(self):
        for sibling in ("r0c0", "r3c1"):
            for shared in ("cell", "control"):
                with self.subTest(sibling=sibling, shared=shared):
                    self.ax = DedicatedList(self.ax.project)
                    if shared == "cell":
                        self.ax.same = lambda a, b: a == b or {a, b} == {"r0c1", sibling}
                    else:
                        self.ax.nodes["r0c1"] = self.ax.nodes[sibling] = ["mute_flag"]
                    with self.assertRaises(RuntimeError):
                        self.capture()

    def test_replaced_checkbox_with_equal_value_invalidates_readback(self):
        self.ax.nodes["r0c1"] = ["mute_flag"]
        self.ax.roles["replacement"] = "AXCheckBox"
        self.ax.values["replacement"] = 1
        original = self.ax.elements

        def elements(item, key):
            if item == "r3c1" and self.ax.epoch == 2:
                self.ax.nodes["r0c1"] = ["replacement"]
            return original(item, key)

        self.ax.elements = elements
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_unreadable_lock_is_not_an_empty_cell(self):
        self.ax.bad_flag = True
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_unknown_flags_are_explicit_and_opt_in(self):
        original = self.ax.elements

        def elements(item, key):
            if item in ("r0c0", "r3c1") and key == "AXChildren":
                return {"status": -25200, "elements": None}
            return original(item, key)

        self.ax.elements = elements
        with self.assertRaises(RuntimeError):
            self.capture()
        result = self.capture(allow_unknown_flags=True)
        self.assertTrue(result["partial"])
        self.assertEqual(result["first"], result["second"])
        rows = result["first"]["events"]
        self.assertEqual(rows[0]["lock"], {"unknown": True, "status": -25200})
        self.assertEqual(rows[3]["mute"], rows[0]["lock"])
        self.assertIsNone(rows[0]["mute"])
        self.assertEqual([e["raw"] for e in rows], [90] * 4)

    def test_partial_mode_still_rejects_drift_and_other_read_failures(self):
        for cell, status, passes in [("r0c0", -25200, (1,)), ("r1c1", -25204, (1, 2)),
                                     ("r2c6", -25200, (1, 2)), ("r0c0", 0, (1, 2))]:
            with self.subTest(cell=cell, status=status, passes=passes):
                self.ax = DedicatedList(self.ax.project)
                original = self.ax.elements

                def elements(item, key):
                    if item == cell and key == "AXChildren" and self.ax.epoch in passes:
                        return {"status": status, "elements": None}
                    return original(item, key)

                self.ax.elements = elements
                with self.assertRaises(RuntimeError):
                    self.capture(allow_unknown_flags=True)

    def test_numeric_selection_cannot_prove_track_ownership(self):
        original = self.ax.value
        for header, number in (("h1", 0), ("h2", 0.0), ("h4", 1), ("h4", 1.0)):
            for partial in (False, True):
                with self.subTest(header=header, number=number, partial=partial):
                    self.ax.epoch = 0

                    def read(item, key):
                        if self.ax.epoch == 2 and (item, key) == (header, "AXSelected"):
                            return {"status": 0, "value": number}
                        return original(item, key)

                    with patch.object(self.ax, "value", side_effect=read):
                        with self.assertRaisesRegex(RuntimeError, "Select track four"):
                            self.capture(allow_unknown_flags=partial)

    def test_duplicate_header_handle_does_not_establish_track_four(self):
        self.ax.same = lambda a, b: a == b or {a, b} == {"h1", "h2"}
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_window_title_must_identify_the_same_track_as_the_list_path(self):
        for title, valid in (
            ("Copy - Track Automation Root Folder:Keys - Event List", True),
            ("Copy - Track Automation Root Folder:Keys - 이벤트 목록", True),
            ("Copy - Track Automation Root Folder:Keys 2 - Event List", False),
            ("Track Automation Root Folder:Bass", False),
            ("Track Automation Root Folder:Bass - Track Automation Root Folder:Keys - Event List", False),
        ):
            with self.subTest(title=title):
                original = self.ax.value

                def read(item, key):
                    if (item, key) == ("event_window", "AXTitle"):
                        return {"status": 0, "value": title}
                    return original(item, key)

                with patch.object(self.ax, "value", side_effect=read):
                    if valid:
                        self.assertEqual(len(self.capture()["first"]["events"]), 4)
                    else:
                        with self.assertRaises(RuntimeError):
                            self.capture()

    def test_replaced_lane_controls_and_path_cannot_corroborate_identical_values(self):
        for change in ("parameter_box", "mode_box", "event_path"):
            for epoch in (1, 2):
                with self.subTest(change=change, epoch=epoch):
                    self.ax = DedicatedList(self.ax.project)
                    elements, value = self.ax.elements, self.ax.value

                    def children(item, key):
                        answer = elements(item, key)
                        if self.ax.epoch >= epoch and key == "AXChildren" and change in answer["elements"]:
                            return dict(answer, elements=["replacement" if e == change else e for e in answer["elements"]])
                        return answer

                    self.ax.elements = children
                    self.ax.value = lambda item, key: value(change if item == "replacement" else item, key)
                    with self.assertRaises(RuntimeError):
                        self.capture()

    def test_binding_loss_during_final_row_is_not_a_stable_capture(self):
        for change in ("project", "selection", "parameter", "path", "rows"):
            with self.subTest(change=change):
                self.ax = DedicatedList(self.ax.project)
                original = self.ax.elements

                def elements(item, key):
                    if item == "r3c1" and self.ax.epoch == 2:
                        if change == "project":
                            project = self.ax.project
                            project.rename(project.with_name("Previous.logicx"))
                            project.mkdir()
                        elif change == "parameter":
                            self.ax.values["parameter_box"] = "Pan"
                        elif change == "path":
                            self.ax.path_override = "Other"
                        elif change == "rows":
                            self.ax.empty = True
                    if change == "selection" and self.ax.epoch >= 2 and key == "AXSelectedChildren":
                        return {"status": 0, "elements": ["h3"]}
                    return original(item, key)

                self.ax.elements = elements
                with self.assertRaises(RuntimeError):
                    self.capture()

    def test_reassigned_level_during_final_row_invalidates_the_capture(self):
        original = self.ax.elements

        def elements(item, key):
            if item == "r3c1" and self.ax.epoch == 2:
                # The row handles, owner and every displayed value stay the same.
                cells = self.ax.nodes
                cells["r0c6"], cells["r1c6"] = cells["r1c6"], cells["r0c6"]
            return original(item, key)

        self.ax.elements = elements
        with self.assertRaisesRegex(RuntimeError, "Changing automation level"):
            self.capture()

    def test_final_row_cannot_hide_changes_to_an_earlier_point(self):
        for change in ("position", "level", "channel", "number", "type", "parameter", "mute", "position_owner"):
            with self.subTest(change=change):
                self.ax = DedicatedList(self.ax.project)
                original = self.ax.elements

                def elements(item, key):
                    if item == "r3c1" and self.ax.epoch == 2:
                        if change == "position":
                            self.ax.desc["r0c2_value"] = "2 1 1 2"
                        elif change == "type":
                            self.ax.desc["r0c3_value"] = "Note"
                        elif change == "parameter":
                            self.ax.desc["r0c7_value"] = "Pan"
                        elif change == "mute":
                            self.ax.nodes["r0c1"] = ["mute_flag"]
                        elif change == "position_owner":
                            self.ax.nodes["r0c2"] = ["replacement"]
                            self.ax.roles["replacement"] = "AXGroup"
                            self.ax.desc["replacement"] = self.ax.positions[0]
                        else:
                            column = {"channel": 4, "number": 5, "level": 6}[change]
                            self.ax.values[f"r0c{column}_value"] += 1
                    if item == "r2c0":
                        return {"status": -25200, "elements": None}
                    return original(item, key)

                self.ax.elements = elements
                with self.assertRaises(RuntimeError):
                    self.capture(allow_unknown_flags=True)

    def test_data_cell_ownership_cannot_change_behind_stable_fields(self):
        for column in range(2, 8):
            for phase in ("shared", "second", "last"):
                with self.subTest(column=column, phase=phase):
                    self.ax = DedicatedList(self.ax.project)
                    cell = f"r0c{column}"
                    original = self.ax.elements
                    if phase == "shared":
                        self.ax.same = lambda a, b: a == b or {a, b} == {cell, f"r3c{column}"}

                    trigger = {"second": "r0", "last": "r3c1"}.get(phase)

                    def elements(item, key):
                        if self.ax.epoch == 2 and item == trigger:
                            # The slider or text field survives under a replacement cell.
                            self.ax.nodes["r0"][column] = "replacement"
                            self.ax.roles["replacement"] = "AXCell"
                            self.ax.nodes["replacement"] = self.ax.nodes[cell]
                        return original(item, key)

                    self.ax.elements = elements
                    with self.assertRaises(RuntimeError):
                        self.capture(allow_unknown_flags=phase == "last")

    def test_equal_event_fields_must_have_distinct_stable_owners(self):
        for column in (3, 4, 5, 7):
            for phase in ("shared", "second", "last"):
                with self.subTest(column=column, phase=phase):
                    self.ax = DedicatedList(self.ax.project)
                    first, last = f"r0c{column}", f"r3c{column}"
                    original = self.ax.elements
                    if phase == "shared":
                        self.ax.nodes[last] = self.ax.nodes[first]

                    def elements(item, key):
                        if self.ax.epoch == 2 and (
                            (phase == "second" and item == first) or (phase == "last" and item == "r3c1")
                        ):
                            fields = self.ax.nodes
                            fields[first], fields[last] = fields[last], fields[first]
                        return original(item, key)

                    self.ax.elements = elements
                    with self.assertRaises(RuntimeError):
                        self.capture(allow_unknown_flags=phase == "last")

    def test_shared_position_is_not_independent_point_evidence(self):
        self.ax.same = lambda a, b: a == b or {a, b} == {"r0c2_value", "r3c2_value"}
        with self.assertRaisesRegex(RuntimeError, "Shared position"):
            self.capture()

    def test_shared_level_is_not_independent_point_evidence(self):
        self.ax.nodes["r3c6"] = self.ax.nodes["r0c6"]
        with self.assertRaisesRegex(RuntimeError, "Shared level"):
            self.capture()

    def test_repeated_row_handle_cannot_bind_two_positions(self):
        self.ax.same = lambda a, b: a == b or {a, b} == {"r0", "r3"}
        with self.assertRaisesRegex(RuntimeError, "Invalid event row"):
            self.capture()

    def test_non_row_with_matching_cells_is_rejected(self):
        self.ax.roles["r1"] = "AXGroup"
        with self.assertRaisesRegex(RuntimeError, "Invalid event row"):
            self.capture()

    def test_empty_table_is_not_the_prepared_fixture(self):
        self.ax.empty = True
        with self.assertRaises(RuntimeError):
            self.capture()

    def test_wrong_initial_value_is_not_the_prepared_fixture(self):
        self.ax.values["r3c6_value"] = 89
        with self.assertRaises(RuntimeError):
            self.capture()


if __name__ == "__main__":
    unittest.main()
