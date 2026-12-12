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

    def test_policy_readback_failure_blocks_receipt(self):
        job = self.job
        job.policy = "initial"
        job.settings = Mock(side_effect=[None, RuntimeError("changed")])
        with self.assertRaisesRegex(RuntimeError, "project_policy"):
            job.cleanup()
        job.settings.assert_called_with(verify=True)
        with self.assertRaisesRegex(RuntimeError, "unverified cleanup"):
            live.seal(self.root)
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
