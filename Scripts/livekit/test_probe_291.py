"""Offline checks of the #291 observations. No application or server is started."""
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import probe_291 as probe


class Probe291Tests(unittest.TestCase):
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

    def test_live_census_moves_occupied_row_and_rejects_stale_ordinals(self):
        empty = dict(AXRole="AXButton", kind="send")
        group = dict(AXRole="AXGroup", kind="other", children=[
            dict(AXRole="AXCheckBox", AXDescription="pluginBypassControl")])
        it = SimpleNamespace(ax=SimpleNamespace(children=lambda node: node["children"]),
                             L=SimpleNamespace(matches=lambda a, b: a == b),
                             get=lambda node, key: node.get(key),
                             slot_kinds=lambda rows: [r["kind"] for r in rows])
        slots = [dict(ordinal=i, state="observed_empty") for i in range(3)]
        with patch.object(probe, "strip", return_value=dict(children=[empty] * 3)):
            self.assertEqual(probe.send_ordinal(it, slots, True), 2)
        for count in (1, 2):
            with patch.object(probe, "strip", return_value=dict(children=[empty] * count + [group])):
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


if __name__ == "__main__":
    unittest.main()
