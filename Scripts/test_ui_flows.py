import json
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent
if not __package__:
    # Direct execution puts Scripts/ on sys.path, but package imports need its parent.
    sys.path.insert(0, str(SCRIPTS.parent))

from Scripts import ui_flows
from Scripts.livekit import probe_1921 as probe


class UiFlowsTests(unittest.TestCase):
    def test_patch_deltas_are_exact_and_version_scoped(self):
        icon = "globalMenuItemCall:Track/Assign Track Icon…:1"
        keys = [["Localizable.strings", key] for key in ("Assign Track Icon…", "Assign Track Icon…#DMD")]
        changes = {icon: dict(expected=keys, observed=keys[1:]),
                   "pluginWindowControlsViewMenuItem": dict(expected={"zh-TW": ["控制"]}, observed={"zh-TW": ["控制項目"]})}
        self.assertEqual(probe.unexpected_changes(probe.PATCH_HOST, changes), {})
        self.assertEqual(probe.unexpected_changes(ui_flows.LOGIC, changes), changes)
        changes[icon]["observed"] = []
        self.assertIn(icon, probe.unexpected_changes(probe.PATCH_HOST, changes))

    def test_version_command_is_scoped_to_its_parent(self):
        from unittest.mock import patch
        labels = dict({name: name for name in probe.LEGACY}, **{"Legacy Algorithms": "Legacy", "Version 5": "V5"})
        with patch.object(ui_flows, "_strings", return_value=labels):
            expected = probe.predict(ui_flows.registry()["commands"], "en-US", probe.PATCH_HOST)
        self.assertEqual(expected[183][1][-1], "Legacy")
        self.assertEqual(expected[183][2], "V5")
        probe.check_commands(expected, expected)
        with self.assertRaises(RuntimeError):
            probe.check_commands(expected, expected[:183] + [(*expected[183][:2], "V6")] + expected[184:])

    def test_osc_trial_starts_a_connected_surface_under_restriction(self):
        import os
        from unittest.mock import Mock, patch
        it = Mock(server=None)
        surface = Mock()
        def check(host):
            self.assertIs(host, it)
            self.assertEqual(os.environ["LOGIC_MCP_OSC_SURFACE"], "1")
            self.assertEqual(os.environ["LOGIC_MCP_DEBUG_ONLY_CHANNEL"], "OSC")
        surface.start_surface.side_effect = check
        with patch.dict(sys.modules, probe_299=surface), patch.object(ui_flows, "swift_tables", return_value=({},)):
            probe.restrict_channel(it, "OSC")
        surface.start_surface.assert_called_once_with(it)

    def test_generated_citation_requires_its_value(self):
        import subprocess
        from tempfile import TemporaryDirectory
        data = ui_flows.generate()
        citation = data["controls"]["track_mute"]["keys"][0]
        with TemporaryDirectory() as tmp:
            flow = Path(tmp) / "flow.json"
            def check():
                flow.write_text(ui_flows.compact({"controls": {"track_mute": {"keys": [citation]}}}))
                return subprocess.run([sys.executable, str(SCRIPTS / "check-canon-citations.py"),
                                       "--text", str(flow)], capture_output=True, text=True)
            valid = check()
            self.assertEqual(valid.returncode, 0, valid.stdout + valid.stderr)
            citation.pop("value")
            invalid = check()
            self.assertNotEqual(invalid.returncode, 0)
            self.assertIn("resolves to", invalid.stdout + invalid.stderr)
            with self.assertRaises(ValueError):
                ui_flows.validate(data)

    def test_multiline_citations_round_trip_and_reject_changed_text(self):
        from Scripts import logic_canon
        data = ui_flows.load()
        row = data["controls"]["systemOverloadAlertText"]
        for uri, citation in zip(ui_flows.resource_keys(row), row["keys"]):
            self.assertIn("\n", citation["value"])
            logic_canon.check_citation(uri, citation["value"])
        row["keys"][0]["value"] = row["keys"][0]["value"].splitlines()[0]
        with self.assertRaises(ValueError):
            ui_flows.validate(data)

    def test_patch_build_records_running_host_and_retries_old_success(self):
        from tempfile import TemporaryDirectory
        from unittest.mock import Mock, patch
        host = dict(ui_flows.LOGIC, version=ui_flows.LOGIC["version"] + ".1",
                    build=ui_flows.LOGIC["build"] + ".111.1")
        it = Mock()
        it.record.closed = False
        rows = ui_flows.flows("en-US")
        hits = dict.fromkeys(set(rows) | set(ui_flows.registry()["controls"]), [])
        old = dict(locale="en-US", logic=ui_flows.LOGIC, controls=hits,
                   outcomes={"cycle": {"AXPress": True}}, evidence=[])
        results = {}
        def report(point, ok, detail):
            results[point] = ok
        with TemporaryDirectory() as tmp, patch.object(probe, "owned"), \
                patch.object(probe, "layout", return_value={}), patch.object(probe, "widths", return_value={}) as resize, \
                patch.object(probe, "crawl", return_value=([], hits)), patch.object(probe, "reversible") as write:
            it.out = Path(tmp)
            probe.inspect_fixture(it, old, report, float("inf"), (1, 1), "en-US", host)
            probe.finish(it, results, report)
            self.assertTrue(results["host"])
            resize.assert_called_once()
            self.assertTrue(any(call.args[2:4] == ("cycle", "AXPress") and call.args[1]["logic"] == host
                                for call in write.call_args_list))
            self.assertEqual(json.loads((it.out / "atlas.json").read_text())["logic"], host)
            self.assertEqual(ui_flows.load(it.out / "ui-flows.json")["evidence_host"], host)

    def test_offline_resource_replay_refuses_changed_labels_or_build(self):
        snapshot = ui_flows.load()
        ui_flows.replay_resources(snapshot)
        snapshot["commands"][0]["keys"] = []
        with self.assertRaises(ValueError):
            ui_flows.replay_resources(snapshot)
        with self.assertRaises(ValueError):
            ui_flows.replay_resources(dict(ui_flows.registry(), logic={"measured_host": "unqualified"}))

    def test_resource_comparison_preserves_baseline_and_detects_alias_loss(self):
        rows = {"commands": [dict(id="menu", keys=[["table", "a"], ["table", "b"]],
                                  labels={"en": "Name", "ko": "이름"})],
                "controls": {"button": {"labels": {"en": ["Name"], "ko": ["이름"]}}},
                "resources": {"locales": ["en", "ko"]}}
        delta = ui_flows.resource_changes(rows, {"button": {"en": ["Name"], "ko": ["변경"]}},
                                          {("Name", "이름"): [["table", "a"]]})
        self.assertEqual(set(delta), {"menu", "button"})
        self.assertEqual(rows["controls"]["button"]["labels"]["ko"], ["이름"])

    def test_unregistered_build_collects_census_without_resize_or_writes(self):
        from tempfile import TemporaryDirectory
        from unittest.mock import Mock, patch
        host = dict(ui_flows.LOGIC, build="other")
        it = Mock()
        it.record.closed = False
        it.window_evidence.return_value = {"title": "Atlas", "selected": [2]}
        rows = ui_flows.flows("en-US")
        hits = dict.fromkeys(set(rows) | set(ui_flows.registry()["controls"]), [])
        old = dict(locale="en-US", logic=ui_flows.LOGIC, controls=hits,
                   outcomes={"cycle": {"AXPress": True}}, evidence=[])
        with TemporaryDirectory() as tmp, patch.object(probe, "owned"), \
                patch.object(probe, "layout", return_value={}), patch.object(probe, "widths") as resize, \
                patch.object(probe, "crawl", return_value=([], hits)) as crawl, \
                patch.object(probe, "reversible") as write:
            it.out = Path(tmp)
            results = {"cleanup": True}
            def report(point, ok, detail):
                results[point] = ok
            probe.inspect_fixture(it, old, report, 0, (1, 1), "en-US", host)
            probe.finish(it, results, report)
            self.assertFalse(results["host"])
            crawl.assert_called_once()
            resize.assert_not_called()
            write.assert_not_called()
            self.assertFalse((it.out / "ui-flows.json").exists())
            snapshot = json.loads((it.out / "atlas.json").read_text())
            self.assertEqual(snapshot["logic"], host)
            self.assertFalse(snapshot["outcomes"]["cycle"]["AXPress"])
            self.assertFalse(snapshot["evidence"])

    def test_diagnostic_points_to_failing_guard_caller(self):
        try:
            probe.require(False, "refused")
        except RuntimeError as exc:
            self.assertRegex(probe.diagnostic(None, exc), r"test_ui_flows.py:\d+")

    def test_partial_census_reuses_only_unchanged_successes(self):
        prior = dict(locale="en-US", controls={"a": [], "b": [], "c": []},
                     readOutcomes={"a": True, "b": False, "c": True})
        now = dict(locale="en-US", controls={"a": [], "b": [], "c": [1], "d": []})
        self.assertEqual(probe.retained_readings(prior, now), {"a": True})
        self.assertEqual(probe.retained_readings(None, now), {})

    def test_settings_and_region_template_are_resource_rows(self):
        controls = ui_flows.registry()["controls"]
        self.assertEqual(controls["settings.27.label"]["labels"]["es-ES"], ["Gestión del proyecto"])
        self.assertEqual(controls["settings.FAh-CO-ZL6.title"]["labels"]["ja-JP"], ["現在のプロジェクトを開いたままにする"])
        self.assertEqual(controls["region.muted"]["labels"]["ko-KR"], ["%@, 음소거"])

    def test_mixer_setup_requires_independent_header_selection(self):
        from unittest.mock import Mock, patch
        it = Mock()
        it.read_tracks.return_value = ["Bass", "Drums"]
        it.read_tracks_selected.return_value = [1]
        it.settle.return_value = [1]
        with patch.object(probe, "owned"):
            with self.assertRaisesRegex(RuntimeError, "first strip"):
                probe.select_first_track(it)
            it.call.assert_called_once_with("tracks.select", {"index": 0})
            it.settle.return_value = [0]
            probe.select_first_track(it)

    def test_every_ax_action_has_an_owner_role_and_area(self):
        for key, entry in ui_flows.registry()["actions"].items():
            if "Accessibility" in entry["routes"] or "AXPress" in entry["routes"]:
                self.assertTrue(entry["roles"] and entry["owner"] and entry["area"], key)

    def test_plugin_keys_are_scoped_and_faders_are_observed(self):
        controls = ui_flows.registry()["controls"]
        self.assertEqual(controls["limiter_gain"]["keys"], [["MADSP", "Limiter", "1"]])
        self.assertEqual(controls["gain_gain"]["keys"], [["MADSP", "Gain", "5"]])
        self.assertEqual(controls["chromaverb_room_type"]["keys"], [["MADSP", "ChromaVerb", "3"]])
        self.assertEqual(controls["channel_eq_gain"]["keys"], [])
        self.assertEqual(controls["mixer_fader"]["labels"]["de-DE"], ["Lautstärkeregler"])
        self.assertEqual(controls["mixer_fader"]["source"], "census")

    def test_read_only_projection_uses_locale_tables_without_english_fallback(self):
        atlas, rows = probe.census_selectors("de-DE")
        self.assertIn("Stumm", atlas["trackMuteButton"]["labels"])
        self.assertNotIn("Mute", atlas["trackMuteButton"]["labels"])
        self.assertEqual(rows["settings_general"]["find"]["menu"][-1], "Allgemein …")
        self.assertEqual(set(rows), set(ui_flows.flows("en-US")))

    def test_fold_changes_are_local_to_affected_controls(self):
        labels = {"controlBar/playButton": ["controlBar/playButton"], "track_mute": ["track_mute"]}
        forms = {"window/0": dict(wide=[("AXButton", "controlBar/playButton", 0)], narrow=[])}
        self.assertEqual(probe.related_folds(forms, labels["track_mute"]), [])
        self.assertEqual(probe.related_folds(forms, labels["controlBar/playButton"]), ["window/0"])

    def test_dispatcher_requires_every_stable_occurrence_in_order(self):
        for locale in ui_flows.registry()["resources"]["locales"]:
            expected = probe.predict(ui_flows.registry()["commands"], locale)
            self.assertEqual(len(expected), 430)
            probe.check_commands(expected, expected)
            with self.assertRaises(RuntimeError):
                probe.check_commands(expected, expected[1:])
            with self.assertRaises(RuntimeError):
                probe.check_commands(expected, expected[:134] + expected[135:])

    def test_grouped_chord_position_is_not_just_a_count(self):
        recipe = dict(read="chords", params=dict(root="D", quality="major", bar=3, beat=3))
        before = [[3, 1, "c major"]]
        for beat in [2, 3]:
            after = before + [[3, beat, "d major"]]
            self.assertEqual(probe.recipe_verified(recipe, {"delta": 1}, before, after), beat == 3)

    def test_shared_controls_do_not_hide_missing_action_entries(self):
        data = ui_flows.load()
        del data["actions"]["edit.cut"]
        with self.assertRaises(ValueError):
            ui_flows.validate(data)

    def test_dispatcher_census_is_keyed_and_keeps_occurrences(self):
        data = ui_flows.registry()
        commands = data["commands"]
        self.assertGreaterEqual(len(commands), 391)
        self.assertEqual(len({c["id"] for c in commands}), len(commands))
        for command in commands:
            self.assertEqual(len(command["labels"]), 10)
            self.assertTrue(command["keys"])
            self.assertTrue(command["ancestry"])
        self.assertEqual(data["resources"]["keyCount"], 10146)
        self.assertIn("Mute", data["controls"]["trackMuteButton"]["labels"]["en-US"])
        self.assertIn("음소거", data["controls"]["trackMuteButton"]["labels"]["ko-KR"])
        self.assertEqual(set(data["actions"]), set(ui_flows.flows()))
        for action in data["actions"].values():
            self.assertTrue(action["routes"])
            self.assertIn("lastMeasuredBuild", action)
            self.assertTrue(action["readback"])

    def test_probe_parts_keep_all_paths_for_a_control_and_isolate_errors(self):
        keys = sorted(ui_flows.flows())
        groups = [probe.partition(keys, (i, 4)) for i in range(1, 5)]
        self.assertEqual(sorted(sum(groups, [])), keys)
        self.assertEqual(probe.partition(keys, (3, 4)), probe.partition(list(reversed(keys)), (3, 4)))
        errors = []
        observed = []
        for key in ("bad", "good"):
            def run():
                if key == "bad":
                    raise ValueError("unknown editor view")
                observed.append(key)
            probe.isolate(None, key, run, lambda *args: errors.append(args))
        self.assertEqual(observed, ["good"])
        self.assertIn("unknown editor view", errors[0][2])
        with self.assertRaises(TimeoutError):
            probe.isolate(None, "timeout", lambda: (_ for _ in ()).throw(TimeoutError()), None)

    def test_isolated_recipe_initializes_runner_and_reports_real_failure(self):
        from unittest.mock import Mock
        it = Mock()
        it.window_evidence.return_value = {"headers": ["Bass"], "selected": [0]}
        it.record.closed = False
        with self.assertRaisesRegex(RuntimeError, "failure"):
            with probe.recipe_context(it, "tracks.select"):
                self.assertEqual(it.timing.op, "tracks.select")
                self.assertFalse(it.share_next)
                self.assertIsNone(it.prepared)
                it.timing.switch("independent")
                raise RuntimeError("failure")
        self.assertIsNone(it.timing)
        try:
            raise RuntimeError("failure")
        except RuntimeError as error:
            detail = probe.diagnostic(it, error)
        self.assertRegex(detail, r"test_ui_flows.py:\d+")
        self.assertIn("Bass", detail)
        self.assertIn("RuntimeError: failure", it.note.call_args.kwargs["exception"])
        self.assertEqual(it.note.call_args.kwargs["window"]["selected"], [0])

    def test_header_trial_refuses_unconfirmed_space_before_dispatch(self):
        from unittest.mock import Mock, patch
        it = Mock()
        it.read_mixer_visible.return_value = True
        it.settle.return_value = None
        with patch.object(probe, "owned"), patch.object(probe, "test_toggle") as toggle:
            with self.assertRaisesRegex(RuntimeError, "Mixer still visible"):
                probe.header_trial(it, Mock(), {}, "track_focus", "AXPress")
            toggle.assert_not_called()

    def test_view_needs_consistent_native_evidence(self):
        from types import SimpleNamespace
        live = SimpleNamespace(matches=lambda title, key: key == "pluginWindow" + title + "ViewMenuItem")
        self.assertEqual(probe.view_kind(live, None, "Editor", 0, 0, 4), "Editor")
        self.assertEqual(probe.view_kind(live, None, "Controls", 1, 12, 0), "Controls")
        for evidence in [(None, None, 0, 0, 0), ("Controls", "Editor", 1, 3, 0),
                         ("Controls", None, 1, 0, 0)]:
            with self.assertRaises(RuntimeError):
                probe.view_kind(live, *evidence)

    def test_mono_fixture_and_mixer_readings(self):
        for plugin in ("Gain", "ChromaVerb"):
            self.assertEqual(probe.insert_params(plugin)["configuration"], "mono")
        self.assertNotIn("configuration", probe.insert_params("Limiter"))
        for text, expected in [("Off", 0), ("On", 1), ("끔", 0), ("켬", 1)]:
            self.assertEqual(probe.mute_value(text), expected)
        with self.assertRaises(RuntimeError):
            probe.mute_value(None)

    def test_duplicate_new_default_patch_requires_new_header_identity(self):
        old = ["Bass", "Keys"]
        self.assertEqual(probe.new_track(old, ["Bass", "Keys", "Keys"], [2], [10, 11], [10, 11, 12]), 2)
        with self.assertRaises(RuntimeError):
            probe.new_track(old, ["Bass", "Keys", "Keys"], [1], [10, 11], [10, 11, 12])

    def test_patch_steps_and_native_ladder_are_generated(self):
        for locale in ui_flows.LOCALES:
            patch = ui_flows.flows(locale)["track.set_instrument"]
            self.assertEqual([step["path"] for step in patch["find"]["steps"]],
                             ["AXValue", "AXConfirm", "AXSelected"])
            self.assertEqual(patch["preconditions"]["replaceOnSelectionButton"], True)
        data = ui_flows.load()
        native = ui_flows.native(data)
        self.assertEqual(native, ui_flows.NATIVE.read_text())
        for rows in data["locales"].values():
            rows["track.set_mute"]["native"]["paths"].pop()
        self.assertNotEqual(native, ui_flows.native(data))

    def test_sites_need_an_action_even_after_regeneration(self):
        data = ui_flows.generate()
        self.assertIn("chromaverb_room_type", data["bindings"]["Scripts/song_rebuild/live_fx.py"]["s.press(pop, v)"])
        for rows in data["locales"].values():
            del rows["chromaverb_room_type"]
        with self.assertRaises(ValueError):
            ui_flows.validate(data)

    def test_running_locale_controls_settings_and_menu(self):
        locale = ui_flows.detect_locale(["File", "Edit", "Track", "Navigate"])
        self.assertEqual(locale, "en-US")
        self.assertEqual(ui_flows.find("settings_general", locale)["keep"], "Keep current Project open")
        with self.assertRaises(RuntimeError):
            ui_flows.detect_locale(["File"])

    def test_pending_paths_and_selector_drift(self):
        row = ui_flows.flows()["cycle"]
        current = dict(locale="ko-KR", controls={"cycle": []})
        previous = dict(current, outcomes={"cycle": {"AXPress": True, "AXValue": False}})
        self.assertEqual(probe.pending(previous, current, {"cycle": row}),
                         {"cycle": ["AXValue", "coordinate_click"]})
        self.assertEqual(len(probe.pending(current, current, {"cycle": row})["cycle"]), 3)
        self.assertNotEqual(probe.fingerprint({"title": "Mute"}), probe.fingerprint({"title": "Mute Track"}))

    def test_requested_value_and_position_are_required(self):
        self.assertFalse(probe.verified_change({"differs": True}, "-12 dB", "-9 dB"))
        self.assertFalse(probe.verified_change({"delta": 1}, [], ["chord group d major"]))
        self.assertFalse(probe.target_matches("send0_level", {"level_db": "-6"}, "-9 dB"))
        self.assertTrue(probe.target_matches("send0_level", {"level_db": "-6"}, "−6.0 dB"))
        params = {"bar": 3, "root": "C", "quality": "major"}
        self.assertFalse(probe.target_matches("chords", params, [("C major", 4)]))
        self.assertTrue(probe.target_matches("chords", params, [("C major", 3)]))

    def test_recovered_click_records_the_unchanged_press(self):
        from tempfile import TemporaryDirectory
        from unittest.mock import Mock, patch
        driver, it = Mock(), Mock()
        it.get.return_value = 0
        driver.drive_toggle.side_effect = lambda name, window, resolve, desired, check: driver.click(window, resolve)
        driver.click.side_effect = lambda *_: setattr(it.get, "return_value", 1 - it.get.return_value)
        with TemporaryDirectory() as out, patch.dict(sys.modules, objc=Mock()), patch.object(probe, "owned"), \
                patch.object(probe, "describe"), patch.object(probe.time, "sleep"), \
                patch.object(probe, "capabilities", return_value=dict(actions=["AXPress"], settable=False)):
            it.out = Path(out)
            with self.assertRaisesRegex(RuntimeError, "press swallowed"):
                probe.toggle_trial(it, driver, {}, "track_mute", "AXPress", Mock(),
                                   lambda: {"mute": it.get.return_value}, {"mute": 1})
            evidence = json.loads((it.out / "evidence.jsonl").read_text())
            self.assertFalse(evidence["verified"])
            self.assertEqual(evidence["observed"], {"mute": 0})
            self.assertEqual(evidence["restored"], {"mute": 0})

    def test_toggle_order_and_uncertainty(self):
        from unittest.mock import Mock, patch
        from Scripts.score_rebuild import logic
        ui = Mock(locale="en-US")
        ui.v.return_value = 0
        ui.write.side_effect = lambda *_: setattr(ui.v, "return_value", 1) or 0
        with patch.object(logic.time, "sleep"):
            logic.UI.drive_toggle(ui, "cycle", "window", lambda: "box", 1)
        ui.press.assert_called_once()
        ui.write.assert_called_once()
        ui.click.assert_not_called()
        ui.v.return_value = None
        with self.assertRaises(RuntimeError):
            logic.UI.drive_toggle(ui, "track_mute", "window", lambda: "box", 1)
        ui.click.assert_not_called()

    def test_production_tap_blocks_clipping_and_foreign_owner_before_post(self):
        from unittest.mock import Mock, patch
        from Scripts.score_rebuild import logic
        driver = object.__new__(logic.UI)
        driver.ax = Mock(app=10)
        driver.ax.ax.AXUIElementCreateSystemWide.return_value = 22
        driver.own, driver.at, driver.active, driver.raise_window = 1, Mock(), Mock(), Mock()
        driver.v = Mock(return_value="AXRadioButton")
        driver.frame = Mock(return_value=(0, 0, 50, 50))
        driver.desc = Mock(return_value="radio")
        driver.same = lambda left, right: left == right
        driver.hit = Mock(return_value=(0, True))
        with patch.object(logic.Q, "CGEventCreateMouseEvent", return_value=1), \
                patch.object(logic.Q, "CGEventSetIntegerValueField"):
            driver.measure = Mock(return_value=(2, [], (40, 20, 51, 30), driver.frame(), {"window": driver.frame()}))
            self.assertTrue(probe.refusal(driver, 2))
            driver.measure.return_value = (2, [], (40, 20, 49, 30), driver.frame(), {"window": driver.frame()})
            self.assertTrue(probe.refusal(driver, 2, 42))
            self.assertFalse(probe.refusal(driver, 2, 2))

    def test_pane_requires_actual_window_group_on_both_dispatches(self):
        from unittest.mock import Mock, patch
        from tempfile import TemporaryDirectory
        with TemporaryDirectory() as out, patch.object(probe, "owned"), patch.object(probe, "pane_visible") as pane:
            it = Mock(out=Path(out))
            pane.side_effect = [False, True, True, False, False]
            probe.product_pane(it, {"locale": "en-US"}, "mixer")
            self.assertEqual(it.call.call_count, 2)
            it.call.assert_called_with("navigate.toggle_view", {"view": "mixer"})
            pane.side_effect = [False, False]
            with patch.object(probe.time, "monotonic", side_effect=[0, 4]), self.assertRaises(RuntimeError):
                probe.product_pane(it, {"locale": "ko-KR"}, "inspector")

    def test_failed_and_unattempted_paths_stay_pending_after_publication(self):
        from tempfile import TemporaryDirectory
        from types import SimpleNamespace
        rows = {"cycle": ui_flows.flows()["cycle"]}
        snapshot = dict(locale="ko-KR", controls={"cycle": []}, outcomes={"cycle": {"AXPress": True}})
        required = probe.pending(None, snapshot, rows)
        with TemporaryDirectory() as out:
            it = SimpleNamespace(atlas_snapshot=snapshot, required=required, out=Path(out))
            results = {"cleanup": True}
            probe.finish(it, results, lambda k, ok, msg: results.update({k: ok}))
            old = json.loads((it.out / "atlas.json").read_text())
            self.assertEqual(probe.pending(old, snapshot, rows), required)
            self.assertFalse(results["cycle/coordinate_click"])

    def test_renamed_policy_changes_its_dependent_route(self):
        old = dict(locale="en-US", controls={"track.set_mute": [], "trackMuteButton": []},
                   definitions={"trackMuteButton": "before"})
        current = dict(old, dependencies={"track.set_mute": ["trackMuteButton"]},
                       definitions={"trackMuteButton": "after"})
        self.assertEqual(set(probe.worklist(old, current)), {"track.set_mute", "trackMuteButton"})

    def test_wrong_chord_and_wrong_send_level_do_not_qualify(self):
        chord = dict(read="chords", params=dict(root="C", quality="major", bar=3))
        for after in [[("D major", 3)], [("C major", 4)], [("C major", 3), ("C major", 3)]]:
            self.assertFalse(probe.recipe_verified(chord, {"delta": 1}, [], after))
        self.assertTrue(probe.recipe_verified(chord, {"delta": 1}, [], [("C major", 3)]))
        send = dict(read="send0_level", params={"level_db": "-6"})
        self.assertFalse(probe.recipe_verified(send, {"differs": True}, "-12 dB", "-9 dB"))

    def test_unrecognized_target_fails_in_an_existing_function(self):
        from unittest.mock import patch
        source = Path.read_text
        def changed(path, *args, **kwargs):
            text = source(path, *args, **kwargs)
            if path.name == "live_fx.py":
                return text.replace("s.press(pop,v)", "s.press(pop,v);s.press(unknown,v)")
            return text
        with patch.object(Path, "read_text", changed), self.assertRaisesRegex(ValueError, "unbound drive"):
            ui_flows.generate()

    def test_swallowed_mute_requires_recovery_and_neighbor_readback(self):
        from unittest.mock import Mock, patch
        from Scripts.score_rebuild import logic
        session = Mock(locale="en-US", meta={"lanes": ["target", "neighbor"]})
        session.mapping.return_value = {"target": ("row", None), "neighbor": ("other", None)}
        session.get.return_value = "mute"
        session.drive_toggle = lambda *args: logic.UI.drive_toggle(session, *args)
        state = {"target": False, "neighbor": False}
        session.mute_state.side_effect = state.copy
        session.v.side_effect = lambda *_: state["target"]
        wanted = {"target": True, "neighbor": False}
        with patch.object(logic.time, "sleep"):
            with self.assertRaisesRegex(RuntimeError, "unchanged"):
                logic.Session.set_mutes(session, wanted)
            session.click.side_effect = lambda *_: state.update(target=True, neighbor=True)
            with self.assertRaisesRegex(RuntimeError, "unexpected mute"):
                logic.Session.set_mutes(session, wanted)
            state.update(target=False, neighbor=False)
            session.click.side_effect = lambda *_: state.update(target=True)
            logic.Session.set_mutes(session, wanted)
        self.assertEqual(state, wanted)
        self.assertEqual(session.press.call_count, 3)
        self.assertEqual(session.click.call_count, 3)

    def test_generated_from_current_consumers_in_both_languages(self):
        registry = ui_flows.load()
        self.assertEqual(registry, ui_flows.generate())
        for locale in ("ko-KR", "en-US"):
            flows = ui_flows.flows(locale)
            for key in ("settings_general new_project import_midi bounce_project track_focus "
                        "track_mute eq_bypass mixer_mute mixer_fader cycle sampler_release "
                        "limiter_gain limiter_output_level limiter_release edit.split").split():
                self.assertIn(key, flows)
            for key, row in flows.items():
                for field in ("find", "preferred", "preconditions", "readback"):
                    self.assertTrue(row[field], (key, field))
                self.assertIn("fallback", row)
                for path in row["preferred"]:
                    self.assertIn("evidence", path)
            self.assertEqual(set(flows), set(ui_flows.flows()))
        self.assertEqual(ui_flows.find("track_focus", "en-US")["title"], "Has Focus")
        self.assertEqual(ui_flows.menu("import_midi", "en-US"), ("File", "Import", "MIDI File…"))
        with self.assertRaises(ValueError):
            ui_flows.flows("fr-FR")

    def test_refuse_missing_entry_and_incomplete_click_guards(self):
        for mutation in ("missing", "unsafe", "evidence", "version"):
            data = ui_flows.load()
            controls = data["locales"]["en-US"]
            if mutation == "missing":
                del controls["track_focus"]
            elif mutation == "unsafe":
                controls["track_focus"]["fallback"]["requires"].remove("system_hit_is_target")
            elif mutation == "version":
                data["logic"]["measured_host"] += " (different build)"
            else:
                controls["track_focus"]["preferred"][0]["state"] = "measured"
            with self.assertRaises(ValueError, msg=mutation):
                ui_flows.validate(data)

    def test_worklist_includes_missing_new_and_changed_capabilities(self):
        before = {"a": [{"actions": ["AXPress"]}], "b": [], "c": [1]}
        after = {"a": [{"actions": []}], "b": [], "d": [2]}
        self.assertEqual(ui_flows.changed(before, after), ["a", "c", "d"])

    def test_fallback_requires_proved_zero_and_full_frame(self):
        self.assertTrue(ui_flows.needs_focus_click(0))
        self.assertFalse(ui_flows.needs_focus_click(1))
        for bad in (None, "0", -1):
            with self.assertRaises(RuntimeError):
                ui_flows.needs_focus_click(bad)
        for frame in (None, (0, 0, 2, 11), (1, 1, 1, 2)):
            self.assertFalse(ui_flows.inside(frame, (0, 0, 10, 10)))
        self.assertTrue(ui_flows.inside((1, 1, 2, 2), (0, 0, 10, 10)))

    def test_all_ax_routes_have_bound_selectors_and_language_specific_names(self):
        for locale in ui_flows.LOCALES:
            atlas = ui_flows.registry()["atlas"][locale]
            for key, paths in ui_flows.swift_tables()[0].items():
                if "Accessibility" in paths:
                    spec = ui_flows.find(key, locale)
                    self.assertTrue(spec.keys() & {"policy", "controls", "selectors", "menu"}, key)
                    for policy in spec.get("controls", []):
                        self.assertIn(policy, atlas)
            self.assertIn("AXCheckBox", atlas["trackMuteButton"]["roles"])
        self.assertNotIn("Stumm", ui_flows.registry()["atlas"]["en-US"]["trackMuteButton"]["labels"])

    def test_live_worklist_rejects_locale_changes_and_only_retries_drift(self):
        old = dict(locale="ko-KR", logic={"version": "12.3"}, controls={"mute": [1], "cycle": []})
        current = dict(old, logic=ui_flows.LOGIC, controls={"mute": [1], "cycle": [2]})
        self.assertEqual(probe.worklist(old, current), ["cycle"])
        with self.assertRaises(RuntimeError):
            probe.worklist(dict(old, locale="en-US"), current)

    def test_unknown_capabilities_never_mean_no_actions_or_read_only(self):
        from types import SimpleNamespace
        it = SimpleNamespace(ax=SimpleNamespace(f={
            "AXUIElementCopyActionNames": lambda *_: (-25200, []),
            "AXUIElementIsAttributeSettable": lambda *_: (-25200, False),
        }))
        result = probe.capabilities(it, "item")
        self.assertIsNone(result["actions"])
        self.assertIsNone(result["settable"])

    def test_refuse_a_different_hit_even_in_logic(self):
        self.assertFalse(ui_flows.target_hit(0, "other", "target"))
        self.assertFalse(ui_flows.target_hit(-25200, "target", "target"))
        self.assertFalse(ui_flows.target_hit(0, None, None))
        self.assertTrue(ui_flows.target_hit(0, "target", "target"))

    def test_fx_controls_use_the_actual_plugin_and_tolerance(self):
        self.assertEqual(ui_flows.slider("Limiter", "Gain", .05), "Gain")
        self.assertEqual(ui_flows.slider("ChromaVerb", "Decay Time", .1), "Decay Time")
        self.assertEqual(ui_flows.slider("Channel EQ", "High Shelf Frequency", .5), "High Shelf Frequency")
        with self.assertRaises(ValueError):
            ui_flows.slider("Limiter", "Gain", .5)
        self.assertEqual(ui_flows.release_keys(["Filter Release", "Env 1 Release"]), ["Env 1 Release"])
        self.assertEqual(ui_flows.release_keys(["Filter Release", "Other Release"]), ["Filter Release", "Other Release"])
        self.assertEqual(ui_flows.release_keys(["Filter Release"]), [])

    def test_pipeline_identifier_and_menu_sites_project_from_code(self):
        for loc in ui_flows.LOCALES:
            rows = ui_flows.flows(loc)
            self.assertEqual(rows["bounce.812"]["find"]["identifier"], "_NS:812")
            self.assertEqual(rows["bounce.812"]["find"]["role"], "AXPopUpButton")
            self.assertIn("PathTextField", ui_flows.registry()["atlas"][loc])
        self.assertEqual(ui_flows.pipeline_menu(("트랙", "트랙 이름 변경"), "en-US"), ("Track", "Rename Track"))
        self.assertEqual(ui_flows.pipeline_menu(("파일", "저장"), "en-US"), ("File", "Save"))
        with self.assertRaises(ValueError):
            ui_flows.pipeline_menu(("파일", "unknown"), "en-US")

    def test_live_trials_follow_the_worklist_and_exclude_server_only_oracles(self):
        rows = probe.trials(ui_flows.flows(), ["edit.split", "project.get_regions", "track.create_audio"])
        self.assertEqual({r["op"] for _, r in rows}, {"edit.split", "tracks.create_audio"})
        self.assertFalse(probe.trials(ui_flows.flows(), []))
        self.assertFalse(probe.trials(ui_flows.flows(), ["edit.cut", "edit.copy", "project.quit"]))
        self.assertFalse(probe.verified_change({"equals": 1}, 0, 0))
        self.assertTrue(probe.verified_change({"equals": 1}, 0, 1))
        self.assertFalse(probe.verified_change({"reply_says": {"success": True}}, 0, 1))

    def test_evidence_is_bound_to_control_path_host_and_real_date(self):
        data = ui_flows.generate(retain=False)
        sample = dict(logic=ui_flows.LOGIC, locale="ko-KR", date="2026-12-26T01:00:00+00:00",
                      control="track_focus", path="AXPress", verified=True, observed=1, before=0, expected=1)
        ui_flows.apply_evidence(data, [sample])
        self.assertEqual(data["locales"]["ko-KR"]["track_focus"]["preferred"][0]["state"], "measured")
        self.assertEqual(data["locales"]["en-US"]["track_focus"]["preferred"][0]["state"], "unmeasured")
        for wrong in (dict(date="today"), dict(control="track_mute"), dict(locale="en-US"),
                      dict(logic={}), dict(path="MCU"), dict(observed=0)):
            data["locales"]["ko-KR"]["track_focus"]["preferred"][0]["evidence"] = dict(sample, **wrong)
            with self.assertRaises(ValueError):
                ui_flows.validate(data)

    def test_view_cases_bind_only_their_own_routes(self):
        views = ["view.toggle_score_editor", "view.toggle_step_editor", "view.toggle_automation"]
        rows = dict(probe.trials(ui_flows.flows(), views))
        self.assertEqual([rows[k]["params"]["view"] for k in views], ["score","step_editor","automation"])
        self.assertTrue(probe.recipe_verified(rows[views[0]], {}, False, True))
        self.assertFalse(probe.recipe_verified(rows[views[1]], {}, False, False))

    def test_channel_order_keeps_both_languages_and_server_together(self):
        data = ui_flows.generate(retain=False)
        key = "transport.toggle_cycle"
        first, other = data["server"]["channels"][key]
        stamp = dict(control=key, logic=ui_flows.LOGIC, date="2026-12-29T01:00:00+00:00",
                     locale="ko-KR", before=0, expected=1)
        ui_flows.apply_evidence(data, [dict(stamp, path=first, observed=0, verified=False),
                                       dict(stamp, path=other, observed=1, verified=True)])
        self.assertEqual(data["server"]["channels"][key], [other,first])
        self.assertEqual(data["server"], ui_flows.server_section(data))
        for rows in data["locales"].values():
            self.assertEqual(rows[key]["preferred"][0]["path"], other)

    def test_publish_both_runs_with_failures_and_exclusions(self):
        from tempfile import TemporaryDirectory
        from types import SimpleNamespace
        host = dict(ui_flows.LOGIC, version=ui_flows.DECLARED["version"])
        data = ui_flows.generate(retain=False)
        snapshots = []
        for locale in ui_flows.LOCALES:
            stamp = dict(logic=host, locale=locale, date="2026-12-29T01:00:00+00:00")
            required = {k: [p["path"] for p in ui_flows.plans(row)]
                        for k, row in data["locales"][locale].items()}
            outcomes = {k: dict.fromkeys(paths, False) for k, paths in required.items()}
            outcomes["cycle"]["AXValue"] = True
            reasons = {"cycle/coordinate_click": "not visible in fixture"}
            with TemporaryDirectory() as out:
                it = SimpleNamespace(out=Path(out), required=required,
                                     atlas_snapshot=dict(stamp, outcomes=outcomes, reasons=reasons))
                with (it.out / "evidence.jsonl").open("w") as log:
                    for path, seen in (("AXPress", 0), ("AXValue", 1)):
                        print(json.dumps(dict(stamp, control="cycle", path=path,
                                              verified=bool(seen), before=0, expected=1, observed=seen)), file=log)
                probe.finish(it, {"cleanup": True}, lambda *args: None)
                snapshots.append(json.loads((it.out / "atlas.json").read_text()))
        ui_flows.publish(data, snapshots)
        for rows in data["locales"].values():
            cycle = rows["cycle"]
            self.assertEqual([(p["path"], p["state"]) for p in cycle["preferred"]],
                             [("AXValue","measured"), ("AXPress","failed")])
            self.assertEqual(cycle["fallback"]["reason"], "not visible in fixture")
            for row in rows.values():
                for plan in ui_flows.plans(row):
                    self.assertIsNotNone(plan["evidence"])
                    if plan["state"] == "unmeasured":
                        self.assertTrue(plan["reason"].strip())
        # The file names the host once, and nothing is lost on the way back.
        with TemporaryDirectory() as out:
            file = Path(out) / "map.json"
            file.write_text(ui_flows.compact(ui_flows.packed(data)) + "\n")
            self.assertEqual(file.read_text().count(ui_flows.census_host(host)["measured_host"]), 1)
            self.assertNotIn('"build": ', file.read_text())
            self.assertEqual(ui_flows.load(file), json.loads(json.dumps(data)))
        # A repair run holds one control only and has the last word on it.
        repair = dict(snapshots[0], evidence=[dict(a, verified=True, observed=1, attempted=True)
                      for a in snapshots[0]["evidence"] if (a["control"], a["path"]) == ("cycle", "AXPress")])
        ui_flows.publish(data, [*snapshots, repair])
        cycle_again = data["locales"][repair["locale"]]["cycle"]
        self.assertEqual({p["path"]: p["state"] for p in cycle_again["preferred"]}["AXPress"], "measured")
        with self.assertRaises(ValueError):
            ui_flows.publish(data, [snapshots[0], snapshots[0]])
        snapshots[-1]["evidence"].pop()
        with self.assertRaises(ValueError):
            ui_flows.publish(data, snapshots)
        cycle["fallback"]["reason"] = ""
        with self.assertRaises(ValueError):
            ui_flows.validate(data)

    def test_reasons_and_readings_of_logic_13(self):
        from unittest.mock import Mock
        for key in ("track.select", "track.set_mute"):
            self.assertFalse(probe.can_reverse(key, "MCU", {"operation": key}, {}))
            self.assertIn("does not use MCU", probe.why_not(key, "MCU", {"operation": key}))
        reasons = {probe.why_not(k, "x", s) for k, s in (
            ("bounce.773", {}), ("a", {"operation": "no.such"}), ("b", {"operation": "project.save"}),
            ("c", {"operation": "edit.cut"}), ("d", {"operation": "tracks.solo"}))}
        self.assertEqual(len(reasons), 5)
        # A policy may hold a text in other capitals than Logic ships it; the pinned index says which is Logic's.
        uri = "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Trim#value"
        shipped = [
            "Trim",
        ]
        self.assertEqual(ui_flows.pinned_labels([uri], dict(canonical="trim", variants=[]))["en-US"], shipped)
        automation = {"op": "navigate.toggle_view", "read": "automation_visible"}
        self.assertTrue(probe.recipe_verified(automation, {"differs": True}, False, True))
        self.assertFalse(probe.recipe_verified(automation, {"differs": True}, True, True))
        zoom = {"op": "navigate.set_zoom", "read": "zoom"}
        self.assertTrue(probe.recipe_verified(zoom, {"differs": True}, 169143, 1673278))
        it = Mock()
        it.get.side_effect = lambda e, k: e[k]
        master = {"AXValue": 240.0, "AXValueDescription": "0.0 dB"}
        self.assertTrue(probe.twice_shown(it, [master, dict(master)]))
        self.assertFalse(probe.twice_shown(it, [master, dict(master, AXValueDescription="3.0 dB")]))

    def test_swallowed_press_cannot_be_promoted_by_later_success(self):
        data = ui_flows.generate(retain=False)
        sample = dict(logic=ui_flows.LOGIC, locale="ko-KR", date="2026-12-26T01:00:00+00:00",
                      control="track_focus", path="AXPress", verified=True, observed=1, before=0, expected=1)
        ui_flows.apply_evidence(data, [dict(sample, verified=False, observed=0), sample])
        plan = data["locales"]["ko-KR"]["track_focus"]["preferred"][0]
        self.assertEqual(plan["state"], "failed")
        self.assertEqual(plan["evidence"]["observed"], 0)

    def test_slider_that_moves_one_step_per_write_is_walked_to_its_target(self):
        from tempfile import TemporaryDirectory
        from unittest.mock import Mock, patch
        with TemporaryDirectory() as out:
            it, at = Mock(out=Path(out)), [240.0]
            it.get.return_value = 1
            def step(element, name, target):
                at[0] += 1 if target > at[0] else -1
                return 0
            it.ax.set.side_effect = step
            with patch.object(probe, "owned"), patch.object(probe, "capabilities", return_value={"settable": True}):
                self.assertEqual(probe.attempt(it, {}, "gain", "AXValue", lambda: "slider", 250.0, lambda: at[0]), 250.0)
            self.assertEqual(it.ax.set.call_count, 10)

    def test_zero_ax_status_without_a_state_change_is_a_failed_observation(self):
        from tempfile import TemporaryDirectory
        from unittest.mock import Mock, patch
        with TemporaryDirectory() as out:
            it = Mock(out=Path(out))
            it.get.return_value = 1
            it.ax.perform.return_value = 0
            with patch.object(probe, "owned"), patch.object(probe, "capabilities", return_value={"actions": ["AXPress"]}), \
                    patch.object(probe.time, "monotonic", side_effect=(0, 3)):
                result = probe.attempt(it, {}, "track_focus", "AXPress", lambda: "radio", 1, lambda: 0)
            self.assertEqual(result, 0)
            self.assertIs(json.loads((it.out / "evidence.jsonl").read_text())["verified"], False)
            it.ax.perform.assert_called_once()

    def test_crawl_matches_policy_roles_and_does_not_record_unrelated_titles(self):
        from types import SimpleNamespace
        from unittest.mock import patch
        roots = {"app": {"AXWindows": ["window"], "AXMenuBar": "menu"},
                 "window": {"AXRole": "AXWindow", "AXTitle": "Private song"},
                 "menu": {"AXRole": "AXMenuBar"},
                 "bar": {"AXRole": "AXToolbar"},
                 "cycle": {"AXRole": "AXCheckBox", "AXIdentifier": "controlBar/cycleButton", "AXDescription": "Cycle"},
                 "wrong": {"AXRole": "AXTextField", "AXTitle": "Mute"},
                 "fader": {"AXRole": "AXSlider", "AXHelp": "Volume fader. Set level."}}
        children = {"window": ["bar", "wrong", "fader"], "bar": ["cycle"]}
        it = SimpleNamespace(app=lambda: "app", get=lambda el, key: roots[el].get(key),
                             ax=SimpleNamespace(children=lambda el: children.get(el, [])))
        with patch.object(probe, "capabilities", return_value={"actions": [], "settable": False}):
            nodes, controls = probe.crawl(it, "en-US")
        self.assertNotIn("Private song", json.dumps(nodes))
        self.assertEqual(len(controls["cycle"]), 1)
        self.assertEqual(len(controls["transport.toggle_cycle"]), 1)
        self.assertEqual(len(controls["mixer.set_volume"]), 1)
        self.assertEqual(controls["trackMuteButton"], [])

    def test_swift_identifiers_are_not_confined_to_control_bar_buttons(self):
        for locale in ui_flows.LOCALES:
            atlas = ui_flows.registry()["atlas"][locale]
            for identifier in ("replaceOnSelectionButton", "Track Headers", "OKButton",
                               "Transport", "GoToWindow", "open-panel", "deselectAll:", "selectAll:"):
                self.assertEqual(atlas[identifier]["identifier"], identifier)

    def test_setup_controls_are_not_lost_outside_the_router(self):
        for locale in ui_flows.LOCALES:
            for name, label in (("system.setup_control_surface", "controlSurfaceAddButton"),
                                ("system.setup_arm_key", "recordArmKeyCommandName"),
                                ("system.setup_midi_key_commands", "learnNewAssignmentControl")):
                row = ui_flows.flows(locale)[name]
                self.assertTrue(row["preconditions"]["consent"])
                self.assertIn(label, row["find"]["controls"])

    def test_the_pipeline_reads_labels_from_the_registry(self):
        self.assertEqual(ui_flows.find("track_focus")["title"], "포커스 있음")
        self.assertEqual(ui_flows.menu("bounce_project"), ("파일", "바운스", "프로젝트 또는 섹션…"))
        for name in ("logic.py", "exchange.py", "locales.py"):
            source = (SCRIPTS / "score_rebuild" / name).read_text()
            self.assertNotIn('"포커스 있음"', source, name)
            self.assertNotIn('"바이패스"', source, name)


    def test_capability_answers_from_the_registry_not_from_error_codes(self):
        def element(set_rc, writable, action_rc=0):
            ax = type("AX", (), {})()
            ax.f = {"AXUIElementCopyActionNames": lambda e, _: (action_rc, ["AXPress"] if action_rc == 0 else None),
                    "AXUIElementIsAttributeSettable": lambda e, a, _: (set_rc, writable)}
            return type("It", (), {"ax": ax})()
        # -25205 (no AXValue attribute) means not writable; any other error proves nothing.
        self.assertIs(probe.capabilities(element(-25205, None), object())["settable"], False)
        self.assertIsNone(probe.capabilities(element(-25200, None), object())["settable"])
        pressed = probe.press_roles(probe.census_selectors("en-US")[1])
        self.assertIn("AXButton", pressed)
        self.assertNotIn("AXTextField", pressed)
        field = dict(role="AXTextField", actions=None, settable=False)
        self.assertFalse(probe.capability_unknown(field, pressed))
        self.assertTrue(probe.capability_unknown(dict(field, role="AXButton"), pressed))
        self.assertTrue(probe.capability_unknown(dict(field, settable=None), pressed))

    def test_levels_read_without_unit(self):
        self.assertTrue(probe.target_matches("send0_level", {"level_db": "-6"}, "-6"))
        self.assertFalse(probe.target_matches("send0_level", {"level_db": "-6"}, "-∞"))


if __name__ == "__main__":
    unittest.main()
