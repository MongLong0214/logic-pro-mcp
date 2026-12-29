"""Offline regressions for the Browser and bounce live probes."""
from contextlib import nullcontext
from pathlib import Path
import json
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch

import measure_2000 as measurement
import measure_2000_same_row as same
import measure_2001_submit as submit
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
                it.base = ["old"]
                it.read_tracks.side_effect = lambda: it.base + (["new"] if it.created else [])
                it.read_region_names.return_value = ["take"]
                def five_audio(obj):
                    obj.base = list("ABCDE")
                    obj.read_region_names.return_value = []
                it.created = False
                it.get.return_value = range(500)
                it.slow.touch.side_effect = lambda: setattr(it, "slow_read", True)
                it.slow.unlink.side_effect = lambda: setattr(it, "slow_read", False)
                it.slow_read = False

                def call(op):
                    it.created = op == "tracks.create_audio"
                    it.received = 25000000000 if it.slow_read else 1000000000
                    kind = "S" if it.created else "R"
                    it.log.read_text.return_value = f"+ 1 {kind} 1\n- 1 {kind} {it.received-10}\n" + (suffix if it.slow_read else "")
                    return dict(complete=True, scope="whole_arrangement",
                                _debug=dict(track_headers=len(it.base), track_headers_in_viewport=len(it.base)),
                                regions=[dict(name=x) for x in it.read_region_names()], returned_count=len(it.read_region_names()), state="A",
                                error="operation_timeout" if it.slow_read else None), it.slow_read

                it.call.side_effect = call
                results = {}
                with patch.object(timing, "five_audio", five_audio), patch.object(timing, "skip_tables"), patch.object(timing, "pane"), \
                     patch.object(timing, "browser", return_value=(1, 2, 3)), patch.object(timing, "added_audio", return_value=True), \
                     patch.object(timing.time, "sleep"), patch.object(timing, "uptime_ns", return_value=0), \
                     patch.object(timing.subprocess, "check_output", return_value="1"), patch("builtins.print") as output:
                    with (self.assertRaises(RuntimeError) if suffix else nullcontext()):
                        timing.measure(it, lambda name, ok, detail: results.update({name: ok}))
                self.assertNotIn("reporter_environment", results)
                output.assert_any_call("NOTE installed_logic", it.environment, "reporter environment" if it.environment["version"] == "13.0.1" else "diagnostic only", flush=True)
                self.assertEqual(results["timeout_search_end"], not suffix)
                if not suffix:
                    self.assertTrue(results["five_audio_get_regions"] and results["five_audio_create_audio"])

    def test_reporter_requires_english_and_version_and_five_visible_headers(self):
        for lang, version, expected in [("ko-KR", "13.0.1", False), ("en", "13.0", False), ("en-US", "13.0.1", True)]:
            self.assertEqual(timing.reporter_environment(dict(locale=lang, version=version)), expected)
        reply = dict(complete=True, scope="whole_arrangement", regions=[], returned_count=0,
                     _debug=dict(track_headers=5, track_headers_in_viewport=5))
        self.assertTrue(timing.complete_empty(reply, list("ABCDE")))
        for change in (dict(complete=False), dict(scope="visible_arrange_area"), dict(_debug={})):
            self.assertFalse(timing.complete_empty(dict(reply, **change), list("ABCDE")))

    def test_closed_or_empty_browser_does_not_count_as_preserved(self):
        it = Mock()
        with patch.object(timing, "browser", return_value=(1, 2, 3)):
            for visible, rows in [(False, range(5833)), (True, None), (True, range(5833))]:
                it.read_library_visible.return_value = visible
                it.get.return_value = rows
                self.assertEqual(timing.populated(it), visible and rows is not None)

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

    def test_browser_setup_clears_filters_selects_instruments_and_verifies_sort(self):
        it = Mock()
        it.ax.walk.return_value = [("clear", 1), ("category", 1)]
        attrs = {"clear": {"AXRole": "AXButton", "AXIdentifier": "xmark.circle.fill"},
                 "field": {"AXValue": "pending"}, "table": {"AXRows": range(5833)},
                 "category": {"AXRole": "AXCheckBox", "AXValue": 0}}
        it.get.side_effect = lambda e, k: attrs[e].get(k)
        it.ax.set.return_value = 0
        def press(e, action):
            attrs[e]["AXValue"] = 1
            return 0
        it.ax.perform.side_effect = press
        it.L.matches.side_effect = lambda value, key: key != "patchBrowserName" or value == "Name"
        state = dict(selected=[2], strip=2, filters=[], search="")
        view = dict(sort=["Name"], categories={"Instruments": 1}, replace=1)
        with patch.object(patches, "browser", return_value=("panel", "field", "table")), \
             patch.object(patches.time, "sleep"), \
             patch.object(patches, "presentation", return_value=view) as read, \
             patch.object(patches, "snapshot", return_value=state):
            self.assertEqual(patches.prepare_browser(it, 2), state)
            it.ax.set.assert_called_once_with("field", "AXValue", "")
            self.assertEqual([c.args for c in it.ax.perform.call_args_list],
                             [("clear", "AXPress"), ("category", "AXPress")])
            read.assert_called_once_with(it, choose_name=True)
            view["sort"] = ["Relevance"]
            with self.assertRaisesRegex(RuntimeError, "Sort By > Name"):
                patches.prepare_browser(it, 2)

    def test_retained_patch_requires_a_change_only_on_B(self):
        for failure in ("smart", "chip", "wrong_strip", "hidden", "no_load", "sort", "scroll", "categories", None):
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

                it.strip.side_effect = lambda e: {"name": names[e]}
                it.ax.walk.return_value = [("instruments", 1)]
                def read(e, key):
                    if e == "instruments":
                        return {"AXRole": "AXCheckBox", "AXValue": 1}.get(key)
                    if e == "field" and key == "AXValue":
                        return state["search"]
                    if key == "AXSelectedChildren":
                        return state["selected"]
                    if key == "AXRole":
                        return "AXLayoutItem" if isinstance(e, int) else "AXTextField"
                    if key == "AXValue" and str(e).startswith("name"):
                        return names[int(e[-1])]
                    if key == "AXRows":
                        return range(5833) if it.ax.walk.called else []
                    return int(it.opened and failure == "smart")
                it.get.side_effect = read
                it.opened = False
                state = dict(names=names, settings=names.copy(), rows=[], search="", filters=[])

                def seed(field, key, value):
                    if key == "AXSelectedChildren":
                        state.update(selected=value, strip=value[0])
                        return 0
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
                        if it.opened:
                            return {"mixer_refusal": "mixer_type_filters_unread"}, True
                        state.update(selected=[args["index"]], strip=args["index"])
                    elif op == "tracks.set_instrument":
                        if args["index"] == 0 or failure != "no_load":
                            state["settings"][args["index"]] = args["path"].split("/")[-1]
                        state["rows"] = [] if failure == "hidden" else ["Vintage Upright"]
                        if args["index"] == 1 and failure == "chip":
                            state["filters"].pop()
                        if args["index"] == 1 and failure == "wrong_strip":
                            state["settings"][0] = "Wrong"
                        if args["index"] == 1:
                            return dict(state="A", verified=True), False
                    return {"state": "A"}, False

                it.call.side_effect = call
                results = {}
                start = dict(sort=["Name"], categories={"Instruments": 1}, replace=1)
                with patch.object(patches, "alternate_view"), patch.object(patches, "presentation", side_effect=[start, {}, {}, {}, {failure: 1} if failure in ("sort", "scroll", "categories") else {}]), patch.object(patches, "skip_tables"), patch.object(patches, "pane"), \
                     patch.object(patches, "browser", return_value=("panel", "field", "table")), \
                     patch.object(patches, "remove_seed", side_effect=lambda *a: state.update(filters=[], search="")), \
                     patch.object(patches.time, "sleep"), patch.object(patches, "snapshot", side_effect=lambda it: dict(
                         state, settings=state["settings"].copy(), filters=state["filters"].copy())):
                    def load(obj, args, before=None, readings=None):
                        if before is not None and readings is not None:
                            readings.append(["Vintage Upright"] * 2)
                        return obj.call("tracks.set_instrument", args)
                    with patch.object(patches, "timed_load", load):
                        patches.patches(it, lambda name, ok, detail: results.update({name: ok}))
                self.assertEqual(results["toggle_library_only"], failure != "smart")
                if failure != "smart":
                    self.assertTrue(results["load_from_closed"])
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
                    self.assertEqual(results["load_only_B"], failure in (None, "sort", "scroll", "categories"))
                    if failure in (None, "sort", "scroll", "categories"):
                        self.assertEqual(results["browser_and_selection"], failure is None)

    def test_retained_samples_exclude_transient_loads_on_any_strip(self):
        before = dict(settings=["Vintage Upright", "Old"], strip=1, rows=["Vintage Upright"])
        after = dict(settings=["Vintage Upright"] * 2)
        self.assertFalse(patches.retained_load(before, after, [], dict(state="A", verified=True)))
        # The old value alone passes: Logic draws the strip again with the load and the samples miss the new one.
        for sample, ok in ((before["settings"], True), (after["settings"], True),
                           (["Vintage Upright", "Other"], False), (["Wrong", "Old"], False)):
            self.assertEqual(patches.retained_load(before, after, [sample] if sample == before["settings"] else [sample, after["settings"]], dict(state="A", verified=True)), ok)

    def test_setup_failure_does_not_skip_search_on_new_copy(self):
        it = Mock(server=None)
        def fresh(obj, n):
            if n == 1:
                raise RuntimeError("setup failed")
            return nullcontext(n)

        with tempfile.TemporaryDirectory() as tmp, patch.object(same, "Live", return_value=it), \
             patch.object(same, "skip_tables"), patch.object(same.signal, "signal"), \
             patch.object(same.signal, "alarm"), patch("sys.argv", ["measure", "--binary", "bin", "--out", tmp + "/run"]), \
             patch.object(same, "project", side_effect=fresh) as project, \
             patch.object(same, "attempt") as trial:
            with self.assertRaises(SystemExit) as result:
                same.main()
            self.assertEqual(result.exception.code, 1)
            self.assertEqual(trial.call_args_list[0].args, (it, 2, "search"))
            self.assertEqual(project.call_count, trial.call_count + 1)

    def test_suggestion_compares_whole_paths_in_descendants(self):
        it = Mock()
        it.ax.walk.side_effect = lambda row, depth: [(row, 0), (row + "-cell", 1)]
        it.get.side_effect = lambda cell, attr: {"a-cell": "/tmp/a-longer", "b-cell": "file:///tmp/a/"}.get(cell) if attr == "AXValue" else None
        self.assertEqual([r for r in ("a", "b") if submit.suggestion_paths(it, r) == ["/tmp/a"]], ["b"])

    def test_transfer_refuses_name_collision_and_changed_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "LPM-unique.wav"
            dst = Path(tmp) / "Delivered-LPM-unique.wav"
            src.write_bytes(b"render")
            dst.write_bytes(b"user")
            proof = submit.identity(src)
            with self.assertRaises(FileExistsError):
                submit.transfer(src, dst, "LPM-unique", proof)
            self.assertEqual(dst.read_bytes(), b"user")
            self.assertEqual(src.read_bytes(), b"render")
            src.write_bytes(b"changed")
            with self.assertRaises(RuntimeError):
                submit.transfer(src, dst, "LPM-unique", proof)
            self.assertEqual(src.read_bytes(), b"changed")

    def test_same_row_rejects_transient_other_setting(self):
        it = Mock()
        it.get.return_value = ["row"]
        start = dict(names=list("ABCD"), selected=[3], strip=3, settings=["", "", same.PATCH, "old"])
        wrong = dict(start, settings=["", "", same.PATCH, "other"])
        with patch.object(same, "targets", return_value=dict(table="table", row="row")), \
             patch.object(same, "browser", return_value=(1, 2, 3)), patch.object(same.time, "sleep"), \
             patch.object(same, "snapshot", side_effect=[wrong, dict(start, settings=["", "", same.PATCH, same.PATCH])]):
            with self.assertRaisesRegex(RuntimeError, "unexpected intermediate"):
                same.attempt(it, start, ("row", "AXPress"))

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

    def test_retained_refusal_is_not_a_load(self):
        before = dict(settings=["Vintage Upright", "Old"], strip=1, rows=["Vintage Upright"])
        reply = dict(state="C", row_already_selected=True, write_attempted=False, safe_to_retry=False)
        self.assertFalse(patches.retained_load(before, before, [], reply))
        self.assertFalse(patches.retained_load(before, dict(settings=["Vintage Upright"] * 2), [], reply))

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

    def test_unresolved_requires_observed_sheet_and_false_retry(self):
        reply = dict(state="C", failure_stage="unexpected_sheet", safe_to_retry=False, write_attempted=False)
        self.assertTrue(bounce.withheld(reply, True))
        self.assertFalse(bounce.withheld(reply, False))
        self.assertFalse(bounce.withheld(dict(reply, safe_to_retry=True), True))
        self.assertFalse(bounce.withheld(dict(reply, failure_stage="other"), True))

    def test_alternate_view_detects_forced_sort_and_category(self):
        it = Mock()
        it.ax.walk.return_value = [("all", 0)]
        it.get.return_value = "AXCheckBox"
        it.ax.perform.return_value = 0
        start = dict(categories={"All": 1}, sort=["Relevance"])
        for changed in (dict(categories={"Instruments": 1}), dict(sort=["Name"])):
            check = Mock()
            with patch.object(patches, "browser", return_value=["panel"]), patch.object(patches.time, "sleep"), patch.object(
                    patches, "presentation", side_effect=[start, dict(start, **changed)]), patch.object(
                    patches, "snapshot"), patch.object(patches, "unfiltered_loads"), patch.object(patches, "prepare_browser"):
                patches.alternate_view(it, 2, check)
            self.assertFalse(check.call_args.args[1])

    def test_bounce_requires_r11_duration_and_wav(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "Focus.wav"
            target.write_bytes(b"RIFFxxxxWAVE" + bytes(44))
            for seconds, ok in [(1.0, False), (2.01, True), (3.0, False)]:
                result = Mock(returncode=0, stdout=f"48000 Hz estimated duration: {seconds}")
                with patch.object(bounce.subprocess, "run", return_value=result):
                    self.assertEqual(bounce.valid_bounce(target), ok)

    def test_sampling_reacquires_invalid_control_until_matching_reply(self):
        it = Mock(out=Path("/unused"))
        observed = threading.Event()
        it.submit.return_value = 47
        it.record_reply.return_value = ({}, False)
        it.get.side_effect = [None, "Vintage Upright"]

        def receive(request):
            self.assertEqual(request, 47)
            self.assertTrue(observed.wait(2))
            return {"result": {}}

        it.receive.side_effect = receive
        before = dict(settings=["Old"])
        def snapshot(obj, controls):
            controls.append("new" if it.submit.called else "old")
            return dict(settings=["Wrong"]) if it.submit.called else before

        class Samples(list):
            def append(self, values):
                super().append(values)
                if values == ["Vintage Upright"]:
                    observed.set()

        samples = Samples()
        with patch.object(patches, "snapshot", snapshot):
            patches.timed_load(it, {}, before, samples)
        self.assertEqual(samples, [["Wrong"], ["Vintage Upright"]])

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
