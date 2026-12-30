"""Offline regressions for the #1516 observer. No native application is needed."""
from concurrent.futures import ThreadPoolExecutor
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import Mock, patch

import logic_live_ax as L
import probe_1516 as probe


class ObserverTests(TestCase):
    def setUp(self):
        self.it = Mock(L=L)
        self.it.window.return_value = "window"
        self.it.popup_windows.return_value = []
        self.it.app.return_value = "app"
        self.tree = {"window": ["bar"], "bar": ["play", "group"], "group": ["click"]}
        self.fields = {
            "app": {"AXWindows": ["window"]},
            "setup": {"AXRole": "AXWindow", "AXTitle": "Key Commands"},
            "tag": {"AXRole": "AXHelpTag"},
            "window": {"AXRole": "AXWindow", "AXTitle": "Split - Tracks"},
            "bar": {"AXRole": "AXGroup", "AXDescription": "Control Bar"},
            "play": {"AXRole": "AXCheckBox", "AXDescription": "Play", "AXValue": 0},
            "group": {"AXRole": "AXGroup"},
            "click": {"AXRole": "AXCheckBox", "AXDescription": "Metronome",
                      "AXIdentifier": "controlBar/metronomeButton", "AXValue": 1},
        }
        self.it.get = lambda node, key: self.fields[node].get(key)
        ax = self.it.ax
        ax.children = lambda node: self.tree.get(node, [])
        ax.value = self.it.get
        ax.walk = lambda node, depth, level=0: L.AX.walk(ax, node, depth, level)
        ax.f = {"AXUIElementCopyAttributeValue": lambda node, key, _: (0, self.it.get(node, key))}

    @patch.object(probe.time, "sleep")
    def test_tracks_page_fits_saved_mixer_layout_and_refuses_remaining_overflow(self, _sleep):
        it = self.it
        self.tree.update(window=["hide", "vertical", "horizontal"], scroll=["h", "v"])
        self.fields.update({
            "app": dict(AXFocusedWindow="window"),
            "hide": dict(AXRole="AXCheckBox", AXDescription="Show/Hide Hidden Tracks", AXValue=1),
            "vertical": dict(AXRole="AXSlider", AXDescription="Vertical Zoom", AXValue=0),
            "horizontal": dict(AXRole="AXSlider", AXDescription="Horizontal Zoom", AXValue=0),
            "area": dict(AXParent="scroll"),
            "h": dict(AXRole="AXScrollBar", AXOrientation="AXHorizontalOrientation", AXEnabled=False, AXValue=0),
            "v": dict(AXRole="AXScrollBar", AXOrientation="AXVerticalOrientation", AXEnabled=True, AXValue=22/69),
        })
        it.inside.return_value = "area"
        it.pane.return_value = None
        frames = dict(scroll=(562, 198, 1358, 104), area=(562, 176, 1341, 156))
        it.ax.frame.side_effect = frames.get
        it.headers.return_value = []
        it.read_mixer_visible.return_value = True
        def fit():
            it.read_mixer_visible.return_value = False
            frames.update(scroll=(562, 198, 1358, 500), area=(562, 198, 1341, 156))
            self.fields["v"].update(AXEnabled=False, AXValue=0)
        it.fit_rail.side_effect = fit
        probe.show_all(it)
        it.fit_rail.assert_called_once()
        self.fields["v"].update(AXEnabled=True, AXValue=22/69)
        it.fit_rail.side_effect = None
        with self.assertRaisesRegex(RuntimeError, "incomplete Tracks page.*AXVerticalOrientation"):
            probe.show_all(it)
        self.fields["v"].update(AXEnabled=False, AXValue=0)
        frames["area"] = (562, 176, 1341, 156)
        with self.assertRaisesRegex(RuntimeError, "incomplete Tracks page.*176"):
            probe.show_all(it)

    @patch.object(probe, "focus")
    def test_fixture_selects_exact_extent_after_layout(self, _focus):
        it = self.it
        it.headers.return_value = ["header"]
        it.regions.return_value = ["first", "duplicate"]
        it.ax.frame.return_value = (0, 240, 325, 14)
        for key, start in [("first", 1), ("duplicate", 3)]:
            self.fields[key] = dict(AXDescription="MIDI 리전", AXSelected=key == "duplicate",
                                    AXHelp=f"Region starts at {start} bars and ends at {start+2} bars , MIDI region.")
        def toggle(node, attr, value):
            self.fields[node][attr] = not self.fields[node][attr]
            return 0
        it.ax.set.side_effect = toggle
        rows = probe.regions(it)
        probe.select_exact(it, rows, [0])
        self.assertEqual([c.args[0] for c in it.ax.set.call_args_list], ["duplicate", "first"])
        it.ax.set.reset_mock()
        probe.select_exact(it, rows, [0])
        it.ax.set.assert_not_called()
        self.fields["duplicate"]["AXSelected"] = None
        with self.assertRaisesRegex(RuntimeError, "unreadable selection"):
            probe.select_exact(it, rows, [0])
        it.ax.set.assert_not_called()
        self.fields["duplicate"]["AXSelected"] = False
        self.fields["first"]["AXDescription"] = "different"
        with self.assertRaisesRegex(RuntimeError, "region identity changed.*different"):
            probe.select_exact(it, rows, [0])
        it.ax.set.assert_not_called()

    @patch.object(probe.time, "sleep")
    def test_setup_census_ignores_tags_and_waits_for_close(self, sleep):
        self.fields["app"]["AXWindows"] = ["window", "tag"]
        initial = probe.windows(self.it)
        self.assertEqual(initial, ["window"])
        self.assertEqual(len(probe.window_state(self.it)["windows"]), 1)
        self.fields["app"]["AXWindows"] = ["window", "setup"]
        def settle(_):
            self.fields["app"]["AXWindows"] = ["tag", "window"]
        sleep.side_effect = settle
        probe.wait_for_windows(self.it, initial, probe.describe_windows(self.it, initial))
        sleep.assert_called_once()
        self.fields["app"]["AXWindows"] = ["setup"]
        with self.assertRaisesRegex(RuntimeError, "before.*Split - Tracks.*after.*Key Commands"):
            probe.wait_for_windows(self.it, initial, probe.describe_windows(self.it, initial), limit=0)

    @patch.object(probe, "failure", return_value="missed flip")
    @patch.object(probe, "packets", side_effect=[[], ["BF627F", "BF627F", "BF6200", "BF627F", "BF6200", "BF237F"]])
    @patch.object(probe.time, "sleep")
    def test_missed_flip_still_scores_split(self, *_):
        pool = Mock()
        def sample():
            self.fields["app"]["AXWindows"] = ["window", "setup"]
            return False
        def finish():
            self.fields["app"]["AXWindows"] = ["window"]
            return True
        steps = iter([sample, finish])
        pool.submit.return_value.done.side_effect = lambda: next(steps)()
        pool.submit.return_value.result.return_value = (
            dict(bound_operations=["transport.toggle_metronome"], source_unverified_operations=["edit.split"]), False)
        passed, errors = set(), {}
        probe.setup(self.it, pool, "apply", results=(passed, errors))
        self.assertEqual(passed, {"apply_split"})
        self.assertEqual(errors, {"apply_metronome": "missed flip"})
        pool.submit.assert_called_once()

    @patch.object(probe, "failure", return_value="observation failed")
    @patch.object(probe, "split_once", return_value=["pieces"])
    @patch.object(probe, "select_exact")
    @patch.object(probe, "wrong_focus", side_effect=[RuntimeError("pane"), None])
    @patch.object(probe, "open_copy")
    @patch.object(probe, "prepare", return_value=["a", "b"])
    @patch.object(probe, "regions", return_value=["a", "b"])
    @patch.object(probe, "background")
    @patch.object(probe, "click", side_effect=[0, 1, 0])
    @patch.object(probe, "setup")
    def test_independent_points_continue_after_failed_observations(self, setup, *_):
        it = self.it
        it.out = probe.Path("/tmp/probe")
        it.copy = it.out / "Other.logicx"
        it.read_logic_version.return_value = "13.0"
        it.locale.return_value = "en-US"
        it.read_document_count.return_value = 1
        it.osa.return_value = str(it.copy)
        self.fields["app"]["AXFocusedWindow"] = "window"
        def run(it, pool, mode, consent=True, results=None):
            if not consent:
                return
            if mode == "apply":
                raise RuntimeError("window census")
            results[0].update({"check_metronome", "check_split"})
        setup.side_effect = run
        passed, errors = set(), {}
        probe.exercise(it, None, passed, errors)
        self.assertEqual(set(errors), {"apply_metronome", "apply_split", "piano_roll"})
        self.assertEqual(passed, set(probe.POINTS) - set(errors) - {"cleanup"})
        self.assertEqual(setup.call_count, 3)

    @patch.object(probe, "packets", return_value=[])
    def test_observer_failure_waits_for_inflight_request(self, _packets):
        pool = Mock()
        def lose_windows():
            self.fields["app"]["AXWindows"] = None
            return False
        pool.submit.return_value.done.side_effect = lose_windows
        pool.submit.return_value.result.return_value = ({}, False)
        with self.assertRaisesRegex(RuntimeError, "census unreadable"):
            probe.setup(self.it, pool, "apply", False)
        pool.submit.return_value.result.assert_called_once()

    @patch.object(probe.time, "sleep")
    def test_display_menu_waits_for_owner_but_rejects_another_popup(self, _sleep):
        self.tree["mode"] = ["menu"]
        self.fields.update(mode=dict(AXParent="display"), display=dict(AXRole="AXGroup"))
        self.fields["menu"] = dict(AXRole="AXMenu")
        _sleep.side_effect = lambda _: self.fields["menu"].update(AXParent="mode")
        self.assertEqual(probe.display_menu(self.it, "mode"), ("menu", "mode"))
        self.fields["menu"]["AXParent"] = "display"  # the group around the popup (LB-243)
        self.assertEqual(probe.display_menu(self.it, "mode"), ("menu", "mode"))
        self.fields["other"] = dict(AXRole="AXPopUpButton", AXDescription="Display Mode", AXWindow="foreign")
        self.fields["menu"]["AXParent"] = "other"
        with self.assertRaisesRegex(RuntimeError, "menu not owned"):
            probe.display_menu(self.it, "mode")

    def test_refresh_requires_unique_live_display_parent_in_pinned_window(self):
        self.tree["mode"] = ["menu"]
        self.fields["mode"] = dict(AXParent="display")
        self.fields["menu"] = dict(AXRole="AXMenu", AXParent="new")
        self.fields["new"] = dict(AXRole="AXPopUpButton", AXDescription="Display Mode", AXWindow="window")
        self.fields["app"]["AXFocusedWindow"] = "window"
        self.tree["bar"].append("new")
        self.assertEqual(probe.display_menu(self.it, "mode"), ("menu", "new"))
        self.it.ax.perform.assert_not_called()

    @patch.object(probe.time, "sleep")
    def test_display_waits_for_both_menu_witnesses(self, _sleep):
        self.it.popup_windows.side_effect = [[("popup", 123, 7)], [], []]
        with patch.object(probe, "display_candidates", side_effect=[[], ["replacement"], []]) as read:
            probe.wait_display_release(self.it, "mode", "before")
        self.assertEqual(read.call_count, 3)
        self.it.ax.perform.assert_not_called()

    @patch.object(probe.time, "sleep")
    @patch.object(probe, "display_candidates")
    def test_fixture_beats_display_and_restore(self, candidates, _sleep):
        candidates.side_effect = lambda it, popup, offset: self.tree.get(popup, [])
        it = self.it
        self.fields["app"]["AXFocusedWindow"] = "window"
        self.tree["bar"].extend(["mode", "position"])
        self.fields.update(mode=dict(AXRole="AXPopUpButton", AXDescription="Display Mode", AXValue="Beats & Project"),
                           position=dict(AXRole="AXGroup", AXDescription="Playhead Position"),
                           menu=dict(AXRole="AXMenu", AXParent="mode"),
                           beats=dict(AXRole="AXMenuItem", AXTitle="Beats", AXEnabled=True),
                           old=dict(AXRole="AXMenuItem", AXTitle="Beats & Project", AXEnabled=True))
        for name in ["bar", "beat", "division", "tick"]:
            self.fields["s"+name] = dict(AXRole="AXSlider", AXDescription=name, AXValue=1)
        self.tree["position"] = ["sbar", "sbeat"]
        self.tree["menu"] = ["old", "beats"]
        def perform(node, action):
            if action == "AXShowMenu":
                self.tree["mode"] = ["menu"]
            elif action == "AXPress":
                self.tree["mode"] = []
                self.fields["mode"]["AXValue"] = self.fields[node]["AXTitle"]
                self.tree["position"] = ["sbar", "sbeat"] + (["sdivision", "stick"] if node == "beats" else [])
            return 0
        it.ax.perform.side_effect = perform
        # One AXShowMenu per transition, even when tracking outlives AX.
        it.popup_windows.side_effect = [[("popup", 1, 5)], [], [("popup", 1, 6)], [], [], []]
        probe.ensure_beats(it)
        self.assertEqual(it.popup_windows.call_count, 4)
        self.assertEqual(self.fields["mode"]["AXValue"], "Beats")
        probe.restore_display(it)
        self.assertEqual(self.fields["mode"]["AXValue"], "Beats & Project")
        self.assertEqual([call.args for call in it.ax.perform.call_args_list],
                         [("mode", "AXShowMenu"), ("beats", "AXPress"),
                          ("mode", "AXShowMenu"), ("old", "AXPress")])

    @patch.object(probe.time, "sleep")
    @patch.object(probe, "focus")
    @patch.object(probe, "regions", return_value=[(3,), (3,)])
    @patch.object(probe, "text_refusal")
    def test_selection_scan_precedes_inline_rename(self, refusal, *_):
        it = self.it
        it.read_tracks_selected.return_value = [3]
        refusal.side_effect = lambda live, pool, field: probe.verify_internal_focus(live, "window", field)
        self.fields["app"].update(AXFocusedWindow="window", AXFocusedUIElement="play")
        self.fields["field"] = dict(AXRole="AXTextField", AXFocused=True, AXSelectedTextRange="range")
        self.fields.update(a=dict(AXSelected=True), b=dict(AXSelected=False))
        def scan(*args):
            self.fields["app"]["AXFocusedUIElement"] = "play"
            return [], ["a", "b"], [True, False]
        def rename(*args):
            self.fields["app"]["AXFocusedUIElement"] = "field"
        with patch.object(probe, "selection", side_effect=scan), patch.object(probe, "track_menu", side_effect=rename):
            probe.wrong_focus(it, None, [(3,), (3,)], "text_entry")
        refusal.assert_called_once_with(it, None, "field")

    def test_text_entry_needs_actual_focused_editor(self):
        self.fields["app"]["AXFocusedUIElement"] = "editor"
        self.fields["editor"] = dict(AXRole="AXTextField", AXFocused=True, AXWindow="window")
        self.assertFalse(probe.text_entry(self.it, "editor"))
        self.fields["editor"]["AXSelectedTextRange"] = "range"
        self.assertTrue(probe.text_entry(self.it, "editor"))
        self.fields["other"] = dict(AXRole="AXGroup")
        self.fields["app"]["AXFocusedUIElement"] = "other"
        self.assertFalse(probe.text_entry(self.it, "editor"))

    def test_packets_use_shared_timestamp_format_and_exclude_mcu(self):
        with TemporaryDirectory() as root:
            it = probe.Live.__new__(probe.Live)
            it.out = probe.Path(root)
            it.listener = Mock()
            it.listener.poll.return_value = None
            (it.out / "midi.txt").write_text("1538153049.2530835 BF627F\n1538173358.8873334 MCU:902E7F\n"
                                             "1538206175.8617916 BF237F\n1538206175.9410417 BF2300\n")
            self.assertEqual(probe.packets(it), ["BF627F", "BF237F", "BF2300"])

    @patch.object(probe.time, "sleep")
    @patch.object(probe, "packets", side_effect=[[], [], [], ["BF237F"]])
    def test_text_refusal_keeps_logic_editing_and_checks_silence(self, *_):
        it = self.it
        it.front.return_value = it.L.LOGIC_BUNDLE
        self.fields["app"].update(AXFocusedWindow="window", AXFocusedUIElement="field")
        self.fields["field"] = dict(AXRole="AXTextField", AXFocused=True, AXSelectedTextRange="range")
        it.call.return_value = (dict(write_attempted=False), True)
        with ThreadPoolExecutor(max_workers=1) as pool:
            probe.text_refusal(it, pool, "field")
            with self.assertRaisesRegex(RuntimeError, "BF237F"):
                probe.text_refusal(it, pool, "field")
            self.fields["app"]["AXFocusedUIElement"] = "play"
            with self.assertRaisesRegex(RuntimeError, "internal focus changed"):
                probe.text_refusal(it, pool, "field")
        self.assertEqual(it.call.call_count, 2)

    def test_nested_button_when_first_group_only_has_play(self):
        self.assertEqual(probe.click(self.it), 1)
        reading = self.it.note.call_args.kwargs["metronome"]
        self.assertIsNone(reading["legacy"])
        self.assertEqual(reading["direct_boxes"], [("Play", "0")])
        self.fields["click"]["AXValue"] = 0
        self.assertEqual(probe.click(self.it), 0)

    @patch.object(probe.time, "sleep")
    def test_no_inferred_bit(self, _sleep):
        for children, status, raw in [([], 0, 0), (["click", "click"], 0, 1),
                                      (["click"], -25204, None), (["click"], 0, 2)]:
            self.tree["group"] = children
            self.it.ax.f["AXUIElementCopyAttributeValue"] = lambda *_: (status, raw)
            with self.assertRaisesRegex(RuntimeError, "Split - Tracks"):
                probe.click(self.it)
        self.assertEqual(self.it.send.call_count, 4)

    @patch.object(probe, "packets", return_value=[])
    def test_consent_needs_no_metronome(self, _packets):
        self.it.call.return_value = (dict(error="consent_required", write_attempted=False), True)
        with ThreadPoolExecutor(max_workers=1) as pool:
            probe.setup(self.it, pool, "apply", False)
        self.it.call.assert_called_once_with("system.setup_midi_key_commands",
                                             {"mode": "apply"})
        self.it.window.assert_not_called()

    @patch.object(probe.time, "sleep")
    def test_focus_stops_at_inner_group(self, _sleep):
        self.it.inside.return_value = "content"
        for node, parent, role in [("content", "scroll", "AXGroup"), ("scroll", "a", "AXScrollArea"),
                                   ("a", "b", "AXSplitGroup"), ("b", "inner", "AXSplitGroup"),
                                   ("inner", "outer", "AXGroup")]:
            self.fields[node] = dict(AXParent=parent, AXRole=role)
        self.fields["app"]["AXFocusedUIElement"] = "inner"
        probe.focus(self.it)
        self.it.ax.set.assert_called_once_with("inner", "AXFocused", True)

    @patch.object(probe.time, "sleep")
    def test_combined_apply_requires_flip_and_restore(self, _sleep):
        reply = dict(bound_operations=["transport.toggle_metronome"], source_unverified_operations=["edit.split"])
        sent = ["BF627F", "BF627F", "BF6200", "BF627F", "BF6200", "BF237F"]
        for flip in (False, True):
            pool = Mock()
            def sample():
                self.fields["app"]["AXWindows"] = ["window", "setup"]
                self.fields["click"]["AXValue"] = int(not flip)
                return False
            def finish():
                self.fields["app"]["AXWindows"] = ["window"]
                self.fields["click"]["AXValue"] = 1
                return True
            steps = iter([sample, finish])
            pool.submit.return_value.done.side_effect = lambda: next(steps)()
            pool.submit.return_value.result.return_value = (reply, False)
            with patch.object(probe, "packets", side_effect=[[], sent]):
                if flip:
                    probe.setup(self.it, pool, "apply")
                else:
                    with self.assertRaises(RuntimeError):
                        probe.setup(self.it, pool, "apply")

    def test_wrong_focus_must_stay_in_the_same_window_and_field(self):
        self.fields["app"].update(AXFocusedWindow="window", AXFocusedUIElement="field")
        self.fields["field"] = dict(AXRole="AXTextField")
        probe.verify_internal_focus(self.it, "window", "field")
        with self.assertRaises(RuntimeError):
            probe.verify_internal_focus(self.it, "other", "field")
        with self.assertRaises(RuntimeError):
            probe.verify_internal_focus(self.it, "window", "editor")

    @patch.object(probe, "click", return_value=0)
    @patch.object(probe, "background")
    @patch.object(probe, "focus")
    @patch.object(probe, "regions")
    def test_repeat_split_preserves_first_pieces(self, regions, _focus, background, _click):
        def row(start, end):
            return (0, "verse", f"Region starts at {start} bars and ends at {end} bars, MIDI region.")
        before = [row(1, 2), row(2, 3), row(3, 5)]
        after = before[:2] + [row(3, 4), row(4, 5)]
        self.it.regions.return_value = ["first", "second", "target"]
        self.fields["first"] = self.fields["second"] = dict(AXSelected=False)
        self.fields["target"] = dict(AXSelected=True)
        regions.side_effect = [before, before, after, before, before, after[1:]]
        self.assertEqual(probe.split_once(self.it, None, before, before[-1], 0, move=True), after)
        background.assert_called_once_with(self.it, None, "edit.split", {}, ["BF237F", "BF2300"])
        with self.assertRaisesRegex(RuntimeError, "unrelated region changed"):
            probe.split_once(self.it, None, before, before[-1], 0, move=True)

    def test_server_configuration_is_scoped_to_each_launch(self):
        seen = []
        key = probe.SPLIT_PROJECT
        with patch.dict(probe.os.environ, {key: "/tmp/Inherited.logicx"}):
            self.it.start.side_effect = lambda: seen.append(probe.os.environ.get(key))
            probe.start_server(self.it)
            probe.start_server(self.it, "/tmp/Split.logicx")
            self.assertEqual(seen, [None, "/tmp/Split.logicx"])
            self.assertEqual(probe.os.environ[key], "/tmp/Inherited.logicx")

    @patch.object(probe, "launch_services_front", return_value='"pid"=42')
    def test_typist_wait_pumps_events_and_checks_the_owned_field(self, owner):
        it = self.it
        it.typist.pid = 42
        it.typist.poll.return_value = None
        it.ax.f["AXUIElementCreateApplication"] = lambda pid: f"app-{pid}"
        self.fields.update({"app-42": dict(AXFocusedWindow="typing", AXFocusedUIElement="field"),
                            "typing": dict(AXTitle="Recipe typing"),
                            "field": dict(AXRole="AXTextArea", AXWindow="typing")})
        front = it.AppKit.NSWorkspace.sharedWorkspace.return_value.frontmostApplication.return_value
        front.bundleIdentifier.return_value = "com.apple.python3"
        front.processIdentifier.return_value = 41
        def pump():
            front.processIdentifier.return_value = 42
        with patch.object(probe, "pump_events", side_effect=pump) as events:
            probe.bring_typist(it)
            events.assert_called_once()
        owner.return_value = '"pid"=41'
        self.assertFalse(probe.typist_state(it)["ready"])
        owner.return_value = '"pid"=42'
        self.fields["field"]["AXWindow"] = "elsewhere"
        self.assertFalse(probe.typist_state(it)["ready"])
        front.processIdentifier.return_value = 41
        self.fields["field"]["AXWindow"] = "typing"
        self.assertFalse(probe.typist_state(it)["ready"])

    def test_typist_timeout_reports_both_pids_and_window(self):
        it = self.it
        it.typist.pid = 42
        it.typist.poll.return_value = None
        it.ax.f["AXUIElementCreateApplication"] = lambda pid: "app"
        self.fields["app"]["AXFocusedWindow"] = "window"
        front = it.AppKit.NSWorkspace.sharedWorkspace.return_value.frontmostApplication.return_value
        front.processIdentifier.return_value = 41
        front.bundleIdentifier.return_value = "com.apple.python3"
        with patch.object(probe, "launch_services_front", return_value="pid=41"):
            with self.assertRaisesRegex(RuntimeError, "42.*41.*Split - Tracks"):
                probe.bring_typist(it, limit=0)

    @patch.object(probe, "tracks_page", return_value={"viewport": [562, 198, 1358, 104]})
    def test_diagnostic_includes_origin_and_window(self, _page):
        self.it.front.return_value = "com.apple.logic10"
        try:
            raise ValueError("sample")
        except ValueError as error:
            detail = probe.failure(self.it, error)
        self.assertRegex(detail, r"test_probe_1516.py:\d+ .*sample.*Split - Tracks")
        self.assertIn('"viewport": [562, 198, 1358, 104]', detail)
