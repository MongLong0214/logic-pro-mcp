"""A press that closes its own window can answer -25205 although it worked: the effect decides, never a second press."""
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock


@unittest.skipUnless(sys.platform == "darwin", "macOS host adapter")
class LatePress(unittest.TestCase):
    def setUp(self):
        from Scripts.score_rebuild import logic
        self.logic, self.now = logic, 0.
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.root = Path(t.name).resolve()

    def sleep(self, x):
        self.now += x

    def session(self, caption, rc=-25205, writes=True, closes=True, delay=2.):
        logic, test = self.logic, self

        class Fake(logic.Session):
            def __init__(self):
                self.presses, self.knownpanels, self.last, self.pid = [], set(), test.root, 1
                self.ax = SimpleNamespace(perform=self.perform)
                self.at_ = None

            def perform(self, e, act):
                self.presses.append(e)
                self.at_ = test.now + delay
                return rc

            def landed(self):
                return self.at_ is not None and test.now >= self.at_

            def dialog(self, *a, **k):
                return "panel"

            def get(self, w, role, title=None, ident=None, depth=None):
                return ident or title

            def v(self, e, name):
                return {"where popup": test.root.name, "패키지": 1}.get(e, self.path.stem)

            def set(self, *a):
                pass

            def at(self, w=None):
                pass

            active = at

            def reveal(self, e, w):
                return e

            def done(self, w):
                if self.landed() and writes and not self.path.exists():
                    self.path.mkdir() if self.path.suffix == ".logicx" else self.path.write_bytes(b"x")
                return self.landed() and closes
        s = Fake()
        s.path = self.root / ("New.logicx" if caption == "저장" else "New.wav")
        return s

    def panel(self, s, caption, **k):
        clock = SimpleNamespace(monotonic=lambda: self.now, time=lambda: self.now, sleep=self.sleep)
        with mock.patch.object(self.logic, "time", clock), mock.patch.object(self.logic, "base", self.root), \
             mock.patch.object(self.logic, "note", lambda *a: None):
            s.panel(s.path, caption, package=caption == "저장", **k)

    def test_late_answer_with_its_effect_passes_without_a_second_press(self):
        for caption in ("저장", "바운스"):
            s = self.session(caption)
            self.panel(s, caption)
            self.assertTrue(s.path.exists())
            self.assertEqual(s.presses, ["OKButton"])

    def test_late_answer_without_the_file_fails_and_says_what_was_seen(self):
        for caption in ("저장", "바운스"):
            s = self.session(caption, writes=False)
            with self.assertRaisesRegex(TimeoutError, caption + ": panel gone, .*New.* absent"):
                self.panel(s, caption)
            self.assertEqual(len(s.presses), 1)

    def test_late_answer_with_the_panel_still_open_fails(self):
        s = self.session("저장", closes=False)
        with self.assertRaisesRegex(TimeoutError, "저장: panel open, .*New.logicx exists"):
            self.panel(s, "저장")
        self.assertEqual(len(s.presses), 1)

    def test_other_answers_still_fail_at_once(self):
        for rc in (-25200, -25202, -25206):
            with self.assertRaisesRegex(RuntimeError, "press status %d" % rc):
                self.panel(self.session("저장", rc=rc), "저장")

    def test_only_a_closing_press_may_answer_late(self):
        s = self.session("저장")
        with mock.patch.object(self.logic, "note", lambda *a: None), self.assertRaisesRegex(RuntimeError, "press status -25205"):
            s.press("Button")


if __name__ == "__main__":
    unittest.main()
