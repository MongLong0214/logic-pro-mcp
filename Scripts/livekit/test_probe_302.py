import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import Mock, patch

import probe_302 as probe


class Probe302Tests(unittest.TestCase):
    def test_qualification_binds_fingerprint_owner_build_and_locale(self):
        from types import SimpleNamespace
        notes = Counter([(0, 480, 83, 91, 1)])
        reply = dict(region_ref="take", canonical_notes_complete=False, event_list_owner_proven=True,
                     qualification_sha256=probe.digest(notes, 0), logic_version="13.1",
                     logic_build="7900", logic_ui_locale="ko-KR")
        it = SimpleNamespace(qualifying=True)
        self.assertTrue(probe.proven(it, reply, notes, 0))
        self.assertFalse(probe.proven(it, reply, notes, 1))
        for change in (dict(logic_build="7901"), dict(logic_ui_locale="en-US"),
                       dict(event_list_owner_proven=False), dict(notes=[])):
            self.assertFalse(probe.proven(it, dict(reply, **change), notes, 0))
        it.qualifying = False
        self.assertFalse(probe.proven(it, reply, notes, 0))

    def test_receipt_never_combines_different_builds(self):
        import json
        with tempfile.TemporaryDirectory() as tmp, patch("builtins.print"):
            dest = Path(tmp) / "receipt.json"
            for locale in ("ko-KR", "en-US"):
                probe.publish(("13.1", "7900", locale), ["test"], dest)
            self.assertEqual(set(json.loads(dest.read_text())["runs"]), {"ko-KR", "en-US"})
            probe.publish(("13.1", "7901", "en-US"), ["test"], dest)
            self.assertEqual(set(json.loads(dest.read_text())["runs"]), {"en-US"})

    def test_unknown_sequence_cannot_prove_cross_region_rejection(self):
        it = Mock()
        it.read_region_names.return_value = ["Lane302Test", "Take"]
        results = {}
        replies = [({"region_ref": "small"}, False), ({"reason": "wrong_sequence_region"}, True)]
        with patch.object(probe, "record_take", return_value={"sequence_ref": "seq_ab1"}), \
                patch.object(probe, "open_events"), patch.object(probe, "live_events", return_value=Counter()), \
                patch.object(probe, "raw_events", return_value=Counter()), patch.object(probe, "compare_take"), \
                patch.object(probe, "observed_call", side_effect=replies) as call:
            probe.measure_take(it, results)
        self.assertTrue(results["unknown-sequence"][0])
        self.assertFalse(probe.cross_region_rejection(it, {}, {"sequence_ref": "seq_ab1"}, "small")[0])
        self.assertEqual(call.call_args.args[1], "midi.read_region_events")
        self.assertEqual(call.call_args.args[2], {"region_ref": "small", "sequence_ref": "seq_ab0"})

    def test_real_sequence_must_be_rejected_on_other_region(self):
        with patch.object(probe, "observed_call", return_value=({}, False)) as call:
            self.assertFalse(probe.cross_region_rejection(None, {"region_ref": "large"},
                                                         {"sequence_ref": "seq_1"}, "small")[0])
            self.assertEqual(call.call_args.args[2], {"region_ref": "large", "sequence_ref": "seq_1"})

    def test_list_tabs_never_walks_event_table(self):
        it = Mock()
        it.window.return_value = "win"
        it.ax.children.side_effect = {"win": ["group", "table"], "group": ["tab"], "tab": []}.__getitem__
        it.get.side_effect = lambda node, key: {"AXRole": {"table": "AXTable", "tab": "AXRadioButton"}.get(node),
                                               "AXParent": "group", "AXValue": 1}.get(key)
        self.assertEqual(probe.list_tabs(it), ("tab", "tab"))

    def test_candidate_match_is_separate_from_production_comparison(self):
        notes = Counter([(0, 480, 83, 91, 1), (960, 480, 86, 92, 1)])
        reply = {"region_ref": "take", "canonical_notes_complete": False, "qualification_comparison": "match",
                 "qualification_sha256": probe.digest(notes, 0), "event_list_owner_proven": True}
        for published in (False, True):
            if published:
                reply = {"region_ref": "take", "canonical_notes_complete": True, "sequence_comparison": "match",
                         "event_list_owner_proven": True, "origin_ticks_from_bar_one": 0, "ppq": 960,
                         "notes": [dict(zip(("start_ticks", "duration_ticks", "pitch", "velocity", "channel"), note))
                                   for note in notes.elements()]}
            results = {}
            with patch.object(probe, "observed_call", return_value=(reply, False)), \
                    patch.object(probe, "raw_events", return_value=notes), \
                    patch.object(probe, "event_table", side_effect=RuntimeError("stop before edit")):
                with self.assertRaisesRegex(RuntimeError, "stop before edit"):
                    probe.compare_take(Mock(), results, "name", {"sequence_ref": "seq"}, reply, notes)
            self.assertEqual(results["authored-match"][0], published)
            if not published:
                self.assertTrue(results["candidate-authored-match"][0])

    def test_selection_identity_and_unread_flag(self):
        it = Mock()
        it.regions.return_value = ["a", "b"]
        it.get.side_effect = [True, False, False, True, True, None]
        self.assertNotEqual(probe.selected_regions(it), probe.selected_regions(it))
        with self.assertRaisesRegex(RuntimeError, "AXSelected"):
            probe.selected_regions(it)

    def test_warm_table_needs_only_more_rows_than_visible(self):
        it = Mock()
        it.get.side_effect = lambda _, key: {"AXRows": range(1000), "AXVisibleRows": range(29)}[key]
        self.assertTrue(probe.paging_needed(it, "table"))
        it.get.side_effect = lambda _, key: range(1000)
        self.assertFalse(probe.paging_needed(it, "table"))
        it.ax.children.assert_not_called()

    def test_thousand_warm_rows_run_without_tab_switch_or_cell_precondition(self):
        it = Mock()
        it.copy = Path("/tmp/control.logicx")
        it.get.side_effect = lambda _, key: {"AXRows": range(1000), "AXVisibleRows": range(29)}[key]
        expected = Counter((i * 6, 300, 48 + i % 24, 100, 1) for i in range(500) for _ in range(2))
        fields = ("start_ticks", "duration_ticks", "pitch", "velocity", "channel")
        answer = dict(region_ref="control", canonical_notes_complete=True, event_list_owner_proven=True,
                      verified=False, event_list_region_path="Lane302Test", ppq=960, origin_ticks_from_bar_one=7680,
                      notes=[dict(zip(fields, row)) for row in expected.elements()])
        live = Counter({("3 1 1 1", "0 0 1 60", 48, 100, 1): 1000})
        results = {"wrong-owner": (True, ""), "wrong-sequence": (False, "no recording")}
        with patch.object(probe, "select", return_value="Region starts at 3 bars and ends at 4 bars"), \
                patch.object(probe, "event_table", return_value="table"), \
                patch.object(probe, "live_events", return_value=live), patch.object(probe, "raw_events", return_value=live), \
                patch.object(probe, "view", return_value=("win", ["a"], ["a"], [], "table", [], [], "focus")), \
                patch.object(probe, "diagnostic", return_value="no bundle"), \
                patch.object(probe, "observed_call", return_value=(answer, False)) as read:
            probe.measure_control(it, expected, results, {}, {}, 1)
        self.assertEqual([call.args[1] for call in read.call_args_list],
                         ["midi.read_selected_region_events", "midi.read_region_events"])
        it.ax.perform.assert_not_called()
        it.ax.children.assert_not_called()
        for key in ("1000-overlapping-duplicates", "selected-owner", "relative-ticks", "ordinary-read",
                    "privacy", "exact-reference", "ui-restored"):
            self.assertTrue(results[key][0], key)

    def test_ordinary_and_reference_reads_reject_spurious_match_even_when_unverified(self):
        it = Mock(copy=Path("/tmp/control.logicx"))
        expected = Counter({(0, 300, 60, 100, 1): 1})
        answer = dict(region_ref="control", canonical_notes_complete=True, event_list_owner_proven=True,
                      verified=False, sequence_comparison="match", ppq=960, origin_ticks_from_bar_one=7680,
                      notes=[dict(start_ticks=0, duration_ticks=300, pitch=60, velocity=100, channel=1)])
        self.assertTrue(probe.agrees(answer, expected, 7680))
        results = {"wrong-owner": (True, ""), "wrong-sequence": (True, "")}
        with patch.object(probe, "select", return_value="Region starts at 3 bars and ends at 4 bars"), \
                patch.object(probe, "event_table"), patch.object(probe, "paging_needed", return_value=True), \
                patch.object(probe, "live_events", return_value=None), patch.object(probe, "diagnostic", return_value=""), \
                patch.object(probe, "view", return_value=("win", ["a"], ["a"], [], "table", [], [], "focus")), \
                patch.object(probe, "observed_call", return_value=(answer, False)):
            probe.measure_control(it, expected, results, {}, {}, 1)
        for point in ("ordinary-read", "exact-reference"):
            with self.subTest(point=point):
                self.assertFalse(results[point][0])
                self.assertIn("sequence_comparison=match", results[point][1])

    def test_note_order_is_checked_even_when_counts_match(self):
        rows = [(0, 300, 48, 100, 1)] * 2 + [(6, 300, 49, 100, 1)] * 2
        fields = ("start_ticks", "duration_ticks", "pitch", "velocity", "channel")
        answer = dict(region_ref="control", canonical_notes_complete=True, event_list_owner_proven=True,
                      ppq=960, origin_ticks_from_bar_one=7680, notes=[dict(zip(fields, row)) for row in rows])
        self.assertTrue(probe.agrees(answer, Counter(rows), 7680))
        answer["notes"].reverse()
        self.assertFalse(probe.agrees(answer, Counter(rows), 7680))

    def test_wrong_owner_and_view_errors_do_not_stop_control_or_exact_read(self):
        it = Mock()
        results = {"wrong-owner": None, "wrong-sequence": None}
        reply = {"region_ref": "control", "reason": "complete_note_observation", "verified": False}
        calls = [TimeoutError("wrong-owner transport"), (reply, False)]
        with patch.object(probe, "select", return_value="Region starts at 3 bars and ends at 4 bars"), \
                patch.object(probe, "live_events", side_effect=RuntimeError("oracle failed")), \
                patch.object(probe, "view", side_effect=RuntimeError("focus unread")), \
                patch.object(probe, "observed_call", side_effect=calls) as read, \
                patch.object(probe, "cross_region_rejection", side_effect=RuntimeError("foreign failed")), \
                patch.object(probe, "window_reading", side_effect=RuntimeError("no window")), \
                patch.object(probe, "exact_read", return_value=(True, "")) as exact:
            probe.measure_control(it, Counter(), results, {}, {"region_ref": "take"}, 2)
        self.assertEqual(read.call_args.args[1], "midi.read_selected_region_events")
        exact.assert_called_once_with(it, "control", Counter())
        self.assertTrue(results["exact-reference"][0])
        for key in ("wrong-owner", "wrong-sequence", "ui-restored", "1000-overlapping-duplicates"):
            self.assertFalse(results[key][0])

    def test_exact_read_without_authored_intent_checks_duplicates(self):
        note = dict(start_ticks=0, duration_ticks=300, pitch=48, velocity=100, channel=1)
        expected = Counter([(0, 300, 48, 100, 1)] * 2)
        answer = dict(region_ref="control", canonical_notes_complete=True, verified=False, ppq=960,
                      origin_ticks_from_bar_one=7680, notes=[note, note], event_list_owner_proven=True)
        with patch.object(probe, "observed_call", return_value=(answer, False)) as call:
            self.assertTrue(probe.exact_read(None, "control", expected)[0])
            call.assert_called_once_with(None, "midi.read_region_events", {"region_ref": "control"})
            answer["notes"].pop()
            self.assertFalse(probe.exact_read(None, "control", expected)[0])

    def test_import_observes_panel_while_waiting_without_resubmitting(self):
        it = Mock()
        it.submit.return_value = 17
        it.receive.side_effect = [probe.queue.Empty(), {"result": {"isError": True}}]
        it.front.return_value = "logic"
        it.app.return_value = "app"
        it.ax.children.return_value = ["sheet"]
        values = {"app": {"AXWindows": ["main"]}, "sheet": {"AXRole": "AXSheet",
                  "AXIdentifier": "open-panel", "AXTitle": "Import"}}
        it.get.side_effect = lambda node, key: values.get(node, {}).get(key)
        probe.observed_call(it, "tracks.record_sequence", {"bar": 1})
        it.submit.assert_called_once()
        self.assertEqual([a.args[0] for a in it.receive.call_args_list], [17, 17])
        sheet = it.note.call_args.kwargs["window"]["windows"][0]["sheets"][0]
        self.assertEqual((sheet["AXIdentifier"], sheet["AXTitle"]), ("open-panel", "Import"))
        it.record_reply.assert_called_once()

    def test_unanswered_read_identifies_request_and_exit(self):
        it = Mock()
        it.submit.return_value = 5
        it.receive.side_effect = probe.queue.Empty()
        it.server.poll.return_value = 1
        with patch.object(probe.time, "monotonic", side_effect=[0, 1, 121, 121]):
            with self.assertRaisesRegex(RuntimeError, "read_selected_region_events request 5.*server_exit=1"):
                probe.observed_call(it, "midi.read_selected_region_events")
        self.assertGreater(it.receive.call_args.kwargs["limit"], 90)
        it.submit.assert_called_once()

    def test_control_track_uses_region_parent_not_selected_track(self):
        it = Mock()
        it.read_tracks.return_value = ["A", "B", "Deluxe Classic", "Studio Grand"]
        it.headers.return_value = ["A", "B", "Target", "Owner"]
        it.regions.return_value = ["Lane302Test"]
        it.get.side_effect = lambda node, attr: "Owner" if attr == "AXParent" else node
        it.call.return_value = ({}, False)
        it.settle.return_value = ["A", "B", "Deluxe Classic", "Lane302Owner"]
        probe.distinguish_owner(it)
        it.call.assert_called_once_with("tracks.rename", {"index": 3, "name": "Lane302Owner"})
        it.save_rail.assert_called_once_with(force=True)

    def test_record_refreshes_project_after_save_before_import(self):
        from contextlib import nullcontext
        it = Mock()
        it.mixer_for_read.return_value = nullcontext()
        it.read_tracks.return_value = ["A", "B", "C"]
        events = []
        it.call.side_effect = lambda op: events.append(op)
        with patch.object(probe, "prepare_mixer"), \
                patch.object(probe, "distinguish_owner", side_effect=lambda _: events.append("save")), \
                patch.object(probe, "observed_call", side_effect=lambda _, op, params:
                             (events.append(op) or {"verified": True}, False)):
            probe.record_take(it)
        self.assertEqual(events, ["save", "system.refresh_cache", "tracks.record_sequence"])

    def test_mixer_is_ready_before_rename_and_restored_on_refusal(self):
        from contextlib import contextmanager
        it = Mock()
        events = []

        @contextmanager
        def mixer():
            events.append("open")
            try:
                yield
            finally:
                events.append("close")

        def refuse(_):
            events.append("rename")
            raise RuntimeError("mixer_view_unread")

        it.mixer_for_read = mixer
        with patch.object(probe, "prepare_mixer", side_effect=lambda _: events.append("tracks")), \
                patch.object(probe, "distinguish_owner", side_effect=refuse):
            with self.assertRaisesRegex(RuntimeError, "mixer_view_unread"):
                probe.record_take(it)
        self.assertEqual(events, ["open", "tracks", "rename", "close"])
        it.call.assert_not_called()

    def test_refused_setup_keeps_diagnostic_and_reaches_control_without_retry(self):
        it = Mock()
        it.read_region_names.return_value = ["Lane302Test"]
        results = dict.fromkeys(("second-owner", "authored-match", "manual-velocity-mismatch",
                                 "wrong-owner", "wrong-sequence", "ordinary-read"))
        with patch.object(probe, "window_reading"), \
                patch.object(probe, "measure_take", side_effect=RuntimeError("mixer_view_unread")) as take, \
                patch.object(probe, "open_events") as events, \
                patch.object(probe, "select", return_value="Region starts at 3 bars and ends at 4 bars"), \
                patch.object(probe, "live_events", side_effect=RuntimeError("control reached")) as read, \
                patch.object(probe, "observed_call", side_effect=RuntimeError("selected read failed")), \
                patch.object(probe, "view", side_effect=RuntimeError("view failed")), \
                patch.object(probe, "measure_empty") as empty:
            probe.measure(it, Counter(), results)
        empty.assert_called_once()
        take.assert_called_once()
        events.assert_called_once_with(it, "Lane302Test")
        read.assert_called_once_with(it, 1000)
        self.assertIn("selected read failed", results["ordinary-read"][1])
        for key in ("second-owner", "authored-match", "manual-velocity-mismatch", "wrong-owner", "wrong-sequence"):
            self.assertFalse(results[key][0])
            self.assertIn("mixer_view_unread", results[key][1])

    def test_empty_selection_uses_project_zoom_minimum(self):
        it = Mock()
        it.get.side_effect = [.05, .05]
        it.ax.set.return_value = 0
        with patch.object(probe.time, "sleep"):
            probe.fit_empty_selection(it)
        it.ax.set.assert_called_once_with(it.arrange_control.return_value, "AXValue", .05)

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
        self.assertFalse(probe.agrees(answer, notes, 7680))
        self.assertTrue(probe.candidate_agrees(answer, notes, 7680))
        self.assertFalse(probe.candidate_agrees(answer, notes, 0))
        self.assertFalse(probe.candidate_agrees(answer, Counter(list(notes)), 7680))
        answer["notes"] = []
        self.assertFalse(probe.candidate_agrees(answer, notes, 7680))
        self.assertFalse(probe.agrees(answer, notes, 7680))

    def test_control_focus_requires_unique_forward_membership_and_header(self):
        it = Mock()
        it.headers.return_value = ["header"]
        it.read_tracks.return_value = ["Lane302Owner"]
        it.window.return_value = "win"
        it.read_tracks_selected.return_value = [0]
        fields = {"header": {"AXParent": "rail", "AXRole": "AXLayoutItem"},
                  "rail": {"AXWindow": "win", "AXDescription": "Track Headers"}}
        it.get.side_effect = lambda node, key: fields[node].get(key)
        it.L.matches.return_value = True
        it.ax.children.return_value = ["header"]
        it.ax.set.return_value = 0
        links = dict(forward_indices=[0], item_indices=[0], parent_link="unread",
                     header_selected=False, root_window=True)
        for change in [dict(parent_link="different"), dict(root_window=False), dict(header_selected=None),
                       dict(forward_indices=[0, 0]), dict(item_indices=[1]), dict(parent_link="same")]:
            self.assertFalse(probe.focus_control_header(it, "win", {**links, **change}))
        it.ax.set.assert_not_called()
        with patch.object(probe.time, "sleep"):
            self.assertTrue(probe.focus_control_header(it, "win", links))
        it.ax.set.assert_called_once_with("rail", "AXSelectedChildren", ["header"])

    def test_missing_lane_parent_is_distinct_from_foreign_parent(self):
        it = Mock()
        it.content_area.return_value = "root"
        it.headers.return_value = ["header"]
        fields = {"item": {"AXParent": "lane"}, "lane": {"AXChildren": ["item"]},
                  "root": {"AXWindow": "win", "AXChildren": ["lane"]},
                  "header": {"AXSelected": False}, "other": {"AXWindow": "win"}}
        it.get.side_effect = lambda node, key: fields[node].get(key)
        native = Mock(side_effect=[(-25212, None), (0, "other"), (0, "root")])
        it.ax.f = {"AXUIElementCopyAttributeValue": native}
        for expected, code in [("unread", -25212), ("different", 0), ("same", 0)]:
            seen = probe.lane_links(it, "win", "item")
            self.assertEqual(seen["parent_status"], code)
            self.assertEqual(seen["parent_link"], expected)
            self.assertEqual(seen["forward_indices"], [0])
            self.assertEqual(seen["item_indices"], [0])
            self.assertFalse(seen["header_selected"])

    def test_selected_flag_does_not_hide_a_different_lane_selection(self):
        it = Mock()
        fields = {"region": {"AXParent": "lane", "AXSelected": True},
                  "lane": {"AXParent": "workspace", "AXChildren": ["other", "region"],
                           "AXSelectedChildren": ["other"]},
                  "workspace": {"AXChildren": ["lane"], "AXWindow": "main"}}
        it.get.side_effect = lambda node, key: fields[node].get(key)
        seen = probe.owner_reading(it, "main", "region")
        self.assertFalse(seen["sole_member"])
        self.assertEqual(seen["ordinals"], [1])
        self.assertEqual(seen["lane_indices"], [0])
        self.assertTrue(seen["same_window"])

    def test_wrong_table_has_window_evidence_and_failure_location(self):
        it = Mock()
        it.window.return_value = "win"
        it.headers.return_value = []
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
