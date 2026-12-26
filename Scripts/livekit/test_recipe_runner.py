#!/usr/bin/env python3
"""The parts of recipe_runner.py that need no Logic."""
import json, struct, tempfile, unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import recipe_runner as R
import logic_live_ax as L

DUMPS = R.REPO / "docs/observations/evidence/2026-09-27-send-slot-strip-dumps-ko-KR-en-US.json"


class PinnedMixerTests(unittest.TestCase):
    @patch.object(R.subprocess, "run")
    def test_only_an_exact_native_open_and_close_pair_explains_the_change(self, run):
        for opened, closed in [(False, False), (True, False), (False, True)]:
            live = Mock(out=Path("/tmp"), copy=Path("/tmp/Recipes.logicx"))
            one, both = ["Recipes.logicx"], ["Recipes.logicx", "Second.logicx"]
            live.read_documents.side_effect = [one, both, one]
            live.read_mixer_visible.side_effect = [True, False, False, False]
            live.settle.side_effect = [both, one, True]
            live.osa.return_value = "/tmp/Recipes.logicx, /tmp/Second.logicx"
            self.assertEqual(R.Live.compare_open_mixer(live, True, opened, closed), not opened and not closed)
            live.ax.perform.assert_called_once()
            live.osa.assert_called_with('close document "Second.logicx" saving no')

    def test_inspector_and_repeated_paths_are_not_second_mixers(self):
        live = R.Live.__new__(R.Live)
        live.pinned_document, live.window = "copy", Mock(return_value="window")
        live.ax, live.L = Mock(), Mock()
        live.get = lambda e, k: "AXGroup" if k == "AXRole" else e
        live.L.matches.side_effect = lambda text, label: text.startswith("mixer")
        live.ax.children.return_value = ["inspector", "mixer", "mixer"]
        self.assertTrue(live.read_mixer_visible())
        live.ax.children.assert_called_once_with("window")
        live.ax.children.return_value = ["inspector"]
        self.assertFalse(live.read_mixer_visible())
        live.ax.children.return_value = ["mixer", "mixer2"]
        with self.assertRaisesRegex(RuntimeError, "ambiguous Mixer"):
            live.read_mixer_visible()


class SagaCancellationTests(unittest.TestCase):
    def test_execution_reply_survives_cancel_receiving_first(self):
        live = R.Live.__new__(R.Live)
        live.pending, live.lines = {}, Mock()
        live.lines.get.side_effect = ['{"id":1}', '{"id":2}']
        self.assertEqual(live.receive(2), {"id": 2})
        self.assertEqual(live.receive(1), {"id": 1})


