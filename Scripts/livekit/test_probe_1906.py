"""Offline checks for the background probe. No Logic process is required."""
from unittest import TestCase
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

import logic_live_ax as L
import probe_1906 as probe


class BackgroundTests(TestCase):
    def setUp(self):
        self.it = probe.Background.__new__(probe.Background)
        self.it.L = L
        self.it.point = "transport.play"
        self.it.note = Mock()
        self.it.window = lambda: "window"
        self.tree = {"window": ["toolbar"], "toolbar": ["views", "transport", "position"],
                     "views": ["other"], "transport": ["play"], "position": ["bar"]}
        self.fields = {
            "toolbar": dict(AXRole="AXToolbar"),
            "views": dict(AXRole="AXGroup", AXDescription="Control Bar"),
            "other": dict(AXRole="AXCheckBox", AXDescription="Mixer", AXValue=0),
            "transport": dict(AXRole="AXGroup"),
            "play": dict(AXRole="AXCheckBox", AXIdentifier="controlBar/playButton", AXValue=1),
            "position": dict(AXRole="AXGroup", AXDescription=L.label("playheadPositionGroupLabel")[1][0]),
            "bar": dict(AXRole="AXSlider", AXDescription=L.label("barSliderLabel")[1][0], AXValue=7)}
        self.it.get = lambda node, key: self.fields.get(node, {}).get(key)
        ax = self.it.ax = Mock()
        ax.children = lambda node: self.tree.get(node, [])
        ax.value = self.it.get
        ax.walk = lambda node, depth, level=0: L.AX.walk(ax, node, depth, level)

    def test_transport_and_lcd_in_separate_groups(self):
        self.assertTrue(self.it.button("Play"))
        self.assertEqual(self.it.read_bar(), 7)

    def test_ambiguous_control_logs_both_values(self):
        self.tree["views"].append("play")
        with self.assertRaises(ValueError):
            self.it.button("Play")
        self.assertEqual(len(self.it.note.call_args.kwargs["toolbar"]), 3)

    def test_duplicate_uses_the_editors_numeric_value(self):
        self.assertEqual(probe.OFFLINE["file.region_duplicate"],
                         [dict(field="region_duplicate", region="#1", value=53760)])

    def test_batches_cover_each_point_once(self):
        self.assertCountEqual([point for batch in probe.BATCHES.values() for point in batch],
                              list(probe.OFFLINE) + probe.POINTS)

    def test_file_parts_are_disjoint_with_one_watch_comparison_each(self):
        parts = [probe.file_part(part) for part in ("1/2", "2/2")]
        self.assertEqual(parts[0] + parts[1], list(probe.OFFLINE))
        self.assertEqual([len(set(p) & probe.WATCH_ROWS) for p in parts], [1, 1])

    def test_default_file_queue_runs_both_parts_with_fresh_budgets(self):
        import sys
        import io
        calls = []
        def run(args, results, *, deadline):
            args.out.mkdir()
            calls.append((list(results), deadline))
            for name in ("records.jsonl", "server.stderr"):
                (args.out / name).write_text(str(len(calls)) + "\n")
            results.update(dict.fromkeys(results, ""))
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "run"
            with patch.object(sys, "argv", ["probe_1906_file.py", "--binary", "build", "--out", str(out)]), \
                    patch.object(probe, "run", side_effect=run), patch.object(probe, "compare_watch") as compare, \
                    patch.object(probe.signal, "signal"), patch.object(probe.signal, "alarm"), \
                    patch.object(probe.time, "monotonic", side_effect=[0, 300]), patch("sys.stdout", io.StringIO()):
                self.assertEqual(probe.main(files=True), 0)
            self.assertEqual(calls, [(probe.file_part("1/2"), 535), (probe.file_part("2/2"), 835)])
            self.assertEqual(compare.call_count, 2)
            self.assertEqual((out / "records.jsonl").read_text(), "1\n2\n")

    def test_receipt_timing_uses_the_current_interval_only(self):
        with TemporaryDirectory() as tmp:
            log = Path(tmp) / "receipts"
            log.write_text("1.0 1\n2.0 2\n2.1 3\n2.4 4\n")
            self.assertAlmostEqual(probe.receipt_gap(log, 1.9, 1, 4), .3)
            self.assertIsNone(probe.receipt_gap(log, 1.9, 1, 5))

    def test_watch_control_has_own_copy_and_keeps_primary_verdict(self):
        import argparse
        import json
        point = "file.send_remove"
        with TemporaryDirectory() as root:
            args = argparse.Namespace(out=Path(root), binary="build", only=probe.file_part("1/2"))
            def record(directory, watch):
                call = dict(call="project.offline_edit", params=dict(destination=str(directory / (point + ".logicx"))),
                            reply=dict(verified=True, front_taken_ms=0 if watch else None))
                sample = dict(point=point, sender_ok=not watch, front_ok=True, delivery_ok=True,
                              operation=dict(gap=.3 if watch else .12, duration=10, blocked=[.1, "HID"], phases=[]))
                (directory / "records.jsonl").write_text(json.dumps(call) + "\n" + json.dumps(sample) + "\n")
            record(args.out, True)
            def control(options, verdict, *, deadline, watch):
                self.assertFalse(watch)
                self.assertEqual(options.only, [point])
                options.out.mkdir()
                record(options.out, watch)
                verdict[point] = ""
            results = {point: "late"}
            with patch.object(probe, "run", side_effect=control), patch.object(probe.signal, "alarm"):
                probe.compare_watch(args, results, probe.time.monotonic() + 200)
            self.assertEqual(results[point], "late")
            pair = json.loads((args.out / "records.jsonl").read_text().splitlines()[-1])
            self.assertTrue(pair["watch_comparison_valid"])
            self.assertEqual(pair["without_watch"]["gap_ms"], 120)

    def test_eq_observes_actual_enable_label_and_nested_checkbox(self):
        self.tree.update(editor=["table"], table=["row"], row=["cell"], cell=["label", "group"], group=["box"])
        self.fields.update(table=dict(AXRole="AXTable", AXRows=["row"]), cell=dict(AXRole="AXCell"),
                           label=dict(AXRole="AXStaticText", AXValue="Peak 1 On/Off:"),
                           box=dict(AXRole="AXCheckBox", AXValue=1))
        self.it.eq_controls("editor", "background")
        evidence = self.it.note.call_args.kwargs["eq_controls"]
        self.assertIn("Peak 1 On/Off:", str(evidence))
        self.assertIn("AXCheckBox", str(evidence))

    def test_timeout_resumes_only_proved_points_on_same_build(self):
        previous = dict(identity="one", passed=["file.output", "tracks.mute"])
        results = dict.fromkeys(["file.output", "tracks.mute", "tracks.arm", "plugins.set_bypass_verified"], "not run")
        probe.resume_passes(results, previous, "two")
        self.assertEqual(set(results.values()), {"not run"})
        probe.resume_passes(results, previous, "one")
        self.assertEqual(results, {"file.output": "", "tracks.mute": "", "tracks.arm": "not run",
                                   "plugins.set_bypass_verified": "not run"})

    def test_layout_difference_is_not_lost_to_diagnostic_truncation(self):
        expected = "count=4|0=4/1,1,1|1=4/1|12=4/1"
        observed = "count=4|0=4/1,1,1|1=4/1,0|12=4/1,1"
        reply = dict(expected=dict(send_layout=expected), rounds=[dict(readback=dict(send_layout=observed))])
        self.assertEqual(probe.layout_changes(reply), [("1=4/1", "1=4/1,0"), ("12=4/1", "12=4/1,1")])

    def test_queue_continuation_runs_interrupted_point_and_retries_failures(self):
        for exception in (probe.BudgetExpired, KeyboardInterrupt):
            with self.subTest(exception=exception):
                self.check_continuation(exception)

    def check_continuation(self, exception):
        with TemporaryDirectory() as tmp, patch.object(probe, "Background") as background, \
                patch.object(probe, "run_identity", return_value="same"), patch.object(probe, "tone"), \
                patch.object(probe.signal, "alarm"):
            root = Path(tmp)
            fixture = root / "fixture"
            fixture.mkdir()
            out = root / "run"
            args = Mock(binary="test", out=out, only=None, batch=None)
            host = background.return_value
            host.read_logic_running.return_value = False
            host.server = host.typist = None
            host.failure.return_value = "expired"
            points = ["file.output", "tracks.arm", "plugins.set_bypass_verified"]

            def interrupt(results):
                results["tracks.arm"] = "refused"
                host.point = "plugins.set_bypass_verified"
                raise exception()

            def finish(results):
                self.assertEqual(host.priority, {"plugins.set_bypass_verified"})
                self.assertEqual(results["file.output"], "")
                self.assertEqual(results["tracks.arm"], "not run")
                results.update({"tracks.arm": "refused", "plugins.set_bypass_verified": ""})

            host.offline.side_effect = lambda results: results.update({"file.output": ""})
            host.run_points.side_effect = interrupt
            with patch.object(probe, "FIXTURE", fixture):
                for attempt in range(2):
                    host.record = (root / "records").open("w")
                    host.open_copy.side_effect = lambda: (out / "records.jsonl").write_text("{}\n")
                    results = dict.fromkeys(points, "not run")
                    probe.run(args, results)
                    probe.shutil.rmtree(out)
                    host.run_points.side_effect = finish
            self.assertEqual(host.offline.call_count, 1)
            self.assertEqual(results["tracks.arm"], "refused")
            self.assertEqual(results["plugins.set_bypass_verified"], "")
            self.assertFalse((root / "run.resume.json").exists())

    def test_creation_kind_follows_new_row_not_header_text(self):
        import json
        import struct
        from uuid import UUID
        track = bytearray(58)
        track[51] = 1
        track[24:40] = bytes(range(16))
        def obj(kind, number, size):
            data = bytearray(size)
            struct.pack_into("<I12xI", data, 0, kind, number)
            return b"ivnE", 0, 0, data
        child = obj(468, 104, 262)
        child[-1][256] = 100
        track[8] = 104
        rows = [(b"karT", 0, 0, track), child, obj(496, 100, 2302)]
        self.assertTrue(probe.saved_kind(rows, 0, "external_midi"))
        self.assertFalse(probe.saved_kind(rows[:-1], 0, "external_midi"))
        child[-1][160:178] = b"Back1906"
        child[-1][158] = 8
        self.assertTrue(probe.saved_kind(rows, 0, "external_midi"))
        child[-1][-84] = 1
        self.assertFalse(probe.saved_kind(rows, 0, "external_midi"))
        instrument = obj(1312, 96, 469)
        instrument[-1][-16:] = bytes(range(16))
        strip = bytearray(201)
        strip[24:26] = b"\1\1"
        strip[60:67] = b" Inst 3"
        strip[-48:-32] = bytes(range(16))
        state = {"genInstDrummerBaseModel.state": {"drummerModelTrackStates":
                 {str(UUID(bytes=bytes(range(16)))).upper(): {"selectedCharacterIdentifier": "Acoustic"}}}}
        rows.extend([instrument, (b"OCuA", 0, 65535, strip),
                     (b"MneG", 0, 0, bytes(36) + json.dumps(state).encode())])
        self.assertFalse(probe.saved_kind(rows, 0, "drummer"))
        track[8] = 96
        self.assertTrue(probe.saved_kind(rows, 0, "drummer"))
        track[24] = 123
        self.assertFalse(probe.saved_kind(rows, 0, "drummer"))

    def test_issue_scope_excludes_live_file_edits(self):
        self.assertEqual(len(probe.POINTS), 29)
        self.assertFalse(set(probe.POINTS) & {"tracks.rename", "tracks.create_audio", "mixer.insert_plugin",
                                             "navigate.get_markers", "project.get_tempo_map", "tracks.record_sequence"})

    def test_no_echo_is_not_a_key_error_or_a_pass(self):
        with self.assertRaisesRegex(ValueError, "osc_echo"):
            probe.mixer_matches(None, None, {"data_source": "cache_stale"}, True)

    def test_normalized_send_level(self):
        self.assertEqual(probe.db("-6"), -6)
        self.assertEqual(probe.db("−6,0 dB"), -6)
        self.assertEqual(probe.db("−∞"), float("-inf"))
        with self.assertRaises(ValueError):
            probe.db("-6 Hz")

    def test_preparation_never_inserts_or_routes_live(self):
        with TemporaryDirectory() as tmp, patch.object(probe, "saved", return_value=True):
            self.it.out = Path(tmp)
            fixture = self.it.out / "fixture"
            fixture.mkdir()
            self.it.close_own = Mock()
            self.it.call = Mock(return_value=({}, False))
            with patch.object(probe, "FIXTURE", fixture):
                for kind, field in (("compressor", "plugin_insert"), ("send", "send_add")):
                    self.it.live_fixture(kind)
                    op, params = self.it.call.call_args.args
                    self.assertEqual(op, "project.offline_edit")
                    self.assertEqual(params["edits"][0]["field"], field)

    def test_marker_read_checks_the_stored_template(self):
        self.assertEqual(probe.marker_name(br"{\rtf1\ansi Marker ##}"), "Marker ##")

    def test_resource_retries_until_verified_and_rejects_expired_poll(self):
        seen = ("Audio", 0, 0, 0, [-6])
        strip = dict(name="Audio", trackIndex=0, level_db="0", pan=0,
                     send_slots=[dict(ordinal=0, state="occupied_known_destination", level_db="-6")])
        current = dict(data_source="ax_poll", cache_age_sec=5, strip=strip)
        for age in [5.01, -1]:
            self.assertFalse(probe.mixer_matches(seen, seen, dict(current, cache_age_sec=age), True))
        self.assertFalse(probe.mixer_matches(seen, seen, dict(current, strip=dict(strip, pan=.5)), True))
        answers = [dict(error="stale_snapshot", state="C"), current]
        def read(*args, **kwargs):
            import json
            return {"result": {"contents": [{"text": json.dumps(answers.pop(0))}]}}
        self.it.send = read
        self.assertEqual(self.it.wait_resource("logic://mixer/0",
                         lambda r: probe.mixer_matches(seen, seen, r, True)), current)

    def test_resource_transport_uses_current_ax_when_osc_is_off(self):
        current = dict(source="ax_live", cache_age_sec=.4, data=dict(state=dict(isPlaying=False)))
        self.assertTrue(probe.transport_matches(False, False, current))
        self.assertFalse(probe.transport_matches(False, False, dict(current, cache_age_sec=6)))

    def test_typing_checks_live_keyboard_owner_on_every_edge(self):
        import sys
        from types import SimpleNamespace
        it = self.it
        it.typed = ""
        it.arrived = Mock(return_value=True)
        it.typist = SimpleNamespace(pid=42)
        it.front_pid = lambda: 42
        it.stayed = Mock(return_value=True)
        it.ax.f = {"AXUIElementCreateSystemWide": lambda: "desktop",
                   "AXUIElementGetPid": lambda app, _: (0, 42 if app == "typist" else 99)}
        self.fields["desktop"] = dict(AXFocusedApplication="typist")
        quartz = Mock()
        with TemporaryDirectory() as directory, patch.dict(sys.modules, {
                "Quartz": quartz, "objc": Mock(), "Foundation": Mock()}), \
                patch.object(probe, "typist_state", return_value={"ready": True}):
            it.losses = Path(directory) / "losses"
            it.losses.touch()
            it.type_while(lambda: None)
            self.assertTrue(it.focus_ok)
            self.assertGreaterEqual(it.sent, 3)
            self.assertEqual(quartz.CGEventPost.call_count, 2 * len(it.typed))
            quartz.CGEventSourceCreate.assert_called_once_with(quartz.kCGEventSourceStateHIDSystemState)
            for call in quartz.CGEventCreateKeyboardEvent.call_args_list:
                self.assertIs(call.args[0], quartz.CGEventSourceCreate.return_value)
            self.assertEqual(it.stayed.call_count, 2)
            quartz.reset_mock()
            self.fields["desktop"]["AXFocusedApplication"] = "elsewhere"
            with self.assertRaisesRegex(RuntimeError, "lost foreground"):
                it.type_while(lambda: None)
            quartz.CGEventPost.assert_not_called()

    def test_control_only_explains_sender_delay(self):
        row = dict(front=True, delivered=True, duration=1.0, gap=.30, sender_errors=[], sent=12)
        for idle, passes in ((.31, True), (.28, True), (.12, False)):
            self.it._typing_interval = Mock(side_effect=[("result", row), (None, dict(row, gap=idle))])
            self.assertEqual(self.it.type_while(lambda: None), "result")
            self.assertEqual(self.it._typing_interval.call_args.args, (None, 1.0))
            self.assertEqual(self.it.sender_ok, passes)
            self.assertTrue(self.it.focus_ok and self.it.delivery_ok)
        self.it._typing_interval = Mock(side_effect=[("result", row), (None, dict(row, duration=.2))])
        self.it.type_while(lambda: None)
        self.assertFalse(self.it.sender_ok)
        for field in ("front", "delivered"):
            self.it._typing_interval = Mock(return_value=("result", dict(row, gap=.1, **{field: False})))
            self.it.type_while(lambda: None)
            self.assertEqual(self.it.focus_ok, field != "front")
            self.assertEqual(self.it.delivery_ok, field != "delivered")
            self.assertFalse(self.it.typing_ok())

    def test_gap_phase_uses_time_overlap(self):
        phases = [(1, "opening"), (3, "saving"), (4, "closing"), (5, "closed")]
        self.assertEqual(probe.gap_phases(2.9, 3.2, phases), ["opening", "saving"])
        self.assertEqual(probe.gap_phases(5.2, 6, phases), [])

    def test_only_documented_drummer_refusal_without_write_counts(self):
        reply = dict(state="C", error="invalid_params", success=False, verified=False, write_attempted=False,
                     hint="Session Player kit and generated region need Logic; use tracks.create_drummer in open Logic")
        self.assertTrue(probe.drummer_refusal(reply))
        for change in (dict(write_attempted=True), dict(hint="unknown kind"), dict(state="B")):
            self.assertFalse(probe.drummer_refusal(dict(reply, **change)))

    def test_record_needs_two_positive_readings(self):
        with patch.object(probe.time, "sleep"):
            self.it.read_recording = Mock(side_effect=[False, True, False, True, True])
            self.assertTrue(self.it.record_landed())
            self.assertEqual(self.it.read_recording.call_count, 5)
            self.it.read_recording = Mock(side_effect=[True, ValueError("unread")])
            with self.assertRaises(ValueError):
                self.it.record_landed()

    def test_eq_reads_every_field_as_the_recipes_do(self):
        # Both EQ commands compare all 32 fields; one that disagrees with itself or is absent is no reading.
        self.it.reading_manifest = self.it.full_eq = False
        self.tree.update(editor=["table"], table=["row"], row=["cell"], cell=["name", "direct", "inline"])
        self.fields.update(table=dict(AXRole="AXTable", AXRows=["row"]), row=dict(AXRole="AXRow"),
                           cell=dict(AXRole="AXCell"), name=dict(AXRole="AXStaticText", AXValue="Peak 1 Gain:"),
                           direct=dict(AXRole="AXSlider", AXValue=240),
                           inline=dict(AXRole="AXSlider", AXValue=240, AXValueDescription="0.0 dB"))
        with self.assertRaisesRegex(ValueError, "incomplete EQ Controls: .'Peak 1 Gain'."):
            self.it.eq_gain("editor")
        self.fields["inline"]["AXValue"] = 241
        with self.assertRaisesRegex(ValueError, "too many values"):
            self.it.eq_gain("editor")

    def test_parameter_editor_retries_inert_press_and_reuses_one_window(self):
        from types import SimpleNamespace
        for op, plugin, label, value, back in (
                ("plugins.get_param_verified", "Compressor", "Threshold", 38, None),
                ("plugins.get_channel_eq_state_verified", "Channel EQ", "Peak 1 Gain", 3, None),
                ("plugins.get_channel_eq_state_verified", "Channel EQ", "Peak 1 Gain", 3, (5, 6)),
                ("plugins.get_channel_eq_state_verified", "Channel EQ", "Peak 1 Gain", 3, (50, 6))):
            with self.subTest(plugin=plugin, back=back), patch("probe_1921.owned"), patch("probe_1921.first_strip", return_value="strip"), \
                    patch.object(probe.time, "sleep"), patch.object(probe.time, "monotonic", side_effect=range(0, 100, 3)):
                it = self.it
                it.app = lambda: "app"
                it.read_mixer_visible = lambda: True
                it.bring = Mock()
                it.L = SimpleNamespace(LOGIC_BUNDLE="logic", matches=lambda a, b: a == b)
                self.tree.update(strip=["slot"], slot=["open"], editor=["slider"])
                self.fields.update(app=dict(AXWindows=["tracks"]), slot=dict(AXDescription=plugin),
                                   open=dict(AXDescription="pluginSlotOpenControl"),
                                   editor=dict(AXCloseButton="close"), slider=dict(AXRole="AXSlider",
                                   AXDescription=label, AXValue=value, AXValueDescription=f"{value} dB"))
                if plugin == "Channel EQ":
                    self.tree["editor"] = ["table"]
                    self.fields.update(table=dict(AXRole="AXTable", AXRows=["row"]))
                    value = {label: [value, f"{value} dB"]}
                    it.eq_gain = Mock(return_value=value)
                calls = []
                def press(key, action):
                    calls.append(key)
                    if calls == ["open", "open"]:
                        self.fields["app"]["AXWindows"].append("editor")
                    elif key.startswith("close"):
                        self.fields["app"]["AXWindows"].pop()
                    return 0
                it.ax.perform = press
                places = {"editor": (5, 6, 700, 500), "again": (*(back or ()), 700, 500)}
                it.ax.frame = places.get
                def used():
                    with it.parameter_editor(op):
                        self.assertEqual(it.read_parameter(), value)
                        if back:
                            # The server closed the window and opened it again behind the front application.
                            self.tree["again"] = self.tree["editor"]
                            self.fields["again"] = dict(AXCloseButton="close again")
                            self.fields["app"]["AXWindows"][:] = ["tracks", "again"]
                        self.assertEqual(it.read_parameter(), value)
                if back == (50, 6):
                    with self.assertRaisesRegex(ValueError, "came back otherwise"):
                        used()
                    continue
                used()
                self.assertEqual(calls, ["open", "open", "close again" if back else "close"])
