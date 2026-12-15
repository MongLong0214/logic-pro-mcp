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
                                   requested_step_windows=[row], strips=row.split()))

    def result(self, **after):
        return compare_windows(self.census, self.moves, {**self.census, **after})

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

    def test_every_move_needs_a_fresh_ordered_window(self):
        for move in self.moves:
            for key, bad in [("state", "B"), ("window_before", ""), ("window_after", "x"*56),
                             ("requested_step_windows", []), ("strips", move["strips"][::-1])]:
                saved = move[key]
                move[key] = bad
                self.assertEqual(self.result(), "window_mismatch")
                move[key] = saved
        self.moves.pop()
        self.assertEqual(self.result(), "window_mismatch")


if __name__ == "__main__":
    unittest.main()