class SortPreparationTests(unittest.TestCase):
    def test_sort_maps_all_four_numeric_names_to_fresh_refs(self):
        live = Mock(names={})
        original = ["오디오 1", "오디오 2", "Deluxe", "오디오 3"]
        before = ["003 Recipe sort", "002 Recipe sort", "001 Recipe sort", "000 Recipe sort"]
        live.read_tracks.side_effect = [original, before]
        live.call.return_value = ({"verified": True}, False)
        live.settle.side_effect = [before[:i] + original[i:] for i in range(1, 5)]
        live.resource.return_value = {"data": [{"name": n, "track_ref": str(i)} for i, n in enumerate(before)]}
        R.Live.learn_sort(live, original)
        self.assertEqual(live.names["sorted_refs"], ["3", "2", "1", "0"])
        self.assertEqual(live.names["sorted_names"], before[::-1])
        self.assertEqual(live.call.call_count, 4)

    def test_sort_requires_each_rename_to_land(self):
        live = Mock()
        original = list("ABCD")
        live.read_tracks.return_value = original
        live.call.return_value = ({"verified": True}, False)
        live.settle.return_value = original
        with self.assertRaisesRegex(RuntimeError, "rename failed"):
            R.Live.learn_sort(live, original)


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
    def test_report_requires_exact_issues_and_successful_transport(self):
        expected = {"ok": False, "issues": ["missing_project"]}
        self.assertEqual(R.report_errors(expected, expected, False), [])
        self.assertTrue(R.report_errors(expected, expected, True))
        for changed in ({"ok": 0}, {"issues": []}, {"issues": ["missing_project", "other"]}):
            self.assertTrue(R.report_errors(expected, dict(expected, **changed), False))

    def test_input_leaf_requires_matching_bus_numbers(self):
        reader = Dumped([])
        self.assertTrue(reader.input_bus_leaf("Bus 5  (버스 5) ← Audio", 5))
        self.assertFalse(reader.input_bus_leaf("Bus 5  (버스 6)", 5))
        self.assertFalse(reader.input_bus_leaf("Bus 15", 5))

    def test_master_measurement_returns_only_a_borrowed_mixer_even_on_error(self):
        for visible in (False, True):
            live = R.Live.__new__(R.Live)
            live.ax, live.owned_mixer = Mock(), False
            live.pane = Mock(return_value="button")
            live.get = Mock(return_value=0)
            live.read_mixer_visible = Mock(side_effect=lambda: visible or live.owned_mixer)
            live.settle = Mock(side_effect=[True, False, True, False])
            live.strips = Mock(side_effect=[[dict(sliders=1, output=None, volume="-6.0 dB")], RuntimeError("AX")])
            self.assertEqual(live.read_master(), -6.0)
            self.assertFalse(live.owned_mixer)
            with self.assertRaisesRegex(RuntimeError, "AX"):
                live.read_master()
            self.assertFalse(live.owned_mixer)
            self.assertEqual(live.ax.perform.call_count, 0 if visible else 4)

    def test_sort_cleanup_restores_original_selection_only_on_the_original_rail(self):
        start = dict(tracks=["a", "b", "c", "d"], regions=["r"], mixer=True,
                     tracks_selected=[2], regions_selected=[0])
        end = dict(start, tracks_selected=[3], regions_selected=[])
        live = Mock()
        live.whole.return_value = start
        R.Live.restore_sort_selection(live, start, end, {})
        live.steps.assert_called_once_with([{"call": "tracks.select", "params": {"index": 2}}], {})
        live.restore_selection.assert_called_once_with(start)
        live.reset_mock()
        for changed in (dict(tracks=list("dcba")), dict(mixer=False), dict(regions=[])):
            with self.assertRaises(RuntimeError):
                R.Live.restore_sort_selection(live, start, dict(end, **changed), {})
        live.steps.assert_not_called()
        live.whole.return_value = end
        with self.assertRaisesRegex(RuntimeError, "selection not restored"):
            R.Live.restore_sort_selection(live, start, end, {})

    def test_unproved_pair_never_uses_matching_name_and_ordinal(self):
        live = Mock(names={"track0": "오디오 1"})
        live.call.return_value = ({"strips": {"rows": [{"name": "오디오 1", "mixer_strip_ref": "mix"}]},
                                   "associations": {"coverage": "unavailable", "rows": []}}, False)
        with patch.object(R.time, "sleep"), self.assertRaisesRegex(RuntimeError, "no uniquely associated"):
            R.Live.reference(live, 0)

    def test_reference_uses_assignment_and_ordinal_from_the_same_read(self):
        live = Mock(names={"track0": "Audio 1"})
        strips = {"rows": [{"name": "Audio 1", "mixer_strip_ref": "mix_1",
                            "send_slots": [{"state": "occupied_unknown_destination", "ordinal": 1}]}]}
        def snapshot(index):
            return {"strips": strips, "associations": {"coverage": "partial",
                    "rows": [{"track_index": index, "mixer_strip_ref": "mix_1"}]}}, False
        live.call.side_effect = [snapshot(3), snapshot(0)]
        with patch.object(R.time, "sleep"):
            self.assertEqual(R.Live.reference(live, 0), "mix_1")
        self.assertEqual(R.Live.send_ordinal(live), 1)
        self.assertEqual([c.args[0] for c in live.call.call_args_list], ["project.inspect_session"] * 2)

    def test_threshold_requires_both_selection_samples(self):
        before = dict(tracks_selected=[3], regions_selected=[])
        after = dict(tracks_selected=[0], regions_selected=[])
        reply = dict(target_identity=dict(track_index=0), observed_track_selection=dict(before=[3], after=[0]))
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_track_selection"]["before"] = [1]
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), before)

    def test_compressor_reports_both_selections(self):
        before = dict(tracks_selected=[2], regions_selected=[0], regions=[["MIDI", "help"]])
        after = dict(before, tracks_selected=[0], regions_selected=[])
        reply = dict(target_identity=dict(track_index=0), observed_track_selection=dict(before=[2], after=[0]))
        self.assertNotEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_region_selection"] = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                                                  selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        self.assertEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)
        reply["observed_region_selection"]["selected_tracks_before"] = [2]
        self.assertNotEqual(R.effect_view(before, after, "threshold_selects_audio_1", reply), after)

    def test_insert_requires_selection_disclosure_and_preserves_every_other_field(self):
        before = dict(tracks_selected=[3], regions_selected=[0], regions=[["MIDI", "help"]], mixer=True)
        after = dict(before, tracks_selected=[0], regions_selected=[])
        trace = dict(track_select_verified=True, requested_track=0)
        reply = dict(select_trace=trace)
        unselected = dict(before, regions_selected=[])
        self.assertEqual(R.effect_view(unselected, after, "insert_selects_audio_1", reply), after)
        self.assertEqual(R.effect_view(unselected, after, "insert_selects_audio_1", {}), unselected)
        self.assertEqual(R.effect_view(before, after, "insert_selects_audio_1", reply), before)
        reply["observed_region_selection"] = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                                                  selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        self.assertEqual(R.effect_view(before, dict(after, mixer=False), "insert_selects_audio_1", reply), after)

    def test_region_deselection_requires_two_matching_observations(self):
        start = dict(regions=[["MIDI", "help"]], regions_selected=[0])
        after = dict(start, regions_selected=[])
        evidence = dict(regions_before=1, regions_after=1, selected_names_before=["MIDI"],
                        selected_names_after=[], selected_tracks_before=[3], selected_tracks_after=[])
        def expected(fields):
            return R.effect_view(start, after, "clear_only_region", dict(observed_region_selection=fields))
        self.assertEqual(expected(evidence), after)
        for key in evidence:
            self.assertEqual(expected({k: v for k, v in evidence.items() if k != key}), start)

    def test_send_mode_requires_one_checked_mode_and_preserves_other_marks(self):
        self.assertEqual(R.checked_send_mode(["포스트 페이더", "Bus 5"]), {"mode": "post_fader", "other": ["Bus 5"]})
        self.assertEqual(R.checked_send_mode(["推子前"])["mode"], "pre_fader")
        self.assertEqual(R.checked_send_mode(["Post-balance"])["mode"], "post_pan")
        for marks in ([], ["Post Pan", "Pre Fader"], ["Bus 5"]):
            with self.assertRaises(RuntimeError):
                R.checked_send_mode(marks)

    def test_import_requires_a_fresh_save_even_before_edited_mark(self):
        it = Mock(copy=Path("/tmp/Recipes.logicx"), sequence_needs_save=True)
        it.get.return_value = False
        it.call.return_value = (dict(verified=True, document_path=str(it.copy), unsaved_changes=False,
                                     verify_source="file_mtime"), False)
        R.Live.save_rail(it)
        R.Live.save_rail(it)
        it.call.assert_called_once_with("project.save", {"path": str(it.copy)})
        it.sequence_needs_save = True
        it.call.return_value = (dict(verified=True, document_path="/tmp/Other.logicx"), False)
        with self.assertRaises(RuntimeError):
            R.Live.save_rail(it)

    def test_compact_read_uses_original_slider_scale_even_on_failure(self):
        live = Mock(original_zoom=0.8)
        live.snapshot.side_effect = RuntimeError("unreadable header")
        with self.assertRaises(RuntimeError):
            R.Live.whole(live)
        self.assertEqual([c.args for c in live.vertical_zoom.call_args_list], [(0.8,), (0.0,)])

    def test_pending_creation_needs_single_matching_path_for_cleanup(self):
        live = Mock(created_document=None)
        live.read_document_count.return_value = 1
        reply = dict(phase="created_project_window_pending", state="B", operation="project.new",
                     write_attempted=True, observed_document_path="/Music/Untitled.logicx")
        live.osa.return_value = "/Music/Other.logicx"
        R.Live.remember_created_document(live, reply, True)
        self.assertIsNone(live.created_document)
        live.osa.return_value = reply["observed_document_path"]
        R.Live.remember_created_document(live, reply, True)
        self.assertEqual(live.created_document, live.osa.return_value)

    def test_external_document_must_be_exact_created_project_and_alone(self):
        live = Mock(out=Path("/tmp/run"), created_document="/Music/Untitled.logicx")
        live.read_document_count.return_value = 1
        for paths in ["/Music/Other.logicx", "/tmp/run-other/X.logicx", "/Music/Untitled.logicx, /tmp/run/X.logicx"]:
            live.osa.return_value = paths
            with self.assertRaises(RuntimeError):
                R.Live.close_own(live)
        self.assertFalse(any(c.args == ("close every document saving no",) for c in live.osa.call_args_list))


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
                it.row.side_effect = [problem, ([], [], [], [])]

                def session(args, out, rows, states, report):
                    report["locale"] = "en-US"
                    return R.run_rows(it, rows, states, report["results"])

                with patch.object(R, "session", session):
                    self.assertEqual(R.live(args), 1)
                report = json.loads((Path(folder) / "results.json").read_text())
                self.assertEqual(report["sha256"], R.sha256(__file__))
                interrupted = isinstance(problem, SystemExit)
                self.assertEqual(report["complete"], not interrupted)
                self.assertNotEqual(report["results"]["edit.copy"], "pass")
                self.assertEqual(report["results"]["edit.paste"], "not run" if interrupted else "parser only")
                self.assertEqual(it.row.call_count, 1 if interrupted else 2)
                self.assertEqual(it.cleanup.call_count, it.row.call_count)
                self.assertEqual(it.recover.call_count, 0 if interrupted else 1)

    def test_cleanup_cancels_nested_ui_and_preserves_existing_windows(self):
        it = Mock(owned_mixer=False)
        it.overlays.side_effect = [["menu", "sheet", "dialog", "old"], ["sheet", "dialog", "old"],
                                   ["dialog", "old"], ["old"]]
        it.get.side_effect = lambda e, key: {"AXRole": "AXMenu" if e == "menu" else "AXWindow",
                                             "AXCancelButton": e + "-cancel"}.get(key)
        it.dismiss.side_effect = lambda e: R.Live.dismiss(it, e)
        it.ax.perform.return_value = 0
        with patch.object(R.time, "sleep"):
            R.Live.cleanup(it, ["old"])
        self.assertEqual([c.args for c in it.ax.perform.call_args_list],
                         [("menu", "AXCancel"), ("sheet-cancel", "AXPress"), ("dialog-cancel", "AXPress")])

    def test_popup_without_ax_menu_is_closed_only_for_its_owner(self):
        it, quartz = Mock(), Mock()
        owned, old = ("popup", 123, 5), ("popup", 123, 3)
        it.overlays.side_effect = [[owned, old], [old]]
        it.popup_windows.return_value = [owned, old]
        it.front.return_value = "com.apple.logic10"
        with patch.dict(R.sys.modules, {"Quartz": quartz}), patch.object(R.time, "sleep"):
            R.Live.cleanup(it, [old])
        self.assertEqual([c.args[0] for c in quartz.CGEventPostToPid.call_args_list], [123, 123])

    def test_cleanup_exception_cannot_pass_or_stop_the_next_row(self):
        it, results = Mock(), {}
        it.row.side_effect = [([], [], None, None), ([], [], None, None)]
        it.cleanup.side_effect = [RuntimeError("open sheet"), None, None]
        rows = {r["op"]: r for r in R.read_table()["recipes"]}
        R.run_rows(it, [rows["system.dialog_state"], rows["edit.copy"]], {}, results)
        self.assertEqual(results, {"system.dialog_state": "fail", "edit.copy": "pass"})
        it.recover.assert_called_once()

    def test_only_a_reported_single_deselection_is_accounted_for(self):
        prior = dict(regions=["one"], regions_selected=[0], tracks_selected=[3])
        now = dict(prior, regions_selected=[])
        reply = dict(state="B", reason="readback_mismatch", verified=False, selected_before=1,
                     selected_after=0, regions_before=1, regions_after=1)
        self.assertEqual(R.effect_view(prior, now, "deselect_only_region", reply), now)
        for field in reply:
            partial = dict(reply)
            del partial[field]
            self.assertNotEqual(R.effect_view(prior, now, "deselect_only_region", partial), now)
        self.assertNotEqual(R.effect_view(prior, now, "deselect_only_region", reply), dict(now, tracks_selected=[1]))

    def test_drummer_cannot_hide_an_edit_to_an_existing_region(self):
        start = dict(regions=[["old"]], regions_selected=[0])
        after = dict(regions=[["new"], ["old"]], regions_selected=[0], tracks_selected=[3])
        reply = dict(observed_region_selection=dict(regions_before=1, regions_after=2, selected_names_before=["old"],
                                                   selected_names_after=["new"], selected_tracks_after=[3]), observed_track_index=3)
        effect = "selected_session_player_region"
        self.assertEqual(R.effect_view(start, after, effect, reply)["regions"], after["regions"])
        for bad in (dict(after, regions=["new", "edited"]), dict(after, regions_selected=[1]),
                    dict(after, regions=["new", "extra", "old"])):
            self.assertEqual(R.effect_view(start, bad, effect, reply), start)
        self.assertEqual(R.effect_view(start, after, effect, {}), start)

    def test_recording_snapshot_reads_the_live_checkbox(self):
        live = Mock(apart=False, labels=json.loads(R.LEDGER.read_text())["labels"])
        live.headers.return_value, live.regions.return_value = ["header"], []
        live.ax.children.return_value = ["name", "box"]
        fields = {"name": {"AXRole": "AXTextField", "AXDescription": "instrument"},
                  "box": {"AXRole": "AXCheckBox", "AXDescription": "녹음 중 녹음 활성화", "AXValue": 1},
                  "header": {"AXSelected": True}}
        live.get.side_effect = lambda node, key: fields[node].get(key)
        self.assertEqual(R.Live.snapshot(live)["tracks"][0]["armed"], 1)
        fields["box"]["AXDescription"] += " extra"
        self.assertNotIn("armed", R.Live.snapshot(live)["tracks"][0])

    def test_record_accounts_for_only_the_selected_tracks_arm_bit(self):
        before = dict(tracks=[dict(armed=0, mute=0) for _ in range(4)], tracks_selected=[3])
        after = dict(before, tracks=before["tracks"][:3] + [dict(armed=1, mute=0)])
        reply = {"observed_record_arm": {"track": 3, "before": False, "after": True}}
        expected = R.effect_view(before, after, "arm_selected_track_3", reply)
        self.assertEqual(expected, after)
        self.assertNotEqual(R.effect_view(before, after, "arm_selected_track_3", {}), after)
        after["tracks"][3]["mute"] = 1
        self.assertNotEqual(expected, after)

    def test_marker_name_cell_is_read_once_and_partial_tables_are_retried(self):
        it = Mock()
        it.app.return_value = "app"
        it.ax.walk.return_value = [("table", 0)]
        it.get.side_effect = lambda obj, key: {"app": ["window"], "table": {
            "AXRole": "AXTable", "AXRows": ["one", "two"]}.get(key), "name": "Marker"}[obj]
        cells = [0, 1, "cell", 3]
        it.ax.children.side_effect = [cells, ["name"], cells, [], cells, ["name"], cells, ["name"]]
        self.assertEqual(R.Live.read_marker_window(it), [])
        self.assertEqual(R.Live.read_marker_window(it), ["Marker", "Marker"])

    def test_marker_count_does_not_call_delete(self):
        it = Mock()
        it.read_markers.return_value = ["same", "same", "last"]
        self.assertEqual(R.Live.read_marker_count(it), 3)
        it.call.assert_not_called()

    def test_live_menu_titles_identify_each_locale(self):
        it = Mock()
        it.get.side_effect = lambda obj, key: obj
        for loc in R.LOCALES:
            it.ax.children.return_value = [k.title for k in R.census_menus(loc).kids]
            self.assertEqual(R.Live.locale(it), loc)
        it.ax.children.return_value = []
        with self.assertRaises(RuntimeError):
            R.Live.locale(it)

    def test_threshold_uses_named_insert_in_reverse_ax_order_and_closes_on_error(self):
        for value in (40, "bad"):
            live = Mock(names={"track0": "Audio 1"})
            live.strip.return_value = {"name": "Audio 1"}
            live.mixer_area.return_value = "area"
            live.app.return_value = "app"
            children = {"area": ["strip"], "strip": ["comp", "eq"], "comp": ["open"], "eq": ["other"]}
            live.ax.children.side_effect = children.get
            live.ax.walk.return_value = [("threshold", 1)]
            windows = ["original"]
            def press(button, action):
                self.assertEqual(action, "AXPress")
                if button == "open":
                    windows.append("editor")
                else:
                    self.assertEqual(button, "close")
                    windows.remove("editor")
            live.ax.perform.side_effect = press
            roles = dict(strip="AXLayoutItem", comp="AXGroup", eq="AXGroup", open="AXButton",
                         other="AXButton", threshold="AXSlider")
            descriptions = dict(comp="Compressor", eq="Channel EQ", threshold="Threshold")
            live.get.side_effect = lambda e, k: {"AXRole": roles.get(e), "AXDescription": descriptions.get(e),
                "AXWindows": windows, "AXCloseButton": "close", "AXValue": value}.get(k)
            if value == "bad":
                with self.assertRaises(ValueError):
                    R.Live.read_threshold(live)
            else:
                self.assertEqual(R.Live.read_threshold(live), value)
            self.assertEqual(windows, ["original"])

    def test_missing_readers_never_prepare_the_plugin(self):
        self.assertFalse([r for r in R.read_table()["recipes"] if R.missing_reader(r)])
        rows = [dict(op="plugins.get_param_verified", read="missing_reader")]
        it, results = Mock(), {}
        R.run_rows(it, rows, {}, results)
        self.assertEqual(results, {"plugins.get_param_verified": "no reader"})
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
        it = Mock(behind=False, typing=False, pinned_document=None, names={"saga_steps": [], "saga_key": "test"})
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
            self.assertTrue(any("report" in w for w in R.Live.row(it, row, {})[0]))
        self.assertNotIn("report", rows["system.saga_execute"]["refuse"])

    def test_refusal_cannot_move_selection(self):
        it = Mock(behind=False, typing=False, pinned_document=None, names={})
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
        unread = patch.object(R, "missing_reader", lambda row: row["op"] == "plugins.get_param_verified" and "threshold")
        with unread, tempfile.TemporaryDirectory() as folder:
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

    def test_reply_pitches_uses_length_not_controller_number_or_localized_status(self):
        rows = [{"Num": {"slider_value": 110}, "Length/Info": {}, "Status": {"value_description": "컨트롤"}},
                *[{"Num": {"slider_value": pitch}, "Length/Info": {"group_slider_values": [0, 0, 3, 48]}}
                  for pitch in (64, 60)]]
        after = [[0, 60, 100, 1], [1, 64, 90, 1]]
        self.assertEqual(R.unmet({"reply_pitches": True}, None, after, {"raw_rows": rows}), [])
        rows[1]["Length/Info"] = {}
        self.assertEqual(R.unmet({"reply_pitches": True}, None, after, {"raw_rows": rows}), ["reply_pitches"])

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


