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


if __name__ == "__main__":
    unittest.main()
