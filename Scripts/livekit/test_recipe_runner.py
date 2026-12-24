#!/usr/bin/env python3
"""The parts of recipe_runner.py that need no Logic."""
import json, struct, tempfile, unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import recipe_runner as R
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
    def test_empty_and_unknown_selections_never_start_a_session(self):
        rows = R.read_table()["recipes"]
        for only in ("", " ", "edit.undo,typo"):
            with self.assertRaises(SystemExit):
                R.select_rows(rows, only, False)
    def test_release_skips_only_after_reading_both_inputs(self):
        args = SimpleNamespace(only=None, release=True)
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        with tempfile.TemporaryDirectory() as folder, patch.object(R, "session") as session:
            path = Path(folder) / "list.json"
            with patch.object(R, "LIST", path):
                for contents in (None, "{", '{"schema":1,"entries":{}}', '{"schema":1,"entries":[{}]}'):
                    if contents is not None:
                        path.write_text(contents)
                    self.assertEqual(R.live(args), 1)
                path.write_text(json.dumps(dict(schema=1, entries=[dict(operation="edit.copy")])))
                with patch.object(R, "read_table", return_value=dict(states={}, recipes=[rows["edit.cut"], rows["edit.copy"]])):
                    self.assertEqual(R.live(args), 0)
                self.assertEqual(R.select_rows([rows["edit.copy"], rows["edit.undo"]], None, True), [rows["edit.undo"]])
                for contents in ("", '// recipes:begin\n#"""{"states":{},"recipes":[]}"""#\n// recipes:end'):
                    table = Path(folder) / "table.swift"
                    table.write_text(contents)
                    with patch.object(R, "TABLE", table):
                        self.assertEqual(R.live(args), 1)
            session.assert_not_called()

    def test_parser_refusal_does_not_pass_or_hide_an_operation_result(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        it, results = Mock(), {}
        it.row.return_value = [], [], None, None
        self.assertTrue(R.run_rows(it, [rows["edit.undo"], rows["edit.copy"]], {}, results))
        self.assertEqual(results, {"edit.undo": "parser only", "edit.copy": "pass"})
        it.row.return_value = ["missing strict parameter refusal"], [], None, None
        R.run_rows(it, [rows["edit.undo"]], {}, results)
        self.assertEqual(results["edit.undo"], "fail")

    def test_broken_project_exception_and_timeout_leave_a_complete_accounting(self):
        for problem in (([], ["tracks"], [], []), RuntimeError("broken"), SystemExit("alarm")):
            with self.subTest(problem=problem), tempfile.TemporaryDirectory() as folder:
                args = SimpleNamespace(out=folder, binary=__file__, only="edit.copy,edit.paste", release=False)
                it = Mock()
                it.row.side_effect = [problem]

                def session(args, out, rows, states, report):
                    report["locale"] = "en-US"
                    return R.run_rows(it, rows, states, report["results"])

                with patch.object(R, "session", session):
                    self.assertEqual(R.live(args), 1)
                report = json.loads((Path(folder) / "results.json").read_text())
                self.assertEqual(report["sha256"], R.sha256(__file__))
                self.assertFalse(report["complete"])
                self.assertNotEqual(report["results"]["edit.copy"], "pass")
                self.assertEqual(report["results"]["edit.paste"], "not run")
                self.assertEqual(it.row.call_count, 1)

    def test_live_menu_titles_identify_each_locale(self):
        it = Mock()
        it.get.side_effect = lambda obj, key: obj
        for loc in R.LOCALES:
            it.ax.children.return_value = [k.title for k in R.census_menus(loc).kids]
            self.assertEqual(R.Live.locale(it), loc)
        it.ax.children.return_value = []
        with self.assertRaises(RuntimeError):
            R.Live.locale(it)

    def test_missing_readers_never_prepare_the_plugin(self):
        rows = [r for r in R.read_table()["recipes"] if R.missing_reader(r)]
        it, results = Mock(), {}
        R.run_rows(it, rows, {}, results)
        self.assertEqual(results, {"plugins.get_param_verified": "no reader",
                                   "plugins.set_param_verified": "no reader"})
        it.row.assert_not_called()

    def test_preservation_is_scoped_to_the_effect(self):
        a, b = dict(name="A", mute=False), dict(name="B", mute=False)
        view = dict(tracks=[a, b], regions_selected=[0], tracks_selected=[1])
        row = dict(op="tracks.select", read="tracks_selected", undo=[])
        self.assertFalse(R.changed(view, dict(view, tracks_selected=[0]), row))
        self.assertTrue(R.changed(view, dict(view, regions_selected=[1]), row))
        moved = dict(view, tracks=[a, dict(b, mute=True)])
        self.assertTrue(R.changed(view, moved, dict(row, moves=["mute:0"])))
        self.assertFalse(R.changed(view, moved, dict(row, moves=["mute:1"])))
        create = dict(op="tracks.create_audio", read="tracks", undo="edit")
        self.assertTrue(R.changed(view, dict(view, tracks=[a, dict(b, name="C"), {}]), create))
        self.assertFalse(R.changed(view, dict(view, tracks=[a, {}, b]), create))
        self.assertTrue(R.changed(view, moved, dict(row, read="tracks")))

    def test_empty_saga_requires_a_non_error_validation_report(self):
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        it = Mock(behind=False, typing=False, names={"saga_steps": [], "saga_key": "test"})
        it.read.return_value = it.settle.return_value = []
        it.whole.return_value = {}
        it.recipe_call.return_value = (dict(ok=True, writes_performed=0), False)
        report = dict(ok=False, issues=[dict(code="empty_plan")], writes_performed=0)
        row = rows["system.saga_preflight"]
        it.call.return_value = (report, False)
        self.assertEqual(R.Live.row(it, row, {})[:2], ([], []))
        for reply, refused in [(report, True), ({}, False), (dict(report, ok=True), False),
                               (dict(report, ok=0), False), (dict(report, writes_performed=1), False),
                               (dict(report, issues=[dict(code="other")]), False)]:
            it.call.return_value = (reply, refused)
            self.assertIn("wrong validation report", R.Live.row(it, row, {})[0])
        self.assertNotIn("reply_says", rows["system.saga_execute"]["refuse"])

    def test_refusal_cannot_move_selection(self):
        it = Mock(behind=False, typing=False, names={})
        it.read.return_value = it.settle.return_value = True
        it.recipe_call.return_value = ({}, False)
        it.call.return_value = ({}, True)
        view = {"tracks_selected": [0]}
        it.whole.side_effect = [view] * 5 + [{"tracks_selected": [1]}, view]
        row = dict(op="project.is_running", read="logic_running", expect={"is": True},
                   undo=[], refuse={"params": {}})
        _, lost, *_ = R.Live.row(it, row, {})
        self.assertIn("refusal changed state", lost)

    def test_only_complete_same_binary_results_can_cut_the_list(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            ledger = root / R.LIST.name
            md = root / "NOT_QUALIFIED_ON_LOGIC13.md"
            for source in (R.LIST, R.LIST.with_name(md.name), R.REPO / "README.md"):
                (root / source.name).write_bytes(source.read_bytes())
            digest = R.sha256(__file__)
            op = "audio.analyze_file"
            results = {op: "pass", "plugins.get_param_verified": "pass",
                       "edit.undo": "pass", "edit.paste": "parser only"}
            for loc in R.LOCALES:
                path = root / loc / "results.json"
                path.parent.mkdir()
                report = dict(sha256=digest, locale=loc, complete=True, selected=list(results), results=results)
                path.write_text(json.dumps(report))
            for change in (dict(complete=False), dict(sha256="other"), dict(locale=R.LOCALES[0]),
                           dict(results=dict(results, **{op: "fail"})),
                           dict(results=dict(results, **{op: "not run"}))):
                path.write_text(json.dumps(dict(report, **change)))
                self.assertFalse(R.eligible(root, digest))
            path.write_text(json.dumps(dict(report, results={})))
            with self.assertRaises(ValueError):
                R.eligible(root, digest)
            path.write_text(json.dumps(report))
            self.assertEqual(R.eligible(root, digest), {op})
            original = json.loads(ledger.read_text())
            original["entries"] = [e for e in original["entries"] if e["operation"] != op]
            with patch.object(R, "LIST", ledger), patch.object(R, "REPO", root):
                R.promote(root, __file__)
            self.assertEqual(json.loads(ledger.read_text()), original)
            self.assertNotIn(f"`{op}`", md.read_text())
            self.assertIn(f"Listed operations: {len(original['entries'])}", md.read_text())
            self.assertIn(f"{len(original['entries'])} of the ", (root / "README.md").read_text())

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
        for op in ("edit.cut", "edit.redo", "tracks.select"):
            self.assertFalse(R.released(rows[op]), op)
        for op in ("edit.copy", "midi.send_note", "edit.undo", "tracks.stack"):
            self.assertTrue(R.released(rows[op]), op)


if __name__ == "__main__":
    unittest.main()
