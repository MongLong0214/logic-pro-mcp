"""Offline counterexamples for the disposable #969 measurements."""
from contextlib import contextmanager
from unittest import TestCase
from unittest.mock import Mock, patch

import probe_969 as probe


class Measurements(TestCase):
    def test_stationary_faders(self):
        names = ["a", "folder", "c", "b", "d"]
        it = Mock()
        it.read_tracks.return_value = names
        it.strips.return_value = [dict(name=n, volume=f"{db} dB") for n, db in zip(names, [-6, 0, -9, -12, -15])]
        with self.assertRaises(RuntimeError):
            probe.check_markers(it, names, [0, None, 2, 1, 3])

    @patch.object(probe, "stopped")
    @patch.object(probe.time, "sleep")
    def test_sort_timeout(self, *_):
        it = Mock()
        names = ["B", "a", "가", "あ"]
        it.read_tracks.return_value = it.settle.return_value = names
        with self.assertRaises(RuntimeError):
            probe.native_sort(it, names)

    def test_wrong_mixed_order(self):
        it = Mock()
        it.locale.return_value = "en-US"
        with patch.object(probe, "rename", side_effect=lambda _, names, i, n: names[:i]+[n]+names[i+1:]), \
             patch.object(probe, "native_sort", side_effect=[["0001 z", "0002 あ", "0003 가", "0010 A"],
                                                            ["B", "a", "あ", "가"]]):
            with self.assertRaises(RuntimeError):
                probe.collation(it, ["w", "x", "y", "z"])

    def test_recovery_is_not_preservation(self):
        it = Mock()
        with self.assertRaises(RuntimeError):
            probe.automatic_result(it, preserved=False, recovered=True)
        it.note.assert_called_with(automatic_preserved=False, automatic_recovered=True)

    def test_intervening_fader_edit(self):
        it = Mock()
        expected = dict(names=["Bass"], strips=[dict(name="Bass", volume="-6 dB")])
        changed = dict(expected, strips=[dict(name="Bass", volume="-9 dB")])
        with patch.object(probe, "undo_state", return_value=changed), patch.object(probe, "stopped"):
            with self.assertRaises(RuntimeError):
                probe.undo_once(it, expected)
        it.call.assert_not_called()

    def test_restoration_failure(self):
        @contextmanager
        def mixer():
            yield
            raise RuntimeError("Mixer restore failed")

        it, passed = Mock(), set()
        it.mixer_for_read = mixer
        it.read_tracks.return_value = list("abcd")
        it.strips.return_value = [dict(name=n) for n in "abcd"]
        with patch.object(probe, "stopped"), patch.object(probe, "select_mode"), \
             patch.dict(probe.MEASUREMENTS, {"stack": Mock()}):
            with self.assertRaisesRegex(RuntimeError, "Mixer restore"):
                probe.mixer_phase(it, "stack", passed, {})
        self.assertFalse(passed)

    def test_undo_only_from_observed_checkpoint(self):
        it = Mock()
        it.call.return_value = ({}, False)
        state = dict(names=["Bass"], flags=[[("mute", 0)]], owner=0, region=["Bass", "bars 1-2"],
                     title="Undo Rename", strips=[dict(name="Bass", output="Stereo Out")])
        with patch.object(probe, "stopped"), patch.object(probe, "undo_state") as read:
            for key, changed in (("title", "Undo Edit"), ("flags", [[("mute", 1)]]),
                                 ("owner", 1), ("region", ["Bass", "bars 2-3"]),
                                 ("strips", [dict(name="Bass", output="Bus 1")])):
                read.return_value = dict(state, **{key: changed})
                with self.assertRaises(RuntimeError):
                    probe.undo_once(it, state)
            it.call.assert_not_called()
            read.return_value = state
            probe.undo_once(it, state)
            it.call.assert_called_once_with("edit.undo")

    def test_default_observes_both_surfaces_without_trial(self):
        from contextlib import nullcontext
        from tempfile import TemporaryDirectory
        from pathlib import Path

        it = Mock()
        it.mixer_for_read.side_effect = nullcontext
        it.read_document_count.return_value = 0
        it.read_tracks.return_value = list("abcd")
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
             patch.object(probe, "observe_header_menu", return_value="observed menu") as menu, \
             patch.object(probe, "rename") as rename, patch.object(probe, "native_sort") as sort:
            probe.run(Mock(binary="unused", out=Path(root)/"run", measure=None), set(), errors)
            actions.assert_called_once()
            menu.assert_called_once()
            self.assertIn('"rail": []', errors["L2-anchor-move"])
            self.assertIn("observed menu", errors["L2-anchor-move"])
            rename.assert_not_called()
            sort.assert_not_called()
