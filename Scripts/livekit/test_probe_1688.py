"""Offline checks for the independent edit between approval and apply."""
from contextlib import nullcontext
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import Mock, call, patch

import probe_1688 as probe


class ChangedProjectTests(TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.it = Mock(out=Path(folder.name))
        self.before = ["A", "B"]
        self.it.read_tracks.return_value = self.before
        self.it.read_tracks_selected.return_value = [1]
        self.writer = Mock()
        self.writer.call.return_value = ({"success": True}, False)
        self.stop = Mock()
        mocks = patch.multiple(probe, Live=Mock(return_value=self.writer), owned=Mock(), stop_server=self.stop,
                               wait_for=lambda read, ready, limit: read())
        mocks.start()
        self.addCleanup(mocks.stop)

    def tearDown(self):
        self.it.call.assert_not_called()
        self.stop.assert_called_once_with(self.writer)
        self.writer.record.close.assert_called_once_with()

    def test_edit_through_other_server(self):
        expected = ["A", "Manual"]
        self.it.read_tracks.side_effect = [self.before, self.before, expected]
        self.assertEqual(probe.intervening_rename(self.it, 1, self.before), expected)
        self.assertEqual(self.writer.call.call_args_list, [
            call("tracks.select", {"index": 1}), call("tracks.rename", {"index": 1, "name": "Manual"})])

    def test_no_rename_when_selection_did_not_move(self):
        self.it.read_tracks_selected.return_value = [0]
        with self.assertRaisesRegex(RuntimeError, "select rename target"):
            probe.intervening_rename(self.it, 1, self.before)
        self.writer.call.assert_called_once_with("tracks.select", {"index": 1})

    def test_writer_success_without_rail_change_fails(self):
        with self.assertRaisesRegex(RuntimeError, "intervening rename failed"):
            probe.intervening_rename(self.it, 1, self.before)


class StopTests(TestCase):
    def setUp(self):
        self.rows = [dict(name=n, uuid=i, color=81, depth=0) for i, n in enumerate("ABC")]

    def test_swap_preserves_physical_order(self):
        effects = [("name", "A", "B"), ("name", "B", "A")]
        swapped = [dict(r, name=n) for r, n in zip(self.rows, "BAC")]
        probe.check_stop_rows(self.rows, effects, swapped, list("BAC"))
        with self.assertRaisesRegex(RuntimeError, "saved rows"):
            probe.check_stop_rows(self.rows, effects, self.rows[1::-1] + self.rows[2:], list("BAC"))

    def test_residual_folder_and_color(self):
        effects = [("color", (("A", 81, 73),)), ("stack", "Vocals", ("A", "B"))]
        saved = [dict(name="Vocals", channel="Sub 1", uuid=3, depth=0),
                 dict(self.rows[0], color=73, depth=1), dict(self.rows[1], depth=1), self.rows[2]]
        for rail in (["Vocals", "C"], ["Vocals", "A", "B", "C"]):
            probe.check_stop_rows(self.rows, effects, saved, rail)
        with self.assertRaisesRegex(RuntimeError, "rail"):
            probe.check_stop_rows(self.rows, effects, saved, ["Vocals", "B", "C"])
        with self.assertRaisesRegex(RuntimeError, "saved rows"):
            probe.check_stop_rows(self.rows, effects[1:], saved, ["Vocals", "C"])

    def test_refusal_needs_explicit_no_write(self):
        it = Mock()
        it.read_tracks_selected.return_value = [1]
        reply = dict(run="stopped", safe_to_retry=False, next_action="inspect_and_plan_again",
                     final_disposition="refused_before_write", view=dict(selection="changed", mixer_visible="unchanged"))
        args = it, reply, [dict(kind="name", id="a")], [0], "refused_before_write"
        with self.assertRaisesRegex(RuntimeError, "attempted"):
            probe.stop_answer(*args)
        reply["write_attempted"] = False
        probe.stop_answer(*args)

    def test_fold_by_other_client(self):
        it, writer = Mock(), Mock()
        rows = [dict(name=str(i), depth=0) for i in range(12)]
        names = [r["name"] for r in rows]
        opened = names[:8] + ["Old Folder"] + names[8:]
        folded = opened[:9] + names[10:]
        saved = rows[:8] + [dict(name="Old Folder", depth=0)] + [dict(r, depth=1) for r in rows[8:10]] + rows[10:]
        it.read_tracks.side_effect = [folded, opened, folded, folded, folded]
        plan = ({}, [dict(kind="name", target_ref="a", before=dict(name="0"), after=dict(name="Approved"))], {"a": "0"})
        with patch("probe_969.disclose") as disclose, patch.multiple(
                probe, owned=Mock(), stopped=Mock(), document=Mock(return_value=False), snapshot=Mock(return_value=(("hash",),)),
                saved_rows=Mock(return_value=saved), data=Mock(), stop_plan=Mock(return_value=plan),
                apply_names=Mock(return_value=({}, True)), stop_answer=Mock(), wait_for=lambda read, ready, limit: read()):
            it.mixer_for_read = nullcontext
            probe.stale_run(it, writer, "folded", rows)
        self.assertEqual(disclose.call_args_list, [call(writer, 8, "Old Folder")]*2)
        it.call.assert_not_called()


class TemplateSaveTests(TestCase):
    def test_rechecks_document_and_retries_dirty_copy(self):
        it = Mock(copy=Path("Instrument.logicx"))
        it.overlays.return_value = []
        with patch.object(probe, "document", side_effect=[True, True, True, False]), \
                patch.object(probe, "wait_for", side_effect=[True, False]), \
                patch.object(probe, "snapshot", return_value=(1, b"")), patch.object(probe.time, "sleep"):
            probe.save_template(it)
        self.assertEqual(it.osa.call_count, 2)
