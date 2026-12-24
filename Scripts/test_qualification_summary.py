import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import qualification_summary as q


class QualificationSummaryTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.binary = self.dir / "LogicProMCP"
        self.binary.write_bytes(b"binary")
        self.commit = "a" * 40
        self.complete = self.dir / "complete"
        self.complete.write_text(q.sha256(self.binary) + " " + self.commit + "\n")
        inventory = q.ROOT / "Tests/not-run-on-hosted.json"
        for lane in ("release", "debug", "host-tests"):
            host = lane == "host-tests"
            ids = q.manifest.listed_ids(inventory, "logic_host" if host else "live", None if host else lane)
            cases = [f'<testcase classname="{cls}" name="{name}"></testcase>'
                     for cls, name in q.manifest._expected_xunit_index(set(ids))]
            for i, xml in enumerate(["".join(cases)] if host else cases):
                run = self.dir / lane / str(i)
                run.mkdir(parents=True)
                (run / "results.xml").write_text(f"<testsuite>{xml}</testsuite>")
        gaps = json.loads((q.ROOT / "docs/qualification/not-qualified-logic13.json").read_text())
        self.gate = {e["operation"]: e["reason"] for e in gaps["entries"]}
        for line in (q.ROOT / "docs/COMMAND-PARAMETERS.md").read_text().splitlines():
            if line.startswith("## `logic_"):
                tool = line.split("`")[1][6:]
            elif line.startswith("| `"):
                self.gate.setdefault(tool + "." + line.split("`")[1], "exercised")
        self.row = {"op": "tracks.mute", "gate": False}
        table = patch.object(q.recipe_runner, "read_table", return_value={"recipes": [self.row]})
        table.start()
        self.addCleanup(table.stop)
        self.gate["tracks.mute"] = "recipe_refused"
        (self.dir / "gate.json").write_text(json.dumps(self.gate))
        self.path = self.dir / "recipes/results.json"
        self.path.parent.mkdir()
        self.recipe = dict(sha256=q.sha256(self.binary), locale="en-US", selected=["tracks.mute"],
                           results={"tracks.mute": "pass"}, complete=True)
        self.path.write_text(json.dumps(self.recipe))

    def build(self):
        return q.build(self.binary, self.commit, "13.0 (7801)", self.dir)

    def test_only_observed_operations_and_separate_test_lanes(self):
        summary = self.build()
        for op in ("tracks.mute", "tracks.select", "edit.redo", "tracks.list_library"):
            self.assertIn(op, summary["exercised"])
        self.assertEqual(set(summary["not_qualified"]), self.gate.keys() - set(summary["exercised"]))
        self.assertEqual(set(summary["tests_passed"]), {"release", "debug", "host-tests"})
        self.assertNotIn("operator", json.dumps(summary["tests_passed"]))
        self.assertEqual(summary["recipes"], self.recipe)

    def test_no_results_cannot_build_from_inventory(self):
        with self.assertRaises(TypeError):
            q.build(self.binary, self.commit, "13.0 (7801)")
        self.complete.unlink()
        with self.assertRaises(OSError):
            self.build()

    def test_missing_or_unpassed_xunit(self):
        for lane in ("release", "debug", "host-tests"):
            path = self.dir / lane / "0/results.xml"
            original = path.read_text()
            for status in ("skipped", "failure", "error"):
                path.write_text(original.replace("</testcase>", f"<{status}/></testcase>", 1))
                with self.assertRaises(ValueError):
                    self.build()
            path.unlink()
            with self.assertRaises(ValueError):
                self.build()
            path.write_text(original)

    def test_partial_wrong_or_unobserved_recipes(self):
        for difference in [dict(complete=False), dict(error="interrupted"), dict(sha256="f"*64),
                           dict(locale=None), dict(selected=[]), dict(results={}),
                           dict(selected=["tracks.mute"] * 2), dict(results={"tracks.solo": "pass"}),
                           *(dict(results={"tracks.mute": status})
                             for status in ["not run", "no reader", "parser only", "fail", True])]:
            self.path.write_text(json.dumps({**self.recipe, **difference}))
            with self.subTest(difference=difference), self.assertRaises(ValueError):
                self.build()
        self.path.unlink()
        with self.assertRaises(OSError):
            self.build()

    def test_empty_selection_does_not_give_recipe_credit(self):
        self.path.unlink()
        self.path.parent.rmdir()
        with patch.object(q.recipe_runner, "read_table", return_value={"recipes": []}):
            with self.assertRaises(ValueError):
                self.build()
            self.gate["tracks.mute"] = "exercised"
            (self.dir / "gate.json").write_text(json.dumps(self.gate))
            self.assertIsNone(self.build()["recipes"])

    def test_missing_gate_row_and_changed_candidate(self):
        self.binary.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            self.build()
        self.binary.write_bytes(b"binary")
        del self.gate["tracks.solo"]
        (self.dir / "gate.json").write_text(json.dumps(self.gate))
        with self.assertRaises(ValueError):
            self.build()

    def test_check_replays_instead_of_trusting_nonempty_claims(self):
        path = self.dir / q.NAME
        summary = self.build()
        path.write_bytes(q.encode(summary))
        args = ["summary", "check", "--summary", str(path), "--binary", str(self.binary),
                "--commit", self.commit, "--results", str(self.dir)]
        with patch("sys.argv", args), patch.object(q, "logic_version", return_value="13.0 (7801)"):
            q.main()
            for change in [dict(exercised=["invented"]), dict(not_qualified=["invented"]),
                           dict(source_commit="b"*40), dict(recipes=None), dict(schema=1)]:
                path.write_bytes(q.encode({**summary, **change}))
                with self.assertRaises(SystemExit):
                    q.main()


if __name__ == "__main__":
    unittest.main()
