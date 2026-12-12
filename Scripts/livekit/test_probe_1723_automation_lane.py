"""Offline failure cases for the disposable automation probe."""
import pathlib
import sys
import tempfile
import unittest
from contextlib import ExitStack
from unittest.mock import Mock, patch
from urllib.parse import quote

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import probe_1723_automation_lane as probe


class AutomationProbeTests(unittest.TestCase):
    def setUp(self):
        self.project = pathlib.Path.cwd() / "Fixture With Spaces.logicx"
        self.url = "file://" + quote(str(self.project))

    def test_ownership_accepts_escaped_path_and_package_slash(self):
        self.assertTrue(probe.owns_project(self.url + "/", self.project))

    def test_foreign_window_with_same_project_name_is_refused(self):
        foreign = self.project.parent / "another" / self.project.name
        self.assertFalse(probe.owns_project(foreign.as_uri(), self.project))

    def test_unknown_or_remote_document_does_not_authorize_input(self):
        for url in (None, "", self.url.replace("file://", "file://other-host"), self.url + "?new"):
            with self.subTest(url=url):
                self.assertFalse(probe.owns_project(url, self.project))

    def test_multiple_selected_regions_cannot_be_resolved_by_order(self):
        for items in ([], [1, 2], [1, 1]):
            with self.assertRaises(RuntimeError):
                probe.only(items, "region")
        self.assertEqual(probe.only([42], "region"), 42)

    def test_absent_rows_and_empty_rows_are_distinct(self):
        for read in ({"status": -1, "elements": None}, {"status": 0, "elements": None}):
            with self.assertRaises(RuntimeError):
                probe.rows_of(read)
        self.assertEqual(probe.rows_of({"status": 0, "elements": []}), [])


    def test_foreign_process_selection_stops_before_any_action(self):
        for observed, override in [([2], None), ([1, 2], None), ([1], "com.apple.mobilelogic")]:
            writes = []
            with self.assertRaises(RuntimeError):
                probe.check_process(observed, 1, override)
                writes.append(True)
            self.assertFalse(writes)

    def test_nonunique_or_unreadable_undo_is_never_evidence(self):
        cmd = ("Z", 0, "Undo Create", True)
        self.assertEqual(probe.undo_title([cmd], "Undo Create"), "Undo Create")
        for entries in [[], [cmd, cmd], [("Z", 0, None, True)], [("Z", 0, "Undo Create", False)],
                        [("Z", 0, "Undo Insert", True)], [("Z", 1, "Undo Create", True)]]:
            with self.assertRaises(RuntimeError):
                probe.undo_title(entries, "Undo Create")

    def test_success_and_absence_have_distinct_values(self):
        self.assertEqual(probe.answer({"status": 0, "value": "AXGroup"}, "AXRole"), "AXGroup")
        self.assertIsNone(probe.answer({"status": -25212, "value": None}, "AXValue"))

    def test_missing_row_children_and_failed_census_reads_refuse(self):
        for status in (-25204, -25205, -25212):
            with self.assertRaises(RuntimeError):
                probe.array({"status": status, "elements": None}, "AXChildren")
        with self.assertRaises(RuntimeError):
            probe.answer({"status": -25204, "value": None}, "AXSelected")

    def test_region_header_or_incomplete_event_cannot_be_stable(self):
        headers = ["L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info"]
        event = ["1 1 1 1", "Note", "1", "C3", "100", "0 0 3 48"]
        for titles, cells in [(headers[:6], [event]), (headers, [[]]), (headers, []),
                              (headers, [event[:-1] + [None]])]:
            with self.assertRaises(RuntimeError):
                probe.validate_events("en", titles, cells)
        probe.validate_events("en", headers, [event])


