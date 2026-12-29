"""Offline counterexamples for the disposable #969 checks."""
from collections import Counter
from contextlib import contextmanager
from unittest import TestCase
from unittest.mock import Mock, call, patch

import probe_969 as probe


class Probe(TestCase):
    def test_move_compares_placements_and_sends_without_object_numbers(self):
        def inventory(number, row, start=1, send=2):
            sequence = bytearray(260)
            sequence[8] = number
            sequence[242] = row
            event = bytearray(80)
            event[8] = start
            event[20] = row
            event[32] = number
            return Counter([(b"OCuA", number, b"", b"A", b"a" * 48),
                            (b"UCuA", number, 1, send), (number, bytes(sequence)), (b"qSvE", bytes(event))])

        before, after = inventory(5, 4), inventory(8, 3)
        self.assertEqual(probe.contents(before), probe.contents(after))
        for changed in (inventory(8, 3, start=4), inventory(8, 3, send=1)):
            self.assertTrue(probe.lost(before, changed))
        after.update([(b"OCuA", 9, b"", b" Sub 1", b"b" * 48), (9, (b"b" * 16, "Sub 1", 16))])
        self.assertTrue(probe.only_folder_records(before, after))
        after.update([(b"UCuA", 9, 1, 4)])
        self.assertFalse(probe.only_folder_records(before, after))

    def test_late_mixer_and_region(self):
        read = Mock(side_effect=[ValueError("region missing"), RuntimeError("Mixer stale"), "ready"])
        self.assertEqual(probe.settled_read(read), "ready")
        self.assertEqual(read.call_count, 3)

    def test_persistent_difference(self):
        with self.assertRaisesRegex(RuntimeError, "wrong route"):
            probe.settled_read(Mock(side_effect=RuntimeError("wrong route")), limit=0)

    def test_timeout_is_never_retried(self):
        read = Mock(side_effect=TimeoutError())
        with self.assertRaises(TimeoutError):
            probe.settled_read(read)
        read.assert_called_once()

    @patch.object(probe, "owned")
    @patch.object(probe.time, "sleep")
    def test_late_faders_do_not_repeat_writes(self, *_):
        it = Mock()
        names = list("abcd")
        it.read_tracks.return_value = names
        it.get.return_value = 0
        stale = [dict(name=n, volume="0 dB") for n in names]
        fresh = [dict(name=n, volume=f"{db} dB") for n, db in zip(names, probe.LEVELS)]
        it.strips.side_effect = [stale, stale, fresh] * 4
        probe.mark_tracks(it, names)
        self.assertEqual(it.call.call_count, 4)

    def test_restoration_failure(self):
        @contextmanager
        def mixer():
            yield
            raise RuntimeError("Mixer restore failed")

        it, passed = Mock(), set()
        it.mixer_for_read = mixer
        def observe(_, pending, errors, summing):
            pending.add("L3-one-summing-return")

        with patch.object(probe, "measure", side_effect=observe):
            with self.assertRaisesRegex(RuntimeError, "Mixer restore"):
                probe.mixer_phase(it, "summing", passed, {})
        self.assertFalse(passed)

    def test_default_measures_both_sizes_and_reports_move_failure(self):
        from tempfile import TemporaryDirectory
        from pathlib import Path

        it = Mock()
        it.read_document_count.return_value = 0
        passed, errors = set(), {}
        with TemporaryDirectory() as root, patch.object(probe, "Live", return_value=it), \
             patch.object(probe.subprocess, "run", return_value=Mock(stdout="0")), \
             patch.object(probe.shutil, "copytree"), patch.object(probe.signal, "alarm"), \
             patch.object(probe, "owned"), patch.object(probe, "observe_legend"), \
             patch.object(probe, "mixer_phase"), patch("measure_969_moves.twins"), \
             patch.object(probe, "named"), patch.object(probe, "membership"), \
             patch.object(probe, "anchor_move", side_effect=[None, RuntimeError("wrong route")]) as move:
            probe.run(Mock(binary="unused", out=Path(root)/"run"), passed, errors)
        self.assertEqual(move.call_args_list, [call(it, 4), call(it, 30)])
        self.assertNotIn("L2-anchor-move", passed)
        self.assertEqual(errors["L2-anchor-move"], "wrong route")
