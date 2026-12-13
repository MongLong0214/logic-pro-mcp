"""Exercise restart boundaries without launching Logic."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from Scripts.score_rebuild import schedule as batch


class BatchTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def test_retry_preserves_first_attempt_and_reuses_receipt(self):
        kind = "arrangement"
        old = batch.private_dir(self.root / "Host" / kind / "1")
        project = old / "Open.logicx"
        project.mkdir()
        def complete(folder, target, attempt):
            batch.put_json(folder / "Host" / target / attempt / "host.json",
                           dict(completed=True, reopenedWithBankDetached=True))
        with patch.object(batch.unattended, "launch", side_effect=complete) as launch:
            result = batch._host(self.root, kind)
            self.assertNotEqual(result[0], old)
            self.assertTrue(project.is_dir())
            self.assertEqual(result, batch._host(self.root, kind))
            launch.assert_called_once()

    def test_reject_alias_and_ambiguous_resume(self):
        parent = batch.private_dir(self.root / "Host" / "edits")
        link = parent / "1"
        link.symlink_to(self.root)
        with self.assertRaisesRegex(batch.Refuse, "unsafe_host_attempt"):
            batch._host(self.root, "edits")
        link.unlink()
        for name in ("1", "2"):
            batch.put_json(batch.private_dir(parent / name) / "host.json", {})
        with self.assertRaisesRegex(batch.Refuse, "ambiguous_host"):
            batch._host(self.root, "edits")

    def test_lease_released_on_failure(self):
        with self.assertRaisesRegex(batch.Refuse, "job_already_running"):
            with batch.lease(self.root), batch.lease(self.root):
                self.fail()
        with batch.lease(self.root):
            pass

    def test_bad_manifest_row_does_not_stop_batch(self):
        manifest = self.root / "batch.json"
        batch.put_json(manifest, [None, dict(mix="absent.wav", stems="parts")])
        records = batch.run(batch.entries(manifest), self.root / "runs", True)
        self.assertEqual(len(records), 2)
        self.assertEqual(records[0]["reason"], "invalid_manifest_row")
        self.assertNotEqual(records[1]["reason"], records[0]["reason"])
        for row in records:
            self.assertEqual(row["status"], "failed")
            self.assertGreater(row["processHighWaterBytes"], 0)
            self.assertEqual(row["sunoCredits"], 0)
