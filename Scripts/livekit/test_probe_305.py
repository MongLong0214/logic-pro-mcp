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

    def test_fringe_and_strict_prefix(self):
        a, b = self.tone(0), self.tone(-6)

        def check():
            check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False)

        bit = bytes([1, 0, 0])*2
        i = (self.span[1]+300)*6
        b[i:i+6] = bit
        check()
        b[i:i+6] = bytes([83, 0, 0])*2  # Logic redraws an edge at -100 dBFS
        check()
        b[i:i+6] = bit
        for frame, value in ((self.span[0]-1, bit), (self.span[1]+480, bit),
                             (self.span[1]+300, bytes([44, 1, 0])*2)):
            k = frame*6
            b[k:k+6] = value
            with self.assertRaisesRegex(RuntimeError, "outside|edge"):
                check()
            b[k:k+6] = bytes(6)

    def test_neighbour_course_level_attack_and_tail(self):
        other = (26400, 40800)

        def pair(db, shift=0, gain=0, hz=440):
            raw = self.tone(db) + bytearray(24000*6)
            for i in range(other[0]+shift, other[1]):
                value = int(2000000 * 10**(gain/20) * math.sin(2*math.pi*hz*(i-shift)/48000))
                raw[6*i:6*i+6] = value.to_bytes(3, "little", signed=True)*2
            return raw

        a = pair(0)

        def check(b):
            check_sound(Mock(), "gain", a, b, 0, [self.span]*2, False, ([other], [other]))

        check(pair(-6, 54))
        for b, reason in ((pair(-6, 1920), "note 2 audible start changed by 1920"),
                          (pair(-6, gain=.6), "note 2 .*dB"),
                          (pair(-6, hz=445), "note 2 pitch")):
            with self.assertRaisesRegex(RuntimeError, reason):
                check(b)
        b = pair(-6, 54)
        b[-6:] = bytes([85, 0, 0])*2
        with self.assertRaisesRegex(RuntimeError, "outside"):
            check(b)

    def test_reference_precedes_dirtying_click_switch(self):
        from unittest.mock import patch
        from probe_305 import prepare_bounce
        events = []
        with patch("probe_305.foreground_tracks", side_effect=lambda *_: events.append("tracks")), \
             patch("probe_305.click_off", side_effect=lambda _: events.append("click")):
            prepare_bounce(Mock(), lambda: events.append("bind"))
        self.assertEqual(events, ["tracks", "bind", "tracks", "click"])

    def test_restored_editor_uses_unique_legend(self):
        from probe_305 import editor_legend
        it = Mock()
        it.get.side_effect = lambda e, key: e.get(key)
        label = "Track 4 “Audio 3”"
        header = dict(AXDescription=label)
        lane = dict(AXDescription="Track 1 “Audio 1”", AXRole="AXLayoutArea")
        legend = dict(AXDescription="Audio 3", AXRole="AXStaticText")
        it.ax.walk.return_value = [(lane, 1), (legend, 2)]
        self.assertTrue(editor_legend(it, "editor", label, [lane, header]))
        self.assertFalse(editor_legend(it, "editor", label, [header, header]))
        legend["AXDescription"] = "Audio 1"
        self.assertFalse(editor_legend(it, "editor", label, [lane, header]))

    def test_vibrato_residual_and_prefix(self):
        def tone(depth, late=None):
            raw = bytearray(24000*6)
            phase = 0
            for i in range(*self.span):
                t = (i-self.span[0])/48000
                left = math.sin(2*math.pi*5*t) - (math.sin(2*math.pi*5*(t-late)) if late else 0)
                phase += 2*math.pi*440*2**(depth*left/12)/48000
                raw[6*i:6*i+6] = int(2000000*math.sin(phase)).to_bytes(3, "little", signed=True)*2
            return raw

        source = tone(.55)
        flat = tone(0)
        check_sound(Mock(), "vibrato", source, flat, 0, [self.span]*2, False)
        with self.assertRaisesRegex(RuntimeError, "vibrato deviation"):
            check_sound(Mock(), "vibrato", source, tone(.20), 0, [self.span]*2, False)
        # Logic's own curve runs 7.5 ms late; 25 ms is not its curve.
        check_sound(Mock(), "vibrato", source, tone(.55, .0075), 0, [self.span]*2, False)
        with self.assertRaisesRegex(RuntimeError, "vibrato deviation"):
            check_sound(Mock(), "vibrato", source, tone(.55, .025), 0, [self.span]*2, False)
        k = (self.span[0]-30)*6
        flat[k:k+6] = bytes([1, 0, 0])*2
        with self.assertRaisesRegex(RuntimeError, "before attack"):
            check_sound(Mock(), "vibrato", source, flat, 0, [self.span]*2, False)
