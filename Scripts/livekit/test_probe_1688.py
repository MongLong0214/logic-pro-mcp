"""Offline checks for the independent edit between approval and apply."""
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import Mock, call, patch

import probe_1688 as probe


class ChangedProjectTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.it = Mock(out=Path(folder.name))
        self.before = ["A", "B"]
        self.it.read_tracks.return_value = self.before
        self.it.read_tracks_selected.return_value = [1]
        self.writer = Mock()
        self.writer.call.return_value = ({"success": True}, False)
        self.stop = Mock()
        mocks = patch.multiple(probe, Live=Mock(return_value=self.writer), owned=Mock(), stop_server=self.stop,
                               wait_for=lambda read, ready, limit: read())
        mocks.start()
        self.addCleanup(mocks.stop)

    def tearDown(self):
        self.it.call.assert_not_called()
        self.stop.assert_called_once_with(self.writer)
        self.writer.record.close.assert_called_once_with()

    def test_edit_through_other_server(self):
        expected = ["A", "Manual"]
        self.it.read_tracks.side_effect = [self.before, self.before, expected]
        self.assertEqual(probe.intervening_rename(self.it, 1, self.before), expected)
        self.assertEqual(self.writer.call.call_args_list, [
            call("tracks.select", {"index": 1}), call("tracks.rename", {"index": 1, "name": "Manual"})])

    def test_no_rename_when_selection_did_not_move(self):
        self.it.read_tracks_selected.return_value = [0]
        with self.assertRaisesRegex(RuntimeError, "select rename target"):
            probe.intervening_rename(self.it, 1, self.before)
        self.writer.call.assert_called_once_with("tracks.select", {"index": 1})

    def test_writer_success_without_rail_change_fails(self):
        with self.assertRaisesRegex(RuntimeError, "intervening rename failed"):
            probe.intervening_rename(self.it, 1, self.before)
