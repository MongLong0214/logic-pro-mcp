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
            sample = probe.Capture(None)
            self.assertEqual(sample.array(read, "AXRows"), [])
            self.assertTrue(sample.gaps)
        sample = probe.Capture(None)
        self.assertEqual(sample.array({"status": 0, "elements": []}, "AXRows"), [])
        self.assertEqual(sample.gaps, [])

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
        event = ["1 1 1 1", "Note", 1, 60, "100", "0 0 3 48"]
        for titles, cells in [(headers[:6], [event]), (headers, [[]]), (headers, []),
                              (headers, [event[:-1] + [None]]), (headers, [event[:2] + [True] + event[3:]])]:
            self.assertTrue(probe.event_gaps("en", titles, cells))
        self.assertEqual(probe.event_gaps("en", headers, [event]), [])

    def test_only_measured_leaves_may_answer_without_children(self):
        # One rule for every traversal. A container that answers "no children" is unread.
        ax = Mock()
        for kind, status, complete in [("AXButton", -25212, True), ("AXSplitter", -25205, True),
                                       ("AXSlider", -25212, False), ("AXLayoutItem", -25212, False),
                                       ("AXCell", -25212, False), ("AXButton", -25204, False),
                                       ("AXGroup", -25205, False), (None, -25212, False)]:
            with self.subTest(kind=kind, status=status):
                ax.elements.return_value = {"status": status, "elements": None}
                self.assertEqual(probe.child_list(ax, "node", kind)[2] is None, complete)

    def test_an_empty_lane_is_known_only_through_an_empty_selection(self):
        for chosen, complete in [({"status": 0, "elements": []}, True), ({"status": 0, "elements": ["x"]}, False),
                                 ({"status": -25204, "elements": None}, False)]:
            with self.subTest(chosen=chosen):
                ax = Mock()
                ax.elements.side_effect = [{"status": -25212, "elements": None}, chosen]
                self.assertEqual(probe.child_list(ax, "lane", "AXLayoutArea")[2] is None, complete)


