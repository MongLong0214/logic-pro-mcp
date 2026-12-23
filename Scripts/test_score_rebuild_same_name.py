"""Two tracks with one name on the screen: each region belongs to the row it lies in, and a name on two regions is refused."""
import unittest

from .score_rebuild import logic


class Rows(logic.Session):
    """Track rows and their lanes as the accessibility tree gives them, without Logic."""

    def __init__(self, rows, lanes):
        self.meta = dict(lanes=dict.fromkeys(name for _, name in lanes))
        self.heads = [dict(kind="row", Description=title, Position=dict(x=0, y=60 * i), Size=dict(w=200, h=60)) for i, title in enumerate(rows)]
        self.areas = [dict(Description=rows[i], Position=dict(x=200, y=60 * i), Size=dict(w=900, h=60),
                           regions=[dict(Description=name + ", MIDI", row=i)]) for i, name in lanes]

    def rows(self):
        return self.heads, self.areas

    def find(self, e, *_, **__):
        return e["regions"]

    def get(self, e, *_, **__):
        return dict(Value=0)

    def v(self, e, name):
        return e.get(name)


class SameName(unittest.TestCase):
    def test_a_region_is_bound_to_the_row_it_lies_in(self):
        s = Rows(["트랙 ‘Keys’", "트랙 ‘Bass’", "트랙 ‘Keys’"], [(2, "Second"), (0, "First"), (1, "Low")])
        found = s.mapping()
        self.assertEqual({name: s.heads.index(row) for name, (row, _) in found.items()}, dict(First=0, Low=1, Second=2))

    def test_one_region_name_twice_is_refused(self):
        s = Rows(["트랙 ‘Keys’", "트랙 ‘Keys’"], [(0, "Part"), (1, "Part")])
        with self.assertRaisesRegex(RuntimeError, "duplicate region"):
            s.mapping()
