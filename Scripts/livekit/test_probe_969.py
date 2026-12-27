"""Offline counterexamples for the disposable #969 checks."""
from contextlib import contextmanager
from unittest import TestCase
from unittest.mock import Mock, patch

import probe_969 as probe


class Probe(TestCase):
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

    def test_default_observes_both_surfaces_on_copy(self):
        from contextlib import nullcontext
        from tempfile import TemporaryDirectory
        from pathlib import Path

        it = Mock()
        it.mixer_for_read.side_effect = nullcontext
        it.read_document_count.return_value = 0
        it.settle.return_value = it.read_tracks.return_value = list("abcd")
        it.headers.return_value = list("abcd")
        it.strips.return_value = [dict(name=n, volume=f"{db} dB") for n, db in zip("abcd", probe.LEVELS)]
        it.get.return_value = 0
        it.call.side_effect = RuntimeError("end fixture phase")
        errors = {}
        with TemporaryDirectory() as root, patch.object(probe, "Live", return_value=it), \
             patch.object(probe.subprocess, "run", return_value=Mock(stdout="0")), \
             patch.object(probe.shutil, "copytree"), patch.object(probe.signal, "alarm"), \
             patch.object(probe, "owned"), patch.object(probe, "select_mode"), \
             patch.object(probe, "observe_legend"), patch.object(probe, "mark_tracks"), \
             patch.object(probe, "failure", return_value="end fixture phase"), \
             patch.object(probe, "observe_move_surface", return_value={"rail": []}) as actions, \
             patch.object(probe, "observe_header_menu", return_value="observed menu") as menu:
            probe.run(Mock(binary="unused", out=Path(root)/"run"), set(), errors)
            actions.assert_called_once()
            menu.assert_called_once()
            self.assertIn('"rail": []', errors["L2-anchor-move"])
            self.assertIn("observed menu", errors["L2-anchor-move"])
