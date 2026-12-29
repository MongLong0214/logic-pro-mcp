"""Offline checks of the #291 observations. No application or server is started."""
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import probe_291 as probe


class Probe291Tests(unittest.TestCase):
    def test_graph_layout_detects_scroll_and_selection_drift(self):
        frames = {1: (-742, 313, 73, 750), 2: (100, 313, 73, 750)}
        selected = [2]
        it = SimpleNamespace(mixer_area=lambda: 0, get=lambda *_: selected,
                             ax=SimpleNamespace(frame=frames.get), named_strips=lambda _: [("A", 1), ("B", 2)])
        baseline = probe.graph_layout(it)
        frames[1] = (92, 313, 73, 750)
        self.assertNotEqual(probe.graph_layout(it), baseline)
        frames[1] = baseline[0][1]
        selected[:] = [1]
        self.assertNotEqual(probe.graph_layout(it), baseline)
        selected[:] = [3]
        with self.assertRaises(RuntimeError):
            probe.graph_layout(it)

    @patch.object(probe, "owned")
    @patch.object(probe, "graph_layout", return_value=[("Session 005", (0, 0, 73, 750), True)])
    def test_inspection_preserves_refusal_and_checks_both_shared_headers(self, layout, owned):
        selections = iter([[6], [6], [5], [6], [6]])
        notes = []
        body = dict(error="stale_snapshot", hint="pathChanged",
                    ui_effects=dict(reason="association_restoration_unverified"))
        it = SimpleNamespace(read_tracks_selected=lambda: next(selections),
                             note=lambda **row: notes.append(row), call=lambda *_: (body, True))
        with self.assertRaisesRegex(RuntimeError, "stale_snapshot.*pathChanged.*association_restoration_unverified"):
            probe.inspect_graph(it, "population32")
        self.assertEqual(notes[0]["selected_before"], [6])
        report = dict(strips=dict(rows=[]), ui_effects=dict(restoration="restored"))
        it.call = lambda *_: (report, False)
        with self.assertRaisesRegex(RuntimeError, "inspection restoration"):
            probe.inspect_graph(it, "population32")
        self.assertEqual(notes[-1]["selected_after"], [5])
        self.assertIs(probe.inspect_graph(it, "population32"), report)

    def test_only_the_reported_sideways_move_is_accepted(self):
        before = [("A", (0.0, 325.0, 73.0, 738.0), False), ("B", (73.0, 325.0, 73.0, 738.0), True)]
        moved = [("A", (-85.0, 325.0, 73.0, 738.0), False), ("B", (-12.0, 325.0, 73.0, 738.0), True)]
        effects = dict(restoration="partially_restored", changed=["mixer_selection", "mixer_horizontal_viewport"],
                       mixer_origin_before=[0, 325], mixer_origin_after=[-85, 325])
        self.assertTrue(probe.layout_kept(before, moved, effects))
        self.assertTrue(probe.layout_kept(before, before, dict(restoration="restored")))
        # The run of 12-28 10:18: moved by 85, reported as restored.
        self.assertFalse(probe.layout_kept(before, moved, dict(restoration="restored", changed=["viewport"])))
        self.assertFalse(probe.layout_kept(before, before, effects))
        for change in (dict(mixer_origin_after=[-84, 325]), dict(mixer_origin_before=[1, 325]), dict(changed=[]),
                       dict(reason="keyboard_focus_not_restored"), dict(restoration="not_restored")):
            self.assertFalse(probe.layout_kept(before, moved, {**effects, **change}), change)
        a, b = moved
        for after in ([a, ("B", (-13.0, 325.0, 73.0, 738.0), True)], [a, ("B", (-12.0, 326.0, 73.0, 738.0), True)],
                      [a, ("B", b[1], False)], [a, ("C", b[1], True)], [a]):
            self.assertFalse(probe.layout_kept(before, after, effects), after)

    def test_graph_reference_requires_unique_current_named_row(self):
        source = dict(name="Session 001", mixer_strip_ref="mix_source")
        moved = dict(name="Session 001", reason="live_population_moved")
        unrelated = dict(name="Aux 1", reason="unread")
        self.assertEqual(probe.graph_reference([unrelated, source], "Session 001"), "mix_source")
        with self.assertRaisesRegex(RuntimeError, "Session 001.*live_population_moved"):
            probe.graph_reference([unrelated, moved], "Session 001")
        for rows in ([source, moved], [unrelated], [dict(source, mixer_strip_ref="")]):
            with self.assertRaises(RuntimeError):
                probe.graph_reference(rows, "Session 001")

    def test_aux_failure_observes_raw_controls_even_for_duplicate_names(self):
        window = dict(AXTitle="Returns.logicx")
        area = dict(AXParent="viewport")
        rows = [("Room", "outside"), ("Other", "inside"), ("Room", "near")]
        it = SimpleNamespace(window=lambda: window, project_mixers=lambda _: [area],
                             named_strips=lambda _: rows, get=lambda node, key: node.get(key),
                             ax=SimpleNamespace(frame=lambda row: row,
                                 children=lambda row: [dict(AXRole="AXButton", AXDescription="output")]))
        seen = probe.RoutingLive.aux_route_ax(it, [dict(name="Room", strip_index=1)])
        self.assertEqual([r["index"] for r in seen["rows"]], [0, 2])
        self.assertEqual(seen["rows"][0]["controls"][0]["AXDescription"], "output")
        self.assertIsNone(seen["rows"][0]["controls"][0]["AXHelp"])

    def test_saved_and_visible_are_independent(self):
        names = [f"row {i}" for i in range(32)]
        names[6] = names[5]
        info = dict(rows=[dict(name=name) for name in names], tracks=32,
                    hidden=[names[0], names[4]], source=names[3], peer=names[10],
                    visible=names[1:4] + names[5:])
        self.assertEqual(probe.designated(info, info["visible"]), [2, 8])
        with self.assertRaises(RuntimeError):
            probe.designated(info, names)
        with self.assertRaises(RuntimeError):
            probe.designated(dict(info, source=names[5]), info["visible"])

    @patch.object(probe, "owned")
    def test_hidden_view_reacquires_switch_and_checks_saved_order(self, owned):
        saved = [f"Session {i}" for i in range(32)]
        visible = saved[:7] + saved[9:]
        attrs = {"app": dict(AXMenuBar="bar", AXFocusedWindow="project"),
                 "track": dict(AXTitle="trackMenuBar"),
                 "leaf": dict(AXRole="AXMenuItem", AXTitle="toggleHideViewMenuItem", AXEnabled=1)}
        for value in (0, 1):
            attrs[value] = dict(AXRole="AXCheckBox", AXDescription="trackHiddenViewControl", AXValue=value)
        for after, switch in [(saved, 1), (visible, 0), (saved[::-1], 1), (saved, 0)]:
            presses = []
            it = SimpleNamespace(app=lambda: "app", window=lambda: "project",
                get=lambda node, key: attrs[node].get(key),
                L=SimpleNamespace(matches=lambda a, b: a == b),
                ax=SimpleNamespace(walk=lambda *_: [(switch if presses else 0, 0)],
                    children=lambda node: dict(bar=["track"], track=["menu"], menu=["leaf"])[node],
                    perform=lambda node, action: presses.append((node, action))),
                read_tracks=lambda: after, note=lambda **kwargs: None)
            with patch.object(probe.time, "monotonic", side_effect=[0, 6, 7]):
                if after == saved and switch:
                    self.assertEqual(probe.reveal_headers(it, saved), saved)
                else:
                    with self.assertRaisesRegex(RuntimeError, "Toggle Hide View"):
                        probe.reveal_headers(it, saved)
            self.assertEqual(presses, [("leaf", "AXPress")])

    @patch.object(probe, "owned")
    def test_peer_setup_uses_actual_shared_fixture_index(self, owned):
        def select(it, name):
            self.assertEqual(name, "Session 002")
            return 2
        presses = []
        attrs = dict(app=dict(AXMainWindow="project"), area=dict(AXSelectedChildren=["peer"]),
                     peer=dict(AXParent="area"), input=dict(AXRole="AXButton", AXParent="peer"),
                     menu=dict(AXRole="AXMenu", AXParent="area"), parent=dict(AXTitle="Bus"),
                     item=dict(AXRole="AXMenuItem", AXTitle="Bus 5", AXEnabled=1))
        def children(node):
            return dict(area=["menu"] if len(presses) == 1 else [], peer=["input"], menu=["parent"])[node]
        it = SimpleNamespace(names={"track0": "Session 001", "track1": "Session 002"},
            window=lambda: "project", app=lambda: "app", project_mixers=lambda w: ["area"],
            get=lambda node, key: attrs[node].get(key), front=lambda: "logic",
            L=SimpleNamespace(LOGIC_BUNDLE="logic", matches=lambda title, key: title == "Bus"),
            target_strip=lambda index, area: ("peer" if index == 1 else "source", {"input": "Input 1"}, []),
            ax=SimpleNamespace(children=children, frame=lambda e: (10, 20, 60, 20),
                               walk=lambda *_: [("item", 2)], perform=lambda e, a: presses.append(e)),
            read_tracks_selected=lambda: [2], slot_kinds=lambda rows: ["input"], overlays=lambda: [],
            input_bus_leaf=lambda title, n: title == f"Bus {n}", popup_windows=lambda: [],
            note=lambda **kwargs: None, read_strip=lambda i, field: probe.BUS if i == 1 else None)
        with patch.dict("sys.modules", session_fixture=SimpleNamespace(select_track=select)):
            with self.assertRaisesRegex(RuntimeError, "peer header moved"):
                probe.prepare_peer_input(it, 0)
            self.assertEqual(presses, [])
            probe.prepare_peer_input(it, 2)
            self.assertEqual(presses, ["input", "item"])

    def test_hidden_receiver_cannot_be_dropped_or_duplicated(self):
        names = ["peer", "hidden"]
        rows = [dict(name=n, mixer_strip_ref="mix_" + n) for n in names]
        matches = lambda observed: probe.matches_receivers(rows, names, names, observed)
        self.assertTrue(matches(["mix_hidden", "mix_peer"]))
        self.assertFalse(matches(["mix_peer"]))
        self.assertFalse(matches(["mix_peer", "mix_peer"]))

    def test_live_census_moves_occupied_row_and_rejects_stale_ordinals(self):
        empty = dict(AXRole="AXButton", kind="send")
        group = dict(AXRole="AXGroup", kind="other", children=[
            dict(AXRole="AXCheckBox", AXDescription="pluginBypassControl", AXValue=0)])
        it = SimpleNamespace(ax=SimpleNamespace(children=lambda node: node["children"]),
                             L=SimpleNamespace(matches=lambda a, b: a == b),
                             get=lambda node, key: node.get(key),
                             slot_kinds=lambda rows: [r["kind"] for r in rows])
        slots = [dict(ordinal=i, state="observed_empty") for i in range(3)]
        with patch.object(probe, "strip", return_value=dict(children=[empty] * 3)):
            self.assertEqual(probe.send_ordinal(it, slots, True), 2)
        unread = dict(AXRole="AXGroup", kind="other", children=[dict(AXRole="AXButton")])
        with patch.object(probe, "strip", return_value=dict(children=[empty, unread])):
            with self.assertRaisesRegex(RuntimeError, "unread Send group"):
                probe.empty_sends(it)
        for count in (1, 2):
            with patch.object(probe, "strip", return_value=dict(children=[empty] * count + [group, dict(AXRole="AXSlider", kind="sendLevel")])):
                live = slots[:count] + [dict(ordinal=count, state="occupied_known_destination")]
                self.assertEqual(probe.send_ordinal(it, live), count)
                with self.assertRaises(RuntimeError):
                    probe.send_ordinal(it, slots)
                with self.assertRaises(RuntimeError):
                    probe.send_ordinal(it, live, True)

    def test_cancel_requires_owned_forward_and_verified_restoration(self):
        pending = dict(status="cancellation_requested", idempotency_key="k")
        journal = dict(forward_write_boundary_count=1, compensation_write_boundary_count=1, verified_compensation_count=1)
        terminal = dict(idempotency_key="k", saga_state="fullyCompensated",
                        compensation=dict(fully_compensated=True, journal_summary=journal))
        self.assertTrue(probe.compensated("k", pending, False, terminal, [probe.STEREO], [probe.STEREO]))
        self.assertFalse(probe.compensated("k", pending, False, terminal, [probe.BUS], [probe.STEREO]))
        self.assertFalse(probe.compensated("k", pending, False, {"reply": "cancelled"}, [], []))
        self.assertFalse(probe.compensated("other", pending, False, terminal, [], []))
        journal["forward_write_boundary_count"] = 0
        self.assertFalse(probe.compensated("k", pending, False, terminal, [], []))

    def test_lost_read_requires_real_forward_and_no_second_step(self):
        row = dict(operation_id="mixer.set_output_verified", result=dict(write_boundary_crossed=True),
                   evidence=dict(verification=dict(disposition="unknown", readback=None)))
        result = dict(state="B", steps=[row], compensation=dict(journal_summary=dict(forward_write_boundary_count=1)))
        before = [dict(sends=[[probe.STEREO, False]])]
        self.assertTrue(probe.stopped_after_loss(result, before, before))
        self.assertFalse(probe.stopped_after_loss(result, [dict(sends=[])], before))
        for steps in ([], [row, row], [dict(row, result={})], [dict(row, evidence={})]):
            self.assertFalse(probe.stopped_after_loss(dict(result, steps=steps), before, before))

    def test_a_strip_is_read_when_it_has_come_to_rest(self):
        reads = iter([[None], ["Input 1"], ["Input 1"]])
        self.assertEqual(probe.settled(lambda: next(reads), pause=0), ["Input 1"])
        count = iter(range(10 ** 9))
        with self.assertRaises(RuntimeError):
            probe.settled(lambda: next(count), limit=0.01, pause=0)
        # One read alone can take longer than the limit.
        slow = iter([["Input 1"], [None], ["Input 1"], ["Input 1"]])
        self.assertEqual(probe.settled(lambda: next(slow), limit=0, pause=0), ["Input 1"])

    def test_an_insert_may_get_its_name_and_nothing_else_may_change(self):
        def strips(**changes):
            return [dict(dict(name="A", input=None, inserts=[["audio plug-in", False], ["Gain", True]]), **changes)]

        def changes(after, before=None):
            return probe.population_changes(before or strips(), after, lambda text: text == "audio plug-in")

        self.assertEqual(changes(strips()), [])
        self.assertEqual(changes(strips(inserts=[["Compressor", False], ["Gain", True]])), [])
        for after in (strips(inserts=[["Compressor", True], ["Gain", True]]), strips(input="Bus 5"),
                      strips(inserts=[["audio plug-in", False], ["EQ", True]]), strips(inserts=[["Gain", True]]), []):
            self.assertTrue(changes(after))
        self.assertTrue(changes(strips(), strips(inserts=[["Compressor", False], ["Gain", True]])))

    def test_only_a_strip_out_of_view_may_become_known(self):
        blank = [dict(name="A", input=None, output={"text": "output"}, inserts=[])]
        drawn = [dict(name="A", input={"text": "Input 1"}, output={"kind": "stereo_output"}, inserts=[], automation="read")]

        def changes(before, after, hidden):
            return probe.population_changes(before, after, lambda _: False, hidden)

        self.assertEqual(changes(blank, drawn, {0}), [])
        self.assertTrue(changes(blank, drawn, set()))
        self.assertTrue(changes(drawn, blank, {0}))
        self.assertTrue(changes(drawn, [dict(drawn[0], input={"text": "Input 2"})], {0}))
        self.assertTrue(changes(drawn, [dict(drawn[0], output={"kind": "bus", "number": 5})], {0}))

    def test_undrawn_slots_of_every_kind_count_as_unknown_only_out_of_view(self):
        # Run 12-28 13:45, strips 28 and 29: instruments whose undrawn slots read as inserts with the bypass on.
        blank = [dict(name="Seed 002", inserts=[["audio plug-in", True], ["Gain", False], ["input", True]])]
        drawn = [dict(name="Seed 002", inserts=[["ChromaVerb", False], ["Gain", False], ["E-Piano", False]])]

        def changes(after, hidden=(0,), before=blank):
            return probe.population_changes(before, after, lambda text: text in ("audio plug-in", "input"), hidden)

        self.assertEqual(changes(drawn), [])
        self.assertEqual(changes([dict(drawn[0], inserts=[["ChromaVerb", False], ["Gain", False]])]), [])
        self.assertTrue(changes(drawn, hidden=()))
        self.assertTrue(changes(blank, before=drawn))
        for inserts in ([["ChromaVerb", False], ["Gain", True], ["E-Piano", False]], [["ChromaVerb", False]],
                        drawn[0]["inserts"] + [["EQ", False]]):
            self.assertTrue(changes([dict(drawn[0], inserts=inserts)]), inserts)

    @patch.object(probe, "settled", side_effect=lambda read: read())
    @patch.object(probe, "strip", return_value="source")
    def test_hidden_undrawn_strips_are_drawn_before_a_comparison(self, strip, settled):
        def fixture(drawn, visible):
            state, scrolls, notes = dict(drawn=drawn), [], []

            def scroll(it, end):
                scrolls.append(end)
                state["drawn"] = True

            row = lambda: dict(name="A", automation="read", output=dict(kind="stereo_output") if state["drawn"] else dict(text="output"))
            frames = dict(area=(0, 0, 100, 10), source=(10 if visible else 80, 0, 73, 10))
            it = SimpleNamespace(L=SimpleNamespace(matches=lambda text, key: text == "output"), mixer_area=lambda: "area",
                                 strips=lambda: [row()], ax=SimpleNamespace(frame=frames.get), note=lambda **k: notes.append(k))
            with patch.object(probe, "scroll_mixer", scroll), \
                    patch.object(probe, "graph_layout", return_value=[("A", (90, 0, 73, 10), False)]):
                return probe.drawn_strips(it), scrolls, notes

        both = ["mixerScrollToOutputsMenuItem", "mixerTypeFilterMasterVCA", "mixerTypeFilterAudio"]
        shown = [dict(name="A", automation="read", output=dict(kind="stereo_output"))]
        self.assertEqual(fixture(True, True), (shown, [], []))
        self.assertEqual(fixture(False, True), (shown, both, [dict(drawn=[0], still_undrawn=[], no_mode={end: [] for end in both})]))
        self.assertEqual(fixture(False, False)[1], both + both[:1])

    @patch.object(probe, "owned")
    def test_scroll_presses_the_leaf_of_the_mixers_own_view_menu(self, owned):
        nodes = dict(area=dict(AXParent="pane"), bar=dict(AXRole="AXGroup", AXParent="pane"),
                     view=dict(AXRole="AXMenuButton", AXTitle="viewMenuBar", AXParent="bar"),
                     edit=dict(AXRole="AXMenuButton", AXTitle="Edit", AXParent="bar"),
                     menu=dict(AXRole="AXMenu"), scroll=dict(AXTitle="mixerScrollToMenuItem"), sub=dict(AXRole="AXMenu"),
                     leaf=dict(AXTitle="mixerTypeFilterAudio"), other=dict(AXTitle="mixerScrollToOutputsMenuItem"))
        for complete in (True, False):
            actions, state = [], dict(open=False)

            def perform(node, action):
                actions.append((node, action))
                state["open"] = node == "view"

            tree = dict(menu=["scroll"], scroll=["sub"], sub=["other", "leaf"] if complete else ["other"])
            it = SimpleNamespace(mixer_area=lambda: "area", get=lambda n, k: nodes[n].get(k),
                L=SimpleNamespace(matches=lambda a, b: a == b), popup_windows=lambda: [],
                ax=SimpleNamespace(walk=lambda *_: [("bar", 1), ("edit", 2), ("view", 2)], perform=perform,
                                   children=lambda n: (["menu"] if state["open"] else []) if n == "view" else tree.get(n, [])))
            if complete:
                probe.scroll_mixer(it, "mixerTypeFilterAudio")
                self.assertEqual(actions, [("view", "AXPress"), ("leaf", "AXPress")])
            else:
                with self.assertRaises(ValueError):
                    probe.scroll_mixer(it, "mixerTypeFilterAudio")
                self.assertEqual(actions, [("view", "AXPress"), ("menu", "AXCancel")])


if __name__ == "__main__":
    unittest.main()
