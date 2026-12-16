import os
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock, patch

from scribble_window import compare_windows, connected_upper_row, track_names


class ScribbleWindowTests(unittest.TestCase):
    def setUp(self):
        self.names = [f"AX{i:04}" for i in range(25)]
        self.refresh = dict(operation="system.refresh_cache", refreshed=True, source="ax_fallback_poller",
                            changed_sections=["project", "tracks"])
        self.tracks = dict(readable=True, source="ax_live", ax_occluded=False, reason="track_population_not_verified",
                           fetched_at="2026-01-01T00:00:01.000Z",
                           data=[dict(id=i, name=name, isSelected=i == 0,
                                      track_ref=f"trk_00000000-0000-4000-8000-{i:012d}")
                                 for i, name in enumerate(self.names)])
        self.census = self.snapshot(self.refresh, self.tracks)
        self.names = self.census["names"]
        self.rows = ["".join(name + " " for name in self.names[i:i+8]) for i in (0, 8, 16)]
        self.moves = []
        for start, end in [(0, 1), (1, 2), (2, 1), (1, 0)]:
            row = self.rows[end]
            self.moves.append(dict(state="A", direction="right" if end > start else "left",
                                   window_before=self.rows[start], window_after=row,
                                   operation="mixer.bank", channel="MCU", verified=True, mcu_connected=True,
                                   verify_source="mcu_lcd_upper_row", banks_requested=1, banks_moved=1,
                                   bank_presses_sent=1, bank_steps_disambiguated=0, bank_probe_unresolved=False,
                                   upper_row_writes_observed=2, step_windows=[row],
                                   requested_step_windows=[row], strips=row.split()))

        self.double = dict(self.moves[1], window_before=self.rows[0], banks_requested=2,
                           banks_moved=2, bank_presses_sent=2, step_windows=self.rows[1:],
                           requested_step_windows=self.rows[1:])
        self.returns = [dict(move) for move in self.moves[2:]]
        self.held = [[move["window_after"]] for move in self.moves + [self.double] + self.returns]

    def replay(self, names, *, drift=False, stall=False, changed_selection=False, transient=None,
               initial=None, entry_state=None, first_edge=None, second_edge=None, last_edge=None,
               after_refresh=False, return_fault=None, malformed_at=None):
        """Exercise the live driver with a simulated clock, surface and AX track resource."""
        evidence = Mock()
        evidence.have_tools.return_value = []
        evidence.is_clean.return_value = True
        driver, log = evidence.Driver.return_value, evidence.Evidence.return_value
        log.write.return_value = {}
        edge = dict(state="B", reason="noop_unobservable", direction="left", verified=False,
                    operation="mixer.bank", channel="MCU", mcu_connected=True, verify_source="mcu_lcd_upper_row",
                    window_before=self.rows[0], window_after=self.rows[0], bank_presses_sent=1,
                    banks_requested=1, banks_moved=0, bank_steps_disambiguated=0, upper_row_writes_observed=1,
                    step_windows=[self.rows[0]], requested_step_windows=[self.rows[0]], bank_probe_unresolved=False)
        self.presses = 0
        returns = [dict(move) for move in self.returns]
        if return_fault:
            index, change = return_fault
            returns[index].update(change)
        replies = iter([{**edge, **(first_edge or {})}, {**edge, **(second_edge or {})}, *self.moves, self.double,
                        *returns, {**edge, **(last_edge or {})}])
        now = 0.0
        row, move, sample = initial or self.rows[0], -2, 0
        last_stamp = None
        track_reads = 0
        refreshed_at = None

        def advance(seconds):
            nonlocal now
            now += seconds

        def tool(surface, action, params=None):
            nonlocal row, move, sample
            if action == "refresh_cache":
                return self.refresh
            self.assertNotEqual(action, "setup_control_surface", "a missing display must not authorize setup")
            self.assertEqual(action, "bank")
            self.presses += 1
            if self.presses == malformed_at:
                return ["invalid receipt"]
            receipt = next(replies)
            move += 1
            sample, row = 0, receipt["window_after"]
            return receipt

        def resource(uri):
            nonlocal sample, last_stamp, track_reads, refreshed_at
            if uri == "logic://tracks":
                data = [dict(track, name=name) for track, name in zip(self.tracks["data"], names)]
                if (changed_selection and move >= 0) or transient == (move, "selection"):
                    data[0]["isSelected"], data[1]["isSelected"] = False, True
                track_reads += 1
                during_final_watch = move == 8 and refreshed_at == move
                refreshed_at = move
                if transient == (move, "replace"):
                    data[0]["track_ref"] = "trk_00000000-0000-4000-8000-999999999999"
                stamp = f"2026-01-01T00:00:{track_reads:02d}.000Z"
                if transient == (move, "replay"):
                    stamp = last_stamp
                last_stamp = stamp
                epoch = 2 if transient == (move, "project") else 1
                if transient == (-2, "during_watch") and track_reads == 2:
                    epoch = 2
                if during_final_watch:
                    if transient == (8, "late_project"):
                        epoch = 2
                    if transient == (8, "late_selection"):
                        data[0]["isSelected"], data[1]["isSelected"] = False, True
                if transient == (move, "epoch"):
                    epoch = True
                envelope = dict(self.tracks, data=data, fetched_at=stamp, project_epoch=epoch,
                                section_revision=track_reads)
                if transient == (move, "reorder"):
                    data[7], data[8] = data[8], data[7]
                if transient == (move, "placeholder"):
                    data[8]["placeholder"] = True
                if transient == (move, "collapsed"):
                    data[8]["stack_collapsed"] = True
                if transient == (move, "revision"):
                    envelope["section_revision"] = max(1, track_reads - 1)
                return envelope
            self.assertEqual(uri, "logic://mcu/state")
            sample += 1
            # Feedback may arrive just after the first resource read.
            if sample == 1 and move == -2 and entry_state is not None:
                return entry_state
            if stall and move == 1:
                advance(2)
            value = self.rows[1] if drift and move == 8 and sample == 4 else row
            if refreshed_at == move and transient == (move, "disconnect"):
                return dict(connection=dict(isConnected=False), display=dict(upperRow=row))
            if refreshed_at == move and transient == (move, "rebank"):
                value = "Z" * 56
            if after_refresh and refreshed_at == 8:
                value = self.rows[1]
            if transient == (move, "lcd") and sample == 3:
                value = "Y" * 56
            return dict(connection=dict(isConnected=True), display=dict(upperRow=value))

        driver.tool.side_effect, driver.resource.side_effect = tool, resource
        script = Path(__file__).with_name("live_862_bank_answers_from_the_redrawn_upper_row.py")
        # datetime may load its timestamp parser during the first simulated poll.
        # Keep the real time module available for its calendar and locale functions.
        with patch("time.monotonic", lambda: now), patch("time.sleep", advance), \
                patch.dict(sys.modules, evidence=evidence), patch.dict(os.environ, LPM_EVIDENCE_ROOT="fake"), \
                patch.object(sys, "argv", [str(script), "fixture", "head"]), patch.object(sys, "path", sys.path[:]), \
                patch("builtins.print"), self.assertRaises(SystemExit) as exit_status:
            runpy.run_path(str(script))
        self.exit_code = exit_status.exception.code
        if not self.presses:
            self.assertNotEqual(exit_status.exception.code, 0)
            driver.close.assert_called_once()
            log.write.assert_called_once()
            return
        if self.exit_code != 0:
            driver.close.assert_called_once()
            log.write.assert_called_once()
            log.restored.assert_called_once()
            self.assertIs(log.restored.call_args.args[1], False)
            return False, False, log.note.call_args.args[1]["comparison"]
        checks = {call.args[0]: call.args[1] for call in log.check.call_args_list}
        _, edge_check, edge_reading, *_ = log.falsifiable.call_args_list[0].args
        self.edge_verified = edge_check(edge_reading)
        _, predicate, reading, counterexample, *_ = log.falsifiable.call_args.args
        self.assertFalse(predicate(counterexample))
        self.count_verified = predicate(reading)
        return (checks.get("862/the-window-after-one-right-is-tracks-9-to-16", False),
                log.restored.call_args.args[1], log.note.call_args.args[1]["comparison"])

    def test_bank_witness_requires_a_unique_complete_window(self):
        self.assertEqual(self.replay(self.names), (True, True, "exact_three_window_round_trip"))
        for names in [self.names[:16] + self.names[8:16],
                      self.names[:17] + [name + " long" for name in self.names[8:16]]]:
            with self.subTest(count=len(names)):
                self.assertFalse(self.replay(names)[0])

    def test_independent_match_requires_unchanged_selection(self):
        self.assertFalse(self.replay(self.names, changed_selection=True)[0])

    def test_matching_endpoints_cannot_hide_a_changed_bank_observation(self):
        self.assertEqual(self.replay(self.names), (True, True, "exact_three_window_round_trip"))
        for move in range(-1, 8):
            for fault in ("selection", "project", "replay", "replace"):
                with self.subTest(move=move, fault=fault):
                    match, _, result = self.replay(self.names, transient=(move, fault))
                    self.assertEqual((match, result), (False, "unstable_census"))
                    self.assertEqual(self.presses, move + 2)
                    self.assertNotEqual(self.exit_code, 0)

    def test_changed_row_order_or_invalid_population_stops_before_another_request(self):
        for fault in ("reorder", "placeholder", "collapsed", "revision"):
            for move in (-2, 1, 6):
                with self.subTest(fault=fault, move=move):
                    result = self.replay(self.names, transient=(move, fault))
                    self.assertEqual(self.presses, move + 2)
                    self.assertNotEqual(self.exit_code, 0)
                    if move != -2:
                        self.assertEqual(result, (False, False, "unstable_census"))

    def test_a_newer_timestamp_cannot_override_a_replayed_tracks_revision(self):
        self.census = self.snapshot(self.refresh, dict(self.tracks, project_epoch=5, section_revision=7))
        for revision in (7, 6, True, -1, 8.0, "8", 2**64, None):
            with self.subTest(revision=revision):
                self.assertEqual(self.result(section_revision=revision), "unstable_census")
        self.assertEqual(self.result(section_revision=10), "exact_three_window_round_trip")

    def test_entry_watch_must_end_on_the_original_project(self):
        self.replay(self.names, transient=(-2, "during_watch"))
        self.assertEqual(self.presses, 0)
        self.assertNotEqual(self.exit_code, 0)

    def test_no_next_press_on_a_changed_or_disconnected_surface_after_refresh(self):
        for move in range(-1, 8):
            for fault in ("rebank", "disconnect"):
                with self.subTest(move=move, fault=fault):
                    result = self.replay(self.names, transient=(move, fault))
                    self.assertEqual(self.presses, move + 2)
                    self.assertNotEqual(self.exit_code, 0)
                    self.assertEqual(result, (False, False, "unstable_window"))

    def test_transient_row_drift_stops_the_walk_before_the_next_request(self):
        for move in range(-1, 8):
            with self.subTest(move=move):
                result = self.replay(self.names, transient=(move, "lcd"))
                self.assertEqual(self.presses, move + 2)
                self.assertNotEqual(self.exit_code, 0)
                self.assertEqual(result, (False, False, "unstable_window"))

    def test_left_edge_that_moves_cannot_be_used_as_the_original_bank(self):
        self.replay(self.names, first_edge={"window_after": self.rows[1]})
        self.assertEqual(self.presses, 1)
        self.assertNotEqual(self.exit_code, 0)

    def test_early_edge_cannot_confirm_a_jump_from_another_window(self):
        early = dict(state="B", reason="noop_unobservable", verified=False, banks_moved=0,
                     window_before=self.rows[0], window_after=self.rows[0],
                     step_windows=[self.rows[0]], requested_step_windows=[self.rows[0]])
        for index in (0, 1):
            with self.subTest(index=index):
                result = self.replay(self.names, return_fault=(index, early))
                self.assertFalse(result[1])
                self.assertEqual(self.presses, 8 + index)

    def test_final_edge_cannot_hide_a_bad_return_move(self):
        for index in (0, 1):
            with self.subTest(index=index, fault="lcd"):
                self.assertEqual(self.replay(self.names, transient=(6 + index, "lcd"))[2], "unstable_window")
            for change in [dict(direction="right"), dict(verified=False), dict(upper_row_writes_observed=0),
                           dict(step_windows=[]), dict(strips=[]), dict(window_before=self.rows[0])]:
                with self.subTest(index=index, change=change):
                    result = self.replay(self.names, return_fault=(index, change))
                    self.assertEqual(result[2], "window_mismatch")
                    self.assertEqual(self.presses, 8 + index)
                    self.assertNotEqual(self.exit_code, 0)
                    self.assertFalse(result[1])

    def test_invalid_starting_census_cannot_authorize_the_walk(self):
        for fault in ["replay", "epoch"]:
            with self.subTest(fault=fault):
                self.replay(self.names, transient=(-2, fault))
                self.assertEqual(self.presses, 0)

    def test_versioned_tracks_require_both_counters(self):
        for metadata in (dict(project_epoch=1), dict(section_revision=2),
                         dict(project_epoch=None, section_revision=None)):
            with self.subTest(metadata=metadata):
                self.census = self.snapshot(self.refresh, {**self.tracks, **metadata})
                self.assertEqual(self.result(), "unstable_census")

    def test_optional_epoch_must_be_an_unsigned_integer_when_present(self):
        for epoch in (True, -1, 1.0, "1", 2**64):
            with self.subTest(epoch=epoch):
                self.census.update(project_epoch=epoch, section_revision=1)
                self.assertEqual(self.result(section_revision=2), "unstable_census")

    def test_count_claim_requires_both_ordered_redraws_from_the_same_start(self):
        self.replay(self.names)
        self.assertTrue(self.count_verified)
        for index, receipt in enumerate([*self.moves[:2], self.double]):
            for key, bad in [("direction", "left"), ("state", "B"), ("window_before", self.rows[2]),
                             ("banks_moved", True), ("requested_step_windows", [self.rows[2]] * 2),
                             ("step_windows", [self.rows[2]] * 2), ("verified", 1),
                             ("bank_probe_unresolved", True), ("bank_presses_sent", 0),
                             ("upper_row_writes_observed", 0), ("bank_steps_disambiguated", 1)]:
                with self.subTest(index=index, key=key):
                    original = receipt[key]
                    receipt[key] = bad
                    result = self.replay(self.names)
                    receipt[key] = original
                    self.assertEqual(result[2], "window_mismatch")
                    self.assertEqual(self.presses, [3, 4, 7][index])
                    self.assertNotEqual(self.exit_code, 0)

    def test_consistent_count_receipt_still_needs_the_same_intermediate_window(self):
        for path in (["Z" * 56, self.rows[2]], [self.rows[1], "WRONG2 " * 8]):
            with self.subTest(path=path):
                end = path[-1]
                self.double.update(step_windows=path, requested_step_windows=path,
                                   window_after=end, strips=end.split())
                self.assertEqual(self.replay(self.names)[2], "window_mismatch")
                self.assertEqual(self.presses, 7)
                self.assertNotEqual(self.exit_code, 0)

    def test_unreadable_names_in_later_windows_prevent_the_first_press(self):
        for index in (8, 15, 16, 23):
            for blank in ("", " \t", "\u00a0"):
                with self.subTest(index=index, blank=blank):
                    names = self.names.copy()
                    names[index] = blank
                    self.replay(names)
                    self.assertEqual(self.presses, 0)

    def test_final_display_watch_must_end_on_the_same_project_and_selection(self):
        for change in ("late_project", "late_selection"):
            with self.subTest(change=change):
                self.assertEqual(self.replay(self.names, transient=(8, change)),
                                 (False, False, "unstable_census"))
                self.assertEqual(self.presses, 10)
                self.assertNotEqual(self.exit_code, 0)

    def test_incomplete_three_window_census_cannot_start_the_walk(self):
        for count in (12, 16, 23):
            with self.subTest(count=count):
                self.replay(self.names[:count])
                self.assertEqual(self.presses, 0)
        self.assertEqual(self.replay(self.names[:24]), (True, True, "exact_three_window_round_trip"))

    def test_first_right_requires_a_unique_independent_witness_before_continuing(self):
        self.assertEqual(self.replay(self.names[:16] + self.names[8:16])[2], "window_mismatch")
        self.assertEqual(self.presses, 3)

    def test_second_right_requires_a_unique_match_at_offset_sixteen(self):
        repeated = self.names[:16] + ["REPEAT"] * 9
        for names, cells in [(self.names, self.names[17:25]), (self.names, ["UNSEEN"] * 8),
                             (repeated, repeated[16:24])]:
            with self.subTest(cells=cells):
                row = "".join(cell + " " for cell in cells)
                self.moves[1].update(window_after=row, strips=cells,
                                     requested_step_windows=[row], step_windows=[row])
                # Even a later return and count-two receipt can repeat the same wrong row.
                self.moves[2]["window_before"] = self.returns[0]["window_before"] = row
                path = [self.rows[1], row]
                self.double.update(window_after=row, strips=cells, step_windows=path, requested_step_windows=path)
                result = self.replay(names)
                self.assertEqual(self.presses, 4)
                self.assertEqual(result[2], "window_mismatch")
                self.assertNotEqual(self.exit_code, 0)

    def test_second_right_accepts_unique_abbreviations_without_claiming_exact_names(self):
        names = self.names[:16] + [name + " long" for name in self.names[16:]]
        self.assertEqual(self.replay(names), (True, True, "unsupported_fixture"))

    def test_second_right_cannot_revisit_the_starting_window(self):
        row = self.rows[0]
        self.moves[1].update(window_after=row, strips=row.split(),
                             requested_step_windows=[row], step_windows=[row])
        self.assertEqual(self.replay(self.names)[2], "window_mismatch")
        self.assertEqual(self.presses, 4)

    def test_wrong_held_return_window_stops_both_return_walks(self):
        unexpected = "WRONG1 " * 8
        change = dict(window_after=unexpected, strips=unexpected.split(),
                      step_windows=[unexpected], requested_step_windows=[unexpected])
        for index in (0, 1):
            with self.subTest(leg="first", index=index):
                original = self.moves[2 + index]
                self.moves[2 + index] = dict(original, **change)
                result = self.replay(self.names)
                self.moves[2 + index] = original
                self.assertEqual(result[2], "window_mismatch")
                self.assertEqual(self.presses, 5 + index)
            with self.subTest(leg="second", index=index):
                result = self.replay(self.names, return_fault=(index, change))
                self.assertEqual(result[2], "window_mismatch")
                self.assertEqual(self.presses, 8 + index)

    def test_malformed_reply_never_triggers_another_request(self):
        for press in (1, 3, 7, 9, 10):
            with self.subTest(press=press):
                self.assertEqual(self.replay(self.names, malformed_at=press)[2], "window_mismatch")
                self.assertEqual(self.presses, press)
                self.assertNotEqual(self.exit_code, 0)

    def test_changed_final_edge_is_not_a_request_to_keep_walking(self):
        extra = dict(self.moves[0], direction="left")
        result = self.replay(self.names, last_edge=extra)
        self.assertFalse(result[1])
        self.assertEqual(self.presses, 10)
        self.assertNotEqual(self.exit_code, 0)

    @staticmethod
    def with_probe(move, trace):
        return dict(move, step_windows=trace, bank_presses_sent=len(trace),
                    upper_row_writes_observed=len(trace), bank_steps_disambiguated=1)

    def test_connected_polls_do_not_repair_a_disconnected_bank_reply(self):
        for press, receipt in enumerate([*self.moves, self.double, *self.returns], start=3):
            for flag in (False, None, 1, "true"):
                with self.subTest(press=press, flag=flag), patch.dict(receipt, mcu_connected=flag):
                    self.assertEqual(self.result(), "window_mismatch")
                    self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
                    self.assertEqual(self.presses, press)

    def test_next_right_press_must_repeat_the_probed_window(self):
        middle, end = self.rows[1:]
        abbreviated = end.replace("AX00", "AX0").replace(" ", "  ")
        self.moves[0] = self.with_probe(self.moves[0], [middle, abbreviated, middle])
        self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
        self.assertEqual(self.presses, 4)

    def test_first_probe_needs_the_next_independent_window(self):
        start, middle, end = self.rows
        original = self.moves[0]
        for probe in (start, "Z" * 56, "".join(name + " " for name in self.names[17:25])):
            with self.subTest(probe=probe):
                self.moves[0] = self.with_probe(original, [middle, probe, middle])
                self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
                self.assertEqual(self.presses, 3)
        self.moves[0] = self.with_probe(original, [middle, end, middle])
        self.assertEqual(self.replay(self.names), (True, True, "window_mismatch"))
        self.assertTrue(self.count_verified)

    def test_ambiguous_probe_stops_before_the_next_single_press(self):
        middle = self.rows[1]
        self.moves[0] = self.with_probe(self.moves[0], [middle, "REPEAT " * 8, middle])
        self.assertEqual(self.replay(self.names[:16] + ["REPEAT"] * 9)[2], "window_mismatch")
        self.assertEqual(self.presses, 3)

    def test_probe_cannot_report_the_edge_before_the_third_window(self):
        middle = self.rows[1]
        self.moves[0].update(step_windows=[middle, middle], bank_presses_sent=2)
        self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
        self.assertEqual(self.presses, 3)

    def test_second_probe_cannot_move_backwards_or_leave_the_census(self):
        start, middle, end = self.rows
        original = self.moves[1]
        for probe in (start, middle, "Z" * 56):
            with self.subTest(probe=probe):
                self.moves[1] = self.with_probe(original, [end, probe, end])
                self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
                self.assertEqual(self.presses, 4)
        shifted = "".join(name + " " for name in self.names[17:25])
        self.moves[1] = self.with_probe(original, [end, shifted, end])
        self.assertEqual(self.replay(self.names), (True, True, "window_mismatch"))
        self.assertTrue(self.count_verified)

    def test_count_probe_must_repeat_the_next_requested_window(self):
        start, middle, end = self.rows
        # The abbreviated probe still matches tracks 17-24, but its redraw
        # disagrees with the next requested step in the very same receipt.
        abbreviated = end.replace("AX00", "AX0").replace(" ", "  ")
        for probes, trace in [(1, [middle, start, middle, end]),
                              (1, [middle, abbreviated, middle, end]),
                              (2, [middle, end, middle, end, middle, end])]:
            with self.subTest(trace=trace):
                self.double = self.with_probe(self.double, trace)
                self.double["bank_steps_disambiguated"] = probes
                self.assertEqual(self.replay(self.names), (False, False, "window_mismatch"))
                self.assertEqual(self.presses, 7)

    def test_repeated_probe_from_third_window_must_agree_before_return(self):
        middle, end = self.rows[1:]
        shifted = "".join(name + " " for name in self.names[17:25])
        abbreviated = shifted.replace("AX00", "AX0").replace(" ", "  ")

        def receipt(move, prefix, probe):
            trace = prefix + ([end, end] if probe == end else [end, probe, end])
            return dict(self.with_probe(move, trace), bank_steps_disambiguated=int(probe != end))

        for single, double in [(end, shifted), (shifted, end), (shifted, abbreviated),
                               (end, end), (shifted, shifted)]:
            with self.subTest(single=single, double=double):
                self.moves[1] = receipt(self.moves[1], [], single)
                self.double = receipt(self.double, [middle], double)
                result = self.replay(self.names)
                if single == double:
                    self.assertEqual(result[:2], (True, True))
                    self.assertTrue(self.count_verified)
                else:
                    self.assertEqual(self.presses, 7)
                    self.assertEqual(result, (False, False, "window_mismatch"))

    def test_count_claim_distinguishes_settlement_from_an_extra_step(self):
        middle, end = self.rows[1:]
        self.double.update(bank_steps_disambiguated=1, bank_presses_sent=5, upper_row_writes_observed=5,
                           step_windows=[middle, end, middle, end, end])
        self.replay(self.names)
        self.assertTrue(self.count_verified)
        self.double["step_windows"] = [middle, end, end, middle, end]
        self.assertEqual(self.replay(self.names)[2], "window_mismatch")
        self.assertEqual(self.presses, 7)

    def test_single_press_requires_continuity_before_more_presses(self):
        for index, move in enumerate(self.moves):
            for change in [dict(direction="left" if index < 2 else "right"), dict(state="C"),
                           dict(window_before="Y" * 56), dict(strips=["bad"] * 8),
                           dict(requested_step_windows=[]), dict(bank_presses_sent=True)]:
                with self.subTest(index=index, change=change):
                    self.moves[index] = dict(move, **change)
                    result = self.replay(self.names)
                    self.moves[index] = move
                    self.assertEqual(self.presses, index + 3)
                    self.assertEqual(result, (False, False, "window_mismatch"))
                    self.assertNotEqual(self.exit_code, 0)

    def test_held_lcd_must_agree_with_the_claimed_strips(self):
        self.moves[0]["window_after"] = self.rows[2]
        self.assertFalse(self.replay(self.names)[0])

    def test_late_feedback_cannot_trigger_a_probe_or_setup(self):
        for state in [{}, ["unavailable"], {"connection": "unavailable"}, {"display": [1]},
                      {"connection": {"isConnected": False}, "display": {"upperRow": self.rows[0]}},
                      {"connection": {"isConnected": True}, "display": {"upperRow": " " * 56}},
                      {"connection": {"isConnected": True}, "display": {"upperRow": 42}}]:
            with self.subTest(state=state):
                self.replay(self.names, entry_state=state)
                self.assertEqual(self.presses, 0)

    def test_unidentified_or_nonzero_start_sends_no_bank_presses(self):
        for initial in (self.rows[1], "X" * 56, "short"):
            with self.subTest(initial=initial):
                self.replay(self.names, initial=initial)
                self.assertEqual(self.presses, 0)
        self.replay(self.names[:17] + self.names[:8])
        self.assertEqual(self.presses, 0)

    def test_ignored_first_press_cannot_confirm_a_left_edge(self):
        self.replay(self.names)
        self.assertTrue(self.edge_verified)
        for presses, key in enumerate(("first_edge", "second_edge"), start=1):
            for fault in [dict(mcu_connected=False), dict(reason="echo_timeout", upper_row_writes_observed=0),
                          dict(bank_steps_disambiguated=1), dict(bank_steps_disambiguated=False),
                          dict(window_before=self.rows[1]), dict(bank_probe_unresolved=True),
                          dict(requested_step_windows=[]), dict(bank_presses_sent=2)]:
                with self.subTest(edge=key, fault=fault):
                    result = self.replay(self.names, **{key: fault})
                    self.assertEqual(self.presses, presses)
                    self.assertNotEqual(self.exit_code, 0)
                    self.assertEqual(result, (False, False, "starting_edge_unverified"))

    def test_restoration_requires_a_fresh_left_edge_and_unchanged_final_observations(self):
        for change in [dict(mcu_connected=False), dict(reason="echo_timeout"), dict(direction="right"),
                       dict(window_before=self.rows[1]), dict(upper_row_writes_observed=0),
                       dict(bank_presses_sent=True), dict(banks_moved=1), dict(bank_probe_unresolved=True), dict(bank_steps_disambiguated=1),
                       dict(step_windows=[self.rows[1]])]:
            with self.subTest(change=change):
                self.assertEqual(self.replay(self.names, last_edge=change)[1:], (False, "restoration_unverified"))
        for fault in [dict(drift=True), dict(after_refresh=True), dict(transient=(8, "selection"))]:
            with self.subTest(fault=fault):
                _, restored, comparison = self.replay(self.names, **fault)
                self.assertFalse(restored)
                self.assertNotEqual(comparison, "exact_three_window_round_trip")

    def test_restoration_must_hold_after_the_first_matching_sample(self):
        self.assertFalse(self.replay(self.names, drift=True)[1])

    def test_one_blocked_poll_cannot_establish_a_stable_window(self):
        self.assertEqual(self.replay(self.names, stall=True)[2], "unstable_window")

    def test_final_window_cannot_hide_a_skipped_intermediate_bank(self):
        for key, bad in [("step_windows", [self.rows[2]] * 2),
                         ("requested_step_windows", self.rows[::-1][:2]),
                         ("banks_moved", 1), ("bank_presses_sent", 3),
                         ("upper_row_writes_observed", 1), ("window_before", self.rows[1])]:
            with self.subTest(key=key):
                original = self.double[key]
                self.double[key] = bad
                self.assertEqual(self.result(), "window_mismatch")
                self.double[key] = original

    def test_disconnected_cached_row_cannot_corroborate_a_move(self):
        row = self.rows[1]
        self.assertEqual(connected_upper_row(dict(isConnected=True, upperRow=row)), row)
        for flag in [False, None, 1, "true"]:
            with self.subTest(flag=flag):
                cached = connected_upper_row(dict(isConnected=flag, upperRow=row))
                self.assertIsNone(cached)
                self.held[0] = [cached]
                self.assertEqual(self.result(), "unstable_window")

    def test_each_reply_must_hold_until_the_next_move(self):
        for index, rows in enumerate(self.held):
            for bad in [[], [None], rows + ["drift"] + rows]:
                with self.subTest(index=index, observations=bad):
                    self.held[index] = bad
                    self.assertEqual(self.result(), "unstable_window")
                    self.held[index] = rows

    def snapshot(self, refresh, tracks):
        driver = Mock()
        driver.tool.return_value = refresh
        driver.resource.return_value = tracks
        return track_names(driver)

    def result(self, **after):
        end = {**self.census, "fetched_at": "2026-01-01T00:00:10.000Z", **after}
        return compare_windows(self.census, self.moves + [self.double] + self.returns, end, self.held)

    def test_matching_rows_require_two_separate_track_observations(self):
        for stamp in [None, "invalid", self.census["fetched_at"], "2026-01-01T00:00:00.999Z"]:
            with self.subTest(stamp=stamp):
                self.assertEqual(self.result(fetched_at=stamp), "unstable_census")
        self.census.update(project_epoch=5, section_revision=1)
        self.assertEqual(self.result(project_epoch=6, section_revision=2), "unstable_census")
        self.assertEqual(self.result(project_epoch=5, section_revision=2), "exact_three_window_round_trip")

    def test_same_labels_do_not_prove_the_same_tracks_or_selection(self):
        rows = self.tracks["data"]
        for changes in [{0: dict(track_ref="trk_00000000-0000-4000-8000-999999999999")},
                        {0: dict(track_ref=rows[1]["track_ref"]), 1: dict(track_ref=rows[0]["track_ref"])},
                        {0: dict(isSelected=False), 24: dict(isSelected=True)}]:
            with self.subTest(changes=changes):
                data = [dict(row, **changes.get(i, {})) for i, row in enumerate(rows)]
                end = self.snapshot(self.refresh, dict(self.tracks, data=data, fetched_at="2026-01-01T00:00:10.000Z"))
                self.assertEqual(self.result(**end), "unstable_census")

    def test_matching_invalid_references_or_selection_are_not_identity(self):
        rows = self.tracks["data"]
        for change in [dict(track_ref=None), dict(track_ref=""), dict(track_ref="mix_wrong"),
                       dict(track_ref=rows[0]["track_ref"]), dict(isSelected=None), dict(isSelected=0)]:
            with self.subTest(change=change):
                data = rows[:-1] + [dict(rows[-1], **change)]
                self.census = self.snapshot(self.refresh, dict(self.tracks, data=data))
                self.assertEqual(self.result(), "unstable_census")

    def test_recent_cache_label_does_not_prove_a_track_refresh(self):
        later = dict(self.tracks, fetched_at="2026-01-01T00:00:10.000Z")
        for receipt, resource in [("scheduled", later), (self.refresh, ["invalid"])]:
            self.assertEqual(self.result(**self.snapshot(receipt, resource)), "unstable_census")
        for changes in [dict(refreshed=False), dict(refreshed=1), dict(changed_sections=["transport"]),
                        dict(changed_sections="tracks"), dict(operation="other"), dict(source="none")]:
            with self.subTest(changes=changes):
                end = self.snapshot({**self.refresh, **changes}, later)
                self.assertEqual(self.result(**end), "unstable_census")
        for changes in [dict(ax_occluded=True), dict(ax_occluded=None), dict(reason="collapsed_track_stack"),
                        dict(collapsed_stacks=[1]), dict(data=[{"id": False}]), dict(data=None)]:
            with self.subTest(changes=changes):
                end = self.snapshot(self.refresh, {**later, **changes})
                self.assertEqual(self.result(**end), "unstable_census")

    def test_round_trip_is_only_a_comparison(self):
        self.assertEqual(self.result(), "exact_three_window_round_trip")

    def test_collision_outside_all_windows(self):
        self.names[-1] = self.names[0] + " copy"
        self.assertEqual(self.result(), "ambiguous_prefix")

    def test_missing_and_changed_census(self):
        for change in [dict(readable=False), dict(source="cache"), dict(names=self.names[::-1]),
                       dict(ids=[0]*25)]:
            self.assertEqual(self.result(**change), "unstable_census")

    def test_abbreviation_is_not_identity(self):
        self.names[4] = "Audio Track"
        self.assertEqual(self.result(), "unsupported_fixture")

    def test_matching_names_do_not_hide_stale_or_unresolved_feedback(self):
        move = self.moves[2]
        for key, bad in [("operation", "other"), ("channel", "AX"), ("verified", 1),
                         ("verify_source", "cache"), ("upper_row_writes_observed", 0),
                         ("upper_row_writes_observed", True), ("bank_presses_sent", 2),
                         ("banks_requested", True), ("banks_moved", 0), ("bank_steps_disambiguated", 1),
                         ("bank_probe_unresolved", True), ("step_windows", [self.rows[0], self.rows[1]])]:
            with self.subTest(key=key, value=bad):
                self.moves[2] = move.copy()
                del self.moves[2][key]
                self.assertEqual(self.result(), "window_mismatch")
                self.moves[2][key] = bad
                self.assertEqual(self.result(), "window_mismatch")
                self.moves[2] = move

    def test_every_move_needs_a_fresh_ordered_window(self):
        for move in self.moves:
            for key, bad in [("state", "B"), ("window_before", ""), ("window_after", "x"*56),
                             ("requested_step_windows", []), ("strips", move["strips"][::-1])]:
                saved = move[key]
                move[key] = bad
                self.assertEqual(self.result(), "window_mismatch")
                move[key] = saved
        self.held.pop()
        self.assertEqual(self.result(), "unstable_window")
        self.moves.pop()
        self.assertEqual(self.result(), "window_mismatch")


if __name__ == "__main__":
    unittest.main()
