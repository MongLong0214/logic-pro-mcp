"""Every press, write and click reveals its control first; window size never decides correctness.

2026-12-18 (focus-diag-1749.json): in a 1024x774 window the 'Opening' focus radio sat 44 px below the
window's bottom edge; AXPress was ignored and a coordinate click hit the desktop. The fake AX tree below
models windows, nested scroll areas with scroll bars and elements Logic recreates after a scroll.
"""
import unittest
from unittest import mock

from Scripts.score_rebuild import logic


_quiet = mock.patch.object(logic.time, "sleep", lambda s: None)  # offline fake; no UI to wait for


def setUpModule():
    _quiet.start()


def tearDownModule():
    _quiet.stop()


class N:
    def __init__(self, role, x, y, w, h, parent=None, name=None):
        self.role, self.x, self.y, self.w, self.h, self.parent, self.name = role, x, y, w, h, parent, name
        self.value, self.vbar, self.hbar, self.stv = None, None, None, False
        self.children, self.orientation, self.refuse = [], None, False
        self.cw, self.ch = w, h

    def __repr__(self):
        return f"N({self.role},{self.name})"


class Bar(N):
    def __init__(self, area, settable=True, step=None):
        super().__init__("AXScrollBar", 0, 0, 0, 0, area)
        self.value, self.settable, self.step = 0.0, settable, step


class Tree:
    def __init__(self, win_w, win_h):
        self.win = N("AXWindow", 0, 0, win_w, win_h)
        self.recreate = False
        self.gen = {}

    def area(self, parent, x, y, w, h, cw, ch, vbar=True, hbar=True, settable=True, step=None):
        a = N("AXScrollArea", x, y, w, h, parent)
        a.cw, a.ch = cw, ch
        a.vbar = Bar(a, settable, step) if vbar else None
        a.hbar = Bar(a, settable, step) if hbar else None
        return a

    def pos(self, n):
        if n.parent is None:
            return n.x, n.y
        px, py = self.pos(n.parent)
        p = n.parent
        if p.role == "AXScrollArea":
            px -= (p.hbar.value if p.hbar else 0) * max(0, p.cw - p.w)
            py -= (p.vbar.value if p.vbar else 0) * max(0, p.ch - p.h)
        return px + n.x, py + n.y

    def scrolled(self):
        if self.recreate:  # Logic rebuilds the rows after a scroll: old handles go stale
            for name, n in [(k, n) for k, n in self.gen.items() if n.role != "AXLayoutItem"]:
                fresh = N(n.role, n.x, n.y, n.w, n.h, n.parent, n.name)
                fresh.stv = n.stv
                n.parent = None
                self.gen[name] = fresh

    def add(self, name, parent, x, y, w=20, h=18, role="AXRadioButton"):
        self.gen[name] = N(role, x, y, w, h, parent, name)
        return self.gen[name]


class FakeAX:
    def __init__(self, tree, calls):
        self.tree, self.calls = tree, calls

    def perform(self, e, act):
        self.calls.append(("perform", act, e))
        if act == "AXScrollToVisible":
            if not e.stv:
                return -25206
            for a in self.ancestors(e):
                if a.role == "AXScrollArea":
                    x, y = self.tree.pos(e)
                    ax, ay = self.tree.pos(a)
                    if a.vbar and a.ch > a.h:
                        a.vbar.value = min(1, max(0, a.vbar.value + (y - ay - a.h / 2) / (a.ch - a.h)))
            self.tree.scrolled()
            return 0
        if act in ("AXIncrement", "AXDecrement"):
            if not getattr(e, "step", None):
                return -25206
            e.value = min(1.0, max(0.0, e.value + (e.step if act == "AXIncrement" else -e.step)))
            self.tree.scrolled()
            return 0
        return 0

    @staticmethod
    def ancestors(e):
        while e.parent:
            e = e.parent
            yield e


