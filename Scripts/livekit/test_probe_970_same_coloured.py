"""Offline tests for the disposable track-colour experiment."""
import unittest

from probe_970_same_coloured import ProbeError, measure


class Fixture:
    def __init__(self, groups=((0, 1), (0, 1), (2, 3), (2, 3))):
        self.groups = groups
        self.current = (2,)
        self.presses = 0

    def selection(self):
        return self.current

    def select(self, index):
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
            self.assertEqual(fx.current, (2,))

    def test_inert_selection_never_presses_menu(self):
        fx = Fixture()
        fx.select = lambda _: None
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
        self.assertEqual(fx.current, (2,))

    def test_restoration_must_be_observed(self):
        fx = Fixture()
        select = fx.select
        fx.select = lambda i: select(i) if fx.presses < 8 else None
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


if __name__ == "__main__":
    unittest.main()
