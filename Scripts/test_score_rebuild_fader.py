"""The fader pass on a strip slider as Logic 13 behaves: reads disabled, moves one step per write, may show a late label."""
import unittest
from types import SimpleNamespace
from unittest import mock

from Scripts.score_rebuild import exchange as ex


class Strip:
    def __init__(self, late=0, step=1, stuck=False):
        self.raw, self.late, self.step, self.stuck = 173., late, step, stuck
        self.shown, self.pending, self.writes, self.touch = 173., 0, 0, None
        self.now = 0.

    def v(self, element, name):
        return {"Enabled": False, "MinValue": 0., "MaxValue": 233., "Value": self.raw}[name]

    def label(self):
        db = round((self.shown - 173) * .1, 1)
        return "%.1f dB" % (db + 0.)

    def readings(self, *_):
        self.now += .1
        if self.pending:
            self.pending -= 1
        else:
            self.shown = self.raw
        return self, (self.raw, self.label())

    def write(self, s, w, key, voice, element, previous, raw):
        self.writes += 1
        if not self.stuck:
            self.raw += self.step * ((raw > self.raw) - (raw < self.raw))
        self.pending = self.late
        if self.touch and self.writes == self.touch:
            self.raw += 5

    def sleep(self, x):
        self.now += x

    def clock(self):
        return mock.patch.multiple(ex, time=SimpleNamespace(monotonic=lambda: self.now, sleep=self.sleep))

    def run(self, target):
        with mock.patch.object(ex, "readings", self.readings), mock.patch.object(ex, "write_level", self.write), \
             self.clock(), mock.patch.object(ex, "note", lambda *a: None):
            return ex.match_level(self, None, "Drum Groove", "Drums (Kit)", target)


class Fader(unittest.TestCase):
    def test_disabled_one_step_slider_reaches_the_target(self):
        self.assertEqual(Strip().run(.61), (179., "0.6 dB"))
        self.assertEqual(Strip().run(-1.2), (161., "-1.2 dB"))

    def test_late_label_is_waited_for(self):
        s = Strip(late=1)
        self.assertEqual(s.run(.61), (179., "0.6 dB"))

    def test_a_label_that_never_catches_up_is_refused_with_both_readings(self):
        s = Strip(late=1000)
        with self.assertRaisesRegex(RuntimeError, r"changed channel fader Drum Groove|unsettled channel fader Drum Groove: previous .* now \(174.0, '0.0 dB'\)"):
            s.run(.61)

    def test_a_fader_that_changes_by_itself_is_refused_with_key_and_readings(self):
        s = Strip()
        real, n = s.readings, []

        def moved(*a):
            n.append(1)
            if len(n) == 25:
                s.raw += 7
            return real(*a)
        s.readings = moved
        with self.assertRaisesRegex(RuntimeError, r"(changed channel fader|did not move toward).*Drum Groove.*previous.*now"):
            s.run(.61)

    def test_foreign_move_between_steps_names_previous_and_current(self):
        s = Strip()
        with mock.patch.object(ex, "readings", s.readings), s.clock():
            s.raw = 180.
            with self.assertRaisesRegex(RuntimeError, r"changed channel fader Drum Groove: previous \(173.0, '0.0 dB'\) now \(180.0, '0.7 dB'\)"):
                ex.walk_level(s, None, "Drum Groove", "V", (173., "0.0 dB"), 177.)

    def test_slider_that_ignores_writes_or_overshoots_is_refused(self):
        with self.assertRaisesRegex(RuntimeError, "did not move toward"):
            Strip(stuck=True).run(.61)
        with self.assertRaisesRegex(RuntimeError, "did not move toward"):
            Strip(step=9).run(.61)


class Unity(unittest.TestCase):
    """A fresh strip's default level goes to 0 dB on the same slider: disabled for good, one step per write."""

    def reset(self, s, earlier):
        s.log = mock.Mock()
        with mock.patch.object(ex, "readings", s.readings), mock.patch.object(ex, "write_level", s.write), \
             s.clock(), mock.patch.object(ex, "note", lambda *a: None):
            ex.set_unity(s, None, "Texture", "FX", earlier)
        return s

    def test_disabled_strip_is_walked_to_unity(self):
        for raw, label in ((176., "0.3 dB"), (164., "-0.9 dB")):
            s = Strip()
            s.raw = s.shown = raw
            self.reset(s, (raw, label))
            self.assertEqual((s.raw, s.writes), (173., abs(raw - 173)))
            self.assertEqual(s.log.call_args[0][1]["after"], (173., "0.0 dB"))

    def test_refusals_name_the_strip_and_both_readings(self):
        for raw, earlier, why in ((176., (175., "0.2 dB"), "unexpected default level"), (190., (190., "1.7 dB"), "unexpected default level")):
            s = Strip()
            s.raw = s.shown = raw
            with self.assertRaisesRegex(RuntimeError, why + ".*channel fader Texture: previous .* now .*" + str(raw)):
                self.reset(s, earlier)
            self.assertEqual(s.writes, 0)
        s = Strip(stuck=True)
        s.raw = s.shown = 176.
        with self.assertRaisesRegex(RuntimeError, "did not move toward 173.0 on Texture: previous .*176.0.* now .*176.0"):
            self.reset(s, (176., "0.3 dB"))


if __name__ == "__main__":
    unittest.main()
