"""Offline regressions for the Browser and bounce live probes."""
from contextlib import nullcontext
from pathlib import Path
import json
import tempfile
import unittest
from unittest.mock import Mock, patch

import measure_2000 as measurement
from recipe_runner import LEDGER
import probe_1999 as timing
import probe_2000 as patches
import probe_2001 as bounce


class BrowserProbes(unittest.TestCase):
    def test_timeout_cannot_hide_a_blocked_search_or_late_completion(self):
        for suffix in ("+ 2 R 26000000000", "+ 2 S 24000000000\n- 2 S 26000000000", ""):
            with self.subTest(suffix=suffix):
                it = Mock()
                it.environment = dict(json.loads(LEDGER.read_text())["logic"], locale="en-US")
                it.read_tracks.side_effect = lambda: ["old", "new"] if it.created else ["old"]
                it.read_region_names.return_value = ["take"]
                it.created = False
                it.get.return_value = range(500)
                it.slow.touch.side_effect = lambda: setattr(it, "slow_read", True)
                it.slow_read = False

                def call(op):
                    it.created = op == "tracks.create_audio"
                    it.received = 25000000000 if it.slow_read else 1000000000
                    kind = "S" if it.created else "R"
                    it.log.read_text.return_value = f"+ 1 {kind} 1\n- 1 {kind} {it.received-10}\n" + (suffix if it.slow_read else "")
                    return dict(regions=[dict(name="take")], returned_count=1, state="A",
                                error="operation_timeout" if it.slow_read else None), it.slow_read

                it.call.side_effect = call
                results = {}
                with patch.object(timing, "skip_tables"), patch.object(timing, "pane"), \
                     patch.object(timing, "browser", return_value=(1, 2, 3)), patch.object(timing, "added_audio", return_value=True), \
                     patch.object(timing.time, "sleep"), patch.object(timing, "uptime_ns", return_value=0), \
                     patch.object(timing.subprocess, "check_output", return_value="1"), patch("builtins.print") as output:
                    with (self.assertRaises(RuntimeError) if suffix else nullcontext()):
                        timing.measure(it, lambda name, ok, detail: results.update({name: ok}))
                self.assertNotIn("reporter_environment", results)
                output.assert_any_call("NOTE reporter_environment", "diagnostic only", it.environment, flush=True)
                self.assertEqual(results["timeout_search_end"], not suffix)

    def test_async_poller_roots_are_distinct_from_command_searches(self):
        for symbol in ("15readTrackStates12stoppingWhen", "15readMixerStates12stoppingWhen",
                       "17defaultGetMarkers7runtime", "24defaultGetTransportState7runtime",
                       "21defaultGetProjectInfo7runtime"):
            self.assertTrue(timing.poller_root("_$s11LogicProMCP20AccessibilityChannelC" + symbol))
        for symbol in ("15readTrackStates4from", "17defaultGetRegions7runtime", "trackHeader"):
            self.assertFalse(timing.poller_root("_$s11LogicProMCP20AccessibilityChannelC" + symbol))

    def test_unknown_stack_is_matched_to_its_own_request(self):
        symbols = {0x100: "first", 0x200: "second", 0x300: "end"}
        trace = ["AX other 12 101", "AX other 13 204 999"]
        self.assertEqual(timing.other_stacks(trace, {"13"}, symbols), {"13": ["second"]})

    def test_child_and_parent_use_the_same_clock_origin(self):
        # The December trace had ~1.5e15 ns in the child but ~6e9 ns in
        # Python. This exercises seconds since boot even in a fresh process.
        with patch.object(timing.ctypes, "CDLL") as lib:
            clock = lib.return_value.clock_gettime_nsec_np
            clock.return_value = 1512538172338291
            self.assertEqual(timing.uptime_ns(), 1512538172338291)
            clock.assert_called_once_with(8)

    def test_gate_runs_with_original_name_and_can_refuse(self):
        with tempfile.TemporaryDirectory() as tmp:
            it = object.__new__(timing.Timed)
            it.out = Path(tmp)
            gate = it.out / "mock gate"
            it.binary = str(gate)
            gate.write_text('#!/bin/bash\n[ -n "$DYLD_INSERT_LIBRARIES" ] && echo "$0"\nexit 75\n')
            Path(str(gate) + "-gated").write_bytes(b"symbol source")
            it.note = Mock()

            def start(obj):
                with timing.subprocess.Popen([obj.binary], env={}, stdout=-1, text=True) as proc:
                    self.assertEqual(proc.communicate(timeout=3)[0].strip(), obj.binary)
                    self.assertEqual(proc.returncode, 75)
                obj.log.touch()

            with patch.object(timing.Live, "start", start), patch.object(timing.subprocess, "run"), \
                 patch.object(timing.subprocess, "check_output", return_value="100 T trackContent\n200 T end") as nm:
                it.start()
                self.assertEqual(nm.call_args.args[0][-1], str(gate) + "-gated")

    def test_audio_requires_an_input_slot_and_no_midi_effect_slot(self):
        it = Mock()
        it.read_tracks_selected.return_value = [0]
        it.mixer_for_read.return_value = nullcontext()
        it.project_mixers.return_value = ["mixer"]
        it.ax.children.side_effect = lambda e: ["strip"] if e == "mixer" else ["control"]
        it.strip.return_value = {"name": "added"}
        it.L.matches.side_effect = lambda tip, key: key in tip
        for slots, expected in [(["inputSlotHelpKeyword"], True), (["midiEffectSlotHelpKeyword"], False)]:
            it.get.side_effect = lambda e, key: {"AXSelectedChildren": ["strip"], "AXRole": "AXLayoutItem",
                                               "AXHelp": slots}[key]
            self.assertEqual(timing.added_audio(it, [], ["added"]), expected)

    def test_fixture_rename_refusal_never_falls_back_to_an_editor(self):
        for wrong_editor in (True, False):
            it = Mock()
            names = ["Deluxe Classic", "Studio Grand"]
            it.read_tracks.side_effect = names.copy
            it.project_mixers.return_value = ["mixer"]
            it.ax.children.side_effect = lambda e: [0, 1] if e == "mixer" else ["name" + str(e)]
            it.window.return_value = "project"
            it.read_tracks_selected.side_effect = lambda: [it.selected]

            def read(e, key):
                if key == "AXRole":
                    return "AXLayoutItem" if isinstance(e, int) else "AXTextField"
                if key == "AXValue":
                    return "other" if e == "editor" and wrong_editor else names[it.selected]
                return {"AXSelectedChildren": [it.selected], "AXMainWindow": "project",
                        "AXFocusedUIElement": "editor"}.get(key)

            def call(op, params):
                it.selected = params["index"]
                return dict(error="track_selection_failed", write_attempted=False), True

            it.get.side_effect = read
            it.call.side_effect = call
            with patch.object(patches, "pane"), patch.object(patches.time, "sleep"):
                with self.assertRaisesRegex(RuntimeError, "fixture rename"):
                    patches.prepare_tracks(it)
                it.ax.set.assert_not_called()
                it.ax.perform.assert_not_called()
                self.assertEqual(names, ["Deluxe Classic", "Studio Grand"])

    def test_browser_proof_does_not_need_a_server_selection_flag(self):
        for failure in ("smart", "chip", "wrong_strip", "hidden", None):
            with self.subTest(failure=failure):
                it = Mock()
                names = ["Deluxe Classic", "Studio Grand"]
                it.read_tracks.side_effect = lambda: names.copy()
                it.pane.return_value = "smart"
                it.read_library_visible.return_value = True
                it.ax.set.return_value = it.ax.perform.return_value = 0
                it.project_mixers.return_value = ["mixer"]
                it.ax.children.side_effect = lambda e: [0, 1] if e == "mixer" else ["name" + str(e)]
                it.read_tracks_selected.side_effect = lambda: state["selected"]

                def read(e, key):
                    if key == "AXSelectedChildren":
                        return state["selected"]
                    if key == "AXRole":
                        return "AXLayoutItem" if isinstance(e, int) else "AXTextField"
                    if key == "AXValue" and str(e).startswith("name"):
                        return names[int(e[-1])]
                    return [1] if key == "AXRows" else int(it.opened and failure == "smart")
                it.get.side_effect = read
                it.opened = False
                state = dict(settings=names.copy(), rows=[], search="", filters=[])

                def seed(field, key, value):
                    state["search"] = value
                    if value == "Vintage":
                        state["filters"] = [("", "Vintage", ""), ("", "Other", "")]
                    return 0

                it.ax.set.side_effect = seed

                def call(op, args):
                    if op == "navigate.toggle_view":
                        self.assertEqual(args, {"view": "library"})
                        it.opened = True
                    elif op == "tracks.rename":
                        names[args["index"]] = args["name"]
                    elif op == "tracks.select":
                        state.update(selected=[args["index"]], strip=args["index"])
                    elif op == "tracks.set_instrument":
                        state["settings"][args["index"]] = args["path"].split("/")[-1]
                        state["rows"] = [] if failure == "hidden" else ["Vintage Upright"]
                        if args["index"] == 1 and failure == "chip":
                            state["filters"].pop()
                        if args["index"] == 1 and failure == "wrong_strip":
                            state["settings"][0] = "Wrong"
                    return {"state": "A"}, False

                it.call.side_effect = call
                results = {}
                with patch.object(patches, "skip_tables"), patch.object(patches, "pane"), \
                     patch.object(patches, "browser", return_value=("panel", "field", "table")), \
                     patch.object(patches, "remove_seed", side_effect=lambda *a: state.update(filters=[], search="")), \
                     patch.object(patches.time, "sleep"), patch.object(patches, "snapshot", side_effect=lambda it: dict(
                         state, settings=state["settings"].copy(), filters=state["filters"].copy())):
                    patches.patches(it, lambda name, ok, detail: results.update({name: ok}))
                self.assertEqual(results["toggle_library_only"], failure != "smart")
                if failure != "smart":
                    self.assertTrue(results["unfiltered_pairs"])
                    loads = [c.args[1]["path"].split("/")[-1] for c in it.call.call_args_list
                             if c.args[0] == "tracks.set_instrument"]
                    self.assertEqual(loads[:6], ["Vintage Upright", "Studio Grand"] * 3)
                if failure == "hidden":
                    self.assertTrue(results["load_only_A"])
                    self.assertFalse(results["retained_on_B"])
                    self.assertNotIn("load_only_B", results)
                elif failure != "smart":
                    self.assertTrue(results["retained_on_B"])
                    self.assertEqual(results["load_only_B"], failure is None)

    def test_retained_samples_exclude_transient_loads_elsewhere(self):
        before, middle, final = ["A", "Old"], ["A", "Other"], ["A", "A"]
        for readings, ok in (([before, middle, final], True), ([before, final], False),
                             ([["Wrong", "Old"], middle, final], False), ([middle, before, final], False)):
            self.assertEqual(patches.only_target_changed(readings, before, 1, "Other", "A"), ok)

    def test_load_phases_report_elapsed_seconds_including_transport(self):
        log = "[ax] patch_browser ms=250 target_verified (src)\nnoise\n[ax] patch_browser ms=875 found index=3 (src)"
        self.assertEqual(patches.phases(log, 1.125),
                         [("target_verified", .25), ("found", .625), ("reply", .25)])

    def test_neighbour_trial_stops_on_an_unaccounted_load(self):
        it = Mock()
        it.get.return_value = ["row", "other"]
        start = dict(settings=["one", "two", "Vintage Upright", "Studio Grand"],
                     names=["one", "two", "Probe A", "Probe B"], selected=[3], strip=3)
        middle = dict(start, settings=["one", "two", "Wrong", "Neighbour"])
        with patch.object(measurement, "select", return_value=0) as select, \
             patch.object(measurement, "row_name", return_value="Neighbour"), \
             patch.object(measurement, "snapshot", return_value=middle), \
             patch.object(measurement.time, "sleep"), \
             patch.object(measurement.time, "monotonic", side_effect=range(20)):
            measurement.trial(it, start, dict(table="table", row="row"), "c_neighbour")
            select.assert_called_once_with(it, 1, "Neighbour")

    def test_retained_refusal_measures_only_on_unchanged_fixture(self):
        it = Mock()
        start = dict(selected=[3], strip=3, rows=["Vintage Upright"], filters=[], search="warm pad",
                     tracks=["one", "two", "Probe A", "Probe B"],
                     settings=["setting", "setting", "Vintage Upright", "Studio Grand"])
        it.ax.set.return_value = 0
        reply = dict(state="C", row_already_selected=True, write_attempted=False)
        with patch.object(patches, "browser", return_value=("panel", "field", "table")), \
             patch.object(patches, "snapshot", return_value=dict(start, search="")), \
             patch.object(measurement, "targets", return_value="elements"), \
             patch.object(measurement, "trial") as trial:
            patches.measure_refusal(it, start, dict(start, strip=2), reply)
            patches.measure_refusal(it, start, start, dict(reply, write_attempted=True))
            it.ax.set.assert_not_called()
            patches.measure_refusal(it, start, start, reply)
            trial.assert_called_once_with(it, dict(start, search=""), "elements", "c_neighbour")

    def test_failed_pair_reads_the_restored_table_independently(self):
        it = Mock()
        it.ax.children.side_effect = lambda row: [row]
        def read(row, key):
            if key == "AXRows":
                return list(range(5833))
            if key == "AXRole":
                return "AXStaticText"
            return "Studio Grand" if row == 9 else None if row == 17 else "Other"
        it.get.side_effect = read
        with patch.object(patches, "browser", return_value=("panel", "field", "table")):
            evidence = patches.restored_rows(it, "Studio Grand")
        self.assertEqual(evidence, dict(total=5833, checked=100, matches=[9], unreadable=[17]))

    def test_cancel_waits_for_panel_to_leave_the_window_list(self):
        with patch.object(bounce.time, "sleep"):
            self.assertTrue(bounce.panel_gone(Mock(side_effect=[["panel"], ["panel"], []])))
            self.assertFalse(bounce.panel_gone(Mock(return_value=["panel"])))

    def test_sheet_close_can_clear_the_probe_edit_before_dismissing(self):
        for case in ("clear", "edit", "adjacent", "stuck"):
            with self.subTest(case=case):
                it = Mock()
                attrs = {"app": {"AXWindows": ["panel"]},
                         "panel": {"AXRole": "AXWindow", "AXIdentifier": "save-panel",
                                   "AXCancelButton": "cancel", "AXChildren": ["sheet"]},
                         "sheet": {"AXRole": "AXSheet", "AXIdentifier": "GoToWindow", "AXCancelButton": "close"},
                         "field": {"AXValue": "/probe/", "AXIdentifier": "PathTextField"},
                         "other": {"AXRole": "AXWindow", "AXModal": True, "AXChildren": []}}
                it.get.side_effect = lambda e, key: attrs[e].get(key)
                it.ax.walk.return_value = [("field", 1)]
                it.ax.f = {"AXUIElementCopyAttributeValue": lambda *a: (-25205, None)}
                pressed = []

                def press(button, action):
                    self.assertEqual(action, "AXPress")
                    pressed.append(button)
                    if len(pressed) == 1:
                        attrs["field"]["AXValue"] = "/foreign/" if case == "edit" else ""
                        if case == "adjacent":
                            attrs["app"]["AXWindows"].append("other")
                    elif case == "clear":
                        attrs["panel"]["AXChildren"] = []
                    return 0

                it.ax.perform.side_effect = press
                with patch.object(bounce.time, "sleep"):
                    ok = bounce.safe_cancel(it, "app", [], "panel", "sheet", "field", ["/probe/"])
                self.assertEqual(ok, case == "clear")
                self.assertEqual(pressed, {"clear": ["close", "close", "cancel"],
                                           "stuck": ["close", "close"]}.get(case, ["close"]))

    def test_adjacent_dialog_or_missing_role_forbids_panel_cancel(self):
        for extra in ("bounce", "unknown", "split", "delayed", None):
            it = Mock()
            attrs = {"app": {"AXWindows": ["panel"] + ([extra] if extra else [])},
                     "panel": {"AXRole": "AXWindow", "AXIdentifier": "save-panel", "AXCancelButton": "cancel",
                               "AXChildren": ["sheet"]},
                     "sheet": {"AXRole": "AXSheet", "AXIdentifier": "GoToWindow"},
                     "field": {"AXValue": "/owned/", "AXIdentifier": "PathTextField"},
                     "bounce": {"AXRole": "AXWindow", "AXModal": True, "AXChildren": []}, "unknown": {}}
            if extra == "delayed":
                attrs["app"]["AXWindows"] = ["panel"]
                attrs["sheet"]["AXCancelButton"] = "close"
            if extra == "split":
                attrs["app"]["AXWindows"] = ["panel"]
                del attrs["panel"]["AXCancelButton"]
                attrs["panel"]["AXChildren"].append("group")
                attrs["group"] = {"AXRole": "AXSplitGroup", "AXChildren": ["cancel"]}
                attrs["cancel"] = {"AXRole": "AXButton", "AXIdentifier": "CancelButton"}
            it.get.side_effect = lambda e, key: attrs[e].get(key)
            it.ax.walk.return_value = [("field", 1)]
            it.ax.f = {"AXUIElementCopyAttributeValue": lambda *a: (-25205, None)}
            it.ax.perform.return_value = 0
            def redraw(_):
                if extra == "delayed" and sleep.call_count >= 2:
                    attrs["panel"]["AXChildren"] = []
            with patch.object(bounce.time, "sleep", side_effect=redraw) as sleep:
                ok = bounce.safe_cancel(it, "app", [], "panel", "sheet", "field", ["/owned/"])
            self.assertEqual(ok, extra in (None, "split", "delayed"))
            self.assertEqual(it.ax.perform.called, extra in (None, "split", "delayed"))
            if extra == "delayed":
                self.assertEqual([c.args[0] for c in it.ax.perform.call_args_list], ["close", "cancel"])


if __name__ == "__main__":
    unittest.main()
