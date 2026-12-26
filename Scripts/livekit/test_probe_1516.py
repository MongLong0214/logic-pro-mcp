"""Offline regressions for the #1516 observer. No native application is needed."""
from concurrent.futures import ThreadPoolExecutor
from unittest import TestCase
from unittest.mock import Mock, patch

import logic_live_ax as L
import probe_1516 as probe


class ObserverTests(TestCase):
    def setUp(self):
        self.it = Mock(L=L)
        self.it.window.return_value = "window"
        self.it.app.return_value = "app"
        self.tree = {"window": ["bar"], "bar": ["play", "group"], "group": ["click"]}
        self.fields = {
            "app": {"AXWindows": ["window"]},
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

    def test_typist_wait_pumps_events_and_checks_the_owned_field(self):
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
