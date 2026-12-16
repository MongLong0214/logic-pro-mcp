"""Offline tests for the disposable track-colour experiment."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import probe_970_same_coloured as probe
from logic_live_ax import label

from probe_970_same_coloured import ProbeError, measure


class Fixture:
    def __init__(self, groups=((0, 1), (0, 1), (2, 3), (2, 3))):
        self.groups = groups
        self.current = (2,)
        self.presses = 0

    def selection(self):
        return self.current

    def select(self, index, *, expected):
        if self.current != expected:
            raise ProbeError("selection changed before setter")
        self.current = (index,)

    def same_coloured(self, seed):
        self.presses += 1
        self.current = self.groups[self.current[0]]


class ProbeTests(unittest.TestCase):
    def test_opposite_traversals_and_restoration(self):
        fx = Fixture()
        self.assertEqual(measure(fx), [(0, 1), (2, 3)])
        self.assertEqual(fx.presses, 8)
        self.assertEqual(fx.current, (2,))

    def test_inert_menu_or_select_all_is_not_a_differential(self):
        for groups in [tuple((n,) for n in range(4)), ((0, 1, 2, 3),) * 4]:
            fx = Fixture(groups)
            with self.assertRaises(ProbeError):
                measure(fx)
            self.assertEqual(fx.current, (2,))

    def test_asymmetric_and_wrong_target_groups_fail(self):
        for bad in [(0,), (1, 2), (0, 1, 2), (0, 1, 4)]:
            fx = Fixture((bad, (0, 1), (2, 3), (2, 3)))
            with self.assertRaises(ProbeError):
                measure(fx)
            self.assertEqual(fx.current, (2,) if 0 in bad else bad)

    def test_conflicting_pairs_stop_at_first_contradiction_and_restore(self):
        for first, second in [((0, 1), (1, 2)), ((0, 2), (1, 2))]:
            with self.subTest(first=first, second=second):
                fx = Fixture((first, second, (2, 3), (2, 3)))
                with self.assertRaises(ProbeError):
                    measure(fx)
                self.assertEqual(fx.presses, 2)
                self.assertEqual(fx.current, (2,))

    def test_inert_selection_never_presses_menu(self):
        fx = Fixture()
        fx.select = lambda _, **kwargs: None
        with self.assertRaises(ProbeError):
            measure(fx)
        self.assertEqual(fx.presses, 0)

    def test_lost_after_read_cannot_pass(self):
        fx = Fixture()
        def lose_selection(seed):
            fx.current = ()
        fx.same_coloured = lose_selection
        with self.assertRaises(ProbeError):
            measure(fx)
        self.assertEqual(fx.current, ())

    def test_restoration_must_be_observed(self):
        fx = Fixture()
        select = fx.select
        fx.select = lambda i, **kw: select(i, **kw) if fx.presses < 8 else None
        with self.assertRaisesRegex(ProbeError, "restore"):
            measure(fx)

    def test_changed_partition_on_second_pass_fails(self):
        fx = Fixture()
        press = fx.same_coloured
        def switch(seed):
            if fx.presses == 4:
                fx.groups = ((0, 2), (1, 3), (0, 2), (1, 3))
            press(seed)
        fx.same_coloured = switch
        with self.assertRaises(ProbeError):
            measure(fx)
        self.assertEqual(fx.current, (2,))


class AdapterTests(unittest.TestCase):
    modal_results = {
        "sheet": {"state": "detected", "kind": "sheet", "signal": "ax_sheet", "host_title": "", "pid": 42},
        "incomplete": {"state": "cannot_tell", "kind": "cannot_tell",
                       "signal": "accessibility", "reason": "unreadable child list"},
    }

    def setUp(self):
        fx = self.fx = object.__new__(probe.Fixture)
        fx.running = Mock()
        fx.app, fx.window, fx.mixer = "app", "window", "mixer"
        fx.path = Path.cwd()
        fx.fixture_stat = fx.path.stat()
        fx.rows, fx.strips = list(range(4)), list(range(10, 16))
        fx.names = ["a", "b", "c", "d"]
        fx.ax = Mock()
        self.values = {
            ("app", "AXMainWindow"): "window",
            ("rail", "AXWindow"): "window", ("mixer", "AXWindow"): "window",
            ("app", "AXFocusedWindow"): "window", ("window", "AXModal"): False,
            ("window", "AXDocument"): fx.path.as_uri(),
            ("app", "AXFocusedUIElement"): "focus", ("focus", "AXRole"): "AXGroup",
            ("focus", "AXWindow"): "window",
            ("mixer", "AXSelectedChildren"): [12],
        }
        fx.ax.value.side_effect = lambda e, name: self.values.get((e, name))
        fx.ax.f = {"AXUIElementCopyAttributeValue": lambda *args: (-25205, None)}

        fx.running.isActive.return_value = True
        fx.rail = "rail"
        self.values.update({
            ("mixer", "AXRole"): "AXLayoutArea",
            ("mixer", "AXParent"): "owner", ("controls", "AXRole"): "AXGroup",
            ("mode", "AXRole"): "AXRadioGroup", ("filters", "AXRole"): "AXGroup",
            ("app", "AXMenuBar"): "bar", ("edit", "AXTitle"): "Edit",
            ("tracks", "AXTitle"): "Select Tracks", ("same", "AXTitle"): "Same-Colored",
            ("same", "AXEnabled"): True, ("same", "AXRole"): "AXMenuItem",
        })
        modes = ("mixerPresentationSingle", "mixerPresentationTracks", "mixerPresentationAll")
        children = self.children = {
            "owner": ["mixer", "controls"], "controls": ["mode", "filters"],
            "mode": modes, "filters": range(40, 48), "rail": fx.rows, "mixer": fx.strips,
            "bar": ["edit"], "edit": ["edit-menu"], "edit-menu": ["tracks"],
            "tracks": ["tracks-menu"], "tracks-menu": ["same"],
        }
        for mode in modes:
            self.values[mode, "AXRole"] = "AXRadioButton"
            self.values[mode, "AXDescription"] = label(mode)[1][0]
            self.values[mode, "AXValue"] = int(mode == modes[1])
        for check in children["filters"]:
            self.values[check, "AXRole"] = "AXCheckBox"
            self.values[check, "AXValue"] = 1
        for row in fx.rows + fx.strips:
            self.values[row, "AXRole"] = "AXLayoutItem"
            children[row] = [row + 20]
            self.values[row + 20, "AXRole"] = "AXTextField"
        for strip in fx.strips[:4]:
            self.values[strip + 20, "AXDescription"] = label("mixerStripNameField")[1][0]
        for row, name in enumerate(fx.names):
            self.values[row + 20, "AXDescription"] = self.values[row + 30, "AXValue"] = name
        fx.ax.children.side_effect = lambda element: children.get(element, [])
        fx.ax.set.side_effect = lambda mixer, name, strips: self.select_rows(fx.strips.index(strips[0]))
        fx.ax.perform.side_effect = lambda *args: self.select_rows(*((0, 1) if self.seed < 2 else (2, 3)))
        self.select_rows(2)

    def select_rows(self, *rows):
        self.seed = rows[0] if rows else None
        for row in self.fx.rows:
            self.values[row, "AXSelected"] = row in rows
        self.values["mixer", "AXSelectedChildren"] = [self.fx.strips[i] for i in rows]
        return 0

    def test_writable_control_selects_presses_and_restores(self):
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            self.assertEqual(measure(self.fx), [(0, 1), (2, 3)])
            self.assertEqual(self.fx.selection(), (2,))
        self.assertEqual(self.fx.ax.perform.call_count, 8)
        self.assertEqual(self.fx.ax.set.call_count, 9)
        self.fx.ax.set.assert_called_with("mixer", "AXSelectedChildren", [12])

    def test_unreadable_child_cannot_hide_a_header_strip_or_disclosure(self):
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            for parent in ("rail", "mixer", 0):
                with self.subTest(parent=parent), patch.dict(self.children, {
                        parent: ["unknown", *self.children[parent]]}):
                    self.select_rows(2)
                    self.fx.ax.set.reset_mock()
                    with self.assertRaisesRegex(ProbeError, "unreadable role"):
                        self.fx.select(0, expected=(2,))
                    self.fx.ax.set.assert_not_called()

    @patch.object(probe.time, "sleep")
    @patch.object(probe, "blocking_modal", return_value=None)
    def test_ambiguous_fixture_identity_blocks_input(self, _modal, _sleep):
        name = label("mixerStripNameField")[1][0]
        for fault in ("duplicate_strip", "second_header_field", "second_name", "wrong_field",
                      "unreadable_role", "unreadable_description"):
            with self.subTest(fault=fault), patch.dict(self.values), patch.dict(self.children):
                strips = self.fx.strips.copy()
                if fault == "duplicate_strip":
                    strips[-1] = strips[2]
                    self.children["mixer"] = strips
                elif fault == "wrong_field":
                    self.values[32, "AXDescription"] = "Other"
                else:
                    row = 2 if fault == "second_header_field" else 12
                    self.children[row] = [row + 20, "extra"]
                    if fault != "unreadable_role":
                        self.values["extra", "AXRole"] = "AXTextField"
                    if fault != "unreadable_description":
                        self.values["extra", "AXDescription"] = name
                    self.values["extra", "AXValue"] = "other track"
                with patch.object(self.fx, "strips", strips):
                    self.select_rows(2)
                    self.assert_selection_and_press_refused("fixture|name|role")

    @patch.object(probe, "blocking_modal", return_value=None)
    def test_only_localized_name_plate_identifies_the_strip(self, _modal):
        self.children[12] = ["extra", 32]
        self.values["extra", "AXRole"] = "AXTextField"
        self.values["extra", "AXDescription"] = "Other"
        self.values["extra", "AXValue"] = "other track"
        self.values[32, "AXDescription"] = label("mixerStripNameField")[1][1]
        self.assertEqual(self.fx.selection(), (2,))

    def test_group_selection_must_match_mixer_before_replacing_it(self):
        fx = self.fx
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            self.select_rows(0, 1)
            self.values["mixer", "AXSelectedChildren"] = [11, 10]
            self.assertEqual(fx.selection(), (0, 1))
            for strips in (None, [], [10], [10, 10], [10, 12], [10, 11, 14]):
                with self.subTest(strips=strips):
                    self.select_rows(0, 1)
                    self.values["mixer", "AXSelectedChildren"] = strips
                    with self.assertRaisesRegex(ProbeError, "Mixer selection"):
                        fx.select(2, expected=(0, 1))
                    fx.ax.set.assert_not_called()

    def test_unreadable_mixer_control_cannot_hide_another_filter_group(self):
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            self.values["other", "AXRole"] = "AXGroup"
            self.children["controls"].append("other")
            self.children["other"] = list(range(40, 47))
            for parent in ("owner", "controls", "other"):
                with self.subTest(parent=parent), patch.dict(self.children, {
                        parent: [*self.children[parent], "unknown"]}):
                    self.select_rows(2)
                    self.fx.ax.reset_mock()
                    self.assert_selection_and_press_refused("unreadable role")

    def test_repeated_mixer_or_filter_handle_cannot_authorize_input(self):
        for parent, children in (("owner", ["mixer", "controls", "mixer"]),
                                 ("filters", [40, 41, 42, 43, 44, 45, 46, 40])):
            with self.subTest(parent=parent), patch.dict(self.children, {parent: children}), \
                    patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
                self.select_rows(2)
                self.fx.ax.reset_mock()
                self.assert_selection_and_press_refused("mixer owner|Mixer type filters")

    def test_command_change_during_last_selection_read_blocks_press(self):
        for attribute, value in (("AXTitle", "Other"), ("AXRole", "AXButton"), ("AXEnabled", False)):
            with self.subTest(attribute=attribute), patch.dict(self.values), \
                    patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
                self.select_rows(2)
                self.fx.ax.reset_mock()
                reads = 0

                def read(element, name):
                    nonlocal reads
                    if (element, name) == ("mixer", "AXSelectedChildren"):
                        reads += 1
                        if reads == 2:
                            self.values["same", attribute] = value
                    return self.values.get((element, name))

                self.fx.ax.value.side_effect = read
                with self.assertRaises(ProbeError):
                    self.fx.same_coloured(2)
                self.assertGreaterEqual(reads, 2)
                self.fx.ax.perform.assert_not_called()
                self.fx.ax.set.assert_not_called()

    def test_final_menu_lookup_cannot_change_the_seed_or_command(self):
        fx = self.fx
        for fault in ("selection", "disabled", "wrong_role", "unreadable"):
            with self.subTest(fault=fault), patch.object(probe, "blocking_modal", return_value=None), \
                    patch.object(probe.time, "sleep"):
                fx.ax.reset_mock()
                self.select_rows(2)
                self.values["same", "AXEnabled"] = True
                self.values["same", "AXRole"] = "AXMenuItem"
                lookups = 0

                def read(element, name):
                    nonlocal lookups
                    if (element, name) == ("same", "AXTitle"):
                        lookups += 1
                        if lookups == 2:
                            if fault == "selection":
                                self.select_rows(3)
                            elif fault == "disabled":
                                self.values["same", "AXEnabled"] = False
                            else:
                                self.values["same", "AXRole"] = "AXButton" if fault == "wrong_role" else None
                    return self.values.get((element, name))

                fx.ax.value.side_effect = read
                with self.assertRaises(ProbeError):
                    fx.same_coloured(2)
                self.assertEqual(lookups, 2)
                fx.ax.perform.assert_not_called()
                fx.ax.set.assert_not_called()
                self.assertEqual(fx.selection(), (3,) if fault == "selection" else (2,))

    def test_menu_replacement_during_enablement_prevents_press(self):
        fx = self.fx
        for parent, original in (("bar", "edit"), ("tracks-menu", "same")):
            with self.subTest(parent=parent), patch.object(probe, "blocking_modal", return_value=None), \
                    patch.object(probe.time, "sleep"):
                fx.ax.reset_mock()
                self.select_rows(2)
                self.values["replacement", "AXTitle"] = self.values[original, "AXTitle"]
                self.children["replacement"] = self.children.get(original, [])

                def read(element, name):
                    if (element, name) == ("same", "AXEnabled"):
                        self.children[parent] = ["replacement"]
                    return self.values.get((element, name))

                fx.ax.value.side_effect = read
                try:
                    with self.assertRaisesRegex(ProbeError, "menu path"):
                        fx.same_coloured(2)
                    fx.ax.perform.assert_not_called()
                finally:
                    self.children[parent] = [original]

    def test_seed_change_during_enablement_stops_menu_and_preserves_new_selection(self):
        fx = self.fx

        def read(element, name):
            if (element, name) == ("same", "AXEnabled"):
                self.select_rows(3)
            return self.values.get((element, name))

        fx.ax.value.side_effect = read
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            with self.assertRaises(ProbeError):
                measure(fx)
            fx.ax.perform.assert_not_called()
            fx.ax.set.assert_called_once_with("mixer", "AXSelectedChildren", [10])
            self.assertEqual(fx.selection(), (3,))

    @patch.object(probe, "blocking_modal", return_value=None)
    @patch.object(probe.time, "sleep")
    def test_post_press_selection_without_seed_is_not_ours_to_restore(self, _sleep, _modal):
        fx = self.fx
        for selection in ((), (3,), (1, 3), (2,)):
            with self.subTest(selection=selection):
                self.select_rows(2)
                fx.ax.reset_mock()

                fx.ax.perform.side_effect = lambda *args: self.select_rows(*selection)
                with self.assertRaisesRegex(ProbeError, "lost the seed"):
                    measure(fx)
                self.assertEqual(fx.selection(), selection)
                fx.ax.perform.assert_called_once_with("same", "AXPress")
                fx.ax.set.assert_called_once_with("mixer", "AXSelectedChildren", [10])

    def test_intervening_selection_before_next_seed_or_restore_is_preserved(self):
        fx = self.fx
        for stop in (1, 8):
            with self.subTest(stop=stop), patch.object(probe, "blocking_modal", return_value=None), \
                    patch.object(probe.time, "sleep"):
                fx.ax.reset_mock()
                self.select_rows(2)
                changed = False

                def read(element, name):
                    nonlocal changed
                    value = self.values.get((element, name))
                    if not changed and fx.ax.perform.call_count == stop and (element, name) == (3, "AXSelected"):
                        changed = True
                        self.select_rows(3)
                    return value

                fx.ax.value.side_effect = read
                with self.assertRaises(ProbeError):
                    measure(fx)
                self.assertTrue(changed)
                self.assertEqual(fx.ax.perform.call_count, stop)
                self.assertEqual(fx.ax.set.call_count, stop)
                self.assertEqual(fx.selection(), (3,))

    def test_project_switch_during_final_reads_prevents_input(self):
        fx = self.fx
        for trigger, action in (((33, "AXValue"), lambda: fx.select(0, expected=(2,))),
                                (("same", "AXEnabled"), lambda: fx.same_coloured(2))):
            with self.subTest(trigger=trigger), patch.object(probe, "blocking_modal", return_value=None), \
                    patch.object(probe.time, "sleep"):
                self.values["window", "AXDocument"] = fx.path.as_uri()
                self.select_rows(2)
                fx.ax.reset_mock()

                def read(element, name):
                    if (element, name) == trigger:
                        self.values["window", "AXDocument"] = (fx.path / "Other.logicx").as_uri()
                    return self.values.get((element, name))

                fx.ax.value.side_effect = read
                with self.assertRaisesRegex(ProbeError, "wrong fixture"):
                    action()
                fx.ax.set.assert_not_called()
                fx.ax.perform.assert_not_called()

    def test_lost_custody_after_menu_press_blocks_restoration(self):
        for change in (*self.modal_results, "focus"):
            message = "editing focus" if change == "focus" else "incomplete sheet search"
            with self.subTest(change=change), patch.object(probe, "blocking_modal", return_value=None) as modal, \
                    patch.object(probe.time, "sleep"):
                self.values["focus", "AXRole"] = "AXGroup"
                self.select_rows(2)
                self.fx.ax.reset_mock()

                def lose_custody(*args):
                    if change in self.modal_results:
                        modal.return_value = self.modal_results[change]
                    else:
                        self.values["focus", "AXRole"] = "AXTextField"
                    return 0

                self.fx.ax.perform.side_effect = lose_custody
                with self.assertRaisesRegex(ProbeError, message):
                    measure(self.fx)
                self.fx.ax.perform.assert_called_once_with("same", "AXPress")
                self.fx.ax.set.assert_called_once_with("mixer", "AXSelectedChildren", [10])

    def assert_no_write(self):
        with self.assertRaises(ProbeError):
            self.fx.select(2, expected=(2,))
        self.fx.ax.set.assert_not_called()
        self.fx.ax.perform.assert_not_called()

    def assert_selection_and_press_refused(self, message):
        with self.assertRaisesRegex(ProbeError, message):
            self.fx.select(0, expected=(2,))
        with self.assertRaisesRegex(ProbeError, message):
            self.fx.same_coloured(2)
        self.fx.ax.set.assert_not_called()
        self.fx.ax.perform.assert_not_called()

    def test_only_absolute_existing_fixture_url_authorizes_input(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(probe, "blocking_modal", return_value=None), \
                patch.object(probe.time, "sleep"):
            fixture = Path(directory).resolve() / "A #1 트랙.logicx"
            fixture.mkdir()
            self.fx.path = fixture
            self.fx.fixture_stat = fixture.stat()
            key = ("window", "AXDocument")
            url = fixture.as_uri()
            self.values[key] = url + "/"
            self.assertEqual(self.fx.selection(), (2,))
            relative = os.path.relpath(fixture.parent) + "/" + url.rsplit("/", 1)[1]
            for document in ("file:" + relative, url + "?copy=1", url + "#other",
                             url + "/missing/..", "file:%2F" + url[len("file:///"):]):
                with self.subTest(document=document):
                    self.fx.ax.reset_mock()
                    self.select_rows(2)
                    self.values[key] = document
                    self.assert_selection_and_press_refused("wrong fixture")
            fixture.rename(fixture.with_name("original.logicx"))
            self.select_rows(2)
            self.fx.ax.reset_mock()
            self.values[key] = url
            self.assert_selection_and_press_refused("wrong fixture")
            fixture.mkdir()
            self.assert_selection_and_press_refused("wrong fixture")

    def test_blocking_sheet_or_incomplete_scan_prevents_writes(self):
        for name, result in self.modal_results.items():
            with self.subTest(change=name), patch.object(probe, "blocking_modal", return_value=result):
                self.select_rows(2)
                self.fx.ax.reset_mock()
                self.assert_selection_and_press_refused("incomplete sheet search")

    def test_window_change_during_selection_read_prevents_input(self):
        fx = self.fx
        for key in (("app", "AXMainWindow"), ("rail", "AXWindow"), ("mixer", "AXWindow")):
            for owner in (None, "other-window"):
                for action in ("select", "press"):
                    with self.subTest(key=key, owner=owner, action=action), patch.dict(self.values), \
                            patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
                        fx.ax.reset_mock()
                        self.select_rows(2)

                        def read(element, name):
                            if (element, name) == ("mixer", "AXSelectedChildren"):
                                self.values[key] = owner
                            return self.values.get((element, name))

                        fx.ax.value.side_effect = read
                        with self.assertRaisesRegex(ProbeError, "window"):
                            if action == "select":
                                fx.select(0, expected=(2,))
                            else:
                                fx.same_coloured(2)
                        fx.ax.set.assert_not_called()
                        fx.ax.perform.assert_not_called()

    def test_lost_fixture_during_final_read_cannot_certify_restoration(self):
        fx = self.fx
        fx.check_layout = Mock()
        for key, value in [
            (("app", "AXMainWindow"), "other-window"),
            (("app", "AXFocusedWindow"), "other-window"),
            (("window", "AXDocument"), (fx.path / "Other.logicx").as_uri()),
            (("window", "AXModal"), True),
            (("focus", "AXWindow"), "other-window"),
            (("focus", "AXRole"), "AXTextField"),
        ]:
            with self.subTest(key=key), patch.dict(self.values), patch.object(probe, "blocking_modal", return_value=None), \
                    patch.object(probe.time, "sleep"):
                fx.ax.reset_mock()
                self.select_rows(2)

                def read(element, name):
                    if fx.ax.set.call_count == 9 and (element, name) == ("mixer", "AXSelectedChildren"):
                        self.values[key] = value
                    return self.values.get((element, name))

                fx.ax.value.side_effect = read
                with self.assertRaises(ProbeError):
                    measure(fx)
                self.assertEqual(self.values[key], value)
                self.assertEqual(fx.ax.set.call_count, 9)
                self.assertEqual(fx.ax.perform.call_count, 8)

    def test_focus_must_belong_to_the_fixture_before_input(self):
        fx = self.fx
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            for owner in (None, "another-window"):
                for action in ("select", "press"):
                    with self.subTest(owner=owner, action=action):
                        fx.ax.reset_mock()
                        self.select_rows(2)
                        self.values["focus", "AXWindow"] = owner
                        with self.assertRaisesRegex(ProbeError, "focus owner"):
                            if action == "select":
                                fx.select(0, expected=(2,))
                            else:
                                fx.same_coloured(2)
                        fx.ax.set.assert_not_called()
                        fx.ax.perform.assert_not_called()
            self.values["app", "AXFocusedUIElement"] = "window"
            self.values["window", "AXRole"] = "AXWindow"
            self.select_rows(2)
            self.assertEqual(fx.selection(), (2,))

    def test_focus_leaving_fixture_after_press_blocks_cleanup(self):
        fx = self.fx

        def switch_window(*args):
            self.values["focus", "AXWindow"] = "another-window"
            return self.select_rows(0, 1)

        fx.ax.perform.side_effect = switch_window
        with patch.object(probe, "blocking_modal", return_value=None), patch.object(probe.time, "sleep"):
            with self.assertRaisesRegex(ProbeError, "focus owner"):
                measure(fx)
        fx.ax.perform.assert_called_once_with("same", "AXPress")
        fx.ax.set.assert_called_once_with("mixer", "AXSelectedChildren", [10])

    def test_unreadable_or_editing_focus_prevents_writes(self):
        with patch.object(probe, "blocking_modal", return_value=None):
            for role in (None, "AXTextField", "AXTextArea", "AXComboBox"):
                self.values["focus", "AXRole"] = role
                self.assert_selection_and_press_refused("editing focus")
            self.values["focus", "AXRole"] = "AXGroup"
            self.fx.ax.f["AXUIElementCopyAttributeValue"] = lambda *args: (-25204, None)
            self.assert_selection_and_press_refused("unreadable insertion point")

    @patch.object(probe, "blocking_modal", return_value=None)
    def test_mixer_selection_must_independently_confirm_header(self, _modal):
        fx = self.fx
        fx.check_binding = Mock()
        for i in fx.rows:
            self.values[i, "AXSelected"] = i == 2
        self.assertEqual(fx.selection(), (2,))
        for children in ([14], [10], [12, 15], None):
            self.values["mixer", "AXSelectedChildren"] = children
            with self.assertRaises(ProbeError):
                measure(fx)
        fx.ax.set.assert_not_called()
        fx.ax.perform.assert_not_called()

    def test_stale_descriptions_do_not_remap_a_strip(self):
        fx = self.fx
        fx.check_window = Mock()
        fx.inventory = Mock(return_value=(fx.rows, fx.strips))
        fx.check_layout = Mock()
        fx.ax.children.side_effect = lambda row: [row + 20]
        for i, name in enumerate(fx.names):
            self.values[i + 20, "AXRole"] = self.values[i + 30, "AXRole"] = "AXTextField"
            self.values[i + 20, "AXDescription"] = self.values[i + 30, "AXValue"] = name
            self.values[i + 10, "AXDescription"] = fx.names[3-i]
        fx.check_binding()
        self.values[30, "AXValue"], self.values[31, "AXValue"] = "b", "a"
        self.assert_no_write()

    def test_foreign_live_lock_prevents_fixture_construction(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {
            "LPM_LIVE_LOCK": str(Path(tmp) / "LIVE.lock"), "LPM_LIVE_LOCK_INHERITED": ""
        }), patch.object(probe, "Fixture") as fixture:
            held, release = probe.live_lock.take("other-probe")
            self.assertTrue(held)
            try:
                with self.assertRaises(ProbeError):
                    probe.run(Path(tmp))
            finally:
                release()
            fixture.assert_not_called()

    def test_release_even_if_fixture_fails(self):
        release = Mock()
        with patch.object(probe.live_lock, "take", return_value=(True, release)), \
                patch.object(probe, "Fixture", side_effect=ProbeError("bad fixture")):
            with self.assertRaises(ProbeError):
                probe.run(Path.cwd())
        release.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
