"""Read synthetic SMFs and simulate the Logic driver without opening a DAW."""
import contextlib
import io
from hashlib import sha256
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

try:
    import mido
except ImportError:
    mido = None

from Scripts.verify.live import score_fixture

if sys.platform == "darwin":
    from Scripts.verify.live import score_reopen as live


@unittest.skipUnless(mido, "live MIDI parser")
class LaneTests(unittest.TestCase):
    def test_cc11_must_follow_each_note_channel(self):
        with tempfile.TemporaryDirectory() as directory:
            for part in (1, 2):
                path = Path(directory) / f"parts-{part}.mid"
                score_fixture.generate(path)
                doc = mido.MidiFile(path)
                for event in doc.tracks[part]:
                    if event.type == "control_change":
                        event.channel = 15
                doc.save(path)
                with self.assertRaisesRegex(ValueError, "expression channel"):
                    score_fixture.verify_midi(path, "first")

    def test_note_off_must_release_the_original_channel(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "parts.mid"
            score_fixture.generate(path)
            doc = mido.MidiFile(path)
            note_off = next(event for event in doc.tracks[1] if event.type == "note_off")
            note_off.channel += 1
            doc.save(path)
            with self.assertRaisesRegex(ValueError, "release"):
                score_fixture.verify_midi(path, "first")

    def test_preserving_note_counts_does_not_permit_a_swap(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "parts.mid"
            score_fixture.generate(path)
            score_fixture.verify_midi(path, "first")
            doc = mido.MidiFile(path)
            lead, bass = doc.tracks[1:]
            # Keep the control changes at their original absolute times.
            for lane, changes in [(lead, [(4320, 480), (5760, 1560)]),
                                  (bass, [(480, 4320), (1560, 5760)])]:
                absolute, events = 0, []
                for message in lane:
                    absolute += message.time
                    target = absolute
                    if message.type in ("note_on", "note_off") and message.note in (43, 69):
                        target = dict(changes)[absolute]
                        message.note = 43 if lane is lead else 69
                        if message.type == "note_on":
                            message.velocity = 82 if lane is lead else 96
                    events.append((target, message))
                lane.clear()
                previous = 0
                for at, message in sorted(events, key=lambda item: item[0]):
                    lane.append(message.copy(time=at - previous))
                    previous = at
            doc.save(path)
            with self.assertRaisesRegex(ValueError, "note"):
                score_fixture.verify_midi(path, "first")


@unittest.skipUnless(sys.platform == "darwin" and mido, "Logic qualification dependencies")
class DriverTests(unittest.TestCase):
    def setUp(self):
        private = tempfile.TemporaryDirectory()
        self.addCleanup(private.cleanup)
        self.root = Path(private.name).resolve()
        with patch.object(live.Host, "__init__", return_value=None):
            fixture = live.Qualification(self.root, Mock())
        self.job = fixture
        fixture.ax = Mock()
        fixture.ax.same.side_effect = lambda a, b: a == b

    def test_transient_ax_read_is_retried_inside_the_deadline_only(self):
        job = self.job
        job.check_lane, job.host = Mock(), Mock()
        job.host.isTerminated.return_value = False
        for code in (-25204, -25202):
            # Busy once, then Logic answers: the wait passes on the real answer.
            job.ax.value.reset_mock()
            job.ax.value.side_effect = [dict(status=code, value=None), dict(status=0, value=True)]
            with patch.object(live.time, "sleep"):
                self.assertTrue(live.wait(lambda: job.active() or True, "front"))
            self.assertEqual(job.ax.value.call_count, 2)
            # Busy until the deadline: fail closed, never a pass.
            job.ax.value.side_effect = None
            job.ax.value.return_value = dict(status=code, value=None)
            with patch.object(live.time, "sleep"), patch.object(
                    live.time, "monotonic", side_effect=range(0, 1000, 4)), \
                    self.assertRaisesRegex(TimeoutError, f"front .*{code}"):
                live.wait(lambda: job.active() or True, "front")
            # Outside a wait the same read is a failure, not a retry.
            with self.assertRaises(live.TransientRead):
                job.active()
            job.ax.value.return_value = None
        job.ax.value.side_effect = None
        job.ax.value.return_value = dict(status=-25200, value=None)
        with patch.object(live.time, "sleep"), self.assertRaisesRegex(RuntimeError, "read Frontmost -25200"):
            live.wait(lambda: job.active() or True, "front")

    def test_transient_window_list_is_retried_by_the_waiting_reader(self):
        job = self.job
        job.polling_new = False
        answers = [dict(status=-25204, elements=None)] * 4 + [dict(status=0, elements=[])]
        job.ax.elements.side_effect = answers
        with patch.object(live.time, "sleep"):
            self.assertEqual(live.wait(lambda: job.inventory() == [], "inventory"), True)

    def test_host_locale_requires_catalog_track_menu(self):
        job = self.job
        job.ax.copy.return_value = (0, 50)
        job.find = Mock(return_value=[1])
        self.addCleanup(setattr, live, "language", live.language)
        job.value = Mock(return_value="Spur")
        with self.assertRaisesRegex(RuntimeError, "unsupported host locale"):
            job.require_locale()
        for title, language in (("Track", "en"), ("트랙", "ko")):
            job.value.return_value = title
            job.require_locale()
            self.assertEqual(live.language, language)
        for key in ("trackContentExplicit", "trackHeadersDescription", "trackSoloButton",
                    "trackMuteButton", "arrangeWindowTitleSuffix"):
            self.assertRegex(live.korean(key), "[가-힣]")

    def test_destination_must_still_match_at_confirmation(self):
        job = self.job
        job.dialog, job.modal_owner = Mock(return_value=11), Mock()
        job.set, job.press = Mock(), Mock()
        job.one = lambda *a, ident=None: ident
        wrong = (job.root / "other" / job.root.name).as_uri()
        urls = iter([job.root.as_uri()] * 3 + [wrong])
        job.value = lambda e, k: next(urls) if k == "URL" else "mix"
        with patch.object(live.time, "sleep"), self.assertRaisesRegex(RuntimeError, "destination"):
            job.panel(job.root / "mix.wav", "Save")
        job.press.assert_not_called()

    def test_replaced_or_unfocused_folder_field_never_confirms(self):
        job = self.job
        job.press, job.modal_owner, job.hid_key = Mock(), Mock(), Mock()
        for field, focused in [(44, 1), (33, 0)]:
            job.one = Mock(return_value=field)
            job.value = lambda e, k: focused if k == "Focused" else str(job.root)
            with self.assertRaisesRegex(RuntimeError, "path field"):
                job.confirm_path(11, 33, str(job.root))
        job.press.assert_not_called()
        job.hid_key.assert_not_called()

    def test_patch_search_rechecks_lead_before_assignment(self):
        job = self.job
        job.select_lead, job.current, job.press = Mock(), Mock(), Mock()
        job.tracks = Mock(return_value=11)
        job.lanes = Mock(return_value={"lead": (1, 2), "bass": (3, 4)})
        job.find = lambda parent, role, *a, **kw: [role]
        job.one = lambda parent, role, *a, **kw: parent
        job.children = Mock(return_value=[55])
        job.value = lambda e, k: {"TextField": "AXSearchField", "StaticText": "Solid Soul Electric Bass"}.get(e, 1)
        for changed in (1, 2, 3, 4):
            job.set = Mock()
            job.flag = lambda e, *a: (e in (1, 2)) != (e == changed)
            with patch.object(live.time, "sleep"), self.assertRaisesRegex(RuntimeError, "lead focus"):
                job.replace_patch()
            job.set.assert_called_once_with("TextField", "Solid Soul Electric Bass")

    def test_every_korean_text_of_the_driver_has_an_english_one(self):
        source = Path(live.__file__).read_text(encoding="utf-8")
        texts = {t for t in re.findall(r'"([^"\n]*[가-힣][^"\n]*)"', source.split("class Window", 1)[1])
                 if not t.startswith("Read-only")} - {"노트", "음표"}  # listed beside "Note" where they are compared
        self.assertGreater(len(texts), 30)
        with patch.object(live, "language", "en"):
            self.assertEqual([t for t in texts if re.search("[가-힣]", live.ui(t))], [])
            self.assertTrue(live.shows("Tracks Header", "트랙 헤더"))
            self.assertFalse(live.shows("Track", "트랙 콘텐츠"))
            # As English Logic showed them (evidence/2026-12-12-en-US-navigation.census.jsonl, live runs of 2026-12-31).
            for text, shown in (("44.1kHz", "44.1 kHz"), ("24비트", "24-bit"), ("인터리브", "Interleaved"), ("WAVE", "WAVE")):
                self.assertEqual(live.ui(text), shown)
            self.assertEqual([live.label(key) for key in (
                "trackContentExplicit", "trackHeadersDescription", "trackSoloButton", "trackMuteButton",
                "arrangeWindowTitleSuffix")], ["Tracks contents", "Tracks header", "Solo", "Mute", "Tracks"])
            for name, spec in live.COMMANDS.items():
                self.assertEqual(len(spec["path"]), len(live.menu_entry(name)["path"]))
                self.assertNotRegex("".join(live.menu_entry(name)["path"]), "[가-힣]")

    def command_fixture(self, name):
        job = self.job
        spec = live.COMMANDS[name]
        bar = list(range(10, 22))
        selected = bar[spec["bar"]]
        tree = {1: bar, selected: [22]}
        attributes = {v: dict(Role="AXMenuBarItem") for v in bar}
        attributes.update({1: dict(Role="AXMenuBar"), 50: dict(Role="AXWindow", Main=True)})
        attributes[selected]["Title"] = spec["path"][0]
        attributes[22] = dict(Role="AXMenu")
        parent = 22
        for title in spec["path"][1:]:
            leaf = parent + 1
            tree[parent] = [leaf]
            attributes[leaf] = dict(Role="AXMenuItem", Title=title)
            parent = leaf + 1
            attributes[parent] = dict(Role="AXMenu")
            tree[leaf] = [parent]
        tree[leaf] = []
        attributes[leaf].update(Identifier=spec["identifier"], Enabled=True)
        job.active, job.current, job.press = Mock(), Mock(), Mock()
        job.tracks, job.tracks_key = Mock(return_value=50), Mock(return_value=True)
        job.ax.copy.return_value = (0, 1)
        job.ax.elements.side_effect = lambda e, key: dict(status=0, elements=tree.get(e, []))
        job.value = lambda e, k: attributes[e].get(k)
        return tree, attributes, leaf

    def test_reopened_edit_populates_after_first_read(self):
        # Logic 13.0/7801 ko-KR census rows 158-159 and the decoy at 181.
        tree, attrs, leaf = self.command_fixture("select_all")
        self.assertEqual([attrs[k]["Title"] for k in (13, 23, 25)], ["편집", "선택", "모두"])
        self.assertEqual(attrs[leaf]["Identifier"], "selectAll:")
        attrs[31] = dict(Role="AXMenuItem", Title="트랙 선택")
        attrs[32] = dict(Role="AXMenu")
        attrs[33] = dict(Role="AXMenuItem", Title="모두", Identifier="localMenuItemAction:", Enabled=True)
        tree.update({31: [32], 32: [33]})
        reads = []
        def children(e, key):
            if e == 22:
                reads.append(e)
                return dict(status=0, elements=[31] if len(reads) == 1 else [31, 23])
            return dict(status=0, elements=tree.get(e, []))

        self.job.ax.elements.side_effect = children
        self.job.tracks_key.side_effect = [False, True, True, True]
        with patch.object(live.time, "sleep"):
            self.job.menu("select_all", window=50)
        self.assertEqual(len(reads), 2)
        self.job.press.assert_called_once_with(leaf)

    def test_shared_command_waits_for_complete_bar_and_rejects_permanent_shift(self):
        tree, _, leaf = self.command_fixture("new")
        full = tree[1]
        tree[1] = full[1:]
        with patch.object(live.time, "sleep", side_effect=lambda _: tree.update({1: full})) as pause:
            self.job.menu("new", window=50)
        pause.assert_called_once()
        self.job.press.assert_called_once_with(leaf)
        self.job.press.reset_mock()
        for bar in (full[1:], [full[2]]):
            tree[1] = bar
            with self.subTest(bar=bar), patch.object(live.time, "monotonic", side_effect=[0, 10]), \
                    self.assertRaisesRegex(TimeoutError, "menu not ready"):
                self.job.menu("new", window=50)
            self.job.press.assert_not_called()

    def test_disabled_item_with_open_editor_is_settled_with_return(self):
        _, attrs, leaf = self.command_fixture("new")
        attrs[leaf]["Enabled"] = 0
        keys = []
        job = self.job
        job.editing = Mock(side_effect=[True])
        job.flag = Mock(side_effect=lambda e, k="Value": bool(keys) if (e, k) == (leaf, "Enabled") else job.value(e, k))
        job.send_key_code = Mock(side_effect=keys.append)
        with patch.object(live.time, "sleep"):
            job.menu("new", window=50)
        self.assertEqual(keys, [36])
        job.press.assert_called_once_with(leaf)

    def test_disabled_item_without_editor_sends_no_keys(self):
        _, attrs, leaf = self.command_fixture("new")
        attrs[leaf]["Enabled"] = 0
        job = self.job
        job.editing = Mock(return_value=False)
        job.send_key_code = Mock()
        job.flag = Mock(side_effect=lambda e, k="Value": 0 if (e, k) == (leaf, "Enabled") else job.value(e, k))
        with patch.object(live.time, "sleep"), patch.object(live.time, "monotonic", side_effect=[0, 10]), \
                self.assertRaisesRegex(TimeoutError, "menu not ready"):
            job.menu("new", window=50)
        job.send_key_code.assert_not_called()
        job.press.assert_not_called()

    def test_export_probe_reads_enabled_states_and_never_raises(self):
        tree, attrs, leaf = self.command_fixture("export_midi")
        attrs[23]["Enabled"] = True
        attrs[leaf]["Enabled"] = False
        attrs[40] = dict(Role="AXMenuItem", Title="저장", Enabled=True)
        tree[22].append(40)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.job.probe("first")
            tree[22].remove(40)
            self.job.probe("first")
        lines = out.getvalue().splitlines()
        self.assertEqual(json.loads(lines[0].removeprefix("export probe ")),
                         dict(tag="first", export=True, item=False, save=True))
        broken = json.loads(lines[1].removeprefix("export probe "))
        self.assertEqual((broken["export"], broken["item"]), (True, False))
        self.assertIn("count 0", broken["error"])
        self.job.press.assert_not_called()
        self.job.ax.copy.side_effect = TimeoutError("qualification deadline")
        with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(TimeoutError):
            self.job.probe("first")

    def test_export_probes_before_menu_and_after_settle(self):
        _, attrs, leaf = self.command_fixture("export_midi")
        attrs[leaf]["Enabled"] = 0
        job = self.job
        keys = []
        job.editing = Mock(side_effect=[True])
        job.flag = Mock(side_effect=lambda e, k="Value": bool(keys) if (e, k) == (leaf, "Enabled") else job.value(e, k))
        job.send_key_code = Mock(side_effect=keys.append)
        order = Mock()
        job.probe = order.probe
        order.attach_mock(job.press, "press")
        with patch.object(live.time, "sleep"):
            job.menu("export_midi", window=50)
        call = unittest.mock.call
        self.assertEqual(order.mock_calls, [call.probe("settled"), call.press(leaf)])
        job.menu, job.panel = order.menu, Mock()
        job.validate_midi = Mock(return_value=0)
        job.validated["first.mid"] = "digest"
        order.reset_mock()
        with patch.object(live.time, "sleep"), contextlib.redirect_stdout(io.StringIO()):
            job.export("first")
        self.assertEqual(order.mock_calls, [call.probe("first"), call.menu("export_midi", window=50)])

    def test_command_selectors_and_complete_shared_paths(self):
        self.assertEqual(len(live.COMMANDS), 10)
        for name, spec in live.COMMANDS.items():
            with self.subTest(command=name):
                tree, attrs, leaf = self.command_fixture(name)
                if name in ("save_as", "select_all"):
                    attrs[leaf]["Title"] = "changed"
                self.job.menu(name, window=50)
                self.job.press.assert_called_once_with(leaf)
                self.job.press.reset_mock()
                tree[leaf - 1].append(leaf)
                with self.assertRaises(RuntimeError):
                    self.job.menu(name, window=50)
                tree[leaf - 1].pop()
                attrs[leaf]["Identifier"] = "different:"
                with patch.object(live.time, "monotonic", side_effect=[0, 10]), \
                        self.assertRaises((RuntimeError, TimeoutError)):
                    self.job.menu(name, window=50)
                self.job.press.assert_not_called()

    def test_command_wait_refuses_missing_disabled_and_wrong_scope(self):
        self.job.editing = Mock(return_value=False)
        for name in live.COMMANDS:
            for reason in ("missing", "disabled"):
                tree, attrs, leaf = self.command_fixture(name)
                if reason == "missing":
                    tree[22] = []
                else:
                    attrs[leaf]["Enabled"] = False
                with self.subTest(name=name, reason=reason), \
                        patch.object(live.time, "monotonic", side_effect=[0, 11]), \
                        self.assertRaisesRegex(TimeoutError, "menu not ready"):
                    self.job.menu(name, window=50)
                self.job.press.assert_not_called()
        self.command_fixture("select_all")
        self.job.tracks_key.side_effect = [True, False]
        with patch.object(live.time, "monotonic", side_effect=[0, 11]), self.assertRaises(TimeoutError):
            self.job.menu("select_all", window=50)
        self.job.press.assert_not_called()

    def test_mute_clicks_once_and_waits_for_both_readbacks(self):
        job = self.job
        job.lanes = Mock(return_value={"bass": (1, 2)})
        job.tracks = Mock(return_value=50)
        job.one = Mock(return_value=3)
        job.flag = Mock(return_value=False)
        job.click = Mock()
        job.press = Mock()
        job.current = Mock()
        job.value = Mock(side_effect=[1, "Bass", 1, "Bass, 음소거"])
        with patch.object(live.time, "sleep"):
            job.mute("bass", True)
        job.click.assert_called_once_with(50, 3)
        job.press.assert_not_called()
        job.value.side_effect = [0, "Bass, 음소거"]
        with patch.object(live.time, "monotonic", side_effect=[0, 10]), self.assertRaises(TimeoutError):
            job.mute("bass", True)
        job.value.side_effect = [1, "Bass"]
        with patch.object(live.time, "monotonic", side_effect=[0, 10]), self.assertRaises(TimeoutError):
            job.mute("bass", True)

    def test_bounce_targets_regions_when_export_leaves_table_focused(self):
        job = self.job
        job.tracks = Mock(return_value=50)
        job.lanes = Mock(return_value={"lead": (1, 2), "bass": (3, 4)})
        job.one = Mock(return_value=5)
        job.click = Mock()
        job.current = Mock()
        job.value = Mock(return_value=0)
        job.menu = Mock(side_effect=AssertionError("global selection"))
        selected = {2}
        job.flag = lambda e, key="Value": e in selected
        job.set = Mock(side_effect=lambda e, value, key: selected.add(e))
        job.select_all()
        job.set.assert_called_once_with(4, True, "Selected")
        job.click.assert_not_called()
        selected.clear()
        job.set.side_effect = None
        with self.assertRaisesRegex(RuntimeError, "bounce selection"):
            job.select_all()

    def test_timeout_distinguishes_tracks_from_edit_tree(self):
        for focused, why in [(False, "Tracks focus unavailable"), (True, "selector missing")]:
            tree, attrs, leaf = self.command_fixture("select_all")
            attrs[leaf]["Identifier"] = "wrong:"
            attrs[50] = dict(Role="AXWindow", Main=True)
            attrs[51] = dict(Role="AXLayoutArea")
            self.job.ax.copy.side_effect = lambda app, key: (0, {
                "AXFocusedWindow": 50, "AXFocusedUIElement": 51, "AXMenuBar": 1}[key])
            self.job.tracks_key.return_value = focused
            with patch.object(live.time, "monotonic", side_effect=[0, 11]), self.assertRaisesRegex(
                    TimeoutError, why) as result:
                self.job.menu("select_all", window=50)
            self.assertIn('"edit_children": 1', str(result.exception))
            self.assertIn('"focus_role": "AXLayoutArea"', str(result.exception))
            self.job.press.assert_not_called()

    def test_text_focus_and_non_key_windows_do_not_own_selection(self):
        job = self.job
        job.owned, job.document = 50, "fixture"
        job.current, job.one = Mock(), Mock(return_value=52)
        attrs = {50: {"Document": "fixture", "Main": 1}, 51: {"Role": "AXTextField"}}
        job.value = lambda e, k: attrs[e].get(k)
        job.ax.copy.side_effect = [(0, 48), (0, 50), (0, 51), (0, 50), (0, 51), (0, 52)]
        self.assertFalse(job.tracks_key(50))
        self.assertFalse(job.tracks_key(50))
        attrs[51]["Role"] = "AXLayoutArea"
        self.assertTrue(job.tracks_key(50))
        attrs[50]["Document"] = "other"
        with self.assertRaisesRegex(RuntimeError, "target changed"):
            job.tracks_key(50)

    def new_fixture(self, statuses):
        job = self.job
        job.existing = []
        job.host = Mock()
        job.host.isTerminated.return_value = False
        job.menu, job.press = Mock(), Mock()
        job.ax.elements.return_value = dict(status=0, elements=[31])
        job.find = Mock(return_value=[32])
        pending = iter(statuses)

        def read(element, name):
            if name == "AXFrontmost":
                return dict(status=next(pending), value=True)
            return dict(status=0, value={"AXRole": "AXWindow", "AXSubrole": "AXStandardWindow",
                                        "AXTitle": "무제 1 - 트랙"}.get(name))

        job.ax.value.side_effect = read
        return job

    def test_busy_after_new_polls_again_without_reissuing_new(self):
        for status in (-25204, -25205):
            with self.subTest(status=status), patch.object(live.time, "sleep") as sleep:
                job = self.new_fixture([status, status, 0])
                job.creating = True
                self.assertEqual(live.wait(job.poll_new_window, "empty project", 25).element, 31)
                self.assertEqual(sleep.call_count, 2)
                job.press.assert_not_called()
                self.assertFalse(job.polling_new)

    def test_busy_after_new_expires_at_original_deadline(self):
        job = self.new_fixture([-25204] * 4)
        with patch.object(live.time, "monotonic", side_effect=[0, 12, 24, 25.1]), \
                patch.object(live.time, "sleep"), self.assertRaisesRegex(TimeoutError, "empty project"):
            job.new_project()
        job.menu.assert_called_once_with("new")
        job.press.assert_not_called()
        self.assertFalse(job.polling_new)
        with self.assertRaisesRegex(RuntimeError, "Frontmost"):
            job.active()

    def test_new_restarts_window_snapshot_and_rechecks_lease(self):
        job = self.new_fixture([0, 0, 0])
        job.creating = True
        job.ax.elements.side_effect = [
            dict(status=-25204, elements=[81]), dict(status=-25205, elements=[]),
            dict(status=0, elements=[31]),
        ]
        with patch.object(live.time, "sleep") as sleep:
            self.assertEqual(live.wait(job.poll_new_window, "empty project", 25).element, 31)
        self.assertEqual(sleep.call_count, 2)
        self.assertEqual(job.check_lane.call_count, 3)
        job.find.assert_called_once_with(31, "Sheet", "새로운 트랙", depth=1)

    def test_new_does_not_retry_lost_focus_or_termination(self):
        job = self.new_fixture([])
        job.ax.value.side_effect = [dict(status=0, value=False), TimeoutError("qualification deadline")]
        with patch.object(live.time, "sleep") as sleep:
            with self.assertRaisesRegex(RuntimeError, "focus"):
                job.new_project()
            with self.assertRaisesRegex(TimeoutError, "qualification deadline"):
                job.poll_new_window()
            sleep.assert_not_called()
            self.assertFalse(job.polling_new)

    def test_ambiguous_reopen_keeps_residual_when_window_is_not_frontmost(self):
        job = self.job
        job.project.mkdir()
        job.active = Mock()
        job.existing = [21]
        job.ax.elements.return_value = dict(status=0, elements=[21, 24])
        job.value = lambda w, key: {
            "Role": "AXWindow", "Subrole": "AXStandardWindow", "Main": int(w == 21),
            "Document": job.project.as_uri() if w == 24 else "file:///other.logicx",
        }.get(key)
        job.close_project = Mock()
        with patch.object(live.subprocess, "run"), patch.object(live, "wait", side_effect=TimeoutError):
            with self.assertRaises(TimeoutError):
                job.open_project()
        with self.assertRaisesRegex(RuntimeError, "generated_project"):
            job.cleanup()
        job.close_project.assert_not_called()
        self.assertIn("generated_project", json.loads((self.root / "cleanup.json").read_text())["residual"])

    def test_parent_termination_requests_verifiable_cleanup(self):
        import signal
        job = self.job
        job.policy = "original"
        job.settings = Mock()
        before = signal.getsignal(signal.SIGTERM)
        def interrupted():
            handler = signal.getsignal(signal.SIGTERM)
            self.assertTrue(callable(handler))
            self.assertIsNot(handler, before)
            handler(signal.SIGTERM, None)
        job.new_project = interrupted
        with self.assertRaises(TimeoutError):
            job.run()
        self.assertIs(signal.getsignal(signal.SIGTERM), before)
        job.settings.assert_called_with(verify=True)
        self.assertEqual(json.loads((self.root / "cleanup.json").read_text())["residual"], [])
        self.assertFalse((self.root / "complete.json").exists())

    def test_bound_open_and_restore_policy_on_timeout(self):
        job = self.job
        job.project.mkdir()
        job.active = Mock()
        job.policy = "original"
        job.new_project = Mock()
        job.settings = Mock()
        job.ax.elements.return_value = dict(status=0, elements=[])
        with patch.object(live.subprocess, "run", side_effect=live.subprocess.TimeoutExpired("open", 15)) as call:
            with self.assertRaises((live.subprocess.TimeoutExpired, RuntimeError)):
                job.run()
        self.assertIn("timeout", call.call_args.kwargs)
        self.assertGreater(call.call_args.kwargs["timeout"], 0)
        self.assertLessEqual(call.call_args.kwargs["timeout"], 30)
        job.settings.assert_called_with(verify=True)
        self.assertIn("generated_project", json.loads((self.root / "cleanup.json").read_text())["residual"])
        self.assertFalse((self.root / "complete.json").exists())

    def test_obscured_control_never_posts_even_if_logic_stays_frontmost(self):
        job = self.job
        job.ax.app = 11
        job.ax.ax.AXUIElementCreateSystemWide.return_value = 22
        job.current = Mock()
        job.value = lambda *args: dict(x=0, y=0, w=10, h=10)
        def hit(root, x, y, result):
            result._obj.value = 33 if root == matching else 44
            return 0
        job.hit = hit
        with patch.object(live, "Quartz") as events, patch.object(live.time, "sleep"):
            for matching in (job.ax.app, 22):
                with self.assertRaisesRegex(RuntimeError, "obscured"):
                    job.click(5, 33)
            events.CGEventPost.assert_not_called()
            events.CGEventPostToPid.assert_not_called()
        released = [call.args[0] for call in job.ax.cf.CFRelease.call_args_list]
        self.assertIn(22, released)
        self.assertIn(44, released)

    def test_seal_rejects_an_export_replaced_after_validation(self):
        self.replaced_evidence("pitch.mid")

    def test_replacing_repeat_with_first_take_cannot_qualify(self):
        self.replaced_evidence("repeat-mix.wav")

    def test_earlier_capture_replaced_during_publication_is_rejected(self):
        self.replaced_evidence("first-mix.wav", during=True)

    def replaced_evidence(self, replaced, *, during=False):
        job = self.job
        job.menu = job.tracks = job.panel = Mock()
        def simulate():
            score_fixture.generate(job.source)
            job.validate_midi(job.source, "first")
            (job.root / "cleanup.json").write_text('{"residual":[],"failures":{}}')
            for name in ["initial-output.json", "initial-policy.json"]:
                (job.root / name).write_text("{}")
            for stage in ("first", "repeat", "pitch", "timing", "velocity", "instrument", "mute"):
                for part in ("mix", "lead", "bass"):
                    path = job.root / f"{stage}-{part}.wav"
                    data = path.name.encode()
                    path.write_bytes(data)
                    job.validated[path.name] = sha256(data).hexdigest()
            for stage in ("saved", "first", "pitch", "timing", "velocity", "instrument", "mute"):
                song = mido.MidiFile(job.source)
                song.ticks_per_beat = 480
                for lane in song.tracks:
                    for event in lane:
                        event.time //= 2
                        if lane is song.tracks[1] and event.type in ("note_on", "note_off"):
                            if stage == "pitch":
                                event.note += 1
                            if stage == "velocity" and event.type == "note_on":
                                event.velocity = 76
                            if stage == "timing" and event.type == "note_on":
                                event.time += 30
                        if stage == "timing" and lane is song.tracks[1] and event.type == "control_change" and event.time:
                            if event.time != 1920:
                                event.time -= 30
                patch_name = "Solid Soul Electric Bass" if stage == score_fixture.INSTRUMENT else "Studio Grand"
                for track, name in zip(song.tracks[1:], (patch_name, "Epic Cloud Formation")):
                    track.insert(1, mido.MetaMessage("instrument_name", name=name))
                song.save(job.root / (stage + ".mid"))
                job.export(stage)
            if during:
                return
            if replaced.endswith(".mid"):
                (job.root / replaced).write_bytes((job.root / "first.mid").read_bytes())
            else:
                for part in ("mix", "lead", "bass"):
                    (job.root / f"repeat-{part}.wav").write_bytes((job.root / f"first-{part}.wav").read_bytes())
        output = io.StringIO()
        def claim(label, timeout, record):
            record["release"] = {"released": True}
            return contextlib.nullcontext(True)
        original = live.snapshot

        def snapshot(path):
            data = original(path)
            if during and path.name == "mute-bass.wav":
                (job.root / replaced).write_bytes(b"replaced")
            return data

        job.run = simulate
        with (patch.object(live.exclusive, "claim", claim), patch.object(live.tempfile, "mkdtemp", return_value=self.root),
              patch.object(live, "Qualification", return_value=job), patch.object(live.time, "sleep"),
              patch.object(live, "snapshot", snapshot),
              patch.object(sys, "argv", ["fixture", "--output-root", str(self.root)]),
              contextlib.redirect_stdout(output), self.assertRaisesRegex(RuntimeError, replaced)):
            live.main()
        self.assertNotIn("LOGIC_SCORE_E2E_", output.getvalue())
        self.assertFalse((job.root / "complete.json").exists())

    def test_capture_validates_and_hashes_the_same_sample_buffer(self):
        import wave
        import soundfile

        job = self.job
        job.bounce_dialog = Mock(return_value=11)
        job.configure = job.current = job.one = job.press = job.panel = Mock()
        job.project_front = Mock(return_value=7)
        job.modal_owner = Mock()
        path = job.root / "first-lead.wav"
        with wave.open(str(path), "wb") as out:
            out.setparams((2, 3, 44100, 338688, "NONE", "not compressed"))
            out.writeframes(bytes(338688 * 6))
        before = path.read_bytes()
        info = soundfile.info

        def swap(stream):
            result = info(stream)
            path.write_bytes(before[:-1] + b"x")
            return result

        with patch.object(soundfile, "info", swap), patch.object(live.time, "sleep"):
            job.bounce("first-lead")
        self.assertEqual(job.validated.get(path.name), sha256(before).hexdigest())
        self.assertNotEqual(job.validated.get(path.name), sha256(path.read_bytes()).hexdigest())

    def test_unreadable_windows_cannot_release_ownership(self):
        job = self.job
        job.tracks = job.project_front = Mock(return_value=34)
        job.menu = job.active = Mock()
        for status, elements in [(live.cfbridge.AX_NO_VALUE, None), (0, None),
                                 (live.cfbridge.AX_ATTRIBUTE_UNSUPPORTED, None), (0, {})]:
            with self.subTest(status=status, elements=elements), patch.object(live.time, "sleep"):
                job.owned = 34
                job.document = job.project.as_uri()
                job.ax.elements.return_value = dict(status=status, elements=elements)
                with self.assertRaisesRegex(RuntimeError, "Windows"):
                    job.close_project()
                self.assertEqual(job.owned, 34)
                self.assertEqual(job.document, job.project.as_uri())
                self.assertLessEqual(job.ax.elements.call_count, 5)
                job.ax.elements.reset_mock()
        job.ax.elements.return_value = dict(status=0, elements=[])
        job.close_project()
        self.assertIsNone(job.owned)
        self.assertIsNone(job.document)

    def test_inventory_cannot_turn_the_termination_deadline_into_an_empty_list(self):
        job = self.job
        job.owned, job.document = 34, job.project.as_uri()
        job.tracks = job.project_front = Mock(return_value=34)
        job.menu = job.active = Mock()
        empty = dict(status=0, elements=[])
        job.ax.elements.side_effect = [TimeoutError("deadline"), empty, empty]
        with patch.object(live.time, "sleep"), self.assertRaisesRegex(TimeoutError, "deadline"):
            job.close_project()
        self.assertEqual(job.ax.elements.call_count, 1)
        self.assertEqual((job.owned, job.document), (34, job.project.as_uri()))

    def test_stale_main_cannot_authorize_panel_confirmation_or_output_restoration(self):
        job = self.job
        job.owned, job.document, job.existing = 22, job.project.as_uri(), [33]
        job.active, job.press, job.set = Mock(), Mock(), Mock()
        job.bounce_dialog = job.dialog = Mock(return_value=11)
        job.bounce_defaults, job.last_stage = {"295": "initial"}, "test"
        attrs = {(11, "Subrole"): "AXDialog", (11, "Modal"): 1, (22, "Main"): 1, (33, "Main"): 0,
                 (22, "Document"): job.document, (33, "Document"): "file:///other.logicx",
                 ("where", "URL"): job.root.as_uri(), ("name", "Value"): "first-mix"}
        job.value = lambda w, key: attrs.get((w, key), {
            "Role": "AXWindow", "Subrole": "AXStandardWindow",
        }.get(key))
        windows = dict(status=0, elements=[11, 22, 33])
        job.ax.elements.return_value = windows

        def other_first(*args):
            windows["elements"] = [11, 33, 22]

        def control(w, role, *args, ident=None):
            if ident == "OKButton":
                other_first()
            return {"where popup": "where", "saveAsNameTextField": "name"}.get(ident, "button")

        job.one, job.configure = control, Mock(side_effect=other_first)
        with patch.object(live.time, "sleep"), self.assertRaisesRegex(RuntimeError, "owner"):
            job.panel(job.root / "first-mix.wav", "바운스")
        job.set.assert_called_once()
        job.press.assert_not_called()
        windows["elements"] = [11, 22, 33]
        with self.assertRaisesRegex(RuntimeError, "owner"):
            job.restore_output()
        job.configure.assert_called_once_with(11, True)
        job.press.assert_not_called()
        self.assertTrue(job.bounce_defaults)

    def test_an_unidentified_remaining_window_does_not_prove_closure(self):
        job = self.job
        job.tracks = job.project_front = Mock(return_value=34)
        job.menu = job.active = Mock()
        job.existing = [44]
        job.ax.elements.return_value = dict(status=0, elements=[44])
        for role, subrole, document in [
            ("AXButton", "AXStandardWindow", "file:///other.logicx"),
            ("AXWindow", None, "file:///other.logicx"),
            ("AXWindow", "AXStandardWindow", None),
            ("AXWindow", "AXStandardWindow", "not a document"),
            ("AXWindow", "AXStandardWindow", "file:///"),
            ("AXWindow", "AXStandardWindow", "file://remote/other.logicx"),
            ("AXWindow", "AXStandardWindow", "file:///other.logicx%00"),
            ("AXWindow", "AXStandardWindow", "file:///other.logicx?query"),
            ("AXWindow", "AXStandardWindow", "file:///bad-%zz.logicx"),
            ("AXWindow", "AXStandardWindow", 3),
        ]:
            with self.subTest(role=role, subrole=subrole, doc=document), patch.object(live.time, "sleep"):
                job.owned, job.document = 34, job.project.as_uri()
                attrs = {"Role": role, "Subrole": subrole, "Document": document, "Main": 0}
                job.value = lambda element, key: attrs.get(key)
                with self.assertRaisesRegex(RuntimeError, "Windows|document"):
                    job.close_project()
                self.assertEqual((job.owned, job.document), (34, job.project.as_uri()))
                self.assertLessEqual(job.ax.elements.call_count, 4)
                job.ax.elements.reset_mock()
        attrs.update(Role="AXWindow", Subrole="AXStandardWindow", Document="file:///other.logicx")
        job.owned, job.document = 34, job.project.as_uri()
        job.close_project()
        self.assertEqual((job.owned, job.document), (None, None))

    def test_dialog_belongs_to_first_standard_document_even_when_main_lags(self):
        job = self.job
        job.active, job.press = Mock(), Mock()
        job.owned, job.document, job.existing = 22, job.project.as_uri(), [33]
        values = {(22, "Main"): 1, (33, "Main"): 0, (22, "Document"): job.document,
                  (33, "Document"): "file:///other.logicx", (11, "Identifier"): "save-panel",
                  (11, "Modal"): 1, (11, "Subrole"): "AXDialog"}
        def value(w, key):
            return values.get((w, key), {"Role": "AXWindow", "Subrole": "AXStandardWindow"}.get(key))
        job.value = value
        job.one = Mock(return_value=81)
        job.project_front = Mock(return_value=22)
        answer = dict(status=0, elements=[11, 22, 33])
        job.ax.elements.return_value = answer
        with self.subTest("owner in front"):
            job.modal_owner(11)
        answer["elements"] = [11, 33, 22]
        with self.subTest("unrelated document behind dialog"):
            with self.assertRaisesRegex(RuntimeError, "owner"):
                job.modal_owner(11)
        with self.subTest("recovery cannot press cancel on the other document"):
            with self.assertRaisesRegex(RuntimeError, "owner"):
                job.cancel_bounce(11)
        job.press.assert_not_called()
        answer["elements"] = [11, 22, 33]
        values[22, "Document"] = "file:///changed.logicx"
        with self.assertRaisesRegex(RuntimeError, "owner"):
            job.cancel_bounce(11)
        job.press.assert_not_called()

    def test_untitled_owner_can_import_and_save_before_it_has_a_document(self):
        job = self.job
        job.active = Mock()
        job.owned, job.document, job.existing = 22, None, []
        answer = dict(status=0, elements=[11, 22])
        job.ax.elements.return_value = answer
        attrs = {(11, "Subrole"): "AXDialog", (11, "Modal"): 1,
                 (22, "Main"): 0, (22, "Title"): "무제 7 - 트랙",
                 (33, "Main"): 0, (33, "Document"): "file:///other.logicx"}
        def value(w, key):
            return attrs.get((w, key), {"Role": "AXWindow", "Subrole": "AXStandardWindow"}.get(key))
        job.value = value
        for kind in ("open-panel", "save-panel"):
            with self.subTest(panel=kind):
                attrs[11, "Identifier"] = kind
                job.modal_owner(11)
        for windows, title in [([11, 22, 33], "무제 7 - 트랙"), ([11, 22], "Another")]:
            with self.subTest(windows=windows, title=title), patch.object(live.time, "sleep"):
                answer["elements"] = windows
                attrs[22, "Title"] = title
                with self.assertRaisesRegex(RuntimeError, "owner|Windows|document"):
                    job.modal_owner(11)

    def test_release_fixture_stays_behind_import_save_and_bounce(self):
        job = self.job
        job.active = Mock()
        job.find = Mock(return_value=[])
        job.owned, job.document, job.existing = 22, None, [33]
        uri = "file:///fixture.logicx"
        job.initial_documents = [(33, uri)]
        job.ax.elements.return_value = dict(status=0, elements=[11, 22, 33])
        attrs = {(11, "Subrole"): "AXDialog", (11, "Modal"): 1,
                 (22, "Main"): 0, (22, "Title"): "무제 7 - 트랙",
                 (33, "Main"): 0, (33, "Modal"): 0, (33, "Document"): uri}
        job.value = lambda w, k: attrs.get((w, k), {"Role": "AXWindow", "Subrole": "AXStandardWindow"}.get(k))
        for kind in ("open-panel", "save-panel"):
            attrs[11, "Identifier"] = kind
            job.modal_owner(11)
        attrs[22, "Main"] = 1
        attrs[11, "Identifier"] = "tempo"
        job.modal_owner(11)
        attrs[22, "Main"] = 0
        attrs[22, "Document"] = job.document = job.project.as_uri()
        attrs[11, "Identifier"] = "_NS:1217"
        job.pending_bounce = 11
        job.modal_owner(11)
        for key, value in [("Main", 1), ("Modal", 1), ("Document", "file:///changed.logicx")]:
            with patch.dict(attrs, {(33, key): value}), self.assertRaises(RuntimeError):
                job.modal_owner(11)
        job.find.return_value = [44]
        with self.assertRaises(RuntimeError):
            job.modal_owner(11)

    def test_save_does_not_reread_the_document_after_matching_the_package(self):
        job = self.job
        job.active, job.lanes, job.menu, job.press = Mock(), Mock(), Mock(), Mock()
        job.saved, job.tracks = Mock(return_value=True), Mock(return_value=22)
        job.export, job.close_project = Mock(), Mock()
        job.existing, job.existing_documents = [], set()
        job.ax.elements.return_value = dict(status=0, elements=[22])
        docs = Mock(side_effect=[job.project.as_uri(), "file:///different.logicx"])
        # The sheet opens with Audio chosen: the MIDI group is not selected, its own radio button still reads 1.
        state = {"sheet": True, "saved": False, "midi": "MIDI, 소프트웨어 악기"}
        def value(w, key):
            if key == "Document":
                return docs() if state["saved"] else None
            return {"Title": "무제 7 - 트랙", "Main": 1, "Role": "AXWindow",
                    "Subrole": "AXStandardWindow", "Value": 1,
                    "Description": state["midi"]}.get(key)
        job.value = value
        group_role = "Group"  # AX role suffix
        job.find = lambda w, role, *a, **kw: [55] if role == group_role or state["sheet"] else []
        job.one = lambda w, role, *a, **kw: 66 if role == "Button" else 55
        job.press.side_effect = lambda button: state.update(
            {"sheet": False} if button == 66 else {"midi": "MIDI, 소프트웨어 악기, 선택됨"})
        job.panel = lambda path, *a, **kw: state.update(saved=path == job.project)
        with patch.object(live.time, "sleep"):
            job.new_project()
        self.assertEqual((job.owned, job.document), (22, job.project.as_uri()))
        self.assertEqual(docs.call_count, 1)
        job.export.assert_called_once_with("saved")
        job.close_project.assert_called_once_with(clean_only=True)

    def test_reopen_and_recovery_bind_the_document_that_passed_verification(self):
        job = self.job
        job.project.mkdir()
        job.active, job.lanes, job.close_project = Mock(), Mock(), Mock()
        job.existing = []
        job.ax.elements.return_value = dict(status=0, elements=[22])
        for recovery in (False, True):
            with self.subTest(recovery=recovery), patch.object(live.subprocess, "run"), patch.object(live.time, "sleep"):
                job.owned, job.document, job.open_pending = None, None, recovery
                docs = Mock(side_effect=[job.project.as_uri(), "file:///unrelated.logicx"])
                def value(w, key):
                    if key == "Document":
                        return docs()
                    return {"Role": "AXWindow", "Subrole": "AXStandardWindow", "Main": 1}.get(key)
                job.value = value
                if recovery:
                    job.cleanup()
                else:
                    job.open_project()
                self.assertEqual((job.owned, job.document), (22, job.project.as_uri()))
                self.assertEqual(docs.call_count, 1)

    def test_missing_solo_flag_is_not_proof_of_solo_off(self):
        job = self.job
        job.tracks = Mock(return_value="window")
        job.one = lambda parent, role, name, **kw: name
        rows = ["A", "B"]
        children = {"트랙 헤더": rows, "트랙 콘텐츠": rows, "A": ["QA1750Lead"], "B": ["QA1750Bass"]}
        job.find = lambda parent, *args, **kw: children[parent]
        job.value = lambda element, attr: element if attr == "Description" else None
        with self.assertRaisesRegex(RuntimeError, "solo"):
            job.lanes()

    def test_document_switch_before_bounce_and_panel_confirmation(self):
        for phase in ("configuration", "confirmation", "panel"):
            with self.subTest(phase=phase), patch.object(live.time, "sleep"):
                job = self.job
                job.active = Mock()
                job.existing = [33]
                job.initial_documents = [(33, "file:///other.logicx")]
                job.owned = 22
                job.document = job.project.as_uri()
                job.ax.elements.return_value = dict(status=0, elements=[11, 22, 33])
                job.dialog = job.bounce_dialog = Mock(return_value=11)
                job.press = Mock(side_effect=AssertionError("wrong document"))
                switched = phase == "configuration"

                def value(element, key):
                    nonlocal switched
                    if key == "Role":
                        return "AXWindow"
                    if key == "Subrole":
                        return "AXDialog" if element == 11 else "AXStandardWindow"
                    if key == "Modal":
                        return int(element == 11)
                    if key == "Main":
                        return int(element == (33 if switched else 22))
                    if key == "Document":
                        return {22: job.document, 33: "file:///other.logicx"}.get(element)
                    if element == "where":
                        return job.root.as_uri()
                    if element == "output_field":
                        return "first-mix"
                    return None

                def control(parent, role, *args, **kwargs):
                    nonlocal switched
                    ident = kwargs.get("ident")
                    if ident == "where popup":
                        return "where"
                    if ident == "saveAsNameTextField":
                        return "output_field"
                    if ident == "OKButton":
                        switched = True
                    return "confirm"

                def configure(*args):
                    nonlocal switched
                    if phase == "configuration":
                        raise AssertionError("wrong document configured")
                    switched = True
                job.one = control
                job.value = value
                job.configure = configure
                job.set = Mock()
                with self.assertRaisesRegex(RuntimeError, "owner"):
                    if phase == "panel":
                        job.panel(job.root / "first-mix.wav", "바운스")
                    else:
                        job.bounce("first-mix")
                job.press.assert_not_called()

    def test_native_panel_can_disable_only_the_single_verified_document(self):
        job = self.job
        job.active = Mock()
        job.existing = []
        job.owned = 22
        job.document = job.project.as_uri()
        job.ax.elements.return_value = dict(status=0, elements=[11, 22])
        values = {(22, "Document"): job.document, (22, "Main"): 0,
                  (11, "Modal"): 1, (11, "Identifier"): "save-panel",
                  (33, "Document"): "file:///other.logicx"}
        for w in (11, 22, 33):
            values[w, "Role"] = "AXWindow"
            values[w, "Subrole"] = "AXDialog" if w == 11 else "AXStandardWindow"
        job.value = lambda w, key: values.get((w, key))
        with self.subTest("only owned project"):
            job.modal_owner(11)
        for windows, changes in [
            ([11, 33], {}), ([11, 22, 33], {}), ([11, 22, 22], {}),
            ([11, 22], {(22, "Main"): None}), ([11, 22], {(11, "Modal"): 0}),
            ([11, 22], {(11, "Identifier"): "unrelated"}),
            ([11, 22], {(22, "Document"): "file:///swapped.logicx"}),
            ([11, 22, 33], {(22, "Main"): 1, (33, "Main"): 1}),
            ([11, 22, 33], {(22, "Main"): 1, (33, "Document"): "file:///other.logicx"}),
        ]:
            with self.subTest(windows=windows, changes=changes), patch.object(live.time, "sleep"):
                job.ax.elements.return_value = dict(status=0, elements=windows)
                job.value = lambda w, key: {**values, **changes}.get((w, key))
                with self.assertRaisesRegex(RuntimeError, "owner|unreadable"):
                    job.modal_owner(11)

    def test_duplicate_normalized_region_identity(self):
        job = self.job
        job.tracks = Mock(return_value="window")
        job.one = lambda parent, role, name, **kw: name
        rows = ["A", "B"]
        children = {"트랙 헤더": rows, "트랙 콘텐츠": rows,
                    "A": ["QA1750Lead", "QA1750Lead, duplicate"], "B": ["QA1750Bass"]}
        job.find = lambda parent, *args, **kw: children[parent]
        job.value = lambda element, attr: element if attr == "Description" else 0
        with self.assertRaisesRegex(RuntimeError, "generated regions"):
            job.lanes()

    def test_failure_between_projects_cannot_skip_output_restoration(self):
        job = self.job
        job.settings = Mock()
        job.new_project = Mock()
        job.open_project = Mock(side_effect=RuntimeError("reopening failed"))
        job.bounce_defaults = {"295": "original", "710": "original"}
        job.project_front = Mock(return_value=False)
        with self.assertRaises(RuntimeError):
            job.run()
        self.assertGreaterEqual(job.open_project.call_count, 2)
        report = json.loads((self.root / "cleanup.json").read_text())
        self.assertIn("bounce_defaults", report["residual"])

    def test_lost_lane_blocks_activation_before_the_first_ui_action(self):
        def claim(label, timeout, record):
            record["release"] = {"released": True}
            return contextlib.nullcontext(True)

        app = Mock()
        with (patch.object(live.exclusive, "claim", claim),
              patch.object(live.exclusive, "still_exclusive", return_value=False),
              patch.object(live, "NSRunningApplication") as hosts,
              patch.object(live, "installed_host"), patch.object(live.cfbridge, "AX"),
              patch.object(live.Host, "inventory", return_value=[]),
              patch.object(live.Host, "value", return_value=True),
              patch.object(live.Qualification, "run", side_effect=AssertionError("entered capture")),
              patch.object(sys, "argv", ["fixture", "--output-root", str(self.root)])):
            hosts.runningApplicationsWithBundleIdentifier_.return_value = [app]
            with self.assertRaisesRegex(RuntimeError, "live lane"):
                live.main()
        app.activateWithOptions_.assert_not_called()

    def test_failed_driver_never_announces_evidence(self):
        def claim(label, timeout, record):
            record["release"] = {"released": True}
            return contextlib.nullcontext(True)
        output = io.StringIO()
        self.job.run = Mock(side_effect=RuntimeError("restoration failed"))
        with (patch.object(live.exclusive, "claim", claim),
              patch.object(live, "Qualification", return_value=self.job),
              patch.object(sys, "argv", ["fixture", "--output-root", str(self.root)]),
              patch.object(live, "seal", return_value="unexpected") as seal,
              contextlib.redirect_stdout(output), self.assertRaisesRegex(RuntimeError, "^restoration failed$")):
            live.main()
        seal.assert_not_called()
        self.assertNotIn("LOGIC_SCORE_E2E_SHA256=", output.getvalue())
        self.assertNotIn("LOGIC_SCORE_E2E_DIR=", output.getvalue())
        self.assertEqual(list(self.root.rglob("complete.json")), [])

    def test_cleanup_waits_for_the_original_lane_before_any_recovery_action(self):
        job = self.job
        job.pending_save = (11, 22, 44)
        job.check_lane = Mock(side_effect=[live.LaneUnavailable("busy"), None])
        def resume():
            self.assertEqual(job.check_lane.call_count, 2)
            job.pending_save = None
        job.recover_private_save = Mock(side_effect=resume)
        with patch.object(live.time, "sleep"):
            job.cleanup()
        job.recover_private_save.assert_called_once()
        job.pending_save = (11, 22, 44)
        job.check_lane.side_effect = live.LaneUnavailable("busy")
        job.recover_private_save.reset_mock()
        with patch.object(live.time, "monotonic", side_effect=[0, 100]), self.assertRaises(TimeoutError):
            job.cleanup()
        job.recover_private_save.assert_not_called()

    def test_interrupted_first_save_resumes_only_the_bound_private_folder(self):
        uri = "file:///fixture.logicx"
        for windows in ([11, 22], [11, 22, 33]):
            with self.subTest(windows=windows):
                self.setUp()
                self._resume_private_save(windows, uri)

    def _resume_private_save(self, windows, uri):
        job = self.job
        job.owned, job.document, job.existing = 22, None, windows[2:]
        job.initial_documents = [(33, uri)]
        job.pending_save = (11, 22, 44)
        job.active = Mock()
        job.ax.elements.return_value = dict(status=0, elements=windows)
        attrs = {(11, "Subrole"): "AXDialog", (11, "Modal"): 1, (11, "Identifier"): "save-panel",
                 (22, "Main"): 0, (22, "Title"): "무제 7 - 트랙", (44, "Value"): str(job.root),
                 (55, "URL"): job.root.as_uri(), (44, "Focused"): 1,
                 (33, "Main"): 0, (33, "Modal"): 0, (33, "Document"): uri}
        job.value = lambda w, k: attrs.get((w, k), {"Role": "AXWindow", "Subrole": "AXStandardWindow"}.get(k))
        job.one = lambda window, role, **kw: 44 if role == "TextField" else 55
        job.find = Mock(return_value=[])
        job.press, job.panel, job.close_project = Mock(), Mock(), Mock()
        job.hid_key = Mock()
        job.saved = Mock(return_value=True)
        job.package_view = Mock(return_value=live.Window(22, "AXStandardWindow",
                                                          job.project.as_uri(), job.project))
        for pending, path in [((12, 22, 44), str(job.root)), ((11, 33, 44), str(job.root)),
                              ((11, 22, 42), str(job.root)), ((11, 22, 44), "/wrong")]:
            job.pending_save, attrs[44, "Value"] = pending, path
            with self.assertRaisesRegex(RuntimeError, "private_save"):
                job.cleanup()
            job.press.assert_not_called()
            job.hid_key.assert_not_called()
            job.panel.assert_not_called()
            job.close_project.assert_not_called()
        job.pending_save, attrs[44, "Value"] = (11, 22, 44), str(job.root)
        job.cleanup()
        job.hid_key.assert_called_once_with(36)
        job.panel.assert_called_once_with(job.project, "저장", package=True)
        job.close_project.assert_called_once_with()
        self.assertIsNone(job.pending_save)

    def test_cleanup_releases_only_recorded_bounce_before_closing(self):
        job = self.job
        job.owned, job.document, job.existing = 22, job.project.as_uri(), []
        job.pending_bounce = 11
        job.active = Mock()
        job.ax.elements.return_value = dict(status=0, elements=[11,22])
        attrs = {(11,"Subrole"): "AXDialog", (11,"Modal"): 1, (11,"Identifier"): "_NS:1217",
                 (22,"Document"): job.document, (22,"Main"): 0}
        job.value = lambda w,k: attrs.get((w,k), {"Role":"AXWindow","Subrole":"AXStandardWindow"}.get(k))
        job.one = Mock(return_value=77)
        job.press = Mock()
        job.project_front = Mock(return_value=22)
        job.close_project = Mock()
        job.cleanup()
        job.press.assert_called_once_with(77)
        job.close_project.assert_called_once()
        job.press.reset_mock()
        for dialog,ident,document in [(12,"_NS:1217",job.document), (11,"other",job.document),
                                     (11,"_NS:1217","file:///other.logicx")]:
            job.pending_bounce = dialog
            attrs[11,"Identifier"] = ident
            attrs[22,"Document"] = document
            with self.assertRaisesRegex(RuntimeError, "bounce_dialog"):
                job.cleanup()
            job.press.assert_not_called()

    def test_verify_output_in_a_second_dialog_before_forgetting_defaults(self):
        job = self.job
        job.last_stage = "timing"
        job.bounce_defaults = {"295": "initial", "710": "initial"}
        job.bounce = Mock()
        job.bounce_dialog = Mock(return_value="new dialog")
        job.configure = Mock(side_effect=RuntimeError("readback mismatch"))
        job.cancel_bounce = Mock()
        with self.assertRaisesRegex(RuntimeError, "readback mismatch"):
            job.restore_output()
        job.configure.assert_called_once_with("new dialog", verify=True)
        job.cancel_bounce.assert_called_once_with("new dialog")
        self.assertTrue(job.bounce_defaults)
        job.configure.side_effect = None
        job.restore_output()
        self.assertFalse(job.bounce_defaults)
        self.assertNotEqual(*(call.args[0] for call in job.bounce.call_args_list))

    def test_close_ignores_a_pathless_background_window_from_the_initial_inventory(self):
        job = self.job
        job.owned, job.document = 22, job.project.as_uri()
        job.existing = [33, 44]  # background project and its floating window
        background = live.Window(33, "AXStandardWindow", "file:///other.logicx", Path("/other.logicx"))
        floating = live.Window(44, "AXFloatingWindow", None, None)
        ours = live.Window(22, "AXStandardWindow", job.document, job.project)
        views = [[ours, background, floating]]
        job.tracks = Mock(return_value=22)
        job.untitled = Mock(return_value=False)
        job.active = Mock()
        job.menu = Mock(side_effect=lambda *a, **k: views.__setitem__(0, [background, floating]))
        job.inventory = lambda: views[0]
        with patch.object(live.time, "sleep"):
            job.close_project()
        self.assertIsNone(job.owned)
        # A new pathless window may still be this project: never treat it as gone.
        job.owned, job.document = 22, job.project.as_uri()
        views[0] = [ours, background, floating]
        job.menu = Mock(side_effect=lambda *a, **k: views.__setitem__(
            0, [live.Window(55, "AXDialog", None, None), background, floating]))
        job.value = Mock(return_value="")
        with patch.object(live.time, "sleep"), patch.object(live.time, "monotonic", side_effect=range(0, 1000, 30)), \
                self.assertRaises(TimeoutError):
            job.close_project()

    def test_failed_output_recovery_still_closes_bound_project_and_blocks_receipt(self):
        job = self.job
        job.owned = 50
        job.project_front = Mock(return_value=50)
        job.bounce_defaults = {"295": "initial"}
        job.restore_output = Mock(side_effect=RuntimeError("readback failed"))
        job.close_project = Mock()
        with self.assertRaisesRegex(RuntimeError, "bounce_defaults"):
            job.cleanup()
        job.close_project.assert_called_once_with(recovering=True)
        self.assertTrue(job.bounce_defaults)
        with self.assertRaisesRegex(RuntimeError, "unverified cleanup"):
            live.seal(self.root, {})

    def test_failure_inside_file_panel_cancels_it_before_closing_the_project(self):
        job = self.job
        job.owned, job.policy, job.pending_panel = 22, "initial", 11
        order = []
        sheet_open = [True]
        def find(root, role, name=None, ident=None, depth=10):
            if ident == "GoToWindow":
                return [66] if sheet_open[0] else []
            return []
        def press(target, action="AXPress"):
            order.append(("press", target))
        def key(code):
            order.append(("key", code))
            sheet_open[0] = False
        job.find = find
        job.one = lambda root, role, *a, ident=None, **kw: {"CancelButton": 88}[ident]
        job.value = lambda w, k: "open-panel"
        job.modal_owner, job.press, job.hid_key = Mock(), press, key
        job.windows = Mock(side_effect=lambda: [22] if ("press", 88) in order else [11, 22])
        job.close_project = Mock(side_effect=lambda: order.append("close"))
        job.settings = Mock(side_effect=lambda **kw: order.append(("settings", kw)))
        with patch.object(live.time, "sleep"):
            job.cleanup()
        self.assertEqual(order[:3], [("key", 53), ("press", 88), "close"])
        self.assertIsNone(job.pending_panel)
        self.assertEqual(json.loads((self.root / "cleanup.json").read_text())["residual"], [])

        # A panel that is not this run's own stays open and blocks the receipt.
        job.owned, job.pending_panel = 22, 11
        job.modal_owner = Mock(side_effect=RuntimeError("modal owner changed"))
        order.clear()
        with self.assertRaisesRegex(RuntimeError, "file_panel"):
            job.cleanup()
        self.assertNotIn(("press", 88), order)

    def test_policy_readback_failure_blocks_receipt(self):
        job = self.job
        job.policy = "initial"
        job.settings = Mock(side_effect=[None, RuntimeError("changed")])
        with self.assertRaisesRegex(RuntimeError, "project_policy"):
            job.cleanup()
        job.settings.assert_called_with(verify=True)
        with self.assertRaisesRegex(RuntimeError, "unverified cleanup"):
            live.seal(self.root, job.validated)
        self.assertFalse((self.root / "complete.json").exists())

    def test_recovered_output_does_not_hide_original_failure(self):
        job = self.job
        job.settings = Mock()
        job.new_project = Mock()
        job.open_project = Mock(side_effect=[RuntimeError("reopen"), None])
        job.project_front = Mock(return_value=True)
        job.bounce_defaults = {"295": "initial", "710": "initial"}
        job.restore_output = Mock(side_effect=job.bounce_defaults.clear)
        with self.assertRaisesRegex(RuntimeError, "reopen"):
            job.run()
        job.restore_output.assert_called_once_with()
        self.assertEqual(json.loads((self.root / "cleanup.json").read_text())["residual"], [])
        self.assertFalse((self.root / "complete.json").exists())


class ExclusiveTests(unittest.TestCase):
    def setUp(self):
        # The real reservation belongs to whatever uses Logic on this Mac; these tests neither meet it nor take it.
        from Scripts.verify.live import exclusive
        directory = tempfile.TemporaryDirectory(); self.addCleanup(directory.cleanup)
        held = patch.object(exclusive, "logic_path", return_value=str(Path(directory.name) / "logic-in-use.lock"))
        held.start(); self.addCleanup(held.stop)

    @staticmethod
    def release_arguments(requested):
        from Scripts.verify.live import exclusive

        root = Path(exclusive.__file__).resolve().parents[3]
        bundle = root / ".build/debug/LogicProMCPPackageTests.xctest"
        binary = str((bundle / "Contents/MacOS/LogicProMCPPackageTests").resolve())
        output = root / ".build/live-tests/release.X1j8zB/results.xml"
        return ["/fixture/swiftpm-testing-helper", "--test-bundle-path", binary, "--no-parallel",
                "--filter", requested, "--xunit-output", str(output), binary,
                "--testing-library", "swift-testing"]

    def test_release_driver_borrows_only_its_pipeline_ancestor_and_never_unlinks(self):
        import os
        from Scripts.verify.live import exclusive
        tree = f"987654 987653 runner\n987653 {os.getpid()} shell\n{os.getpid()} 1 python\n"
        with tempfile.TemporaryDirectory() as directory, patch.object(
                exclusive.os, "getppid", return_value=987654
        ), patch.object(exclusive.obs, "run", return_value=dict(returncode=0, stdout=tree)) as ps, patch.object(
                exclusive, "competing_now", return_value=dict(readable=True, value=[dict(pid=987654)])
        ), patch.object(exclusive, "_isolated_parent", return_value=True):
            path = str(Path(directory) / "lock")
            parent = exclusive.acquire("release-pipeline qualify-and-tag example", path)
            record = {}
            with exclusive.claim("child", 0, record, path=path, parent_test_filter="exact") as held:
                self.assertTrue(held)
                self.assertTrue(exclusive.still_exclusive(record, parent_test_filter="exact"))
            self.assertTrue(record["retained"])
            self.assertTrue(exclusive.same_lock(parent, exclusive.read_lock(path)))
            with exclusive.claim("ordinary", 0, {}, path=path) as held:
                self.assertFalse(held)
            with patch.object(exclusive, "_isolated_parent", return_value=False):
                with exclusive.claim("child", 0, {}, path=path, parent_test_filter="exact") as held:
                    self.assertFalse(held)
            ps.return_value = dict(returncode=0, stdout="987654 1 runner\n")
            with exclusive.claim("child", 0, {}, path=path, parent_test_filter="exact") as held:
                self.assertFalse(held)
            ps.return_value = dict(returncode=0, stdout=tree)
            record = {}
            with exclusive.claim("child", 0, record, path=path, parent_test_filter="exact") as held:
                self.assertTrue(held)
                self.assertTrue(exclusive.release(parent)["released"])
                replacement = exclusive.acquire("release-pipeline native example", path)
                self.assertFalse(exclusive.still_exclusive(record, parent_test_filter="exact"))
            self.assertFalse(record["retained"])
            self.assertTrue(exclusive.release(replacement)["released"])

    def test_only_the_exact_parent_bundle_may_wait_for_its_driver(self):
        import os
        from Scripts.verify.live import exclusive

        wanted = "anchored-filter"
        argv = self.release_arguments(wanted)
        runner, bundle = argv[0], argv[2]
        row = dict(pid=os.getpid(), kind="test bundle", comm=runner, args=" ".join(argv))
        server = dict(row, kind="LogicProMCP server")
        stranger = dict(row, pid=row["pid"] + 10)
        cases = [([], argv, False), ([row], argv, True), ([stranger], argv, False), ([server], argv, False),
                 ([row, stranger], argv, False), ([row, server], argv, False), ([row], None, False)]
        for args in [argv + ["--filter", "another"], argv + ["--filter=.*"],
                     argv[:5] + [wanted + "extended"] + argv[6:],
                     argv[:5] + [wanted + " |.*"] + argv[6:],
                     argv[:5] + [wanted + "  "] + argv[6:], argv + ["--skip", "x"],
                     [runner, bundle + ".extra", "--filter", wanted],
                     [runner, "/fixture/Other.xctest", "--filter", wanted, bundle],
                     [runner, bundle, "--filter=" + wanted, "--filter", wanted]]:
            cases.append(([dict(row, args=" ".join(args))], args, False))
        with tempfile.TemporaryDirectory() as directory:
            lock = str(Path(directory) / "claim")
            for rivals, actual, expected in cases:
                with self.subTest(rivals=rivals, vector=actual), patch.object(
                    exclusive.os, "getppid", return_value=row["pid"]
                ), patch.object(exclusive, "_parent_argv", return_value=actual, create=True), patch.object(
                    exclusive, "competing_now", return_value=dict(readable=True, value=rivals)
                ):
                    record = {}
                    with exclusive.claim("fixture", 0, record, path=lock, parent_test_filter=wanted) as held:
                        self.assertEqual(held, expected)
                    self.assertTrue(record["release"]["released"])
                    with exclusive.claim("normal", 0, {}, path=lock) as held:
                        self.assertEqual(held, not rivals)

    def test_helper_repeats_the_same_test_executable_as_a_positional_argument(self):
        import os
        from Scripts.verify.live import exclusive

        requested = "exact-suite"
        argv = self.release_arguments(requested)
        runner, binary = argv[0], argv[2]
        row = dict(pid=os.getppid(), kind="test bundle", comm=runner)
        for extra, valid in [
            (argv, True), (argv + ["--filter", "another"], False),
            (argv[:2] + ["/other/test"] + argv[3:], False),
            (argv[:8] + ["/fixture/Other.xctest"] + argv[9:], False),
            (argv[:5] + [requested + " |.*"] + argv[6:], False),
            (argv + ["--test-bundle-path", binary], False),
            (argv + ["--test-bundle-path=/other"], False),
            (argv + ["--filter=other"], False),
        ]:
            with self.subTest(args=extra), patch.object(exclusive, "_parent_argv", return_value=extra):
                self.assertEqual(exclusive._isolated_parent([row], requested), valid)

    def test_only_the_measured_release_invocation_can_select_the_parent(self):
        import os
        from Scripts.verify.live import exclusive

        requested = "exact-suite"
        argv = self.release_arguments(requested)
        runner, binary = argv[0], argv[2]
        row = dict(pid=os.getppid(), kind="test bundle", comm=runner)
        for addition in [
            ["--configuration-path", "selection.json"],
            ["--experimental-configuration-path", "selection.json"],
            ["--configuration-path=selection.json"], ["--repetitions", "2"],
            ["--repeat-until", "pass"], ["--future-option"], ["--filter", ".*"],
            ["-j", "2"], ["--skip-build"], ["--parallel"], ["--"],
        ]:
            for where in (3, len(argv)):
                actual = argv[:where] + addition + argv[where:]
                with self.subTest(args=actual), patch.object(exclusive, "_parent_argv", return_value=actual):
                    self.assertFalse(exclusive._isolated_parent([row], requested))
        for actual in (argv[:3] + argv[4:], argv[:-2], argv + [binary],
                       [runner, binary, "--filter", requested],
                       argv[:7] + ["results.xml"] + argv[8:],
                       argv[:7] + [argv[7].replace("release.", "debug.")] + argv[8:],
                       argv[:-1] + ["xctest"], ["/other/swiftpm-testing-helper"] + argv[1:]):
            with self.subTest(args=actual), patch.object(exclusive, "_parent_argv", return_value=actual):
                self.assertFalse(exclusive._isolated_parent([row], requested))

    def test_land_pr_native_parent_is_accepted_and_a_foreign_bundle_is_named(self):
        """release_pipeline land-pr and the train both reach release-qualify.sh's live lane."""
        import os
        import subprocess
        from Scripts.verify.live import exclusive

        root = Path(exclusive.__file__).resolve().parents[3]
        test_id = "LogicProMCPTests.ScoreReopenTests/compareReopenedRenders()"
        requested = subprocess.run(
            [sys.executable, str(root / "Scripts/ci-test-shard-manifest.py"), "host-filter",
             "--not-run", str(root / "Tests/not-run-on-hosted.json"), "--class", "live",
             "--lane", "release", "--id", test_id],
            check=True, capture_output=True, text=True).stdout.strip()
        source = (root / "Scripts/verify/live/score_reopen.py").read_text(encoding="utf-8")
        self.assertIn('r"' + requested + '"', source)
        argv = self.release_arguments(requested)
        parent = dict(pid=os.getppid(), kind="test bundle", comm=argv[0])
        # Another lane's orphaned bundle (reparented to launchd) is a real competitor.
        orphan = dict(pid=41012, kind="test bundle", comm=argv[0])
        server = dict(pid=41013, kind="LogicProMCP server", comm="/fixture/LogicProMCP")
        with patch.object(exclusive, "_parent_argv", return_value=argv):
            self.assertIsNone(exclusive._parent_mismatch([parent], requested))
            self.assertEqual(exclusive._parent_mismatch([parent, orphan], requested),
                             "competitors test bundle,test bundle")
            self.assertEqual(exclusive._parent_mismatch([orphan], requested),
                             "test bundle is not the direct parent")
            self.assertEqual(exclusive._parent_mismatch([server], requested),
                             "competitor is a LogicProMCP server")
            self.assertEqual(exclusive._parent_mismatch([], requested), "no parent test bundle")
        with patch.object(exclusive, "_parent_argv", return_value=argv + ["--parallel"]):
            self.assertEqual(exclusive._parent_mismatch([parent], requested), "parent argc 12")
        with patch.object(exclusive, "_parent_argv", return_value=argv[:5] + ["other"] + argv[6:]):
            self.assertEqual(exclusive._parent_mismatch([parent], requested), "parent argv[5] differs")

    def test_competitor_or_replaced_lock_during_capture_is_refused(self):
        from Scripts.verify.live import exclusive
        with tempfile.TemporaryDirectory() as directory, patch.object(exclusive, "competing_now") as rivals:
            lock = str(Path(directory) / "claim")
            rivals.return_value = dict(readable=True, value=[])
            record = {}
            with exclusive.claim("fixture", 0, record, path=lock) as held:
                self.assertTrue(held)
                self.assertTrue(exclusive.still_exclusive(record))
                rivals.return_value = dict(readable=True, value=[dict(pid=42, kind="test bundle")])
                self.assertFalse(exclusive.still_exclusive(record))
                rivals.return_value = dict(readable=False, cause="missing")
                self.assertFalse(exclusive.still_exclusive(record))
                rivals.return_value = dict(readable=True, value=[])
                Path(lock).write_text("{}")
                self.assertFalse(exclusive.still_exclusive(record))
