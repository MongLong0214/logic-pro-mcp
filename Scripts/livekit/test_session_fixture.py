"""Offline checks against the saved Logic menu observations. No application or server."""
import inspect
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import recipe_runner as runner
import session_fixture as fixture


class SessionFixtureTests(unittest.TestCase):
    def test_share_waits_for_exact_header_without_repeating_command(self):
        live = Mock()
        live.read_tracks.side_effect = [["Shared"], ["Shared", "Shared"]]
        before = [dict(name="Shared")]
        live.strips.return_value = before
        with patch("builtins.print"):
            full = fixture._verify_share(live, before, ["Shared", "Shared"], 0)
        self.assertEqual(full, ["Shared", "Shared"])
        live.ax.perform.assert_not_called()

    def test_share_compares_clipped_strip_in_view_and_after_return(self):
        for changed in (False, True):
            live = Mock()
            headers = ["Session 005", "Session 005"]
            live.read_tracks.return_value = headers
            before = [dict(name="Seed", output={"kind": "stereo_output"})]
            clipped = [dict(name="Seed", output=None)]
            live.strips.side_effect = [clipped, before]
            live.project_mixers.return_value = ["area"]
            clipped_rect = (-523, 0, 73, 750)
            live.ax.frame.side_effect = [(0, 0, 1903, 750), clipped_rect, clipped_rect, (0, 0, 73, 750), clipped_rect]
            live.strip.return_value = dict(name="Seed", output={"kind": "bus", "number": 7}) if changed else before[0]
            with patch.object(fixture, "owned", return_value="window"), patch.object(fixture, "_strips", return_value=["row"]), \
                    patch.object(fixture, "_scroll_outputs", return_value=True) as scroll, \
                    patch.object(fixture, "_route_sample"), patch("builtins.print"):
                if changed:
                    with self.assertRaisesRegex(RuntimeError, "strip"):
                        fixture._verify_share(live, before, headers, 0)
                else:
                    self.assertEqual(fixture._verify_share(live, before, headers, 0), headers)
                self.assertEqual(scroll.call_count, 2)
                self.assertIn("Seed", str(live.note.call_args_list))

    def test_share_exposes_both_edges_and_rechecks_stack_automation(self):
        for mode in ("read", "touch", None):
            live = Mock()
            headers = ["Session 005", "Session 005"]
            live.read_tracks.return_value = headers
            before = [dict(name=str(i), automation="read") for i in range(37)]
            before[-1]["name"] = "Session Inner"
            after = [dict(name=r["name"]) if i < 9 or i == 36 else r for i, r in enumerate(before)]
            live.strips.side_effect = [after, before]
            live.project_mixers.return_value = ["area"]
            visits = []

            def scroll(*args, bank="outputs", **kwargs):
                visits.append(bank)
                return True

            def frame(row):
                if row == "area":
                    return (0, 313, 1903, 750)
                x = {"audio": 0, "master": -798, "outputs": -723}[visits[-1] if visits else "outputs"]
                return (x + row * 73, 313, 73, 750)

            live.ax.frame.side_effect = frame
            live.strip.side_effect = lambda i: before[i] if i != 36 else dict(before[i], automation=mode)
            with patch.object(fixture, "owned", return_value="window"), patch.object(fixture, "_strips", return_value=list(range(37))), \
                    patch.object(fixture, "_scroll_outputs", side_effect=scroll), patch.object(fixture, "_route_sample"), \
                    patch("builtins.print"):
                if mode == "read":
                    self.assertEqual(fixture._verify_share(live, before, headers, 0), headers)
                else:
                    with self.assertRaisesRegex(RuntimeError, "strip 36"):
                        fixture._verify_share(live, before, headers, 0)
            self.assertEqual(visits, ["audio", "master", "outputs"])

    def test_share_reports_only_missing_offscreen_stack_automation(self):
        for fault in ("unread", "mode", "volume", "restored_mode", "target"):
            with self.subTest(fault=fault):
                live = Mock()
                headers = ["Session 005", "Session 005", "Session Inner"]
                live.read_tracks.return_value = headers
                before = [dict(name=str(i), volume="0.0 dB", automation="read") for i in range(37)]
                before[-1]["name"] = headers[0] if fault == "target" else headers[-1]
                missing = dict(before[-1])
                del missing["automation"]
                clipped = before[:-1] + [missing]
                restored = dict(missing, automation="touch") if fault == "restored_mode" else missing
                live.strips.side_effect = [clipped, before[:-1] + [restored]]
                live.project_mixers.return_value = ["area"]
                live.strip.return_value = (dict(missing, automation="touch") if fault == "mode" else
                                           dict(missing, volume="-6.0 dB") if fault == "volume" else missing)
                def frame(row):
                    if row == "area":
                        return (0, 313, 1903, 750)
                    return (-669 + row * 73, 313, 73, 750)
                live.ax.frame.side_effect = frame
                with patch.object(fixture, "owned", return_value="window"), \
                        patch.object(fixture, "_strips", return_value=list(range(37))), \
                        patch.object(fixture, "_scroll_outputs", return_value=True), \
                        patch.object(fixture, "_route_sample"), patch("builtins.print"):
                    if fault == "unread":
                        self.assertEqual(fixture._verify_share(live, before, headers, 0), headers)
                        self.assertIn("shared_unread", str(live.note.call_args_list))
                    else:
                        with self.assertRaises(RuntimeError):
                            fixture._verify_share(live, before, headers, 0)

    def test_share_rejects_changed_drawn_strip_or_wrong_header(self):
        for headers in (["Shared", "Other"], ["Shared", "Shared"]):
            live = Mock()
            live.read_tracks.return_value = headers
            live.strips.return_value = [dict(name="Peer", volume="-6")]
            live.project_mixers.return_value = ["area"]
            live.ax.frame.return_value = (0, 0, 73, 750)
            with patch.object(fixture, "owned"), patch.object(fixture, "_strips", return_value=["row"]), \
                    patch.object(fixture, "_scroll_outputs") as scroll, patch.object(fixture, "_route_sample"), \
                    patch("builtins.print"), self.assertRaises(RuntimeError):
                fixture._verify_share(live, [dict(name="Peer", volume="0")], ["Shared", "Shared"], 0)
            scroll.assert_not_called()

    def test_unverified_return_reports_actual_receiver_and_source_without_replaying(self):
        live = Mock()
        live.strips.return_value = [
            dict(name="Session 003", sends=[({"kind": "bus", "number": 1}, False)]),
            dict(name="Aux 1", input={"kind": "bus", "number": 1})]
        reply = dict(success=True, verified=False, state="B", landing_failure="source_or_peer_mismatch")
        with patch("builtins.print"), self.assertRaisesRegex(RuntimeError, "source_or_peer_mismatch"):
            fixture._return_bus(live, reply, "Session Room", "Session 003")
        self.assertIn("Aux 1", str(live.note.call_args))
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

    def test_flat_selection_recovers_wrong_bank_only_after_tracks_read(self):
        live = Mock()
        names = [f"Session {i:03}" for i in range(29)]
        live.read_tracks.return_value = names
        live.front.return_value = "com.apple.logic10"
        live.read_tracks_selected.side_effect = [[1], [24], [3]]
        live.call.return_value = (dict(error="bank_walk_unverified"), True)
        live.ax.set.return_value = 0
        live.get.side_effect = lambda e, k: ["strip3"] if k == "AXSelectedChildren" else None
        with tempfile.TemporaryDirectory() as tmp, patch.object(fixture, "owned"), \
                patch.object(fixture, "diagnose"), patch.object(fixture, "select_mode") as mode, \
                patch.object(fixture, "_target", return_value=("area", "strip3")), patch("time.sleep"):
            live.out = Path(tmp)
            (live.out / "server.stderr").touch()
            self.assertEqual(fixture.select_track(live, names[3], flat=True), 3)
            self.assertEqual([c.args[1] for c in mode.call_args_list],
                             ["mixerPresentationTracks", "mixerPresentationAll"])
            live.call.assert_called_once_with("tracks.select", dict(index=3))
            live.ax.set.assert_called_once_with("area", "AXSelectedChildren", ["strip3"])

    def test_selection_requires_exclusive_header_even_if_mixer_agrees(self):
        live = Mock()
        live.read_tracks.return_value = ["A", "B"]
        live.front.return_value = "com.apple.logic10"
        live.read_tracks_selected.return_value = [0, 1]
        live.get.side_effect = lambda e, k: ["strip"] if k == "AXSelectedChildren" else None
        live.ax.set.return_value = 0
        with patch.object(fixture, "owned"), patch.object(fixture, "diagnose"), \
                patch.object(fixture, "_target", return_value=("area", "strip")), patch("time.sleep"), \
                self.assertRaisesRegex(RuntimeError, "could not isolate"):
            fixture.select_track(live, "B")
        live.call.assert_not_called()

    def test_setup_commands_are_unique_in_both_recorded_track_menus(self):
        for locale, title in (("en-US", "Track"), ("ko-KR", "트랙")):
            track, = [item for item in runner.census_menus(locale).kids if item.title == title]
            for commands in (fixture.SHARE, fixture.HIDE):
                items = [item.title for item in runner.everything_below(track) if item.title in commands]
                self.assertEqual(len(items), 1, (locale, commands, items))

    def test_never_opens_or_overwrites_an_existing_session(self):
        self.assertEqual(str(inspect.signature(fixture.make)), "(live, folder, *, tracks=32)")
        with tempfile.TemporaryDirectory() as folder:
            live = Mock(server=None)
            for documents in ("", "1", "0"):
                if documents == "0":
                    (Path(folder) / "Session.logicx").mkdir()
                live.osa.return_value = documents
                with self.assertRaises(RuntimeError):
                    fixture.make(live, folder)
            live.start.assert_not_called()
            live.send.assert_not_called()

    def test_population_reserves_two_headers_and_one_shared_track(self):
        for size in (32, 128):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as tmp:
                seed = Path(tmp) / "Standard.logicx"
                seed.mkdir()
                marker = seed / "fixture"
                marker.write_text("unchanged")
                live = Mock(server=True)
                live.osa.return_value = "0"
                live.send.return_value = {"result": {}}
                initial = [dict(name=f"Original {i}", channel=f"Audio {i}", depth=0) for i in range(1, 5)]
                live.record_reply.side_effect = [({"result": initial}, False), ({"error": "stop here"}, True)]
                folder = Path(tmp).resolve() / "work"
                with patch.object(fixture, "FIXTURE", seed), self.assertRaisesRegex(RuntimeError, "stop here"):
                    fixture.make(live, folder, tracks=size)
                self.assertEqual(live.send.call_count, 2)
                request = live.send.call_args.args[1]["arguments"]
                self.assertEqual(request["command"], "offline_edit")
                params = request["params"]
                self.assertEqual(Path(params["source"]), folder / "Seed.logicx")
                self.assertEqual(Path(params["destination"]), folder / "Flat.logicx")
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

        with patch.object(probe, "inspect", return_value=({"snapshot_id": "s"}, {})), \
                patch.object(probe, "call", return_value=dict(executable=True, plan_id="p", digest="d")), \
                patch.object(probe, "select_track", return_value=0), patch.object(probe, "replay"), \
                patch.object(probe, "observe", side_effect=[before, after, changed]), \
                self.assertRaisesRegex(AssertionError, "route_replay"):
            probe.wrong_route(live, check, dict(wrong_route=goal))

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
