"""Tempo and bar lines withheld from a generated band and read back from its sound: one beat of pickup, 120 to 100 a minute, 4/4 to 6/8 and back."""
import io
import json
import os
from pathlib import Path
import tempfile
import unittest

import mido
import numpy as np
import soundfile as sf
from scipy.signal import resample_poly

from . import score_rebuild_metre_song as song
from .score_rebuild import arrange, beat, inventory, meter, midi, notes
from .score_rebuild.storage import Refuse

# The network's two curves for this recording (meter.likelihood), kept so that the test needs no model files.
FIELD = Path(__file__).resolve().parent / "song_rebuild" / "fixtures" / "metre" / "field.npz"


class Metre(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        mix = sum(song.render().values())
        cls.mix = resample_poly(mix, 1, 2, axis=0).astype("f")
        cls.slow = resample_poly(mix, 40, 147, axis=0).astype("f")
        cls.true = song.clock()
        cls.seconds = len(cls.mix) / meter.RATE
        cls.curves = beat.novelty(cls.slow), meter.harmony(cls.mix)
        cls.field = np.load(FIELD)["field"].astype("f")

    def read(self, field):
        return meter.read(field, *self.curves, self.seconds)

    def test_pickup_tempo_change_and_six_eight_are_found_from_the_sound(self):
        clock = self.read(self.field)
        self.assertEqual(clock.meters, self.true.meters)
        self.assertEqual(clock.bars, self.true.bars)
        frames = np.abs(np.array(clock.starts) - self.true.starts) * 44100
        self.assertLess(frames.max(), 882, frames)              # 20 ms, one step of the network
        middle = [np.interp(np.arange(0, c.end, 960), c.bars, c.starts) for c in (clock, self.true)]
        self.assertLess(np.abs(middle[0] - middle[1]).max() * 44100, 882)
        self.assertEqual([round(6e7 / clock.tempi[i]) for i in (4, 12, 20, 28)], [120, 100, 100, 100])

    def test_notes_without_a_tempo_come_back_on_their_beats(self):
        clock, parts = self.read(self.field), {}
        for role, tick, length, key, velocity in song.score():
            a = self.true.seconds(tick)
            parts.setdefault(role, []).append(notes.Note(a, self.true.seconds(min(self.true.end, tick + length)), key, velocity))
        score = arrange.make(clock, [(i, r, r, "", sorted(v)) for i, (r, v) in enumerate(sorted(parts.items()))], arrange.sections(clock, self.slow))
        for line in score.lines:
            truth = sorted((t, k) for r, t, _, k, _ in song.score() if r == line.role)
            self.assertEqual([k for _, _, k, _ in sorted(line.rows, key=lambda r: (round(r[0] / 80), r[2]))],
                             [k for _, k in sorted(truth, key=lambda r: (round(r[0] / 80), r[1]))])
            off = np.sort([r[0] for r in line.rows]) - np.sort([t for t, _ in truth])
            self.assertLessEqual(np.abs(off).max(), 38)         # 20 ms at 120
        conductor = mido.MidiFile(file=io.BytesIO(midi.smf(score))).tracks[0]
        self.assertEqual([(e.numerator, e.denominator) for e in conductor if e.type == "time_signature"], [(1, 4), (4, 4), (6, 8), (4, 4)])

    def test_an_undecided_downbeat_or_pulse_is_refused_by_name(self):
        flat = self.field.copy()
        flat[1] = -2.                                           # no beat is more of a first beat than another,
        still = np.zeros_like(self.curves[1])                   # and no chord changes
        with self.assertRaisesRegex(Refuse, "ambiguous_downbeat"):
            meter.read(flat, self.curves[0], still, self.seconds)
        # The last eight bars, after the 6/8, in which the third beat is as good a first as the first one are refused too.
        twice, chords = self.field.copy(), self.curves[1].copy()
        for bar in range(25, 33):
            first, end = (int(round(t * 50)) for t in self.true.starts[bar:bar + 2])
            half = (end - first) // 2
            for curve in (twice[1], chords):
                curve[first + half - 3:first + half + 4] = curve[first - 3:first + 4]
        with self.assertRaisesRegex(Refuse, "ambiguous_downbeat"):
            meter.read(twice, self.curves[0], chords, self.seconds)
        doubt = np.full((2, 3000), -7., "f")
        doubt[0, ::50], doubt[0, 25::50], doubt[1, ::200] = 5., 0., 5.
        with self.assertRaisesRegex(Refuse, "ambiguous_half_time"):
            meter.read(doubt, np.zeros(12000), np.zeros(3000), 60.)

    def test_a_metre_that_does_not_last_a_section_is_refused_with_its_bars(self):
        four = [(i * 100, 4, 100) for i in range(10)]
        after = lambda start: [(start + i * 100, 4, 100) for i in range(10)]
        self.assertIsNone(meter.undecided_metre(four, [(4, 4)] * 10))
        lone = four + [(1000, 2, 50)] + after(1050)
        self.assertRegex(meter.undecided_metre(lone, [(4, 4)] * 10 + [(2, 4)] + [(4, 4)] * 10), r"bars 11 to 11 \(20.0 to 21.0 s\) are read as 2/4.*not last 8 bars")
        odd = four + [(1000, 4, 70)] + after(1070)
        self.assertRegex(meter.undecided_metre(odd, [(4, 4)] * 21), "bars 11 to 11 .*not last 8 bars")
        slower = four + [(1000 + i * 120, 4, 120) for i in range(8)]
        self.assertIsNone(meter.undecided_metre(slower, [(4, 4)] * 18))
        threes = [(i * 75, 3, 75) for i in range(16)]
        self.assertRegex(meter.undecided_metre(threes, [(3, 4)] * 8 + [(6, 8)] * 8), "bars 9 to 16 .*3/4 and 6/8 side by side")

    def test_a_map_given_by_hand_is_followed_and_a_wrong_one_refused_by_name(self):
        bars = {"1": "4/4", "9": "4/4", "17": "6/8", "25": "4/4"}          # bar 9 is named for its new tempo
        def named(first, second, bars=bars, **more):
            return meter.given(json.dumps(dict(downbeats={"1": first, "2": second, **more}, bars=bars)).encode())
        def read(map_, field=self.field, chords=self.curves[1]):
            return meter.read(field, self.curves[0], chords, self.seconds, map_)
        clock = read(named(.5, 2.5))
        self.assertEqual((clock.meters, clock.bars), (self.true.meters, self.true.bars))
        self.assertLess(np.abs(np.array(clock.starts) - self.true.starts).max(), .04)
        # The way out for a song that is refused: the third beat is as good a first beat as the first one.
        twice, chords = self.field.copy(), np.full_like(self.curves[1], -1.)
        for bar in range(1, 33):
            first, end = (int(round(t * 50)) for t in self.true.starts[bar:bar + 2])
            twice[1, (first + end) // 2 - 3:(first + end) // 2 + 4] = twice[1, first - 3:first + 4]
        with self.assertRaisesRegex(Refuse, "ambiguous_downbeat.*metre.json"):
            meter.read(twice, self.curves[0], chords, self.seconds)
        self.assertEqual(read(named(.5, 2.5), twice, chords).meters, self.true.meters)
        for reason, map_ in (("metre_map_contradicted: bars .* given as 4/4", named(1.5, 3.5)),       # half a bar late
                             ("metre_map_contradicted: bars .* given as 3/4", named(.5, 2., {"1": "3/4"})),
                             ("metre_map_contradicted: no bars of 4/4 lead to the start of bar 2", named(.5, 9.)),
                             ("metre_map_beyond_end: bar 90", named(.5, 2.5, dict(bars, **{"90": "3/4"})))):
            with self.subTest(reason), self.assertRaisesRegex(Refuse, reason):
                read(map_)
        for wrong in (b"{}", b"no", b'{"downbeats": {"1": 1}, "bars": {"1": "4/4"}}', b'{"downbeats": {"1": 2, "2": 1}, "bars": {"1": "4/4"}}',
                      b'{"downbeats": {"1": 1, "2": 3}, "bars": {"1": "5/4"}}', b'{"downbeats": {"1": 1, "2": 3}, "bars": {"2": "4/4"}}'):
            with self.subTest(wrong), self.assertRaisesRegex(Refuse, "invalid_metre_map"):
                meter.given(wrong)

    def test_the_map_beside_the_mix_is_part_of_the_input(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            (root / "stems").mkdir()
            for name in ("Mix.wav", "stems/Bass.wav"):
                sf.write(str(root / name), self.mix[:meter.RATE], meter.RATE, subtype="PCM_24")
            plain = inventory.collect(root / "Mix.wav", root / "stems")
            (root / "metre.json").write_text('{"downbeats": {"1": 0, "2": 2}, "bars": {"1": "4/4"}}')
            named = inventory.collect(root / "Mix.wav", root / "stems")
            self.assertIsNone(plain.metre)
            self.assertNotEqual(plain.digest, named.digest)
            inventory.verify(named)
            (root / "metre.json").write_text('{"downbeats": {"1": 0, "2": 2}, "bars": {"1": "3/4"}}')
            with self.assertRaisesRegex(Refuse, "input_changed"):
                inventory.verify(named)

    @unittest.skipUnless(os.environ.get("LPM_MODEL_DIR"), "set LPM_MODEL_DIR to run the network itself")
    def test_the_kept_curves_are_what_the_network_says(self):
        self.assertLess(np.abs(meter.likelihood(self.mix) - self.field).max(), .1)
        fresh, kept = meter.track(self.mix, self.slow), self.read(self.field)
        self.assertEqual(fresh.meters, kept.meters)
        np.testing.assert_allclose(fresh.starts, kept.starts, atol=.001)