class FakeAX:
    """The native boundary of the probe, including the menu and two independent flag reads."""
    app = "application"
    headings = ["L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info"]

    def __init__(self, path):
        self.path = path
        self.ax = Mock()
        self.ax.AXUIElementIsAttributeSettable.return_value = 0
        self.cf = Mock()
        self.actions = []
        self.missing_header = self.mute_change = self.bad_flag = False
        self.foreign = False
        self.previous = None
        self.event_read = 0
        self.tree = dict(main_window=["rail", "arrange_content"], rail=["h1", "h2", "h3", "h4"],
                         h4=["parameter_box", "mode_box", "level_box"], fourth=["clip"],
                         bar=["mix_root", "edit_root", "window_root"], mix_root=["mix_menu"],
                         mix_menu=["show_lanes", "create_root"], create_root=["create_menu"],
                         create_menu=["make_points"], edit_root=["edit_menu"], edit_menu=["undo_item"],
                         window_root=["window_menu"], window_menu=["show_list"],
                         list_window=["grid"], title_row=list(range(8)), data_row=list(range(10, 18)))
        self.titles = dict(mix_root="Mix", edit_root="Edit", window_root="Window",
                           show_lanes="Show Automation", create_root="Create Track Automation",
                           make_points="Create 2 Automation Points at Region Borders", show_list="Open Event List")

    def close(self):
        pass

    def copy(self, item, key):
        return 0, dict(clip="fourth", h4="rail", application="bar", grid="title_row")[item]

    @staticmethod
    def same(a, b):
        return a == b

    def value(self, item, key):
        self.previous = (item, key)
        roles = dict(main_window="AXWindow", list_window="AXWindow", rail="AXGroup", arrange_content="AXGroup",
                     bar="AXMenuBar", grid="AXTable", clip="AXLayoutItem", h4="AXLayoutItem", divider="AXSplitter",
                     parameter_box="AXPopUpButton", mode_box="AXPopUpButton", level_box="AXButton")
        for root in ("mix_menu", "edit_menu", "create_menu", "window_menu"):
            roles[root] = "AXMenu"
        for header in ("h1", "h2", "h3"):
            roles[header] = "AXLayoutItem"
        for area in ("first", "second", "third", "fourth", "drop"):
            roles[area] = "AXLayoutArea"
        for index in range(8):
            roles[index] = "AXButton"
            roles[index + 10] = "AXCell"
        names = dict(arrange_content="Tracks contents", fourth="fourth-track", h4="fourth-track",
                     clip="fixture-clip", parameter_box="Automation Parameter", mode_box="Automation Mode",
                     level_box="Automation Value", mute_flag="Muted")
        names.update({n: "cell text" for n in range(22, 28)})
        titles = {**self.titles, "undo_item": "Undo Create 2 Track Automation Points at Region Borders"
                  if "make_points" in self.actions else "Undo Earlier"}
        titles.update(enumerate(self.headings))
        values = dict(parameter_box="Volume", mode_box="Read", level_box=0, mute_flag=1)
        attrs = {"AXRole": roles.get(item, "AXButton"), "AXSubrole": "AXSortButton",
                 "AXValue": values.get(item), "AXValueDescription": "+0.0 dB" if item == "level_box" else None,
                 "AXDescription": names.get(item), "AXHelp": "MIDI region" if item == "clip" else None,
                 "AXDocument": None if self.foreign else self.path.as_uri(), "AXFrontmost": True,
                 "AXMain": True, "AXSelected": item == "clip", "AXTitle": titles.get(item),
                 "AXMenuItemCmdChar": "Z", "AXMenuItemCmdModifiers": 0, "AXEnabled": True}
        return {"status": 0, "value": attrs[key]}

    def elements(self, item, key):
        previous, self.previous = self.previous, None
        rows = self.tree.get(item, [])
        if item == "divider":
            return {"status": -25212, "elements": None}
        if key == "AXWindows":
            rows = ["main_window"] + (["list_window"] if "show_list" in self.actions else [])
        elif key == "AXSelectedChildren":
            rows = ["clip"] if item == "fourth" else []
        elif item == "arrange_content":
            rows = []
            for n in ("first", "second", "third", "fourth"):
                rows.append(n)
                if "show_lanes" in self.actions:
                    rows.append("lane_button")
            rows.append("drop")
        elif item == "h4" and self.missing_header and previous and previous[0] == item:
            return {"status": -25212, "elements": None}
        elif key == "AXRows":
            self.event_read += 1
            rows = ["data_row"]
        elif item in (10, 11) and self.bad_flag:
            return {"status": self.bad_flag, "elements": None}
        elif item == 11 and self.mute_change and self.event_read == 2:
            rows = ["mute_flag"]
        elif item in range(12, 18):
            rows = [item + 10]
        return {"status": 0, "elements": rows}

    def perform(self, item, key):
        self.actions.append(item)
        return 0


class ProbeTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(suffix=".logicx")
        self.addCleanup(directory.cleanup)
        self.ax = FakeAX(pathlib.Path(directory.name).resolve())

    def run_probe(self, scenario="baseline"):
        appkit = Mock()
        app = Mock()
        app.bundleURL.return_value.path.return_value = str(self.ax.path)
        app.processIdentifier.return_value = 123
        appkit.NSRunningApplication.runningApplicationsWithBundleIdentifier_.return_value = [app]
        labels = {s: s for s in ("Edit", "Show Automation", "Undo %@", "Create Track Automation",
                                 "Create 2 Automation Points at Region Borders",
                                 "Create 2 Track Automation Points at Region Borders", "Convert Track Automation#und",
                                 "Volume", "Automation Mode", "Automation Parameter", "Automation Value",
                                 "Window", "Open Event List")}
        labels["Mix#mti"] = "Mix"
        self.output = result = {}
        with ExitStack() as stack:
            stack.enter_context(patch.dict(sys.modules, {"AppKit": appkit}))
            stack.enter_context(patch.dict(probe.os.environ, {"LOGIC_PRO_BUNDLE_ID": ""}))
            stack.enter_context(patch.object(probe.subprocess, "check_output", return_value=probe.plistlib.dumps(labels)))
            stack.enter_context(patch.object(probe.cb, "AX", return_value=self.ax))
            stack.enter_context(patch.object(probe.cb, "cfstring", return_value=123))
            stack.enter_context(patch.object(probe.time, "sleep"))
            probe.probe("en", self.ax.path, scenario, result)
        return result

    def test_missing_header_children_cannot_make_two_matching_hashes(self):
        self.ax.missing_header = True
        with self.assertRaisesRegex(RuntimeError, "header.*-25212"):
            self.run_probe("create")
        self.assertNotIn("make_points", self.ax.actions)

    def test_snapshots_include_control_values_and_statuses(self):
        result = self.run_probe("create")
        self.assertTrue(result["census"]["identical"])
        for phase in ("before", "after"):
            snapshot = result["census"][phase]
            self.assertEqual(len(snapshot["readings"]), snapshot["nodes"])
            self.assertEqual(snapshot["readings"][1]["AXValue"], {"status": 0, "value": "Volume"})

    def test_childless_splitter_retains_its_status_and_all_controls(self):
        self.ax.tree["h4"].append("divider")
        result = self.run_probe("create")
        for phase in ("before", "after"):
            rows = result["census"][phase]["readings"]
            self.assertEqual(len(rows), 6)
            self.assertEqual(rows[4]["AXRole"]["value"], "AXSplitter")
            self.assertEqual(rows[4]["child_status"], -25212)
            self.assertEqual(rows[4]["child_count"], 0)

    def test_changed_mute_is_not_stable(self):
        self.ax.mute_change = True
        with self.assertRaisesRegex(RuntimeError, "Changing event rows"):
            self.run_probe()

    def test_failed_flag_read_is_not_an_empty_flag(self):
        for status in (-25204, -25200, -25212):
            with self.subTest(status=status):
                self.ax = FakeAX(self.ax.path)
                self.ax.bad_flag = status
                with self.assertRaisesRegex(RuntimeError, str(status)):
                    self.run_probe()
                self.assertNotIn("stable", self.output)
                for key in ("first", "second"):
                    self.assertEqual(self.output[key]["flags"][0][0], {"status": status, "unreadable": True})
                    self.assertEqual(len(self.output[key]["rows"]), 1)

    def test_foreign_project_never_receives_an_action(self):
        self.ax.foreign = True
        with self.assertRaises(RuntimeError):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])


if __name__ == "__main__":
    unittest.main()
