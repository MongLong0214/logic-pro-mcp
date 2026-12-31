import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import Mock

import probe_303 as probe


class Probe303Tests(unittest.TestCase):
    def test_exactly_one_duplicate_and_intervening_change(self):
        notes = Counter({(0, 120, 60, 100, 1): 2, (120, 240, 64, 91, 2): 1})
        after = probe.change(notes, 60, 100, 91)
        self.assertEqual(after[(0, 120, 60, 100, 1)], 1)
        self.assertEqual(after[(0, 120, 60, 91, 1)], 1)
        user = probe.change(after, 64, 91, 92)
        self.assertEqual(probe.change(user, 60, 91, 100), probe.change(notes, 64, 91, 92))
        self.assertEqual(notes[(0, 120, 60, 100, 1)], 2)

    def test_record_requires_exhaustion_and_one_match(self):
        record = bytearray(36+144)
        record[:4] = b"qSvE"
        record[28] = 144
        record[36] = 0x90
        record[-16] = 0xf1
        data = bytes(24)+record
        self.assertEqual(probe.note_record(data, 4), 60)
        for bad in [data + record, data[:-1], data + b"x"]:
            with self.assertRaises(RuntimeError):
                probe.note_record(bad, 4)

    def test_offline_edits_and_event_list_words(self):
        notes = Counter({(38400+294, 300, 57, 100, 0): 2, (38406, 300, 49, 100, 0): 2, (38412, 300, 60, 100, 0): 2})
        for name, pitches, _, same in probe.OFFLINE:
            notes = probe.edited(notes, pitches, same)
        self.assertEqual(notes, Counter({(38400+240, 300, 57, 100, 0): 2, (39006, 300, 49, 90, 0): 2}))
        self.assertEqual(probe.labels(notes), Counter({("3 1 2 1", "0 0 1 60", 57, 100, 1): 2, ("3 1 3 127", "0 0 1 60", 49, 90, 1): 2}))

    def test_nonempty_session_never_copies_or_deletes_existing_project(self):
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as root:
            existing = Path(root)/"Observation.logicx"
            existing.mkdir()
            with patch.object(probe, "Live", return_value=Mock(server=None)), \
                    patch.object(probe, "document_count", return_value=1), \
                    patch.object(probe.shutil, "copytree") as copy, \
                    patch.object(probe.signal, "signal"), patch.object(probe.signal, "alarm"), \
                    patch("sys.argv", ["probe", "--out", root, "--binary", "unused"]), patch("builtins.print"):
                self.assertEqual(probe.main(), 1)
                copy.assert_not_called()
                self.assertTrue(existing.is_dir())

    def test_preview_and_collateral_delta_are_exact(self):
        disk = Counter({(38400, 300, 60, 100, 0): 2, (38880, 300, 64, 91, 0): 1})
        before = dict(start_tick=0, length=300, pitch=60, velocity=100, channel=1)
        body = dict(before=before, after=dict(before, velocity=91), occurrence=2, ppq=960,
                    note_count=3, selected_count=1, write_attempted=False)
        self.assertTrue(probe.preview_matches(body, disk))
        self.assertFalse(probe.preview_matches(dict(body, after=before), disk))
        old = dict(before, pitch=64, start_tick=480, velocity=91)
        reply = dict(verified=False, observed_delta=dict(missing=[old], unexpected=[dict(old, velocity=92)]))
        self.assertTrue(probe.collateral_detected(reply, disk))
        self.assertFalse(probe.collateral_detected(dict(reply, observed_delta={}), disk))

    def test_cancellation_waits_for_requested_velocity_and_ack(self):
        from unittest.mock import patch
        it = Mock()
        it.submit.return_value = 4
        it.get.side_effect = [['row'], 60, '91', ['row'], 60, '92']
        it.ax.children.return_value = list(range(8))
        it.receive.return_value = {"error": {"code": -32800}}
        with patch.object(probe, 'event_table'), patch.object(probe.time, 'sleep'):
            probe.interrupt(it, "plan", 92)
        self.assertEqual(it.get.call_count, 6)
        it.receive.assert_called_once()