class FakeAX:
    """The native boundary of the probe, including the menu and two independent Event List reads.

    `read_hook(item, key)` and `child_hook(item, key, previous)` replace one answer when they return
    one. `previous` is the attribute read immediately before, so a hook can fail only the census pass,
    which reads AXHelp last and then AXChildren.
    """
    app = "application"
    headings = ["L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info"]

    def __init__(self, path):
        self.path = path
        self.ax = Mock()
        self.ax.AXUIElementIsAttributeSettable.return_value = 0
        self.cf = Mock()
        self.actions = []
        self.mute_change = self.bad_flag = False
        self.foreign = False
        self.previous = None
        self.event_read = 0
        self.read_hook = lambda item, key: None
        self.child_hook = lambda item, key, previous: None
        self.tree = dict(main_window=["rail", "arrange_content"], rail=["h1", "h2", "h3", "h4"],
                         h4=["parameter_box", "mode_box", "level_box"], fourth=["clip"],
                         bar=["mix_root", "edit_root", "window_root"], mix_root=["mix_menu"],
                         mix_menu=["show_lanes", "create_root"], create_root=["create_menu"],
                         create_menu=["make_points"], edit_root=["edit_menu"], edit_menu=["undo_item"],
                         window_root=["window_menu"], window_menu=["show_list"],
                         list_window=["grid"], title_row=list(range(8)), data_row=list(range(10, 18)),
                         volume_slider=["indicator"])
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
        hooked = self.read_hook(item, key)
        if hooked is not None:
            return hooked
        roles = dict(main_window="AXWindow", list_window="AXWindow", rail="AXGroup", arrange_content="AXGroup",
                     bar="AXMenuBar", grid="AXTable", clip="AXLayoutItem", h4="AXLayoutItem", divider="AXSplitter",
                     parameter_box="AXPopUpButton", mode_box="AXPopUpButton", level_box="AXButton",
                     volume_slider="AXSlider", indicator="AXValueIndicator", sheet_child="AXSheet")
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
                     level_box="Automation Value", mute_flag="Muted", volume_slider="Volume")
        names.update({n: "cell text" for n in range(22, 28)})
        titles = {**self.titles, "undo_item": "Undo Create 2 Track Automation Points at Region Borders"
                  if "make_points" in self.actions else "Undo Earlier"}
        titles.update(enumerate(self.headings))
        # Ch and Num carry numbers. Val's raw value is not what the list shows.
        values = {"parameter_box": "Volume", "mode_box": "Read", "level_box": 0, "mute_flag": 1,
                  24: 1, 25: 60, 26: 17}
        shown = {"level_box": "+0.0 dB", "volume_slider": "+0.0 dB", 26: "100"}
        attrs = {"AXRole": roles.get(item, "AXButton"), "AXSubrole": "AXSortButton",
                 "AXValue": values.get(item), "AXValueDescription": shown.get(item),
                 "AXDescription": names.get(item), "AXHelp": "MIDI region" if item == "clip" else None,
                 "AXDocument": None if self.foreign else self.path.as_uri(), "AXFrontmost": True,
                 "AXMain": True, "AXSelected": item == "clip", "AXTitle": titles.get(item),
                 "AXMenuItemCmdChar": "Z", "AXMenuItemCmdModifiers": 0, "AXEnabled": True}
        return {"status": 0, "value": attrs[key]}

    def elements(self, item, key):
        previous, self.previous = self.previous, None
        hooked = self.child_hook(item, key, previous)
        if hooked is not None:
            return hooked
        rows = self.tree.get(item, [])
        if item == "divider":
            return {"status": -25212, "elements": None}
        if key == "AXSheets":
            # Logic answers AXSheets as unsupported, also while a sheet is visible.
            return {"status": -25205, "elements": None}
        if key == "AXWindows":
            rows = ["main_window"] + (["list_window"] if "show_list" in self.actions else [])
        elif key == "AXSelectedChildren":
            rows = {"fourth": ["clip"], "rail": ["h4"]}.get(item, [])
        elif item == "arrange_content":
            rows = []
            for n in ("first", "second", "third", "fourth"):
                rows.append(n)
                if "show_lanes" in self.actions:
                    rows.append("lane_button")
            rows.append("drop")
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

    def fresh(self):
        self.ax = FakeAX(self.ax.path)
        return self.ax

    def assert_refused_with_both_samples(self, pattern):
        with self.assertRaisesRegex(RuntimeError, pattern):
            self.run_probe()
        self.assertNotIn("stable", self.output)
        for key in ("first", "second"):
            self.assertIn(key, self.output)
            self.assertTrue(self.output[key]["gaps"])

    # --- a census is complete or refused ---

    def test_missing_header_children_cannot_make_two_matching_hashes(self):
        self.ax.child_hook = lambda item, key, previous: (
            {"status": -25212, "elements": None} if item == "h4" and previous == ("h4", "AXHelp") else None)
        with self.assertRaisesRegex(RuntimeError, r"AXChildren \(-25212\)"):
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

    def test_only_displayed_toolbar_slider_can_answer_no_value_during_window_walk(self):
        for status, display in [(-25212, True), (-25205, True), (-25212, False)]:
            with self.subTest(status=status, display=display):
                ax = self.fresh()
                ax.tree["main_window"].append("toolbar")
                ax.tree.update(toolbar=["outer"], outer=["inner"], inner=["toolbar_slider"])
                roles = dict(toolbar="AXToolbar", outer="AXGroup", inner="AXGroup", toolbar_slider="AXSlider")

                def read(item, key):
                    if item in roles and key == "AXRole":
                        return {"status": 0, "value": roles[item]}
                    if (item, key) == ("toolbar_slider", "AXValueDescription") and display:
                        return {"status": 0, "value": "40%"}

                ax.read_hook = read
                ax.child_hook = lambda item, key, previous: (
                    {"status": status, "elements": None} if item == "toolbar_slider" else None)
                if status == -25212 and display:
                    self.assertTrue(self.run_probe()["stable"])
                else:
                    with self.assertRaisesRegex(RuntimeError, "AXSlider AXChildren"):
                        self.run_probe()
                    self.assertEqual(ax.actions, [])

    def test_displayed_global_item_is_outside_the_track_census(self):
        for display in (True, False):
            with self.subTest(display=display):
                ax = self.fresh()
                ax.tree["main_window"].append("outer")
                chain = ["outer", "inner", "split1", "split2", "scroll", "global_area", "global_item"]
                roles = dict(zip(chain, ["AXGroup", "AXGroup", "AXSplitGroup", "AXSplitGroup",
                                         "AXScrollArea", "AXLayoutArea", "AXLayoutItem"]))
                for parent, child in zip(chain, chain[1:]):
                    ax.tree[parent] = [child]

                def read(item, key):
                    if item in roles and key == "AXRole":
                        return {"status": 0, "value": roles[item]}
                    if (item, key) == ("global_item", "AXValueDescription") and display:
                        return {"status": 0, "value": "1"}

                ax.read_hook = read
                ax.child_hook = lambda item, key, previous: (
                    {"status": -25212, "elements": None} if item == "global_item" else None)
                if display:
                    self.assertTrue(self.run_probe()["stable"])
                else:
                    with self.assertRaisesRegex(RuntimeError, "AXLayoutItem AXChildren"):
                        self.run_probe()
                    self.assertEqual(ax.actions, [])

    def test_slider_without_its_indicator_is_an_incomplete_census(self):
        # A header slider answering no children in both captures used to hide its indicator.
        self.ax.tree["h4"].append("volume_slider")
        result = self.run_probe("create")
        self.assertEqual([r["AXRole"]["value"] for r in result["census"]["before"]["readings"][4:6]],
                         ["AXSlider", "AXValueIndicator"])
        for status in (-25205, -25212):
            with self.subTest(status=status):
                self.fresh().tree["h4"].append("volume_slider")
                self.ax.child_hook = lambda item, key, previous, status=status: (
                    {"status": status, "elements": None}
                    if item == "volume_slider" and previous == (item, "AXHelp") else None)
                with self.assertRaisesRegex(RuntimeError, rf"AXSlider AXChildren \({status}\)"):
                    self.run_probe("create")
                self.assertNotIn("make_points", self.ax.actions)
                self.assertTrue(self.output["census"]["before"]["gaps"])

    def test_container_without_children_stops_the_guard_before_any_action(self):
        # The same rule in the guard walk: another track header cannot answer "no children".
        self.ax.child_hook = lambda item, key, previous: (
            {"status": -25212, "elements": None} if item == "h2" and key == "AXChildren" else None)
        with self.assertRaisesRegex(RuntimeError, r"AXLayoutItem AXChildren \(-25212\)"):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])

    def test_unreadable_selection_is_refused(self):
        # A failed AXSelectedChildren read could hide a second selection.
        self.ax.child_hook = lambda item, key, previous: (
            {"status": -25204, "elements": None} if item == "third" and key == "AXSelectedChildren" else None)
        with self.assertRaises(RuntimeError):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])

    def test_unreadable_event_row_is_never_two_empty_rows(self):
        # A row whose AXChildren failed twice used to read as [[]] twice.
        self.ax.child_hook = lambda item, key, previous: (
            {"status": -25204, "elements": None} if item == "data_row" else None)
        self.assert_refused_with_both_samples(r"-25204")

    # --- two Event List reads agree only when every field attribute agrees ---

    def test_changed_mute_is_not_stable(self):
        self.ax.mute_change = True
        with self.assertRaisesRegex(RuntimeError, "Changing event rows"):
            self.run_probe()

    def test_velocity_change_behind_a_constant_description_is_not_stable(self):
        self.ax.read_hook = lambda item, key: (
            {"status": 0, "value": "100" if self.ax.event_read == 1 else "90"}
            if (item, key) == (26, "AXValueDescription") else None)
        with self.assertRaisesRegex(RuntimeError, "Changing event rows"):
            self.run_probe()
        self.assertEqual([self.output[k]["rows"][0][4] for k in ("first", "second")], ["100", "90"])

    def test_raw_value_change_behind_constant_text_is_not_stable(self):
        # Val shows AXValueDescription; its AXValue changing is still a change.
        self.ax.read_hook = lambda item, key: (
            {"status": 0, "value": 17 if self.ax.event_read == 1 else 18} if (item, key) == (26, "AXValue") else None)
        with self.assertRaisesRegex(RuntimeError, "Changing event rows"):
            self.run_probe()
        self.assertEqual(self.output["first"]["rows"], self.output["second"]["rows"])

    def test_description_cannot_stand_in_for_the_displayed_value(self):
        self.ax.read_hook = lambda item, key: (
            {"status": -25212, "value": None} if (item, key) == (26, "AXValueDescription") else None)
        self.assert_refused_with_both_samples("Val")

    def test_complete_reads_retain_every_field_attribute(self):
        result = self.run_probe()
        self.assertTrue(result["stable"])
        self.assertEqual(result["first"]["rows"], [["cell text", "cell text", 1, 60, "100", "cell text"]])
        self.assertEqual(result["first"]["fields"][0][4]["AXDescription"], {"status": 0, "value": "cell text"})
        self.assertEqual(result["first"]["fields"][0][4]["AXValue"], {"status": 0, "value": 17})

    # --- one guard before every action and every capture ---

    def test_sheet_listed_only_in_axsheets_never_receives_an_action(self):
        for read in ({"status": 0, "elements": ["sheet"]}, {"status": -25204, "elements": None},
                     {"status": 0, "elements": None, "not_an_array": True}):
            with self.subTest(read=read):
                self.fresh().child_hook = lambda item, key, previous, read=read: (
                    read if (item, key) == ("main_window", "AXSheets") else None)
                with self.assertRaisesRegex(RuntimeError, "AXSheets"):
                    self.run_probe("create")
                self.assertEqual(self.ax.actions, [])

    def test_descendant_sheet_never_receives_an_action(self):
        self.ax.tree["main_window"].append("sheet_child")
        with self.assertRaisesRegex(RuntimeError, "sheet"):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])

    def test_sheet_on_the_event_list_stops_the_second_read(self):
        self.ax.child_hook = lambda item, key, previous: (
            {"status": 0, "elements": ["sheet"]}
            if (item, key) == ("list_window", "AXSheets") and self.ax.event_read else None)
        with self.assertRaisesRegex(RuntimeError, "AXSheets"):
            self.run_probe()
        self.assertIn("first", self.output)
        self.assertNotIn("second", self.output)
        self.assertNotIn("stable", self.output)

    def test_region_membership_must_agree_with_the_selected_lane(self):
        for trigger in ("initial", "enabled", "owner_selection", "selection_lane", "event_read"):
            with self.subTest(trigger=trigger):
                ax = self.fresh()
                armed = False

                def move():
                    # Selection and AXParent can still report the former track.
                    ax.tree["third"] = ["clip"]
                    ax.tree["fourth"] = []

                def read(item, key):
                    nonlocal armed
                    if (item, key) == ("make_points", "AXEnabled"):
                        armed = True
                        if trigger == "enabled":
                            move()
                    if trigger == "event_read" and ax.event_read == 2:
                        move()

                def children(item, key, previous):
                    nonlocal armed
                    if not armed or key != "AXSelectedChildren":
                        return
                    if trigger == "selection_lane":
                        # Only the census is inconsistent. A later direct check
                        # on the fourth lane would see the original selection.
                        if item == "third":
                            return {"status": 0, "elements": ["clip"]}
                        if item == "fourth":
                            armed = False
                            return {"status": 0, "elements": []}
                    if trigger == "owner_selection" and item == "fourth":
                        move()

                if trigger == "initial":
                    move()
                ax.read_hook = read
                ax.child_hook = children
                reason = "owner region" if trigger == "owner_selection" else "Selection disagrees"
                with self.assertRaisesRegex(RuntimeError, reason):
                    self.run_probe("baseline" if trigger == "event_read" else "create")
                self.assertNotIn("stable", self.output)
                self.assertNotIn("make_points", ax.actions)
                if trigger == "initial":
                    self.assertEqual(ax.actions, [])

    def test_enablement_read_cannot_authorize_creation_after_target_drift(self):
        changes = ("track", "region", "mode", "sheet", "trim", "project")
        for change, trigger in ((change, n) for change in changes for n in (1, 2)):
            with self.subTest(change=change, trigger=trigger):
                ax = self.fresh()
                checks = 0

                def read(item, key):
                    nonlocal checks
                    if (item, key) == ("make_points", "AXEnabled"):
                        checks += 1
                        if checks == trigger and change == "project":
                            ax.foreign = True
                        if checks == trigger and change == "sheet":
                            ax.tree["main_window"].append("sheet_child")
                    if checks >= trigger:
                        if change == "region" and (item, key) == ("clip", "AXSelected"):
                            return {"status": 0, "value": False}
                        if change == "mode" and (item, key) == ("mode_box", "AXValue"):
                            return {"status": 0, "value": "Touch"}
                        if change == "trim" and (item, key) == ("level_box", "AXValue"):
                            return {"status": -25212, "value": None}

                def children(item, key, previous):
                    if checks >= trigger and change == "track" and (item, key) == ("rail", "AXSelectedChildren"):
                        return {"status": 0, "elements": ["h3"]}

                ax.read_hook = read
                ax.child_hook = children
                with self.assertRaises(RuntimeError):
                    self.run_probe("create")
                self.assertEqual(checks, trigger)
                self.assertNotIn("make_points", ax.actions)

    def test_visible_lane_description_must_stay_consistent(self):
        for status, late in ((-25201, False), (-25204, False), (-25201, True)):
            with self.subTest(status=status, late=late):
                ax = self.fresh()
                reads = 0

                def read(item, key):
                    nonlocal reads
                    if "show_lanes" in ax.actions and (item, key) == ("fourth", "AXDescription"):
                        reads += 1
                        if not late or reads > 1:
                            return {"status": status, "value": None}

                ax.read_hook = read
                if status == -25201 and not late:
                    self.run_probe("create")
                    self.assertIn("make_points", ax.actions)
                else:
                    with self.assertRaises(RuntimeError):
                        self.run_probe("create")
                    self.assertNotIn("make_points", ax.actions)

    def test_final_volume_read_cannot_authorize_a_replaced_lane(self):
        for change in ("parameter_box", "mode_box", "level_box", "clip", "fourth", "selection"):
            with self.subTest(change=change):
                ax = self.fresh()
                checks = 0
                changed = False

                def read(item, key):
                    nonlocal checks, changed
                    if (item, key) == ("make_points", "AXEnabled"):
                        checks += 1
                    if not changed and checks == 2 and (item, key) == ("level_box", "AXValueDescription"):
                        changed = True
                        if change in ax.tree["h4"]:
                            controls = ax.tree["h4"]
                            controls[controls.index(change)] = "replacement"
                    if changed and item == "replacement":
                        # A new control can display the same label and value.
                        return ax.value(change, key)
                    if changed and item == change and key == "AXDescription" and change in ("clip", "fourth"):
                        return {"status": 0, "value": "renamed"}
                    if changed and change == "selection" and (item, key) == ("clip", "AXSelected"):
                        return {"status": 0, "value": False}

                ax.read_hook = read
                with self.assertRaises(RuntimeError):
                    self.run_probe("create")
                self.assertTrue(changed)
                self.assertNotIn("make_points", ax.actions)

    def test_malformed_volume_cannot_authorize_creation(self):
        faults = [("AXValue", v) for v in (False, None, "0", float("nan"), float("inf"))]
        faults += [("AXValueDescription", v) for v in ("  ", 1, True)]
        for key, value in faults:
            for phase in ("census", "dispatch"):
                with self.subTest(key=key, value=value, phase=phase):
                    ax = self.fresh()
                    reads = checks = 0

                    def read(item, attr):
                        nonlocal reads, checks
                        if (item, attr) == ("make_points", "AXEnabled"):
                            checks += 1
                        if (item, attr) == ("level_box", key):
                            reads += 1
                            if (phase == "census" and reads == 2) or (phase == "dispatch" and checks == 2):
                                return {"status": 0, "value": value}

                    ax.read_hook = read
                    with self.assertRaisesRegex(RuntimeError, "Incomplete census|Incomplete lane"):
                        self.run_probe("create")
                    self.assertEqual(checks, 0 if phase == "census" else 2)
                    self.assertNotIn("make_points", ax.actions)

    def test_malformed_focus_and_enablement_cannot_authorize_automation(self):
        for attribute, trigger in (("AXMain", 1), ("AXFrontmost", 1), ("AXEnabled", 1), ("AXEnabled", 2)):
            for malformed in ("false", 1, 0.5):
                with self.subTest(attribute=attribute, trigger=trigger, malformed=malformed):
                    ax = self.fresh()
                    reads = 0

                    def read(item, key):
                        nonlocal reads
                        if key == attribute and (key != "AXEnabled" or item == "make_points"):
                            reads += 1
                            if reads == trigger:
                                return {"status": 0, "value": malformed}

                    ax.read_hook = read
                    with self.assertRaises(RuntimeError):
                        self.run_probe("create")
                    self.assertEqual(reads, trigger)
                    self.assertNotIn("make_points", ax.actions)
                    if attribute != "AXEnabled":
                        self.assertEqual(ax.actions, [])

    def test_creation_disabled_during_target_check_is_not_dispatched(self):
        enabled_reads = 0

        def read(item, key):
            nonlocal enabled_reads
            if (item, key) == ("make_points", "AXEnabled"):
                enabled_reads += 1
                return {"status": 0, "value": enabled_reads == 1}

        self.ax.read_hook = read
        with self.assertRaisesRegex(RuntimeError, "Menu action unavailable"):
            self.run_probe("create")
        self.assertNotIn("make_points", self.ax.actions)

    def test_last_event_field_cannot_hide_lost_table_or_selection(self):
        for change in ("table", "selection", "mode"):
            with self.subTest(change=change):
                ax = self.fresh()
                changed = False

                def read(item, key):
                    nonlocal changed
                    if ax.event_read == 2 and item == 27:
                        changed = True
                        if change == "table":
                            ax.tree["list_window"] = []
                    if changed and change == "selection" and (item, key) == ("clip", "AXSelected"):
                        return {"status": 0, "value": False}
                    if changed and change == "mode" and (item, key) == ("mode_box", "AXValue"):
                        return {"status": 0, "value": "Touch"}

                ax.read_hook = read
                with self.assertRaises(RuntimeError):
                    self.run_probe()
                self.assertTrue(changed)
                self.assertNotIn("stable", self.output)

    def test_menu_lookup_cannot_authorize_creation_after_target_drift(self):
        for change in ("selection", "order", "mode", "command"):
            with self.subTest(change=change):
                ax = self.fresh()
                resolved = False

                def read(item, key):
                    nonlocal resolved
                    if item == "make_points" and key == "AXTitle" and not resolved:
                        resolved = True
                        if change == "order":
                            ax.tree["rail"] = ["h1", "h2", "h4", "h3"]
                        if change == "command":
                            ax.tree["create_menu"] = []
                    if resolved and change == "mode" and (item, key) == ("mode_box", "AXValue"):
                        return {"status": 0, "value": "Touch"}

                def children(item, key, previous):
                    if resolved and change == "selection" and (item, key) == ("rail", "AXSelectedChildren"):
                        return {"status": 0, "elements": ["h3"]}

                ax.read_hook = read
                ax.child_hook = children
                with self.assertRaises(RuntimeError):
                    self.run_probe("create")
                self.assertTrue(resolved)
                self.assertNotIn("make_points", ax.actions)

    def test_package_replaced_at_same_path_stops_before_action(self):
        path = self.ax.path
        original = path.with_suffix(".original")

        def replace_package(item, key, previous):
            if (item, key) == ("main_window", "AXSheets"):
                self.ax.child_hook = lambda *_: None
                path.rename(original)
                self.addCleanup(original.rename, path)
                path.mkdir()
                self.addCleanup(path.rmdir)

        self.ax.child_hook = replace_package
        with self.assertRaisesRegex(RuntimeError, "Wrong project"):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])

    def test_foreign_project_never_receives_an_action(self):
        self.ax.foreign = True
        with self.assertRaises(RuntimeError):
            self.run_probe("create")
        self.assertEqual(self.ax.actions, [])

    # --- a failed read is data in the sample, not an exception ---

    def test_failed_flag_read_is_not_an_empty_flag(self):
        for status in (-25204, -25200, -25212):
            with self.subTest(status=status):
                self.fresh().bad_flag = status
                with self.assertRaisesRegex(RuntimeError, str(status)):
                    self.run_probe()
                self.assertNotIn("stable", self.output)
                for key in ("first", "second"):
                    self.assertEqual(self.output[key]["flags"][0][0], {"status": status, "unreadable": True})
                    self.assertEqual(len(self.output[key]["rows"]), 1)

    def test_failed_attribute_on_a_populated_flag_keeps_both_samples(self):
        self.ax.child_hook = lambda item, key, previous: (
            {"status": 0, "elements": ["lock_flag"]} if item == 10 else None)
        self.ax.read_hook = lambda item, key: (
            {"status": -25204, "value": None} if (item, key) == ("lock_flag", "AXValue") else None)
        self.assert_refused_with_both_samples(r"L AXValue \(-25204\)")
        for key in ("first", "second"):
            self.assertEqual(self.output[key]["flags"][0][0]["AXValue"], {"status": -25204, "value": None})

    def test_failed_field_attribute_keeps_both_samples(self):
        self.ax.read_hook = lambda item, key: (
            {"status": -25204, "value": None} if (item, key) == (26, "AXValueDescription") else None)
        self.assert_refused_with_both_samples(r"Val AXValueDescription \(-25204\)")

    def test_failed_census_attribute_after_creation_keeps_both_censuses(self):
        self.ax.read_hook = lambda item, key: (
            {"status": -25204, "value": None}
            if (item, key) == ("h4", "AXSelected") and "make_points" in self.ax.actions else None)
        with self.assertRaisesRegex(RuntimeError, r"AXSelected \(-25204\)"):
            self.run_probe("create")
        census = self.output["census"]
        self.assertEqual(census["before"]["gaps"], [])
        self.assertTrue(census["after"]["gaps"])
        self.assertNotIn("identical", census)


if __name__ == "__main__":
    unittest.main()
