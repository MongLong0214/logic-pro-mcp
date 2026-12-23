"""Two tracks with one name on the screen: each region belongs to the row it lies in, and a name on two regions is refused."""
import unittest

from .score_rebuild import logic


class Rows(logic.Session):
    """Track rows and their lanes as the accessibility tree gives them, without Logic."""

    def __init__(self, rows, lanes):
        self.radio = dict(Value=0)
        self.meta = dict(lanes=dict.fromkeys(name for _, name in lanes))
        self.heads = [dict(kind="row", Description=title, Position=dict(x=0, y=60 * i), Size=dict(w=200, h=60)) for i, title in enumerate(rows)]
        self.areas = [dict(Description=rows[i], Position=dict(x=200, y=60 * i), Size=dict(w=900, h=60),
                           regions=[dict(Description=name + ", MIDI", row=i)]) for i, name in lanes]

    def rows(self):
        return self.heads, self.areas

    def find(self, e, *_, **__):
        return e["regions"]

    def get(self, e, kind, *_, **__):
        return self.radio if kind == "RadioButton" else dict(Value=0)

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


class CutLead(unittest.TestCase):
    """The bar in front of a pickup, imported onto the track of the first part, as Logic 13 did it."""

    def run_cut(self, after):
        from unittest import mock
        from .score_rebuild import locales, midi

        s = Rows(["1", "2"], [(0, "Bass Line"), (1, "Keys")])
        s.areas[0]["regions"].insert(0, dict(Description=midi.LEAD + ", MIDI", row=0))
        s.meta["lanes"][midi.LEAD] = None
        for area in s.areas:
            for region in area["regions"]:
                region["Selected"] = region["Description"].startswith("Keys")
        seen = []

        def menu(*path):
            seen.append((path[-1], [r["Description"] for a in s.areas for r in a["regions"] if r["Selected"]]))
            if path == locales.CUT_SECTION:
                after(s)

        s.select_all = lambda: None
        s.ax, s.el, s.log, s.kids = mock.Mock(), lambda *_: {}, lambda *_: None, lambda *_: ()
        s.press = lambda e, w: e.update(Value=1)
        s.menu, s.set = menu, lambda e, value, w, name: e.update({name: value})
        with mock.patch.object(locales, "draft", return_value=None), mock.patch.object(locales.time, "sleep"), \
                mock.patch.object(logic, "wait", lambda ready, why, *_: ready() or self.fail(why)):
            locales.cut_lead(s)
        return s, seen

    def test_only_the_bar_is_selected_and_every_part_stays(self):
        s, seen = self.run_cut(lambda s: s.areas[0]["regions"].pop(0))
        self.assertEqual([names for _, names in seen], [["Lead-in, MIDI"]] * 2)
        self.assertEqual(sorted(s.mapping()), ["Bass Line", "Keys"])

    def test_a_cut_that_takes_a_part_along_is_an_error(self):
        with self.assertRaisesRegex(AssertionError, "bar before the pickup"):
            self.run_cut(lambda s: s.areas[0]["regions"].clear())
