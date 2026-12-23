#!/usr/bin/env python3
"""The parts of live_1697_recipes.py that need no Logic."""
import json, struct, tempfile, unittest
from pathlib import Path

import live_1697_recipes as R
import logic_live_ax as L

DUMPS = R.REPO / "docs/observations/evidence/2026-09-27-send-slot-strip-dumps-ko-KR-en-US.json"


class Dumped(R.Live):
    """The reader over one recorded Mixer strip."""
    def __init__(self, elements):
        self.L, self.ax, self.elements = L, self, elements

    def children(self, element):
        return [e for e in self.elements if e["path"].rpartition(".")[0] == element["path"]]

    def get(self, element, name):
        text = str(element[{"AXRole": "role", "AXDescription": "desc", "AXHelp": "help", "AXValue": "value", "AXValueDescription": "valuedesc"}[name]])
        return None if text.startswith("<-") else int(text[1:]) if text[:1] == "#" and text[1:].isdigit() else text


class Recipes(unittest.TestCase):
    def test_the_table_agrees_with_the_documents_and_the_menu_censuses(self):
        self.assertEqual(R.check(R.LEDGER), 0)

    def test_a_midi_file_is_read_with_running_status_and_skipped_metadata(self):
        track = (b"\x00\xff\x03\x02ab" b"\x00\x90\x3c\x64" b"\x83\x60\x3c\x00" b"\x00\x40\x50" b"\x81\x70\x80\x40\x00" b"\x00\xff\x2f\x00")
        data = b"MThd" + struct.pack(">IHHH", 6, 0, 1, 480) + b"MTrk" + struct.pack(">I", len(track)) + track
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "a.mid"
            path.write_bytes(data)
            self.assertEqual(R.smf(path), [[0.0, 60, 100, 1.0], [1.0, 64, 80, 0.5]])

    def test_an_answer_that_says_something_else_than_the_reading_is_no_proof(self):
        bus = {"kind": "bus", "number": 5}
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {"current": {**bus, "name": "Bus 5"}}), [])
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {"current": {"kind": "bus", "number": 6}}), ["agrees"])
        self.assertEqual(R.unmet({"agrees": "current"}, None, bus, {}), ["agrees"])
        self.assertEqual(R.unmet({"reply_has_all": True}, None, [], {"names": []}), ["reply_has_all"])

    def test_a_strip_is_read_the_same_in_korean_and_in_english(self):
        dumps = json.loads(DUMPS.read_text())["dumps"]
        for locale in ("ko-KR", "en-US"):
            empty, sent, other = [Dumped(d["elements"]).strip(d["elements"][0]) for d in dumps if d["locale"] == locale][:3]
            self.assertEqual((empty["name"], empty["output"], empty["sends"]), ("Audio 1", {"kind": "stereo_output"}, []))
            self.assertEqual(sent["sends"], [[{"kind": "bus", "number": 256}, False]])
            self.assertEqual(sent["levels"], ["-\u221e"])
            self.assertEqual(other["inserts"], [["E-Piano", False]])

    def test_the_release_run_leaves_the_gate_its_own_rows(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        self.assertFalse(R.released(rows["edit.cut"]))
        for op in ("edit.copy", "midi.send_note", "edit.undo", "tracks.stack"):
            self.assertTrue(R.released(rows[op]), op)


if __name__ == "__main__":
    unittest.main()
