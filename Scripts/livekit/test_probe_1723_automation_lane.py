"""Offline failure cases for the disposable automation probe."""
import pathlib
import sys
import unittest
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


if __name__ == "__main__":
    unittest.main()
