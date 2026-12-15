import unittest

from scribble_window import compare_windows


class ScribbleWindowTests(unittest.TestCase):
    def setUp(self):
        self.names = [f"AX{i:04}" for i in range(25)]
        self.census = dict(readable=True, source="ax_live", ids=list(range(25)), names=self.names)
        self.rows = ["".join(name + " " for name in self.names[i:i+8]) for i in (0, 8, 16)]
        self.moves = []
        for start, end in [(0, 1), (1, 2), (2, 1), (1, 0)]:
            row = self.rows[end]
            self.moves.append(dict(state="A", direction="right" if end > start else "left",
                                   window_before=self.rows[start], window_after=row,
                                   operation="mixer.bank", channel="MCU", verified=True,
                                   verify_source="mcu_lcd_upper_row", banks_requested=1, banks_moved=1,
                                   bank_presses_sent=1, bank_steps_disambiguated=0, bank_probe_unresolved=False,
                                   upper_row_writes_observed=2, step_windows=[row],
                                   requested_step_windows=[row], strips=row.split()))

        self.double = dict(self.moves[1], window_before=self.rows[0], banks_requested=2,
                           banks_moved=2, bank_presses_sent=2, step_windows=self.rows[1:],
                           requested_step_windows=self.rows[1:])
        self.held = [[move["window_after"]] for move in self.moves + [self.double]]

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

    def test_each_reply_must_hold_until_the_next_move(self):
        for index, rows in enumerate(self.held):
            for bad in [[], [None], rows + ["drift"] + rows]:
                with self.subTest(index=index, observations=bad):
                    self.held[index] = bad
                    self.assertEqual(self.result(), "unstable_window")
                    self.held[index] = rows

    def result(self, **after):
        return compare_windows(self.census, self.moves + [self.double], {**self.census, **after}, self.held)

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