class Fake(logic.UI):
    def __init__(self, tree):
        self.tree, self.calls = tree, []
        self.fakeax = FakeAX(tree, self.calls)

    @property
    def ax(self):
        return self.fakeax

    def at(self, w):
        pass

    def active(self):
        pass

    def v(self, e, k):
        if k == "Role":
            return e.role
        if k == "Position":
            x, y = self.tree.pos(e)
            return dict(x=x, y=y)
        if k == "Size":
            return dict(w=e.w, h=e.h)
        if k in ("Value", "Selected"):
            return e.value
        if k == "Orientation":
            return e.orientation
        return e.name

    def kids(self, e, k="Children"):
        return e.children

    def el(self, e, k):
        return {"Parent": e.parent, "VerticalScrollBar": e.vbar, "HorizontalScrollBar": e.hbar}.get(k)

    def write(self, e, key, val):
        self.calls.append(("write", key, val, e))
        if isinstance(e, Bar):
            if not e.settable:
                return -25200
            e.value = min(1.0, max(0.0, float(val)))
            self.tree.scrolled()
            return 0
        if e.refuse and not self.shown(*self.measure(lambda: e, self.tree.win)[2:4]):  # Logic ignores this write while the control is off screen
            return 0
        e.value = val
        return 0

    def tap(self, w, e):
        self.calls.append(("tap", e))

    def visible(self, e):
        _, _, rect, clip, _ = self.measure(lambda: e, self.tree.win)
        return self.full(rect, clip)

    def acted(self):
        return [c for c in self.calls if c[0] == "tap" or (c[0] == "perform" and c[1] == "AXPress")
                or (c[0] == "write" and not isinstance(c[3], Bar))]


def tracks(win_w, win_h, rows=30, area_h=None, **kw):
    """Logic-like layout: a track list scroll area under a 100 px control bar. area_h larger than the window
    reproduces focus-diag-1749.json, where the area's AX frame ran past the window's bottom edge."""
    t = Tree(win_w, win_h)
    area = t.area(t.win, 0, 100, win_w, area_h or win_h - 100, win_w, rows * 60, hbar=False, **kw)
    for i in range(rows):
        row = t.add("row%d" % i, area, 0, i * 60, win_w, 58, role="AXLayoutItem")
        t.add("radio%d" % i, row, 10, 20)
    return t, area


class TestWindowSizes(unittest.TestCase):
    def test_every_row_pressable_in_800_1024_and_full_screen(self):
        for size in [(800, 600), (1024, 774), (1728, 1079)]:
            for i in (0, 8, 9, 15, 29):
                t, _ = tracks(*size)
                ui = Fake(t)
                ui.press(lambda i=i: t.gen["radio%d" % i], t.win)
                pressed = ui.acted()[-1][2]
                self.assertIs(pressed, t.gen["radio%d" % i], (size, i))
                self.assertTrue(ui.visible(pressed), (size, i))

    def test_diag_case_row_44px_below_bottom_is_scrolled_not_clicked_blind(self):
        t, _ = tracks(1024, 774, area_h=900)
        target = t.gen["radio11"]  # y = 100 + 660 + 20 = 780 .. 798, past 774
        ui = Fake(t)
        self.assertFalse(ui.visible(target))
        ui.click(t.win, lambda: t.gen["radio11"])
        self.assertEqual(ui.acted(), [("tap", target)])
        self.assertTrue(ui.visible(target))


class TestDirections(unittest.TestCase):
    def test_row_above_viewport(self):
        t, area = tracks(1024, 774)
        area.vbar.value = 1.0
        ui = Fake(t)
        self.assertFalse(ui.visible(t.gen["radio0"]))
        ui.press(lambda: t.gen["radio0"], t.win)
        self.assertTrue(ui.visible(t.gen["radio0"]))

    def horizontal(self, start, x):
        t = Tree(800, 600)
        area = t.area(t.win, 0, 0, 800, 600, 3000, 600, vbar=False)
        area.hbar.value = start
        t.add("knob", area, x, 100)
        ui = Fake(t)
        self.assertFalse(ui.visible(t.gen["knob"]))
        ui.press(lambda: t.gen["knob"], t.win)
        self.assertTrue(ui.visible(t.gen["knob"]))

    def test_control_right_of_viewport(self):
        self.horizontal(0.0, 2500)

    def test_control_left_of_viewport(self):
        self.horizontal(1.0, 30)


class TestNested(unittest.TestCase):
    def test_inner_horizontal_inside_outer_vertical(self):
        t = Tree(800, 600)
        outer = t.area(t.win, 0, 0, 800, 600, 800, 3000, hbar=False)
        inner = t.area(outer, 0, 2000, 800, 200, 4000, 200, vbar=False)
        t.add("pan", inner, 3500, 50, role="AXSlider").refuse = True
        ui = Fake(t)
        ui.set(lambda: t.gen["pan"], 0.5, t.win)
        self.assertTrue(ui.visible(t.gen["pan"]))
        self.assertGreater(outer.vbar.value, 0)
        self.assertGreater(inner.hbar.value, 0)
        self.assertEqual(t.gen["pan"].value, 0.5)