class ChordReadingTests(unittest.TestCase):
    def test_group_members_have_independent_positions(self):
        labels = json.loads(R.LEDGER.read_text())["labels"]
        desc = "코드 그룹 c major, d major/f sharp"
        help_text = "코드 그룹은 3 마디 에서 시작하여 4 마디 , c major 3 마디 , d major/f sharp 3 마디 3 비트 에서 끝납니다."
        rows = R.chord_rows(labels, desc, help_text)
        self.assertEqual(rows, [[3, 1, "c major"], [3, 3, "d major/f sharp"]])
        for bad in ("", "2 디비전", "3 비트 2 디비전"):
            with self.assertRaises(ValueError):
                R.chord_rows(labels, desc, help_text.split("d major")[0] + bad)
        with self.assertRaises(ValueError):
            R.chord_rows(labels, desc, help_text.replace("3 비트", "3 비트 2 디비전"))
        self.assertEqual(R.chord_rows(labels, "Chord group c major", "3 bars to 4 bars"), [[3, 1, "c major"]])

    def test_undo_extension_is_part_of_next_chord(self):
        labels = json.loads(R.LEDGER.read_text())["labels"]
        name = "e minor sharp 9/g sharp"
        desc = "chord group c major, " + name
        help_text = f"Chord group starts at 3 bars and ends at 4 bars , c major 3 bars , {name} 3 bars 3 beats . Chord."
        self.assertEqual(R.chord_rows(labels, desc, help_text), [[3, 1, "c major"], [3, 3, name]])
        for bad in (help_text.replace("3 bars ,", "3 bars 2 divisions ,"), help_text.replace("9/", "7/")):
            with self.assertRaises(ValueError):
                R.chord_rows(labels, desc, bad)

    def test_read_requires_same_positions_and_names(self):
        rows = [[3, 3, "d major/f sharp"]]
        chord = dict(start_bar=3, start_beat=3, start_position="3.3", name=rows[0][2])
        for beat in (1, 3):
            reply = dict(chords=[dict(chord, start_beat=beat)], count=1)
            self.assertEqual(bool(R.unmet({"chord_reply": True}, rows, rows, reply)), beat != 3)


