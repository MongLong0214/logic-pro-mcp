import math
import unittest
from unittest.mock import Mock

from probe_305 import check_gain, check_sound, observe, split_point


class RenderTests(unittest.TestCase):
    span = (2400, 16800)

    def tone(self, db, span=None):
        raw = bytearray(24000*6)
        for i in range(*(span or self.span)):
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

    def test_quantized_silence_is_still_compared(self):
        a, b = self.tone(0), self.tone(-6)
        for raw in (a, b):
            for i in range(0, len(raw), 6):
                if not any(raw[i:i+6]):
                    raw[i:i+6] = bytes([1, 0, 0, 255, 255, 255])
        check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False)
        b[0] = 0
        with self.assertRaisesRegex(RuntimeError, "outside"):
            check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False)

    def test_extended_islands(self):
        def extended(span, db=0):
            return self.tone(db, (span[0]-1920, span[1]+1920))

        a = extended(self.span)
        for name, span in (("gain", self.span), ("move", (4200, 18600)),
                           ("start", (4200, 16800)), ("end", (2400, 15000))):
            b = extended(span, -6 if name == "gain" else 0)
            check_sound(Mock(), name, a, b, 0, (self.span, span), False)
            check_sound(Mock(), name, b, a, 0, (span, self.span), True)
        with self.assertRaisesRegex(RuntimeError, "unread"):
            observe(a, 0, self.span, [(17000, 18000)])
        with self.assertRaisesRegex(RuntimeError, "unread"):
            observe(self.tone(0, (0, 18720)), 0, self.span)
        b = extended(self.span, -6)
        b[18720*6+3] = 1
        with self.assertRaisesRegex(RuntimeError, "outside"):
            check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False)

    def test_split_uses_the_absolute_second_note(self):
        self.assertEqual(split_point(42240, 43590, 33768, 60000), (44115, 46875))
        with self.assertRaisesRegex(RuntimeError, "outside"):
            split_point(42240, 39750, 33768, 60000)

    def test_split_then_join(self):
        cut = 9600
        single = self.tone(0)
        pair = single.copy()
        for i in range(cut, self.span[1]):
            value = int(2000000 * math.sin(2*math.pi*455*(i-cut)/48000))
            pair[6*i:6*i+6] = value.to_bytes(3, "little", signed=True)*2
        for inverse, before, after in ((False, single, pair), (True, pair, single)):
            check_sound(Mock(), "split", before, after, 0, [self.span]*2, inverse, boundary=cut)
