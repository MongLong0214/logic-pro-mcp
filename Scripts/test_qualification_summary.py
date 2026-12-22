import json, tempfile, unittest
from pathlib import Path

import qualification_summary as q

ROOT = Path(__file__).resolve().parent.parent


class QualificationSummaryTests(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.binary = self.dir / "LogicProMCP"
        self.binary.write_bytes(b"binary")
        self.commit = "a" * 40
        self.summary = q.build(self.binary, self.commit, "13.0 (7801)")

    def test_real_inputs_give_a_summary_that_fits_its_binary(self):
        self.assertTrue(self.summary["exercised"])
        self.assertTrue(self.summary["not_qualified"])
        self.assertEqual(q.check(self.summary, self.binary, self.commit), [])

    def test_another_binary_or_commit_is_refused(self):
        other = self.dir / "other"
        other.write_bytes(b"changed")
        self.assertEqual(len(q.check(self.summary, other, self.commit)), 1)
        self.assertEqual(len(q.check(self.summary, self.binary, "b" * 40)), 1)

    def test_empty_evidence_is_refused(self):
        self.summary["exercised"] = []
        self.assertEqual(q.check(self.summary, self.binary, self.commit), ["exercised is empty"])


if __name__ == "__main__":
    unittest.main()
