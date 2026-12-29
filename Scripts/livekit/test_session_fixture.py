"""Offline checks against the saved Logic menu observations. No application or server."""
import inspect
import json
import session_build as builder
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import recipe_runner as runner
import session_fixture as fixture


class SessionFixtureTests(unittest.TestCase):
    def test_undo_newly_drawn_stack_does_not_mask_a_change(self):
        from probe_967 import restored_baseline
        stack = dict(name="Outer", sliders=1, volume="0.0 dB")
        before = dict(strips=[stack])
        drawn = dict(strips=[dict(stack, automation="read")])
        self.assertTrue(restored_baseline(before, drawn))
        self.assertFalse(restored_baseline(drawn, before))
        self.assertFalse(restored_baseline(drawn, dict(strips=[dict(stack, automation="write")])))
        self.assertFalse(restored_baseline(before, dict(strips=[dict(stack, automation="read", volume="-3 dB")])))

    def test_route_check_ignores_only_unread_peer_values(self):
        # 13.0.1, 12-28: after the approved route, Stereo Out and Master lost only `automation`.
        from probe_967 import same_population
        source = dict(name="Session 004", output=dict(kind="bus", number=1), automation="read")
        outs = [dict(name=n, output=dict(kind="stereo_output"), automation="read") for n in ("Stereo Out", "Master")]
        before = dict(tracks=["Session 004"], selected=[0], mixer=[0], strips=[source] + outs)
        expected = dict(before, strips=[dict(source, output=dict(kind="stereo_output"))] + outs)
        undrawn = [{k: v for k, v in s.items() if k != "automation"} for s in outs]
        self.assertTrue(same_population(expected, dict(expected, strips=expected["strips"][:1] + undrawn), {0}))
        self.assertFalse(same_population(expected, before, {0}), "the changed strip is strict")
        unread_source = {k: v for k, v in expected["strips"][0].items() if k != "automation"}
        self.assertFalse(same_population(expected, dict(expected, strips=[unread_source] + outs), {0}))
        moved = [outs[0], dict(outs[1], automation="write")]
        self.assertFalse(same_population(expected, dict(expected, strips=expected["strips"][:1] + moved), {0}),
                         "a value read on both sides still has to match")
        self.assertFalse(same_population(expected, dict(expected, strips=expected["strips"][:2]), {0}))
        self.assertFalse(same_population(expected, dict(expected, selected=[1]), {0}))

    def test_redraw_reads_real_peer_output_after_placeholder(self):
        import probe_967 as probe
        live = Mock()
        live.project_mixers.return_value = ["area"]
        clipped = {"strips": [{"output": {"text": "output"}}]}
        changed = {"strips": [{"output": {"kind": "bus", "number": 8}}]}
        with patch.object(probe, "owned", return_value="window"), patch.object(fixture, "_scroll_outputs") as scroll, \
                patch.object(probe, "observe", side_effect=[clipped, changed]):
            self.assertEqual(probe.observe_redraw(live), changed)
        self.assertEqual([call.args[-1] for call in scroll.call_args_list],
                         ["mixerTypeFilterAudio", "mixerScrollToOutputsMenuItem"])

    def test_early_preflight_reply_stops_cancellation_without_claiming_a_forward_effect(self):
        import probe_971 as probe
        live, check = Mock(), Mock()
        live.receive.return_value = {"result": {}}
        live.record_reply.return_value = ({"state": "C", "issues": [
            {"stage": "native_proof", "reason": "mixer_source_mismatch"}]}, True)
        with patch.object(probe, "owned"), self.assertRaisesRegex(RuntimeError, "native_proof.*mixer_source_mismatch"):
            probe.cancel_after(live, check, {}, {}, lambda: False)
        live.call.assert_not_called()
        check.assert_not_called()

    def cache_stage(self, folder, stage, **extra):
        project = folder / (stage + ".logicx")
        data = project / "Alternatives/000/ProjectData"
        data.parent.mkdir(parents=True)
        data.write_bytes(stage.encode())
        info = dict(stage=stage, sha256=fixture.digest(project), target_tracks=32, **extra)
        project.with_suffix(".json").write_text(json.dumps(dict(info, inventory_sha256=fixture.seal(info))))
        return info["sha256"]

    def test_prepare_tracks_confirms_mode_before_hiding_the_mixer(self):
        live = Mock()
        with patch.object(builder, "set_mixer") as pane, patch.object(builder, "select_mode") as mode:
            calls = Mock()
            calls.attach_mock(pane, "pane")
            calls.attach_mock(mode, "mode")
            builder.prepare_tracks(live)
            from unittest.mock import call
            self.assertEqual(calls.mock_calls, [call.pane(live, True), call.mode(live, "mixerPresentationTracks"),
                                                call.pane(live, False)])

    def test_reveal_headers_uses_menu_and_confirms_switch_and_saved_order(self):
        live = Mock()
        live.app.return_value = "app"
        live.window.return_value = "window"
        live.ax.walk.return_value = [("toggle", 0)]
        live.ax.children.side_effect = {"bar": ["track"], "track": ["menu"], "menu": ["leaf"]}.get
        live.L.matches.side_effect = lambda name, key: name == key
        attrs = {("app", "AXMenuBar"): "bar", ("app", "AXFocusedWindow"): "window",
                 ("track", "AXTitle"): "trackMenuBar", ("leaf", "AXRole"): "AXMenuItem",
                 ("leaf", "AXTitle"): "toggleHideViewMenuItem", ("leaf", "AXEnabled"): 1,
                 ("toggle", "AXRole"): "AXCheckBox", ("toggle", "AXDescription"): "trackHiddenViewControl"}
        values = iter([0, 0, 1])
        live.get.side_effect = lambda e, k: next(values) if k == "AXValue" else attrs[e, k]
        saved = list(range(32))
        live.read_tracks.side_effect = [saved[:30], saved[::-1], saved, saved]
        with patch.object(fixture, "owned"), patch("time.sleep"):
            self.assertEqual(fixture.reveal_headers(live, saved), saved)
        live.ax.perform.assert_called_once_with("leaf", "AXPress")
        self.assertEqual(live.read_tracks.call_count, 4)

    def test_repair_failure_names_the_call_and_reply(self):
        import probe_967 as probe
        live = Mock()
        live.send.return_value = {"result": {}}
        live.record_reply.return_value = (dict(state="C", error="stale_snapshot", hint="Read again"), True)
        with patch.object(probe, "owned"), self.assertRaisesRegex(
                RuntimeError, "project.apply_session_repair.*state=C.*error=stale_snapshot.*hint=Read again"):
            probe.call(live, "project.apply_session_repair", {})

    def test_ax_failure_keeps_product_reply_across_pane_restoration(self):
        import probe_967 as probe
        live = object.__new__(probe.RepairLive)
        with patch.object(runner.Live, "record_reply", return_value=({"state": "B", "hint": "Check AX"}, False)), \
                patch.object(probe, "unexpected", return_value="probe_971.py:42 mismatch"):
            live.record_reply("project.apply_session_repair", {}, None, 0, {})
            live.record_reply("navigate.toggle_view", {}, None, 0, {})
            self.assertEqual(live.failure(RuntimeError()), "call=project.apply_session_repair state=B "
                             "error=- hint=Check AX probe_971.py:42 mismatch")

    def test_twin_channel_swap_is_not_a_shared_header(self):
        rows = [dict(name="Twin", channel=i) for i in range(3)]
        saved = [rows[0], *rows]
        self.assertTrue(builder.same_original_rows(saved, rows, 1))
        self.assertFalse(builder.same_original_rows(saved[:2]+saved[2:][::-1], rows, 1))

    def test_returns_require_named_receiver_enabled_send_and_level(self):
        from copy import deepcopy
        routes = [dict(kind="bus", number=b) for b in (1, 2)]
        strips = [dict(name="Source", sends=[[r, False] for r in routes], levels=["−12,0 dB", "-12"]),
                  dict(name="Room", input=routes[0]), dict(name="Delay", input=routes[1])]
        def verify(rows):
            builder.verify_returns(rows, "Source", ["Room", "Delay"], [1, 2])
        verify(strips)
        for i in (0, 1):
            for fault in ("name", "level", "bypass", "input", "send"):
                bad = deepcopy(strips)
                if fault == "name":
                    bad[i+1]["name"] = "Aux"
                elif fault == "level":
                    bad[0]["levels"][i] = "-∞"
                elif fault == "bypass":
                    bad[0]["sends"][i][1] = True
                elif fault == "send":
                    bad[0]["sends"][i][0] = routes[1-i]
                else:
                    bad[i+1]["input"] = routes[1-i]
                with self.assertRaises(RuntimeError):
                    verify(bad)

    def test_population_requires_32_saved_and_reopened(self):
        from probe_967 import check_population
        rows = [dict(name=str(i)) for i in range(32)]
        names = [r["name"] for r in rows]
        check_population(dict(rows=rows, tracks=32), names)
        for count, seen in ((20, 20), (32, 31), (31, 32)):
            with self.assertRaises(RuntimeError):
                check_population(dict(rows=rows[:count], tracks=count), names[:seen])

    def test_unresolved_close_retains_work(self):
        with tempfile.TemporaryDirectory() as tmp:
            live = Mock()
            live.osa.return_value = "1"
            with self.assertRaisesRegex(RuntimeError, "close"):
                with builder.workspace(live, Path(tmp)) as work:
                    (work / "Session.logicx").mkdir()
                    raise RuntimeError("close")
            self.assertTrue((work / "Session.logicx").exists())

    def test_atomic_stage_retry_after_interruption(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            work = root / "temp"
            work.mkdir()
            self.cache_stage(work, "Seed")
            path = root / "Seed.logicx"
            with patch.object(Path, "rename", side_effect=InterruptedError), self.assertRaises(InterruptedError):
                builder.publish(work, path)
            self.assertFalse(path.exists())
            self.assertFalse(path.with_suffix(".json").exists())
            builder.publish(work, path)
            self.assertEqual(fixture.inventory(path)["stage"], "Seed")

    def test_published_project_argument_finds_private_flat(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            flat = self.cache_stage(folder, "Flat")
            work = folder / "work"
            self.cache_stage(work, "Session", flat_sha256=flat)
            builder.publish(work, folder / "Session.logicx")
            project, info = fixture.copy(folder / "private", folder / "Session.logicx")
            self.assertFalse(project.is_symlink())
            self.assertEqual(fixture.digest(Path(info["flat"])), flat)

    def test_copy_checks_both_projects_and_does_not_share_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            flat = self.cache_stage(folder, "Flat")
            self.cache_stage(folder, "Session", flat_sha256=flat, visible=["a"])
            path, info = fixture.copy(folder / "private", folder)
            self.assertEqual(info["visible"], ["a"])
            self.assertEqual(Path(info["flat"]), path.parent / "Flat.logicx")
            (path / "Alternatives/000/ProjectData").write_bytes(b"private")
            self.assertEqual(fixture.digest(folder / "Session.logicx"), info["sha256"])
            with self.assertRaises(RuntimeError):
                fixture.copy(path.parent, folder)
            for stage in ("Flat", "Session"):
                data = folder / (stage + ".logicx") / "Alternatives/000/ProjectData"
                data.write_bytes(b"changed")
                with self.assertRaisesRegex(RuntimeError, "mismatch"):
                    fixture.copy(folder / "bad", folder)
                data.write_bytes(stage.encode())
            side = folder / "Session.json"
            side.write_text(side.read_text().replace('"a"', '"b"'))
            with self.assertRaisesRegex(RuntimeError, "mismatch"):
                fixture.copy(folder / "bad", folder)

    def test_saved_routes_use_destination_uuid_and_device_input_count_in_slot_order(self):
        def mixer(name, uid, output=0):
            raw = bytearray(240)
            raw[24:26] = b"\1\1"
            raw[60:60+len(name)] = name
            raw[-48], raw[-32] = uid, output
            return bytes(raw)

        def send(slot, bus):
            raw = bytearray(76)
            raw[6], raw[20] = slot, 15 + bus
            return bytes(raw)

        counts = bytearray(136)
        counts[26], counts[36] = 1, 16
        rows = [(b"nCuA", 0, 65535, counts), (b"OCuA", 7, 65535, mixer(b" Audio 1", 2, 3)),
                (b"OCuA", 8, 65535, mixer(b" Bus 1", 3)), (b"UCuA", 7, 1, send(1, 5)),
                (b"UCuA", 7, 0, send(0, 2)), (b"nCuA", 0, 65535, bytes(132))]
        with patch.object(builder, "records", return_value=rows):
            outputs, sends = builder.routes_on_disk(None)
        self.assertEqual(outputs["Audio 1"], "Bus 1")
        self.assertEqual(sends["Audio 1"], [2, 5])

    def test_retry_only_builds_missing_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp).resolve()
            rows = [dict(channel="Audio 1")]
            seed = self.cache_stage(folder, "Seed", rows=rows, parent_sha256="original")
            rows = [dict(name=f"Session {i:03}", channel=f"Audio {i}") for i in range(1, 29)]
            flat = self.cache_stage(folder, "Flat", rows=rows, parent_sha256=seed)
            returns = self.cache_stage(folder, "Returns", buses=[1, 2], parent_sha256=flat)
            live = Mock(server=True)
            live.osa.return_value = "0"
            live.send.return_value = {"result": {}}
            live.record_reply.return_value = ({"error": "stop here"}, True)
            with patch.object(builder, "digest", return_value="original"), patch("builtins.print"):
                with self.assertRaisesRegex(RuntimeError, "stop here"):
                    builder.build(live, folder)
                live.send.assert_called_once()
                request = live.send.call_args.args[1]["arguments"]
                self.assertEqual(request["command"], "offline_edit")
                self.assertEqual(Path(request["params"]["source"]), folder / "Returns.logicx")
                self.assertFalse((folder / "Session.logicx").exists())
                self.cache_stage(folder, "Session", parent_sha256=returns)
                live.reset_mock()
                builder.build(live, folder)
                live.send.assert_not_called()

    def test_error_records_the_window_before_the_borrowed_mixer_closes(self):
        live = Mock()
        live.ax.children.side_effect = lambda e: {"owner": ["area", "group", "bar"],
            "group": ["menu"], "area": ["a", "b"], "a": ["field"]}.get(e, [])
        roles = dict(group="AXGroup", menu="AXMenuButton", bar="AXScrollBar",
                     a="AXLayoutItem", b="AXLayoutItem", field="AXTextField")
        values = {("area", "AXParent"): "owner", ("area", "AXSelectedChildren"): ["a"],
                  ("field", "AXValue"): "A", ("bar", "AXValue"): .5, ("window", "AXTitle"): "Returns"}
        live.get.side_effect = lambda e, k: roles.get(e) if k == "AXRole" else values.get((e, k))
        live.project_mixers.return_value = ["area"]
        live.ax.frame.side_effect = lambda e: (120 if e == "b" else 0, 0, 140 if e == "owner" else 100, 100)
        live.headers.return_value = ["header"]
        live.read_tracks.return_value = ["A"]
        live.read_tracks_selected.return_value = [0]
        with patch.object(fixture, "owned", return_value="window"), patch("builtins.print"), \
                self.assertRaisesRegex(RuntimeError, "selection"):
            with fixture.report_window(live):
                raise RuntimeError("selection")
        data = live.note.call_args.kwargs["selection_diagnostic"]
        self.assertRegex(data["error"], r"test_session_fixture.py:\d+")
        self.assertEqual((data["window"], data["headers"], data["strips"]), ("Returns", 1, 2))
        self.assertEqual((data["unnamed"], data["outside"], data["scroll"]), ([1], [1], [.5]))
        self.assertTrue(data["folded"])

    def test_mixer_exposure_keeps_narrower_strips_and_records_raw_routes(self):
        for first in (0, 1):
            live = Mock()
            state = [first]
            tree = {"pane": ["toolbar", "area"], "toolbar": ["width"], "width": ["small", "large"],
                    "area": ["a", "b"], "a": ["out"], "b": ["out"]}
            roles = dict(toolbar="AXGroup", width="AXRadioGroup", small="AXRadioButton", large="AXRadioButton",
                         a="AXLayoutItem", b="AXLayoutItem", out="AXButton")
            def get(e, k):
                if k == "AXRole":
                    return roles.get(e)
                if k == "AXValue" and e in ("small", "large"):
                    return int(e == ("small", "large")[state[0]])
                return {("area", "AXParent"): "pane", ("toolbar", "AXDescription"): "Mixer",
                        ("out", "AXDescription"): "output" if state[0] else "Stereo Out"}.get((e, k))
            live.get.side_effect = get
            live.project_mixers.return_value = ["area"]
            live.pane.return_value = None
            live.ax.children.side_effect = lambda e: tree.get(e, [])
            live.ax.perform.side_effect = lambda e, action: state.__setitem__(0, ("small", "large").index(e))
            live.ax.frame.side_effect = lambda e: (0, 0, 40 + 30*state[0] if e in ("a","b") else 75, 100)
            live.front.return_value = "com.apple.logic10"
            with patch.object(fixture, "owned"), patch.object(fixture, "select_mode"), patch("time.sleep"), patch("builtins.print"):
                fixture.prepare_mixer(live)
            self.assertEqual(state[0], 0)
            self.assertIn("Stereo Out", str(live.note.call_args))
            self.assertIn("output", str(live.note.call_args_list))

    def test_clipped_bank_scrolls_only_the_owned_horizontal_bar(self):
        for owner in ("pane", "other"):
            live = Mock()
            live.project_mixers.return_value = ["area"]
            live.ax.frame.side_effect = lambda e: {"area": (0, 0, 100, 100), "last": (120, 0, 20, 80),
                                                   "bar": (0, 85, 100, 15)}[e]
            attrs = {("area", "AXParent"): "pane", ("bar", "AXParent"): owner,
                     ("bar", "AXRole"): "AXScrollBar", ("bar", "AXWindow"): "window",
                     ("bar", "AXOrientation"): "AXHorizontalOrientation", ("bar", "AXValue"): .5}
            live.get.side_effect = lambda e, k: attrs.get((e,k))
            live.front.return_value = "com.apple.logic10"
            live.ax.set.return_value = 0
            with patch.object(fixture, "owned", return_value="window"), patch.object(fixture, "_route_sample"), \
                    patch.object(fixture, "_strips", return_value=["last"]), patch("time.sleep"):
                fixture._expose_tail(live, lambda x, y: "bar")
            if owner == "pane":
                live.ax.set.assert_called_once_with("bar", "AXValue", 1.0)
            else:
                live.ax.set.assert_not_called()

    def test_clipped_bank_without_bar_uses_only_unique_mixer_scroll_to_outputs(self):
        for duplicate in (False, True):
            live = Mock()
            live.project_mixers.return_value = ["area"]
            live.front.return_value = "com.apple.logic10"
            tree = {"pane": ["area", "group"], "group": ["view"], "area": ["last"],
                    "root": ["scroll"], "scroll": ["sub"], "sub": ["outputs"] * (1 + duplicate)}
            roles = dict(group="AXGroup", last="AXLayoutItem", view="AXMenuButton", root="AXMenu",
                         scroll="AXMenuItem", sub="AXMenu", outputs="AXMenuItem")
            titles = dict(view="viewMenuBar", scroll="mixerScrollToMenuItem", outputs="mixerScrollToOutputsMenuItem")
            def get(e, k):
                return {"AXRole": roles.get(e), "AXTitle": titles.get(e), "AXWindow": "window",
                        "AXParent": "pane", "AXEnabled": True}.get(k)
            def perform(e, action):
                tree["view"] = ["root"] if e == "view" else []
            live.get.side_effect = get
            live.L.matches.side_effect = lambda text, key: text == key
            live.ax.children.side_effect = lambda e: tree.get(e, [])
            live.ax.perform.side_effect = perform
            live.ax.frame.side_effect = lambda e: (0, 0, 1903, 719) if e == "area" else (2428, 0, 73, 719)
            with patch.object(fixture, "owned", return_value="window"), patch.object(fixture, "_route_sample"), \
                    patch("time.sleep"), patch("builtins.print"):
                fixture._expose_tail(live, lambda x, y: None)
            expected = ("root", "AXCancel") if duplicate else ("outputs", "AXPress")
            self.assertEqual([c.args for c in live.ax.perform.call_args_list], [("view", "AXPress"), expected])

    def test_filter_menu_observation_cancels_without_choosing(self):
        live = Mock()
        children = {"owner": ["toolbar", "area"], "toolbar": ["button"],
                    "popup": ["audio", "aux"]}
        roles = dict(toolbar="AXGroup", button="AXMenuButton", popup="AXMenu")
        def perform(element, action):
            children["button"] = ["popup"] if action == "AXPress" else []
        live.ax.perform.side_effect = perform
        live.ax.children.side_effect = lambda e: children.get(e, [])
        live.get.side_effect = lambda e, k: roles.get(e) if k == "AXRole" else e if k == "AXTitle" and e in ("audio","aux") else None
        live.ax.f = {"AXUIElementCopyAttributeValue": lambda e, k, out: (0, "✓") if e == "audio" else (-25212, None)}
        with patch.object(fixture, "owned"), patch("time.sleep"):
            rows = fixture._filter_menu(live, "button", ["button", "toolbar", "owner", "area"])
        self.assertEqual(rows, [("audio", 0, "✓"), ("aux", -25212, None)])
        self.assertEqual([c.args for c in live.ax.perform.call_args_list], [("button", "AXPress"), ("popup", "AXCancel")])

    def test_rail_hides_mixer_for_clipped_or_unreadable_header_only(self):
        for y in (0, 80, 110, None):
            live = Mock()
            live.pane.return_value = "button"
            live.headers.return_value = ["row"]
            visible = [True]
            def toggle(op, params):
                self.assertEqual((op, params["view"]), ("navigate.toggle_view", "mixer"))
                visible[0] = params["visible"]
                return {}, False
            live.call.side_effect = toggle
            def get(e, key):
                if e == "button":
                    return visible[0]
                return {"row": "rail", "rail": "viewport", "viewport": "AXScrollArea"}[e]
            live.get.side_effect = get
            live.ax.frame.side_effect = lambda e: (0, 0, 100, 100) if e == "viewport" else (
                None if y is None else (0, y, 100, 30))
            with patch.object(fixture, "owned"), fixture.rail_access(live, 0):
                self.assertEqual(visible[0], y == 0)
            self.assertTrue(visible[0])
            self.assertEqual(live.call.call_count, 0 if y == 0 else 2)

    def test_unconfirmed_hidden_mixer_blocks_selection(self):
        live = Mock()
        live.get.return_value = 1
        live.call.return_value = ({}, False)
        with patch.object(fixture, "owned"), patch("time.monotonic", side_effect=[0, 6]), self.assertRaises(RuntimeError):
            fixture.select_track(live, "B", rail_only=True)
        live.call.assert_called_once_with("navigate.toggle_view", dict(view="mixer", visible=False))

    def test_tracks_selection_before_share_and_no_direct_fallback(self):
        live = Mock()
        live.read_tracks.return_value = ["A", "B"]
        live.read_tracks_selected.side_effect = [[0], [1], [0]]
        live.call.side_effect = [({}, False), ({"error": "stale"}, True)]
        with patch.object(fixture, "owned"), patch.object(fixture, "set_mixer") as pane:
            self.assertEqual(fixture.select_track(live, "B", rail_only=True), 1)
            pane.assert_called_once_with(live, False)
            live.call.assert_called_once_with("tracks.select", {"index": 1})
            with self.assertRaisesRegex(RuntimeError, "stale"):
                fixture.select_track(live, "B", rail_only=True)
        live.ax.set.assert_not_called()

    def test_selection_requires_exclusive_header_even_if_mixer_agrees(self):
        live = Mock()
        live.read_tracks.return_value = ["A", "B"]
        live.read_tracks_selected.return_value = [0, 1]
        live.call.return_value = ({}, False)
        with patch.object(fixture, "owned"), patch.object(fixture, "set_mixer"), \
                patch("time.monotonic", side_effect=[0, 6]), self.assertRaisesRegex(RuntimeError, "selection"):
            fixture.select_track(live, "B", rail_only=True)
        live.ax.set.assert_not_called()

    def test_setup_commands_are_unique_in_both_recorded_track_menus(self):
        for locale, title in (("en-US", "Track"), ("ko-KR", "트랙")):
            track, = [item for item in runner.census_menus(locale).kids if item.title == title]
            for commands in (fixture.SHARE, fixture.HIDE):
                items = [item.title for item in runner.everything_below(track) if item.title in commands]
                self.assertEqual(len(items), 1, (locale, commands, items))

    def test_never_opens_or_overwrites_an_existing_session(self):
        self.assertEqual(str(inspect.signature(builder.build)), "(live, folder, *, tracks=32)")
        with tempfile.TemporaryDirectory() as folder:
            live = Mock(server=None)
            for documents in ("", "1", "0"):
                if documents == "0":
                    (Path(folder) / "Session.logicx").mkdir()
                live.osa.return_value = documents
                with self.assertRaises(RuntimeError):
                    builder.build(live, folder)
            live.start.assert_not_called()
            live.send.assert_not_called()

    def test_population_reserves_two_headers_and_one_shared_track(self):
        for size in (32, 128):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as tmp:
                seed = Path(tmp) / "Standard.logicx"
                seed.mkdir()
                marker = seed / "Alternatives/000/ProjectData"
                marker.parent.mkdir(parents=True)
                marker.write_text("unchanged")
                live = Mock(server=True)
                live.osa.return_value = "0"
                live.send.return_value = {"result": {}}
                initial = [dict(name=f"Original {i}", channel=f"Audio {i}", depth=0) for i in range(1, 5)]
                live.record_reply.side_effect = [({"project": {"channels": initial}}, False), ({"result": initial}, False), ({"error": "stop here"}, True)]
                folder = Path(tmp).resolve() / "work"
                with patch.object(builder, "FIXTURE", seed), patch.object(builder, "routes_on_disk", return_value=({}, {})), self.assertRaisesRegex(RuntimeError, "stop here"):
                    builder.build(live, folder, tracks=size)
                self.assertEqual(live.send.call_count, 3)
                request = live.send.call_args.args[1]["arguments"]
                self.assertEqual(request["command"], "offline_edit")
                params = request["params"]
                self.assertEqual(Path(params["source"]), (folder / "Seed.logicx").resolve())
                self.assertEqual(Path(params["destination"]).name, "Flat.logicx")
                self.assertEqual(Path(params["destination"]).parent.parent, folder)
                created = [e["name"] for e in params["edits"] if e["field"] == "track_create"]
                self.assertEqual(len(created), size-len(initial)-3)
                self.assertEqual(len(set(created)), len(created))
                self.assertEqual(marker.read_text(), "unchanged")
                live.start.assert_not_called()

    def test_occupied_refusal_checks_the_project_even_when_the_server_refuses(self):
        import probe_967 as probe
        live = Mock()
        live.call.return_value = (dict(error="stale_snapshot", reason="allocation_bus_occupied", bus=7, write_attempted=False), True)
        before = dict(tracks=["Source", "Peer"], strips=[dict(name="Source", input=None), dict(name="Peer", input=None)],
                      selected=[0], mixer=[0])
        route = dict(kind="bus", number=7)
        occupied = dict(before, strips=[dict(name="Source", input=None, output=route), dict(name="Peer", input=None),
                                        dict(name="Return", input=route)])
        changed = dict(occupied, selected=[1])

        def check(point, ok, _actual):
            self.assertTrue(ok, point)

        replies = [dict(executable=True, plan_id="p", digest="d"),
                   dict(idempotency_key="child", confirmed_plan_hash="hash"), dict(receipt="child")]
        with patch.object(probe, "inspect", return_value=({"snapshot_id": "s"}, {})), \
                patch.object(probe, "call", side_effect=replies), patch.object(probe, "owned"), patch.object(probe, "bus_leaf"), \
                patch.object(probe, "observe", side_effect=[before, occupied, changed]), \
                self.assertRaisesRegex(AssertionError, "occupied_refusal"):
            probe.collision(live, check, dict(peer="Peer", missing_bus=7))

    def test_inspection_requires_nested_issued_reference_and_reports_failed_inverse(self):
        import probe_967 as probe
        report = dict(project_ref="wrong", project=dict(status="unobserved"),
                      ui_effects=dict(reason="association_mixer_viewport_restoration_unverified"),
                      tracks=dict(rows=[dict(is_selected=True, track_ref="t")]))
        with patch.object(probe, "call", return_value=report):
            with self.assertRaisesRegex(RuntimeError, "project.inspect_session.*unobserved.*viewport_restoration"):
                probe.inspect(Mock())
            report["project"]["project_ref"] = "issued"
            self.assertEqual(probe.inspect(Mock())[1]["project_ref"], "issued")

    def test_whole_project_plans_use_visible_routes_without_selection_walk(self):
        import probe_967 as probe
        report = dict(project=dict(project_ref="p"),
                      tracks=dict(rows=[dict(is_selected=True, track_ref="source")]))
        with patch.object(probe, "call", return_value=report) as calls:
            for scope, navigate in [("whole_project", False), ("selection", True)]:
                _, policy = probe.inspect(Mock(), scope)
                self.assertEqual(policy["targets"][0]["track_ref"], "source")
                self.assertIs(calls.call_args.args[2]["allow_ui_navigation"], navigate)

    def test_send_mode_setup_uses_passive_source_reference(self):
        import probe_967 as probe
        it = Mock(names={})
        it.read_send0_mode.side_effect = [dict(mode="pre_fader"), dict(mode="post_fader")]
        before = dict(selected=[1], mixer=[0], strips=[dict(name="Source", sends=[])])
        after = dict(strips=[dict(sends=[[dict(kind="bus", number=1), False]])])
        row = dict(name="Source", mixer_strip_ref="mix", send_slots=[dict(state="occupied", ordinal=0)])
        preview = dict(confirmed_plan_hash="hash", idempotency_key="key")
        with patch.object(probe, "observe", side_effect=[before, after]), \
                patch.object(probe, "call", return_value=preview), \
                patch.object(probe, "inspect", return_value=(dict(strips=dict(rows=[row])), {})) as read:
            self.assertEqual(probe.seed_wrong_send(it, dict(buses=[1, 2])), 2)
        read.assert_called_once_with(it, "whole_project")

    def test_the_probe_waits_as_long_as_the_server_allows_a_saga(self):
        import probe_967 as probe
        source = (Path(__file__).parents[2] / "Sources/LogicProMCP/Server/OperationRegistry.swift").read_text()
        self.assertIn(f"case .saga: {probe.SAGA_SECONDS}\n", source)
        live = Mock()
        live.send.return_value = {"result": {}}
        live.record_reply.return_value = ({}, False)
        with patch.object(probe, "owned"):
            for operation, enough in (("project.apply_session_repair", True), ("project.inspect_session", False)):
                probe.call(live, operation, {})
                self.assertEqual(live.send.call_args.kwargs["limit"] > probe.SAGA_SECONDS, enough)

    def focus_live(self, lands=True, group_role="AXGroup"):
        live = Mock()
        live.L.LOGIC_BUNDLE = live.front.return_value = "logic"
        live.content_area.return_value = "content"
        parents = dict(content="scroll", scroll="split", split="tracks", tracks=None, field="header")
        roles = dict(scroll="AXScrollArea", split="AXSplitGroup", tracks=group_role, field="AXTextField", header="AXLayoutItem")
        focus = ["field"]
        live.ax.set.side_effect = lambda e, k, v: focus.__setitem__(0, e) if lands else None
        app = dict(AXMainWindow="window")
        live.app.return_value = "app"
        live.get.side_effect = lambda e, k: (focus[0] if k == "AXFocusedUIElement" else app.get(k)) if e == "app" else (
            parents.get(e) if k == "AXParent" else roles.get(e) if k == "AXRole" else None)
        return live

    def test_flat_focus_goes_to_the_tracks_group_not_to_a_header_field(self):
        import probe_971 as probe
        live, before = self.focus_live(), dict(selected=[1])
        with patch.object(probe, "owned", return_value="window"), patch.object(probe, "observe", return_value=before):
            probe.focus_tracks_area(live, before)
        live.ax.set.assert_called_once_with("tracks", "AXFocused", True)
        self.assertTrue(live.note.call_args.kwargs["tracks_focus"]["landed"])

    def test_flat_focus_that_stays_in_a_text_field_is_refused_and_recorded(self):
        import probe_971 as probe
        live, before = self.focus_live(lands=False), dict(selected=[1])

        def once(predicate, what):
            if not predicate():
                raise RuntimeError(what)

        with patch.object(probe, "owned", return_value="window"), patch.object(probe, "observe", return_value=before), \
                patch.object(probe, "wait_for", side_effect=once), self.assertRaisesRegex(RuntimeError, "Tracks area focus"):
            probe.focus_tracks_area(live, before)
        self.assertIn("AXTextField", live.note.call_args.kwargs["tracks_focus"]["focus"])
        with patch.object(probe, "owned", return_value="window"), self.assertRaisesRegex(RuntimeError, "Tracks group missing"):
            probe.focus_tracks_area(self.focus_live(group_role="AXSplitGroup"), before)

    def test_flat_focus_refuses_when_the_selection_moved(self):
        import probe_971 as probe
        with patch.object(probe, "owned", return_value="window"), \
                patch.object(probe, "observe", return_value=dict(selected=[2])), \
                self.assertRaisesRegex(RuntimeError, "changed selection"):
            probe.focus_tracks_area(self.focus_live(), dict(selected=[1]))

    def test_flat_focus_preparation_replans_once_with_fresh_snapshot(self):
        import probe_971 as probe
        live = Mock()
        names = ["B", "A"]
        live.read_tracks.return_value = names
        live.ax.walk.return_value = [("hide", 0)]
        live.get.side_effect = lambda e, k: {"AXRole": "AXCheckBox", "AXValue": 1, "AXDescription": "Hide"}[k]
        report = dict(snapshot_id="old", project=dict(project_ref="project"),
                      tracks=dict(rows=[dict(name=n, track_ref=n) for n in names]))
        blocked = dict(executable=False, reasons=["mixer_focus_would_be_retired"])
        with patch.object(probe, "owned"), patch.object(probe, "rail_access"), \
                patch.object(probe, "observe", return_value=dict(tracks=names)), \
                patch.object(probe, "focus_tracks_area") as focus, \
                patch.object(probe, "call", side_effect=[report, blocked, dict(report, snapshot_id="fresh"), blocked]) as calls, \
                self.assertRaisesRegex(RuntimeError, "mixer_focus_would_be_retired"):
            probe.presentation(live, Mock(), dict(flat_names=names))
        focus.assert_called_once()
        self.assertEqual(calls.call_args.args[2]["snapshot_id"], "fresh")

    def plan_after_a_sort(self, replies):
        import probe_971 as probe
        live = Mock(copy="/private/Flat.logicx")
        names = ["B", "A"]
        live.read_tracks.return_value = names
        live.ax.walk.return_value = [("hide", 0)]
        live.get.side_effect = lambda e, k: {"AXRole": "AXCheckBox", "AXValue": 1, "AXDescription": "Hide"}[k]
        full = dict(snapshot_id="saved", project=dict(project_ref="project"),
                    tracks=dict(rows=[dict(name=n, track_ref=n) for n in names]))
        unsaved = dict(full, snapshot_id="unsaved", tracks=dict(full["tracks"], next_step="Save the project."))
        with patch.object(probe, "owned"), patch.object(probe, "rail_access"), \
                patch.object(probe, "observe", return_value=dict(tracks=names)), \
                patch.object(probe, "call", side_effect=[dict(full=full, unsaved=unsaved).get(r, r) if isinstance(r, str)
                                                         else r for r in replies]) as calls, \
                self.assertRaises(RuntimeError) as raised:
            probe.presentation(live, Mock(), dict(flat_names=names))
        return [c.args[1:] for c in calls.call_args_list], str(raised.exception)

    def test_an_unsaved_order_is_saved_once_as_the_server_asks(self):
        stop = RuntimeError("at preview")
        saved = dict(verified=True, unsaved_changes=False)
        calls, _ = self.plan_after_a_sort(["unsaved", saved, "full", stop])
        self.assertEqual([c[0] for c in calls], ["project.inspect_session", "project.save",
                                                 "project.inspect_session", "project.plan_session_repair"])
        self.assertEqual(calls[1][1], dict(path="/private/Flat.logicx"))
        self.assertEqual(calls[3][1]["snapshot_id"], "saved")
        calls, _ = self.plan_after_a_sort(["full", stop])
        self.assertNotIn("project.save", [c[0] for c in calls])
        calls, error = self.plan_after_a_sort(["unsaved", dict(verified=True, unsaved_changes=True)])
        self.assertIn("not saved", error)
        self.assertEqual(len(calls), 2)

    def test_sort_requests_visibility_without_setting_rail_focus(self):
        import probe_971 as probe
        live = Mock()
        names = ["B", "A"]
        live.read_tracks.return_value = names
        live.ax.walk.return_value = [("hide", 0)]
        live.get.side_effect = lambda e, k: {"AXRole": "AXCheckBox", "AXValue": 1, "AXDescription": "Hide"}[k]
        report = dict(snapshot_id="snapshot", project=dict(project_ref="project"),
                      tracks=dict(rows=[dict(name=n, track_ref=n) for n in names]))
        with patch.object(probe, "owned"), patch.object(probe, "rail_access"), \
                patch.object(probe, "observe", return_value=dict(tracks=names)), \
                patch.object(probe, "call", side_effect=[report, RuntimeError("at preview")]) as calls, \
                self.assertRaisesRegex(RuntimeError, "at preview"):
            probe.presentation(live, Mock(), dict(flat_names=names))
        self.assertFalse(calls.call_args.args[2]["policy"]["presentation"]["mixer_visible"])
        live.ax.perform.assert_not_called()
        live.ax.set.assert_not_called()

    def test_wrong_route_replay_detects_a_changed_peer(self):
        import probe_971 as probe
        live = Mock()
        live.read_tracks.return_value = ["Source", "Peer"]
        goal = dict(track="Source", actual=dict(kind="bus", number=2), expected=dict(kind="stereo_output"))
        before = dict(selected=[0], mixer=[0], strips=[dict(name="Source", output=goal["actual"]), dict(name="Peer")])
        after = dict(before, strips=[dict(name="Source", output=goal["expected"]), dict(name="Peer")])
        changed = dict(after, strips=[after["strips"][0], dict(name="Edited")])

        def check(point, ok, _actual):
            self.assertTrue(ok, point)

        with patch.object(probe, "inspect", return_value=({"snapshot_id": "s"}, {})) as inspection, \
                patch.object(probe, "call", return_value=dict(executable=True, plan_id="p", digest="d")), \
                patch.object(probe, "select_track", return_value=0), patch.object(probe, "replay"), \
                patch.object(probe, "observe", side_effect=[before, after, changed]), \
                self.assertRaisesRegex(AssertionError, "route_replay"):
            probe.wrong_route(live, check, dict(wrong_route=goal))
        inspection.assert_called_once_with(live, "whole_project")
        live.ax.set.assert_not_called()
        live.ax.perform.assert_not_called()

    def test_replay_needs_the_retained_disposition_and_no_host_edits(self):
        from probe_967 import verify_duplicate
        outcome = dict(idempotency_key="k", plan_id="p", digest="d", duplicate=False,
                       final_disposition="cancelled", aux_compensation={"aux_removed": True})
        duplicate = dict(outcome, duplicate=True)
        verify_duplicate(outcome, duplicate, True, "cancelled", [], False)
        for change in (dict(duplicate=False), dict(idempotency_key="other"), dict(plan_id="expired"),
                       dict(final_disposition="stale"), dict(aux_compensation=None)):
            with self.assertRaises(RuntimeError):
                verify_duplicate(outcome, dict(duplicate, **change), True, "cancelled", [], False)
        for events, undo in ((["AXMenuItemSelected"], False), ([], True)):
            with self.assertRaises(RuntimeError):
                verify_duplicate(outcome, duplicate, True, "cancelled", events, undo)

    def test_one_plan_must_change_name_send_and_create_return(self):
        import probe_967 as probe
        source = dict(name="Source", input=None, output=dict(kind="stereo_output"),
                      sends=[[dict(kind="bus", number=1), False]])
        state = dict(tracks=["Source"], selected=[0], mixer=[0], strips=[source])
        row = dict(name="Source", send_slots=[dict(state="occupied", ordinal=2)])
        report = dict(snapshot_id="s", strips=dict(rows=[row]))
        live = Mock(names={})
        live.read_send0_mode.return_value = {"mode": "post_fader"}
        wrong = dict(state, tracks=["Group Source"], strips=[dict(source, name="Group Source")])

        def check(point, ok, _actual):
            self.assertTrue(ok, point)

        with patch.object(probe, "seed_wrong_send", return_value=2), \
                patch.object(probe, "bus_leaf", return_value=("Bus 7", False)), \
                patch.object(probe, "inspect", return_value=(report, {})), \
                patch.object(probe, "observe", side_effect=[state, state, wrong]), \
                patch.object(probe, "call", return_value=dict(executable=True, plan_id="p", digest="d")) as call, \
                self.assertRaisesRegex(AssertionError, "combined_send_name"):
            probe.lifecycle(live, check, dict(missing_bus=7), with_name=True)
        request = call.call_args_list[0].args[2]
        self.assertEqual(request["names"], [dict(target="source", name="Group Source")])
        self.assertEqual(request["policy"]["sends"], [dict(target="source", observed_ordinal=2, bus=2)])
        self.assertEqual(request["policy"]["receivers"], [dict(bus=7, aux="new")])
        self.assertTrue(request["allow_replace_send"] and request["allow_create_aux"])

    def test_invalid_last_step_must_reach_plan_and_apply(self):
        import probe_971 as probe
        state = dict(tracks=["Source"], selected=[0], mixer=[0], strips=[dict(name="Source")])
        report = dict(snapshot_id="s", tracks=dict(rows=[dict(track_ref="trk_s")]))
        blocked = dict(executable=False, plan_id="p", digest="d", steps=[dict(kind="name"), dict(kind="track_sort")],
                       reasons=["sort_preservation_adapter_unavailable"])
        live = Mock()
        live.call.return_value = ({"write_attempted": True}, True)

        def check(point, ok, _actual):
            self.assertTrue(ok, point)

        with patch.object(probe, "inspect", return_value=(report, {})), patch.object(probe, "owned"), \
                patch.object(probe, "observe", return_value=state), patch.object(probe, "call", return_value=blocked) as plan, \
                self.assertRaisesRegex(AssertionError, "invalid_final_action"):
            probe.repair(live, check, {})
        self.assertEqual(plan.call_args.args[2]["policy"]["presentation"]["sort"]["expected_order"], ["trk_s"])
        self.assertEqual(live.call.call_args.args[0], "project.apply_session_repair")


if __name__ == "__main__":
    unittest.main()
