import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import Mock, patch

import probe_302 as probe


class Probe302Tests(unittest.TestCase):
    def test_existing_document_is_never_removed(self):
        with tempfile.TemporaryDirectory() as folder:
            existing = Path(folder) / "Observation.logicx"
            existing.mkdir()
            (existing / "keep").write_text("untouched")
            live = Mock(server=None)
            with patch.object(probe, "Live", return_value=live), patch.object(probe, "document_count", return_value=1), \
                    patch("sys.argv", ["probe", "--binary", "unused", "--out", folder]), patch("builtins.print"), \
                    patch.object(probe.signal, "alarm"), patch.object(probe.signal, "signal"):
                self.assertEqual(probe.main(), 1)
            self.assertEqual((existing / "keep").read_text(), "untouched")
            live.start.assert_not_called()

    def test_incomplete_without_fingerprint_cannot_pass(self):
        notes = Counter([(0, 480, 83, 91, 1)] * 2)
        answer = {"canonical_notes_complete": False}
        self.assertFalse(probe.agrees(answer, notes, 7680))
        answer["qualification_sha256"] = probe.digest(notes, 7680)
        self.assertTrue(probe.agrees(answer, notes, 7680))
        self.assertFalse(probe.agrees(answer, notes, 0))
        self.assertFalse(probe.agrees(answer, Counter(list(notes)), 7680))
        answer["notes"] = []
        self.assertFalse(probe.agrees(answer, notes, 7680))

    def test_wrong_table_has_window_evidence_and_failure_location(self):
        it = Mock()
        it.window.return_value = "win"
        it.regions.return_value = ["region"]
        it.ax.children.side_effect = lambda node: {"win": ["pane"], "pane": ["table"]}.get(node, [])
        it.L.matches.side_effect = lambda text, key: text == "Event"
        values = {"win": {"AXTitle": "Observation"}, "pane": {"AXRole": "AXGroup", "AXDescription": "Event"},
                  "table": {"AXRole": "AXTable", "AXRows": [1, 2, 3]},
                  "region": {"AXDescription": "Take", "AXSelected": True}}
        it.get.side_effect = lambda node, key: values[node].get(key)
        with tempfile.TemporaryDirectory() as directory, patch.object(probe.time, "monotonic", side_effect=[0, 7]):
            it.copy = Path(directory) / "Observation.logicx"
            try:
                probe.event_table(it, 2)
            except RuntimeError as exc:
                message = probe.diagnostic(it, exc)
            else:
                self.fail("accepted wrong row count")
            self.assertRegex(message, r"probe_302.py:\d+")
            self.assertIn("(3, 0, 2, True)", message)
            self.assertIn("Take", message)
            self.assertIn('"rows": 3', (it.copy.parent / "window.jsonl").read_text())
