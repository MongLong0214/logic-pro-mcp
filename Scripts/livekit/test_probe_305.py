import math
import unittest
from unittest.mock import Mock

from probe_305 import check_gain, check_sound, observe


class RenderTests(unittest.TestCase):
    span = (2400, 16800)

    def tone(self, db):
        raw = bytearray(20000*6)
        for i in range(*self.span):
            value = int(2000000 * 10**(db/20) * math.sin(2*math.pi*440*i/48000))
            raw[6*i:6*i+6] = value.to_bytes(3, "little", signed=True)*2
        return raw

    def test_pcm_and_wrong_expectation(self):
        a, b = self.tone(0), self.tone(-6)
        x, y = (observe(raw, 0, self.span) for raw in (a, b))
        self.assertLess(abs(x["edges"][0]-self.span[0]), 2)
        self.assertLess(abs(x["edges"][1]-self.span[1]), 2)
        self.assertTrue(all(abs(v-69) < .01 for v in x["pitch"]))
        check_gain(x, y, -6)
        with self.assertRaisesRegex(RuntimeError, "expected"):
            check_gain(x, y, 6)
        for inverse, before, after in ((False, a, b), (True, b, a)):
            check_sound(Mock(), "gain", before, after, 0, [self.span]*2, inverse)
        b[-1] = 1
        with self.assertRaisesRegex(RuntimeError, "outside"):
            check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False)
