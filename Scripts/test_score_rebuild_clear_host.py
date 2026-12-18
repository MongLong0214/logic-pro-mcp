"""clear_host ignores transient help tags and refuses any other window."""
import unittest

from Scripts.score_rebuild import logic


class FakeAX:
    app = object()

    def __init__(self, roles, status=0):
        self.roles, self.status = roles, status

    def elements(self, element, name):
        return {"status": self.status, "elements": list(range(len(self.roles)))}

    def value(self, item, name):
        role = self.roles[item]
        return {"status": 0 if role else -25204, "value": role}


class TestClearHost(unittest.TestCase):
    def test_no_window_passes(self):
        logic.clear_host(FakeAX([]))

    def test_help_tag_only_passes(self):
        logic.clear_host(FakeAX(["AXHelpTag"]))

    def test_real_window_refuses(self):
        with self.assertRaisesRegex(RuntimeError, "pre-existing window"):
            logic.clear_host(FakeAX(["AXWindow"]))

    def test_help_tag_with_window_refuses(self):
        with self.assertRaisesRegex(RuntimeError, "pre-existing window"):
            logic.clear_host(FakeAX(["AXHelpTag", "AXWindow"]))

    def test_unreadable_role_refuses(self):
        with self.assertRaisesRegex(RuntimeError, "pre-existing window"):
            logic.clear_host(FakeAX([None]))

    def test_incomplete_inventory_refuses(self):
        with self.assertRaisesRegex(RuntimeError, "incomplete host window inventory"):
            logic.clear_host(FakeAX([], status=-25204))


if __name__ == "__main__":
    unittest.main()