class TestRecreated(unittest.TestCase):
    def test_element_recreated_after_scroll_is_re_resolved(self):
        t, _ = tracks(1024, 774)
        t.recreate = True
        stale = t.gen["radio20"]
        ui = Fake(t)
        ui.press(lambda: t.gen["radio20"], t.win)
        pressed = ui.acted()[-1][2]
        self.assertIsNot(pressed, stale)
        self.assertIs(pressed, t.gen["radio20"])
        self.assertTrue(ui.visible(pressed))


class TestFallbacks(unittest.TestCase):
    def test_scroll_to_visible_used_when_offered(self):
        t, area = tracks(1024, 774)
        t.gen["radio25"].stv = True
        ui = Fake(t)
        ui.press(lambda: t.gen["radio25"], t.win)
        self.assertIn("AXScrollToVisible", [c[1] for c in ui.calls if c[0] == "perform"])
        self.assertFalse([c for c in ui.calls if c[0] == "write"])
        self.assertTrue(ui.visible(t.gen["radio25"]))

    def test_increment_when_scroll_bar_value_not_settable(self):
        t, area = tracks(800, 600, settable=False, step=0.02)
        ui = Fake(t)
        ui.press(lambda: t.gen["radio22"], t.win)
        self.assertIn("AXIncrement", [c[1] for c in ui.calls if c[0] == "perform"])
        self.assertTrue(ui.visible(t.gen["radio22"]))


class TestNotVisible(unittest.TestCase):
    def assert_refused(self, t, act):
        ui = Fake(t)
        with self.assertRaisesRegex(RuntimeError, "not_visible.*element.*window"):
            act(ui)
        # only the ungated AX write attempt (tier 1, ignored off screen); never a press or a click
        self.assertEqual([c for c in ui.acted() if c[0] != "write"], [])
        self.assertTrue(all(c[3].value is None for c in ui.acted()))

    def test_no_scroll_bar_no_scroll_to_visible(self):
        t, _ = tracks(1024, 774, settable=False)
        t.gen["radio20"].refuse = True
        self.assert_refused(t, lambda ui: ui.click(t.win, t.gen["radio20"]))
        self.assert_refused(t, lambda ui: ui.press(t.gen["radio20"], t.win))
        self.assert_refused(t, lambda ui: ui.set(t.gen["radio20"], True, t.win, "Selected"))

    def test_outside_window_without_scroll_area(self):
        t = Tree(800, 600)
        t.add("ok", t.win, 790, 300)
        self.assert_refused(t, lambda ui: ui.press(t.gen["ok"], t.win))

    def test_sliver_without_scroll_refuses(self):
        t = Tree(800, 600)
        t.add("sliver", t.win, 790, 300, 40, 18)  # 10 px visible, no scroll area
        self.assert_refused(t, lambda ui: ui.click(t.win, t.gen["sliver"]))


