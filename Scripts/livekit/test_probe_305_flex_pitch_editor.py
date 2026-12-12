import pathlib
import unittest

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


if __name__ == "__main__":
    unittest.main()
