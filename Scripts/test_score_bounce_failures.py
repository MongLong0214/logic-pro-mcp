"""Faults which leave plausible sound, file lengths or stale state behind."""
from copy import deepcopy
from pathlib import Path
import struct
import tempfile
import unittest

import numpy as np

from .score_bounces.plan import RenderError, jobs, recover, render
from .score_bounces.verify import compare_runs, measure
from .test_score_bounces import Host, revision, score_bytes, wav
from .score_bounces.revision import score_pair


class Revisions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.plan = revision()

    def capture(self, name="run"):
        path = self.root / name
        return path, render(Host(), self.plan, path)

    def test_invalid_decoded_format_and_multiple_payloads(self):
        directory, _ = self.capture()
        file = directory / "mix.wav"
        original = file.read_bytes()
        self.assertEqual(original[12:16], b"fmt ")
        for field, offset, layout, value in (("bits", 34, "H", 19), ("stride", 32, "H", 8),
                                              ("byte_rate", 28, "I", 176400)):
            with self.subTest(field=field), self.assertRaises(RenderError):
                data = bytearray(original)
                struct.pack_into("<" + layout, data, offset, value)
                file.write_bytes(data)
                measure(directory, self.plan)
        for extra in (b"data" + struct.pack("<I", 6) + bytes(6), original[12:36],
                      b"LIST" + struct.pack("<I", 55) + b"x", b"\0"):
            with self.subTest(trailer=extra[:4]), self.assertRaises(RenderError):
                data = bytearray(original + extra)
                struct.pack_into("<I", data, 4, len(data) - 8)
                file.write_bytes(data)
                measure(directory, self.plan)

    def test_bounded_ancillary_chunks_preserve_the_decoded_hash(self):
        _, first = self.capture()
        directory, _ = self.capture("metadata")
        file = directory / "mix.wav"
        raw = file.read_bytes()
        data = bytearray(raw[:12] + b"JUNK\x01\0\0\0a\0" + raw[12:] + b"LIST\4\0\0\0INFO")
        struct.pack_into("<I", data, 4, len(data) - 8)
        file.write_bytes(data)
        second = measure(directory, self.plan)
        self.assertTrue(compare_runs(first, second, deterministic=True)["identical"])
        self.assertNotEqual(first["files"]["mix"]["file"], second["files"]["mix"]["file"])
        with self.assertRaises(RenderError):
            measure(directory, self.plan, expected=first["digest"])

    def test_aliases_and_missing_controls_fail_before_rendering(self):
        for label in ("BASS", "MIX", "REMOVe-Bass", "NO_NOTES", "mutED"):
            other = deepcopy(self.plan)
            other["parts"][label] = other["parts"].pop("lead")
            with self.subTest(name=label), self.assertRaises(RenderError):
                jobs(other)
        for field, value in (("gain_db", True), ("padding", True), ("inputs", " "),
                             ("revision", [1, 2]), ("stage", None), ("bars", [False, 44100])):
            with self.subTest(field=field), self.assertRaises(RenderError):
                jobs(dict(self.plan, **{field: value}))
        for field, value in (("tracks", "abc"), ("tracks", [" "]), ("tracks", [True]),
                             ("spans", [[0, 12, 15]]), ("spans", [[0, 44100]])):
            other = deepcopy(self.plan)
            other["parts"]["lead"][field] = value
            with self.subTest(field=field), self.assertRaises(RenderError):
                jobs(other)

    def test_loud_but_wrong_outputs_cannot_substitute_for_parts(self):
        for index, name in enumerate(("mix", "bass", "remove-bass", "remove-lead")):
            directory, _ = self.capture(f"audible{index}")
            path = directory / (name + ".wav")
            # A peak test for simultaneous energy cannot catch wrong stereo content.
            changed = np.zeros((44100, 2))
            changed[1000:39001] = [-.04, .07]
            wav(path, changed)
            with self.subTest(output=name), self.assertRaises(RenderError):
                measure(directory, self.plan)

    def test_one_silent_layer_of_a_declared_interval_is_insufficient(self):
        plan = deepcopy(self.plan)
        plan["parts"]["lead"]["spans"].append([4000, 4500])
        with self.assertRaises(RenderError):
            render(Host(), plan, self.root / "silent")

    def test_failed_bounce_cannot_leave_an_apparently_final_wav(self):
        class Partial(Host):
            def bounce(self, path):
                path.write_bytes(b"RIFF")
                raise TimeoutError("unfinished output")

        p = self.root / "partial"
        host = Partial()
        with self.assertRaises(TimeoutError):
            render(host, self.plan, p)
        self.assertEqual(host.state, host.original)
        self.assertFalse((p / "mix.wav").exists())
        self.assertFalse(any(p.rglob("*.wav")))

    def test_replacing_a_previous_output_during_capture_is_rejected(self):
        class Replacement(Host):
            def bounce(self, path):
                result = super().bounce(path)
                if self.count == 1:
                    self.first = result
                if self.count == 2:
                    scratch = self.first.with_suffix(".tmp")
                    scratch.write_bytes(self.first.read_bytes())
                    scratch.replace(self.first)
                return result

        host = Replacement()
        with self.assertRaises(RenderError):
            render(host, self.plan, self.root / "swap")
        self.assertEqual(host.state, host.original)

    def test_state_restoration_requires_exact_types(self):
        class BadRestore(Host):
            def restore(self, state):
                super().restore(state)
                self.state["mutes"][0] = 0

        p = self.root / "typed"
        with self.assertRaises(RenderError):
            render(BadRestore(), self.plan, p)
        self.assertTrue((p / "restore.json").is_file())

    def test_changed_plan_cannot_redirect_recovery(self):
        class Stopped(Host):
            def restore(self, state):
                raise OSError("offline")

        directory = self.root / "private"
        host = Stopped()
        with self.assertRaises(OSError):
            render(host, self.plan, directory)
        later = Host()
        before = later.snapshot()
        with self.assertRaises(RenderError):
            recover(later, dict(self.plan, controls="different"), directory)
        self.assertEqual(later.snapshot(), before)
        link = self.root / "alias"
        link.symlink_to(directory, target_is_directory=True)
        with self.assertRaises(RenderError):
            recover(later, self.plan, link)
        self.assertTrue((directory / "restore.json").is_file())
        self.assertEqual(later.snapshot(), before)

    def test_foreign_document_at_exit_receives_no_restore(self):
        class Switch(Host):
            restored = False

            def bounce(self, path):
                self.state["project"] = "unrelated"
                raise KeyboardInterrupt()

            def restore(self, state):
                self.restored = True

        host = Switch()
        directory = self.root / "lost"
        with self.assertRaises(RenderError):
            render(host, self.plan, directory)
        self.assertFalse(host.restored)
        self.assertEqual(host.state["project"], "unrelated")
        self.assertTrue((directory / "restore.json").is_file())

    def test_distinct_samples_with_the_same_peak_report_variation(self):
        previous, first = self.capture()
        directory, _ = self.capture("variable")
        for name in ("mix", "bass", "lead", "remove-bass", "remove-lead"):
            file = directory / (name + ".wav")
            raw = np.frombuffer(file.read_bytes()[44:], np.uint8).reshape(-1, 6)
            data = file.read_bytes()[:44] + np.roll(raw, 1, axis=0).tobytes()
            file.write_bytes(data)
        second = measure(directory, self.plan)
        result = compare_runs(first, second, deterministic=False, directories=(previous, directory))
        self.assertGreater(result["deviations"]["mix"]["mean_variance"], 0)
        self.assertGreater(result["deviations"]["mix"]["peak"], .16)
        with self.assertRaises(RenderError):
            compare_runs(first, second, deterministic=False)
        with self.assertRaises(RenderError):
            compare_runs(first, second, deterministic=False, directories=(directory, previous))
        self.assertFalse(result["identical"])
        self.assertEqual(result["peak_delta"]["mix"], 0)
        self.assertIn("mix", result["changed"])
        with self.assertRaises(RenderError):
            compare_runs(first, second, deterministic=True)
        with self.assertRaises(RenderError):
            compare_runs(first, second, deterministic=0)

    def test_one_repeat_cannot_be_submitted_twice(self):
        _, first = self.capture()
        with self.assertRaises(RenderError):
            compare_runs(first, deepcopy(first), deterministic=True)

    def test_report_cannot_be_mutated_through_the_plan(self):
        _, report = self.capture()
        copy = deepcopy(report)
        self.plan["bars"][1] += 1
        self.assertEqual(report, copy)

    def test_empty_score_retains_untouched_absolute_wire_events(self):
        primary = score_bytes()
        clean = score_bytes(True)
        parts = self.plan["parts"]
        self.assertEqual(score_pair(primary, clean, parts)["removed"], 3)
        for field in ("marker", "name", "controller_time", "controller", "leftover"):
            with self.subTest(field=field), self.assertRaises(RenderError):
                score_pair(primary, score_bytes(True, field), parts)
        for raw in (primary[:-1], primary + b"x", b"invalid", clean, score_bytes(False, "release")):
            with self.subTest(length=len(raw)), self.assertRaises(RenderError):
                score_pair(raw, clean, parts)

    def test_same_labels_cannot_hide_different_project_or_midi_bytes(self):
        for field in self.plan["files"]:
            class Changed(Host):
                def read_inputs(self):
                    state = super().read_inputs()
                    state["files"][field] += b"changed"
                    return state

            host = Changed()
            with self.subTest(field=field), self.assertRaisesRegex(RenderError, "target_changed"):
                render(host, self.plan, self.root / "target")
            self.assertEqual(host.count, 0)

    def test_revision_only_switch_before_second_capture(self):
        class Changed(Host):
            switched = False

            def snapshot(self):
                row = super().snapshot()
                if self.count == 1 and not self.switched and row == self.state:
                    # Observe must see the genuine target. Only the next ownership read changes.
                    if getattr(self, "after_readback", False):
                        self.switched = True
                        row["revision"] = "other"
                return row

            def observe(self):
                row = super().observe()
                if self.count == 1 and getattr(self, "finished", False):
                    self.after_readback = True
                return row

            def bounce(self, path):
                result = super().bounce(path)
                self.finished = True
                return result

        host = Changed()
        with self.assertRaisesRegex(RenderError, "foreign_project"):
            render(host, self.plan, self.root / "changed")
        self.assertEqual(host.count, 1)
        self.assertEqual(host.state, host.original)

    def test_restore_failure_keeps_original_capture_error(self):
        class Broken(Host):
            def bounce(self, path):
                raise ValueError("capture")

            def restore(self, state):
                raise OSError("restore")

        with self.assertRaisesRegex(OSError, "restore") as caught:
            render(Broken(), self.plan, self.root / "both")
        self.assertIsInstance(caught.exception.__cause__, ValueError)
        self.assertEqual(str(caught.exception.__cause__), "capture")

    def test_sources_are_checked_again_after_restoring_the_copy(self):
        for key in ("primary", "empty", "inputs", "source", "voices"):
            class Changed(Host):
                def read_inputs(self):
                    result = super().read_inputs()
                    if self.count:
                        result[key] = score_bytes(True, "controller") if key in ("primary", "empty") else "stale"
                    return result

            host = Changed()
            with self.subTest(field=key), self.assertRaises(RenderError):
                render(host, self.plan, self.root / ("again-" + key))
            self.assertEqual(host.state, host.original)

    def test_each_layer_requires_its_own_mute_observations(self):
        for field in ("region", "inspector", "mute"):
            class Missing(Host):
                def observe(self):
                    result = super().observe()
                    del result["tracks"][1][field]
                    return result

            host = Missing()
            with self.subTest(field=field), self.assertRaises(RenderError):
                render(host, self.plan, self.root / ("missing-" + field))
            self.assertEqual(host.state, host.original)

    def test_pre_master_solos_use_the_declared_gain_without_fitting(self):
        class Gain(Host):
            def bounce(self, path):
                super().bounce(path)
                if self.state["stage"] == "final":
                    raw = path.read_bytes()
                    x = np.frombuffer(raw[44:], np.uint8).reshape(-1, 3).astype(np.int32)
                    pcm = (x[:, 0] | (x[:, 1] << 8) | (x[:, 2] << 16))
                    signed = ((pcm ^ 8388608) - 8388608).reshape(-1, 2)
                    wav(path, signed / (2 * 8388608.0))
                return path

        target = dict(self.plan, stage="pre_master", gain_db=float(20 * np.log10(.5)))
        report = render(Gain(), target, self.root / "master")
        self.assertAlmostEqual(report["acoustic"]["gain"], .5)
        self.assertEqual(report["files"]["lead"]["gain_db"], 0)
        self.assertEqual(report["files"]["mix"]["stage"], "final")
        with self.assertRaises(RenderError):
            measure(self.root / "master", dict(target, gain_db=0))
        nonlinear = dict(target, mix_law="shared_processing")
        acoustic = measure(self.root / "master", nonlinear)["acoustic"]
        self.assertEqual(acoustic["law"], "shared_processing")
        self.assertIs(acoustic["residual_checked"], False)
        self.assertIn("Shared processing", acoustic["residual_skipped_reason"])

    def test_damaged_journal_cannot_change_the_original_settings(self):
        class Interruption(Host):
            def bounce(self, path):
                journal = path.parent / "restore.json"
                journal.write_bytes(b"{}")
                raise TimeoutError("session lost")

        host = Interruption()
        folder = self.root / "damaged"
        with self.assertRaises(RenderError):
            render(host, self.plan, folder)
        self.assertEqual(host.state, host.original)
        self.assertEqual((folder / "restore.json").read_bytes(), b"{}")
        with self.assertRaises(RenderError):
            recover(host, self.plan, folder)
        self.assertEqual(host.state, host.original)

    def test_directory_alias_cannot_erase_someone_elses_file(self):
        other = self.root / "unrelated"
        other.mkdir()
        untouched = other / "mix.wav"
        untouched.write_bytes(b"other capture")

        class Moved(Host):
            def bounce(self, path):
                path.parent.rename(path.parent.with_name("moved"))
                path.parent.symlink_to(other, target_is_directory=True)
                raise TimeoutError("wrong directory")

        host = Moved()
        with self.assertRaises(RenderError):
            render(host, self.plan, self.root / "alias")
        self.assertEqual(untouched.read_bytes(), b"other capture")
        self.assertEqual(host.original, host.state)