class TestPartial(unittest.TestCase):
    """Rule (x-brain DEC 2026-12-18): scroll to maximize the visible part, act when it is >= 20x12 px,
    coordinate clicks hit its centre."""

    def test_marker_past_right_edge_without_scroll_passes_at_visible_centre(self):
        t = Tree(1920, 1080)
        t.add("Section 2", t.win, 1669, 979, 384, 64, role="AXLayoutItem")  # live 19:41:53 frame
        ui = Fake(t)
        ui.set(lambda: t.gen["Section 2"], True, t.win, "Selected")
        self.assertTrue(t.gen["Section 2"].value)
        self.assertEqual(ui.point(t.gen["Section 2"], t.win), ((1669 + 1920) // 2, (979 + 1043) // 2))

    def test_three_viewports_wide_with_centre_offscreen_passes(self):
        t = Tree(800, 600)
        t.add("region", t.win, -1400, 200, 2400, 40, role="AXLayoutItem")  # centre x = -200
        ui = Fake(t)
        ui.click(t.win, t.gen["region"])
        self.assertEqual(ui.acted(), [("tap", t.gen["region"])])
        self.assertEqual(ui.point(t.gen["region"], t.win), (400, 220))

    def test_partially_off_each_edge_scrolls_fully_in(self):
        for x, y, hv, vv in [(-10, 300, 0.5, 0.5), (790, 300, 0.5, 0.5), (300, -8, 0.5, 0.5), (300, 590, 0.5, 0.5)]:
            t = Tree(800, 600)
            area = t.area(t.win, 0, 0, 800, 600, 1600, 1200)
            area.hbar.value, area.vbar.value = hv, vv
            t.add("k", area, x + 400, y + 300)
            ui = Fake(t)
            ui.press(lambda: t.gen["k"], t.win)
            self.assertTrue(ui.full(*ui.measure(lambda: t.gen["k"], t.win)[2:4]), (x, y))

    def test_sliver_scrolls_in_then_passes(self):
        t = Tree(800, 600)
        area = t.area(t.win, 0, 0, 800, 600, 2400, 600, vbar=False)
        t.add("sliver", area, 795, 300, 40, 18)
        ui = Fake(t)
        ui.click(t.win, lambda: t.gen["sliver"])
        self.assertTrue(ui.full(*ui.measure(lambda: t.gen["sliver"], t.win)[2:4]))


class TestMenus(unittest.TestCase):
    def test_menu_items_are_not_window_clipped(self):
        t = Tree(800, 600)
        menu = N("AXMenu", 0, 0, 100, 400, t.win)
        item = N("AXMenuItem", 0, 900, 100, 20, menu)
        ui = Fake(t)
        ui.press(item, t.win)
        self.assertEqual(ui.acted()[-1][2], item)


if __name__ == "__main__":
    unittest.main()


class TestAxFirst(unittest.TestCase):
    def test_off_window_section_selected_by_ax_write_without_scrolling(self):
        t = Tree(1920, 1080)
        t.add("Section 3", t.win, 2053, 1044, 576, 64, role="AXLayoutItem")  # live 19:46:15 frame
        ui = Fake(t)
        ui.set(lambda: t.gen["Section 3"], True, t.win, "Selected")
        self.assertTrue(t.gen["Section 3"].value)
        self.assertEqual([c[0] for c in ui.calls], ["write"])

    def test_ignored_write_reveals_through_group_scroll_bar_child_then_writes(self):
        t = Tree(1920, 1080)
        group = N("AXGroup", 0, 30, 1920, 1050, t.win)
        bar = Bar(group)
        bar.orientation = "AXHorizontalOrientation"
        group.children, group.cw = [bar], 6000
        group.hbar = None
        t.pos_bar = bar
        sec = t.add("Section 3", group, 2053, 1014, 576, 64, role="AXLayoutItem")
        sec.refuse = True
        ui = Fake(t)
        orig = Tree.pos

        def pos(tree, n):  # the group scrolls through its child bar
            if n.parent is group:
                return n.x - bar.value * (group.cw - group.w), group.y + n.y
            return orig(tree, n)

        t.pos = pos.__get__(t)
        ui.set(lambda: t.gen["Section 3"], True, t.win, "Selected")
        self.assertTrue(sec.value)
        self.assertGreater(bar.value, 0)

    def section_without_bars(self, moves):
        t = Tree(1920, 1080)
        group = N("AXGroup", 0, 30, 1920, 1050, t.win)
        t.add("Section 3", group, 2053, 1014, 576, 64, role="AXLayoutItem").refuse = True
        ui = Fake(t)

        def locate(e, w):  # playhead catch scrolls the arrangement so the section starts at x = 600
            ui.calls.append(("locate", e))
            if moves:
                e.x = 600
            return moves

        ui.locate = locate
        return t, ui

    def test_no_scroll_bar_locate_scroll_brings_section_in(self):
        t, ui = self.section_without_bars(True)
        ui.set(lambda: t.gen["Section 3"], True, t.win, "Selected")
        self.assertTrue(t.gen["Section 3"].value)
        self.assertIn("locate", [c[0] for c in ui.calls])

    def test_no_scroll_bar_and_locate_fails_is_not_visible(self):
        t, ui = self.section_without_bars(False)
        with self.assertRaisesRegex(RuntimeError, "not_visible"):
            ui.set(lambda: t.gen["Section 3"], True, t.win, "Selected")
        self.assertFalse(t.gen["Section 3"].value)
