"""A disabled menu item caused by an open inline editor is committed, then pressed."""
import unittest
from unittest import mock

from Scripts.score_rebuild import logic


class Stub(logic.Session):
    def __init__(self, editing_steps, enable_after_key=True):
        self.keys, self.pressed = [], []
        self.edit = list(editing_steps)
        self.enabled = False
        self.enable_after_key = enable_after_key
        self.pid = 1

    def editing(self):
        return self.edit.pop(0) if self.edit else False

    def v(self, e, key):
        return self.enabled if key == "Enabled" else None


class TestSettle(unittest.TestCase):
    def run_settle(self, ui):
        def fake(script):
            ui.keys.append(script.rsplit("key code ", 1)[1].split()[0])
            if ui.enable_after_key:
                ui.enabled = True
        with mock.patch.object(logic, "automate", side_effect=fake), \
                mock.patch.object(logic, "keyboard_id", return_value="com.apple.keylayout.ABC"), \
                mock.patch.object(logic.time, "sleep"):
            ui.settle("item", timeout=0.05)

    def test_open_editor_is_committed_with_return(self):
        ui = Stub([True])
        self.run_settle(ui)
        self.assertEqual(ui.keys, ["36"])
        self.assertTrue(ui.enabled)

    def test_no_escape_even_if_still_editing(self):
        # Escape opens Logic's Tool menu in the tracks area; settle sends Return only.
        ui = Stub([True, True], enable_after_key=False)
        self.run_settle(ui)
        self.assertEqual(ui.keys, ["36"])

    def test_no_keys_when_not_editing(self):
        ui = Stub([False])
        self.run_settle(ui)
        self.assertEqual(ui.keys, [])


if __name__ == "__main__":
    unittest.main()
