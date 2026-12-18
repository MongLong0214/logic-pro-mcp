"""Track focus presses the radio button through AX instead of a screen-coordinate click."""
import unittest

from Scripts.score_rebuild import logic


class Stub(logic.Session):
    def __init__(self, inside=True, fit_fixes=True):
        self.calls, self.value = [], 0
        self._inside, self._fit_fixes = inside, fit_fixes

    def inside(self, w, e):
        return self._inside

    def fit_window(self, w):
        self.calls.append(("fit", w))
        if self._fit_fixes:
            self._inside = True

    class _AX:
        def __init__(self, ui):
            self.ui = ui

        def perform(self, e, act):
            self.ui.calls.append(("perform", act))
            return 0

    @property
    def ax(self):
        return Stub._AX(self)

    def mapping(self):
        return {"Keys": ("row", "reg")}

    def project(self):
        return "w"

    def get(self, root, role, title):
        return (role, title)

    press_works = True

    def press(self, e, w=None, act="AXPress"):
        self.calls.append(("press", e))
        if self.press_works:
            self.value = 1

    def click(self, w, e):
        self.calls.append(("click", e))
        self.value = 1

    def v(self, e, key):
        return self.value if key == "Value" else False

    def set(self, e, val, w, key="Value"):
        self.calls.append(("set", key, val))


class TestFocusPress(unittest.TestCase):
    def test_focus_uses_ax_press_not_coordinates(self):
        ui = Stub()
        try:
            ui.focus("Keys")
        except Exception:
            pass
        self.assertIn(("press", ("RadioButton", "포커스 있음")), ui.calls)
        self.assertNotIn(("click", ("RadioButton", "포커스 있음")), ui.calls)


class TestFocusFallback(unittest.TestCase):
    def test_click_fallback_when_press_does_not_toggle(self):
        ui = Stub()
        ui.press_works = False
        try:
            ui.focus("Keys")
        except Exception:
            pass
        radio = ("RadioButton", "포커스 있음")
        self.assertEqual([c for c in ui.calls if c[0] in ("press", "click")][:2], [("press", radio), ("click", radio)])
        self.assertEqual(ui.value, 1)


class TestOffWindowRow(unittest.TestCase):
    def test_row_below_window_fits_window_before_press(self):
        ui = Stub(inside=False)
        try:
            ui.focus("Keys")
        except Exception:
            pass
        kinds = [c[0] for c in ui.calls]
        self.assertLess(kinds.index("fit"), kinds.index("press"))

    def test_row_still_outside_scrolls_then_refuses(self):
        ui = Stub(inside=False, fit_fixes=False)
        with self.assertRaisesRegex(RuntimeError, "outside the project window"):
            ui.focus("Keys")
        self.assertIn(("perform", "AXScrollToVisible"), ui.calls)
        self.assertNotIn("press", [c[0] for c in ui.calls])


class TestPressSignature(unittest.TestCase):
    def test_single_press_method_takes_element_first(self):
        import inspect
        self.assertEqual(list(inspect.signature(logic.UI.press).parameters)[:3], ["self", "e", "w"])
        source = inspect.getsource(logic.UI)
        self.assertEqual(source.count("    def press("), 1)


if __name__ == "__main__":
    unittest.main()
