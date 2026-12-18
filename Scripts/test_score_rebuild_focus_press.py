"""Track focus presses the radio button through AX instead of a screen-coordinate click."""
import unittest

from Scripts.score_rebuild import logic


class Stub(logic.Session):
    def __init__(self):
        self.calls, self.value = [], 0

    def mapping(self):
        return {"Keys": ("row", "reg")}

    def project(self):
        return "w"

    def get(self, root, role, title):
        return (role, title)

    def press(self, e, w=None, act="AXPress"):
        self.calls.append(("press", e))
        self.value = 1

    def click(self, w, e):
        self.calls.append(("click", e))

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


class TestPressSignature(unittest.TestCase):
    def test_single_press_method_takes_element_first(self):
        import inspect
        self.assertEqual(list(inspect.signature(logic.UI.press).parameters)[:3], ["self", "e", "w"])
        source = inspect.getsource(logic.UI)
        self.assertEqual(source.count("    def press("), 1)


if __name__ == "__main__":
    unittest.main()