class ReviewTests(unittest.TestCase):
    def test_no_close_with_an_unsaved_document(self):
        import probe_1723 as g
        it = Mock(pinned_document="/a.logicx")
        it.osa.return_value = "/a.logicx, missing value"
        with self.assertRaises(RuntimeError):
            g.close_pinned(it, Path("/a.logicx"))
        self.assertFalse(any("close" in str(c) for c in it.osa.call_args_list))
        it.osa.side_effect = ["/a.logicx", "1", "", "0"]
        g.close_pinned(it, Path("/a.logicx"))
        self.assertIn('whose path is "/a.logicx"', str(it.osa.call_args_list[-2]))

    def test_chord_members_and_menu(self):
        import probe_menu_interruptions as menu
        rows = [[3, 1, "c major"], [3, 3, "d major/f sharp"]]
        reply = dict(cancel_received="after_change", created_at_bar=3, observed_at_bar=["d major/f sharp"])
        self.assertTrue(menu.agrees("edit.write_chord", rows[:1], rows, reply))
        self.assertFalse(menu.agrees("edit.write_chord", rows[:1], rows[:1]+[[3,2,rows[1][2]]], reply))
        it = R.Live.__new__(R.Live)
        it.labels = json.loads(R.LEDGER.read_text())["labels"]
        it.chord_track, it.note, it.ax = Mock(return_value="lane"), Mock(), Mock()
        it.ax.f = {"AXUIElementCopyAttributeValue": lambda *_: (0, ["group"])}
        attrs = dict(AXRole="AXGroup", AXDescription="chord group c major, d major/f sharp",
                     AXHelp="c major 3 bars, d major/f sharp 3 bars 3 beats")
        it.get = lambda e,k: attrs[k]
        self.assertEqual(it.read_chords(), rows)
        self.assertEqual(it.chord_members, [r[2] for r in rows])
        self.assertEqual(len(it.chord_descriptions), 1)
        attrs["AXDescription"] = "unknown"
        with self.assertRaises(ValueError):
            it.read_chords()

    def test_rename_reply(self):
        import probe_1588 as p
        target = dict(track=3, start_bar=1, current_name="old", name="new")
        reply = dict(track=3, start_bar=1, current_name="old", requested="new", observed="new")
        self.assertTrue(p.rename_matches(target, reply, "new"))
        for key in ("track", "start_bar", "observed"):
            self.assertFalse(p.rename_matches(target, {**reply, key: "wrong"}, "new"))


    def test_gain_checks_each_display_and_saved_word(self):
        import probe_1723 as g
        words = [(38400, 0, 1 << 30), (42240, 0, 1 << 29)]
        lane = dict(plugin="Gain", slot=1, parameter_number=4, parameter="Gain", unit="dB", point_count=2,
                    points=[dict(tick=38400, bar=1, raw=.5, value=-10), dict(tick=42240, bar=2, raw=.25, value=-20)])
        g.verify_lane(lane, words, [-100, -200], [-100, -200])
        for bad in (dict(lane, unit="0_to_1"), dict(lane, points=lane["points"][::-1])):
            with self.assertRaises(ValueError):
                g.verify_lane(bad, words, [-100, -200], [-100, -200])
        with self.assertRaises(ValueError):
            g.verify_lane(lane, words, [-100, -100], [-100, -200])

    def test_transient_warning_or_write_invalidates_edit(self):
        from probe_884 import safe_samples
        clear = (0, 0, ("read",), False)
        self.assertTrue(safe_samples([clear, clear]))
        for bad in [(1, 0, ("read",), False), (0, 0, ("write",), False), (0, 0, (), True), (None, 0, (), False)]:
            self.assertFalse(safe_samples([clear, bad, clear]))
        self.assertFalse(safe_samples([]))

    def test_two_point_cycle_reports_silent_lead_and_held_tail(self):
        from probe_884 import fade_reading
        reference = [7000] * 800
        faded = [0] * 600 + reference[600:]
        result = fade_reading(reference, faded)
        self.assertEqual(result["early_ratio"], [0, 0])
        self.assertEqual(result["tail_ratio"], [1, 1])
        self.assertEqual(result["first_audible_seconds"], 15)
        self.assertEqual(result["flat_tail_pairs"], 199)
        self.assertIsNone(fade_reading([0] * 800, faded)["early_ratio"])

    def test_quarter_second_plateaus(self):
        from probe_884 import envelope
        ref = [1000]*800
        steps = ref[:600] + [1000*(20-i//10)/20 for i in range(200)]
        self.assertFalse(envelope(ref, steps))
        self.assertTrue(envelope(ref, ref[:600]+[1000*(200-i)/200 for i in range(200)]))


class AutomationProbeTests(unittest.TestCase):
    def test_only_a_confirmed_close_can_interrupt_a_strip_scan(self):
        from probe_884 import closing_scan
        modes = ("read", "read", None, None, None, None)
        sample = (0, 0, modes, False)
        self.assertTrue(closing_scan(sample, 4, True, [], "0"))
        for args in [(3, True, [], "0"), (4, False, [], "0"), (4, True, None, "0"),
                     (4, True, ["open"], "0"), (4, True, [], "1"), (4, True, [], "")]:
            self.assertFalse(closing_scan(sample, *args))
        for bad in [(1, 0, modes, False), (0, 1, modes, False), (0, 0, modes, True),
                    (0, 0, ("read", "write", *modes[2:]), False)]:
            self.assertFalse(closing_scan(bad, 4, True, [], "0"))

    def test_automation_monitor_uses_group_context_and_rejects_partial_reads(self):
        from probe_884 import strip_mode
        labels = json.loads(R.LEDGER.read_text())["labels"]
        group = ["Read, automation enabled", ["automation", "list"]]
        for groups, expected in [([group], "read"), ([group, group], None), ([], None),
                                 ([["Read", ["open", "list"]]], None),
                                 ([["Read, Write", ["automation"]]], None),
                                 ([["Write, automation enabled", ["automation"]]], "write")]:
            self.assertEqual(strip_mode(labels, groups), expected)

    def test_bounce_uses_both_regions_and_the_exact_cycle(self):
        import probe_884 as p
        it = Mock()
        it.locale.return_value = "en-US"
        it.labels = json.loads(R.LEDGER.read_text())["labels"]
        it.regions.return_value = ["first", "rest"]
        it.settle.return_value = 2
        it.window.return_value = "window"
        children = {"bar": ["Navigate"], "Navigate": ["menu"],
                    "menu": ["Set Locators by Selection and Enable Cycle"],
                    "window": ["toolbar"], "toolbar": ["views", "transport", "customize"],
                    "views": ["Mixer"], "transport": ["Cycle"], "customize": ["Cycle"]}
        roles = {"toolbar": "AXToolbar", "views": "AXGroup", "transport": "AXGroup", "customize": "AXPopover"}
        it.ax.children.side_effect = lambda e: children.get(e, [])
        it.get.side_effect = lambda e,k: {"AXTitle": e, "AXMenuBar": "bar", "AXSelected": True,
                                         "AXEnabled": True, "AXRole": roles.get(e, "AXCheckBox"),
                                         "AXIdentifier": "controlBar/" + str(e).lower() + "Button",
                                         "AXDescription": e, "AXValue": 1}.get(k)
        it.ax.perform.return_value = 0
        it.L.control_bar_boxes.return_value = [("Mixer", 1, "button")]
        p.select_cycle(it)
        it.ax.perform.assert_called_once_with("Set Locators by Selection and Enable Cycle", "AXPress")
        children["transport"] = []
        with self.assertRaises(RuntimeError):
            p.confirm_cycle(it)
        children["transport"] = ["Cycle", "Cycle"]
        with self.assertRaises(RuntimeError):
            p.confirm_cycle(it)
        it.regions.return_value = ["first"]
        with self.assertRaises(RuntimeError):
            p.select_cycle(it)
        it.ax.perform.assert_called_once()

    def test_gain_selection_requires_the_requested_header(self):
        import probe_1723 as g
        it = Mock()
        it.read_tracks_selected.return_value = [2]
        it.read_tracks.return_value = ["Audio 1", "Audio 2"]
        it.settle.return_value = [1]
        g.select_gain_track(it, 1, "Audio 2")
        it.call.assert_called_once_with("tracks.select", {"index": 1})
        it.settle.return_value = [0]
        with self.assertRaises(RuntimeError):
            g.select_gain_track(it, 1, "Audio 2")
        it.settle.return_value = [1]
        with self.assertRaises(RuntimeError):
            g.select_gain_track(it, 1, "Audio 1")

    def test_gain_retries_only_a_swallowed_open(self):
        import probe_1723 as g
        for opens_on in (1, 2, 3):
            it = Mock(labels=json.loads(R.LEDGER.read_text())["labels"])
            it.get.side_effect = lambda e,k: {"AXEnabled": False, "AXRole": "AXButton", "AXDescription": "open",
                                             "AXFrontmost": True, "AXTitle": e}.get(k)
            it.read_tracks_selected.return_value = [0]
            it.ax.perform.return_value = 0
            def current(_):
                return ["Tracks", "Audio 1"] if it.ax.perform.call_count >= opens_on else ["Tracks"]
            with patch.object(g, "windows", side_effect=current), patch.object(g, "retry_gain", return_value=True), \
                    patch.object(g.time, "monotonic", side_effect=range(100)), patch.object(g, "gain_button", return_value="button"):
                if opens_on == 3:
                    with self.assertRaisesRegex(RuntimeError, "Gain editor"):
                        g.press_gain(it, "Audio 1", 0)
                else:
                    self.assertEqual(g.press_gain(it, "Audio 1", 0), ("Audio 1", "Audio 1"))
            self.assertEqual(it.ax.perform.call_count, min(2, opens_on))
            it.ax.perform.assert_called_with("button", "AXPress")

    def test_gain_will_not_press_a_list_button(self):
        import probe_1723 as g
        it = Mock(labels=json.loads(R.LEDGER.read_text())["labels"])
        it.get.side_effect = lambda e,k: {"AXRole": "AXButton", "AXDescription": "list", "AXEnabled": False}.get(k)
        it.read_tracks_selected.return_value = [0]
        with patch.object(g, "windows", return_value=["Tracks"]), patch.object(g, "gain_button", return_value="button"):
            with self.assertRaisesRegex(RuntimeError, "opener changed"):
                g.press_gain(it, "Audio 1", 0)
        it.ax.perform.assert_not_called()

    def test_gain_retry_requires_unchanged_sole_project_and_no_sheet(self):
        from probe_1723 import retry_gain
        it = Mock()
        it.window.return_value = "project"
        it.overlays.return_value = []
        it.get.side_effect = lambda e, k: it.get.return_value if k == "AXWindows" else 0
        it.get.return_value = ["project"]
        self.assertTrue(retry_gain(it, ["project"]))
        for changed in (["other"], ["project", "editor"]):
            it.get.return_value = changed
            self.assertFalse(retry_gain(it, ["project"]))
        it.get.return_value = ["project"]
        it.overlays.return_value = ["sheet"]
        self.assertFalse(retry_gain(it, ["project"]))
        it.overlays.return_value = []
        it.get.side_effect = lambda e, k: ["project"] if k == "AXWindows" else None
        self.assertFalse(retry_gain(it, ["project"]))

    def test_gain_uses_top_slot_even_when_a_second_gain_is_listed_first(self):
        import probe_1723 as gain
        slots = [(90, "Gain", "third"), (50, "Compressor", "second"), (10, "Gain", "first")]
        self.assertEqual(gain.gain_opener(slots, 1), "first")
        for bad in ([], slots[1:], slots + [(10, "Gain", "duplicate")],
                    [(50, "Gain", "first"), *slots[:2]]):
            with self.assertRaisesRegex(RuntimeError, "inserts"):
                gain.gain_opener(bad, 1)

    def test_missing_editor_reports_window_and_failed_line(self):
        import probe_1723 as gain
        try:
            gain.only([], "Gain editor", ["Scale.logicx"])
        except RuntimeError as exc:
            self.assertRegex(gain.failure(exc), r"probe_1723.py:\d+.*Gain editor.*Scale.logicx")
        else:
            self.fail("missing editor accepted")


    def test_a_held_value_and_a_silent_reference_are_not_a_continuous_fade(self):
        from probe_884 import envelope
        reference = [1000] * 800
        fade = reference[:600] + [1000 * ((200-i)/200)**2 for i in range(200)]
        self.assertTrue(envelope(reference, fade))
        self.assertFalse(envelope(reference, reference[:-1] + [0]))
        self.assertFalse(envelope(reference, [500] * 600 + fade[600:]))
        self.assertFalse(envelope([0] * 800, [0] * 800))
        self.assertFalse(envelope(reference, fade[:650] + [0] * 150))


    def test_conflicting_gain_displays_or_mismatched_saved_words_fail(self):
        import probe_1723 as gain
        values = [0.25, 0.5, 0.75]
        points = [(42240 + i * 3840, 0, int(v * 2**31)) for i, v in enumerate(values)]
        self.assertTrue(gain.stable(points, values, [-20, 0, 20, -20, 0, 20]))
        self.assertFalse(gain.stable(points, values, [0, -356, -53, 0, -356, -53]))
        self.assertFalse(gain.stable(points, values, [-20, 0, 20, -20, 1, 20]))
        self.assertFalse(gain.stable(points[::-1], values, [-20, 0, 20, -20, 0, 20]))


if __name__ == "__main__":
    unittest.main()
