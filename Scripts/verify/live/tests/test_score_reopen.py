"""Read synthetic SMFs and simulate the Logic driver without opening a DAW."""
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

try:
    import mido
except ImportError:
    mido = None

from Scripts.verify.live import score_fixture

if sys.platform == "darwin":
    from Scripts.verify.live import score_reopen as live


@unittest.skipUnless(mido, "live MIDI parser")
class LaneTests(unittest.TestCase):
    def test_note_off_must_release_the_original_channel(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "parts.mid"
            score_fixture.generate(path)
            doc = mido.MidiFile(path)
            note_off = next(event for event in doc.tracks[1] if event.type == "note_off")
            note_off.channel += 1
            doc.save(path)
            with self.assertRaisesRegex(ValueError, "release"):
                score_fixture.verify_midi(path, "first")

    def test_preserving_note_counts_does_not_permit_a_swap(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "parts.mid"
            score_fixture.generate(path)
            score_fixture.verify_midi(path, "first")
            doc = mido.MidiFile(path)
            lead, bass = doc.tracks[1:]
            # Keep the control changes at their original absolute times.
            for lane, changes in [(lead, [(4320, 480), (5760, 1560)]),
                                  (bass, [(480, 4320), (1560, 5760)])]:
                absolute, events = 0, []
                for message in lane:
                    absolute += message.time
                    target = absolute
                    if message.type in ("note_on", "note_off") and message.note in (43, 69):
                        target = dict(changes)[absolute]
                        message.note = 43 if lane is lead else 69
                        if message.type == "note_on":
                            message.velocity = 82 if lane is lead else 96
                    events.append((target, message))
                lane.clear()
                previous = 0
                for at, message in sorted(events, key=lambda item: item[0]):
                    lane.append(message.copy(time=at - previous))
                    previous = at
            doc.save(path)
            with self.assertRaisesRegex(ValueError, "note"):
                score_fixture.verify_midi(path, "first")


@unittest.skipUnless(sys.platform == "darwin" and mido, "Logic qualification dependencies")
class DriverTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.root = Path(private.name)
        with patch.object(live.Host, "__init__", return_value=None):
            fixture = live.Qualification(self.root)
        self.job = fixture
        fixture.ax = Mock()
        fixture.ax.same.side_effect = lambda a, b: a == b

    def test_ambiguous_reopen_keeps_residual_when_window_is_not_frontmost(self):
        job = self.job
        job.project.mkdir()
        job.active = Mock()
        job.existing = [21]
        job.windows = Mock(return_value=[21, 24])
        job.value = lambda w, key: job.project.as_uri() if (w, key) == (24, "Document") else None
        job.close_project = Mock()
        with patch.object(live.subprocess, "run"), patch.object(live, "wait", side_effect=TimeoutError):
            with self.assertRaises(TimeoutError):
                job.open_project()
        with self.assertRaisesRegex(RuntimeError, "generated_project"):
            job.cleanup()
        job.close_project.assert_not_called()
        self.assertIn("generated_project", json.loads((self.root / "cleanup.json").read_text())["residual"])

    def test_parent_termination_requests_verifiable_cleanup(self):
        import signal
        job = self.job
        job.policy = "original"
        job.settings = Mock()
        before = signal.getsignal(signal.SIGTERM)
        def interrupted():
            handler = signal.getsignal(signal.SIGTERM)
            self.assertTrue(callable(handler))
            self.assertIsNot(handler, before)
            handler(signal.SIGTERM, None)
        job.new_project = interrupted
        with self.assertRaises(TimeoutError):
            job.run()
        self.assertIs(signal.getsignal(signal.SIGTERM), before)
        job.settings.assert_called_with(verify=True)
        self.assertEqual(json.loads((self.root / "cleanup.json").read_text())["residual"], [])
        self.assertFalse((self.root / "complete.json").exists())

    def test_bound_open_and_restore_policy_on_timeout(self):
        job = self.job
        job.project.mkdir()
        job.active = Mock()
        job.policy = "original"
        job.new_project = Mock()
        job.settings = Mock()
        job.windows = Mock(return_value=[])
        with patch.object(live.subprocess, "run", side_effect=live.subprocess.TimeoutExpired("open", 15)) as call:
            with self.assertRaises((live.subprocess.TimeoutExpired, RuntimeError)):
                job.run()
        self.assertIn("timeout", call.call_args.kwargs)
        self.assertGreater(call.call_args.kwargs["timeout"], 0)
        self.assertLessEqual(call.call_args.kwargs["timeout"], 30)
        job.settings.assert_called_with(verify=True)
        self.assertIn("generated_project", json.loads((self.root / "cleanup.json").read_text())["residual"])
        self.assertFalse((self.root / "complete.json").exists())

    def test_obscured_control_never_posts_even_if_logic_stays_frontmost(self):
        job = self.job
        job.ax.app = 11
        job.ax.ax.AXUIElementCreateSystemWide.return_value = 22
        job.current = Mock()
        job.value = lambda *args: dict(x=0, y=0, w=10, h=10)
        def hit(root, x, y, result):
            result._obj.value = 33 if root == job.ax.app else 44
            return 0
        job.hit = hit
        with patch.object(live, "Quartz") as events, patch.object(live.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "obscured"):
                job.click(5, 33)
            events.CGEventPost.assert_not_called()
            events.CGEventPostToPid.assert_not_called()
        released = [call.args[0] for call in job.ax.cf.CFRelease.call_args_list]
        self.assertIn(22, released)
        self.assertIn(44, released)

    def test_seal_rejects_an_export_replaced_after_validation(self):
        job = self.job
        job.menu = job.tracks = job.panel = Mock()
        def simulate():
            score_fixture.generate(job.source)
            job.validate_midi(job.source, "first")
            (job.root / "cleanup.json").write_text('{"residual":[],"failures":{}}')
            for name in ["initial-output.json", "initial-policy.json"]:
                (job.root / name).write_text("{}")
            for stage in ("first", "repeat", "pitch", "timing", "velocity", "instrument", "mute"):
                for part in ("mix", "lead", "bass"):
                    (job.root / f"{stage}-{part}.wav").write_bytes(b"sample")
            for stage in ("saved", "first", "pitch", "timing", "velocity", "instrument", "mute"):
                song = mido.MidiFile(job.source)
                song.ticks_per_beat = 480
                for lane in song.tracks:
                    for event in lane:
                        event.time //= 2
                        if lane is song.tracks[1] and event.type in ("note_on", "note_off"):
                            if stage == "pitch":
                                event.note += 1
                            if stage == "velocity" and event.type == "note_on":
                                event.velocity = 76
                            if stage == "timing" and event.type == "note_on":
                                event.time += 30
                        if stage == "timing" and lane is song.tracks[1] and event.type == "control_change" and event.time:
                            if event.time != 1920:
                                event.time -= 30
                patch_name = "Solid Soul Electric Bass" if stage == "instrument" else "Studio Grand"
                for track, name in zip(song.tracks[1:], (patch_name, "Epic Cloud Formation")):
                    track.insert(1, mido.MetaMessage("instrument_name", name=name))
                song.save(job.root / (stage + ".mid"))
                job.export(stage)
            (job.root / "pitch.mid").write_bytes((job.root / "first.mid").read_bytes())
        def claim(label, timeout, record):
            record["release"] = {"released": True}
            return contextlib.nullcontext(True)
        job.run = simulate
        with (patch.object(live.exclusive, "claim", claim), patch.object(live.tempfile, "mkdtemp", return_value=self.root),
              patch.object(live, "Qualification", return_value=job), patch.object(live.time, "sleep"),
              patch.object(sys, "argv", ["fixture", "--output-root", str(self.root)]),
              contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, "pitch.mid")):
            live.main()
        self.assertFalse((job.root / "complete.json").exists())

    def test_duplicate_normalized_region_identity(self):
        job = self.job
        job.tracks = Mock(return_value="window")
        job.one = lambda parent, role, name, **kw: name
        rows = ["A", "B"]
        children = {"트랙 헤더": rows, "트랙 콘텐츠": rows,
                    "A": ["QA1750Lead", "QA1750Lead, duplicate"], "B": ["QA1750Bass"]}
        job.find = lambda parent, *args, **kw: children[parent]
        job.value = lambda element, attr: element if attr == "Description" else 0
        with self.assertRaisesRegex(RuntimeError, "generated regions"):
            job.lanes()

    def test_failure_between_projects_cannot_skip_output_restoration(self):
        job = self.job
        job.settings = Mock()
        job.new_project = Mock()
        job.open_project = Mock(side_effect=RuntimeError("reopening failed"))
        job.bounce_defaults = {"295": "original", "710": "original"}
        job.project_front = Mock(return_value=False)
        with self.assertRaises(RuntimeError):
            job.run()
        self.assertGreaterEqual(job.open_project.call_count, 2)
        report = json.loads((self.root / "cleanup.json").read_text())
        self.assertIn("bounce_defaults", report["residual"])

    def test_failed_driver_never_announces_evidence(self):
        def claim(*args):
            return contextlib.nullcontext(True)
        output = io.StringIO()
        self.job.run = Mock(side_effect=RuntimeError("restoration failed"))
        with (patch.object(live.exclusive, "claim", claim),
              patch.object(live, "Qualification", return_value=self.job),
              patch.object(sys, "argv", ["fixture", "--output-root", str(self.root)]),
              contextlib.redirect_stdout(output), self.assertRaises(RuntimeError)):
            live.main()
        self.assertNotIn("LOGIC_SCORE_E2E_DIR=", output.getvalue())
        self.assertEqual(list(self.root.rglob("complete.json")), [])

    def test_verify_output_in_a_second_dialog_before_forgetting_defaults(self):
        job = self.job
        job.last_stage = "timing"
        job.bounce_defaults = {"295": "initial", "710": "initial"}
        job.bounce = Mock()
        job.bounce_dialog = Mock(return_value="new dialog")
        job.configure = Mock(side_effect=RuntimeError("readback mismatch"))
        job.cancel_bounce = Mock()
        with self.assertRaisesRegex(RuntimeError, "readback mismatch"):
            job.restore_output()
        job.configure.assert_called_once_with("new dialog", verify=True)
        job.cancel_bounce.assert_called_once_with("new dialog")
        self.assertTrue(job.bounce_defaults)
        job.configure.side_effect = None
        job.restore_output()
        self.assertFalse(job.bounce_defaults)
        self.assertNotEqual(*(call.args[0] for call in job.bounce.call_args_list))

    def test_policy_readback_failure_blocks_receipt(self):
        job = self.job
        job.policy = "initial"
        job.settings = Mock(side_effect=[None, RuntimeError("changed")])
        with self.assertRaisesRegex(RuntimeError, "project_policy"):
            job.cleanup()
        job.settings.assert_called_with(verify=True)
        with self.assertRaisesRegex(RuntimeError, "unverified cleanup"):
            live.seal(self.root, job.validated)
        self.assertFalse((self.root / "complete.json").exists())

    def test_recovered_output_does_not_hide_original_failure(self):
        job = self.job
        job.settings = Mock()
        job.new_project = Mock()
        job.open_project = Mock(side_effect=[RuntimeError("reopen"), None])
        job.project_front = Mock(return_value=True)
        job.bounce_defaults = {"295": "initial", "710": "initial"}
        job.restore_output = Mock(side_effect=job.bounce_defaults.clear)
        with self.assertRaisesRegex(RuntimeError, "reopen"):
            job.run()
        job.restore_output.assert_called_once_with()
        self.assertEqual(json.loads((self.root / "cleanup.json").read_text())["residual"], [])
        self.assertFalse((self.root / "complete.json").exists())


class ExclusiveTests(unittest.TestCase):
    def test_only_the_exact_parent_bundle_may_wait_for_its_driver(self):
        import os
        from Scripts.verify.live import exclusive

        wanted = "anchored-filter"
        row = dict(pid=os.getpid(), kind="test bundle",
                   args="runner LogicProMCPPackageTests.xctest --filter " + wanted)
        server = dict(row, kind="LogicProMCP server")
        stranger = dict(row, pid=row["pid"] + 10)
        cases = [([], False), ([row], True), ([stranger], False), ([server], False),
                 ([row, stranger], False), ([row, server], False),
                 ([dict(row, args=row["args"] + " --filter another")], False),
                 ([dict(row, args=row["args"] + "extended")], False)]
        with tempfile.TemporaryDirectory() as directory:
            lock = str(Path(directory) / "claim")
            for rivals, expected in cases:
                with self.subTest(rivals=rivals), patch.object(exclusive.os, "getppid", return_value=row["pid"]), \
                        patch.object(exclusive, "competing_now", return_value=dict(readable=True, value=rivals)):
                    record = {}
                    with exclusive.claim("fixture", 0, record, path=lock, parent_test_filter=wanted) as held:
                        self.assertEqual(held, expected)
                    self.assertTrue(record["release"]["released"])
                    with exclusive.claim("normal", 0, {}, path=lock) as held:
                        self.assertEqual(held, not rivals)
