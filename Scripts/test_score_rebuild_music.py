"""Generative checks. The independent transcribers have no access to the expected notes."""
import unittest

import numpy as np

from .score_rebuild import beat, reference, rhythm, polyphony
from .score_rebuild.notes import KIT, compare


def chord(keys, rate=24000, seconds=2., side=False, attack=.20, release=1.52):
    t = np.arange(round(seconds * rate)) / rate
    amp = np.clip((t - attack) / .013, 0, 1) * np.clip((release - t) / .05, 0, 1)
    out = sum(np.cos(t * 2 * np.pi * 440 * 2 ** ((k - 69) / 12)) for k in keys)
    x = .48 * amp * out / len(keys)
    return np.column_stack([x, (-1. if side else .8) * x]).astype("f")


def groove(rate=44100):
    rng = np.random.default_rng(47)
    x = np.zeros(rate * 5, np.float32)
    t = np.arange(round(.35 * rate)) / rate
    expected = []
    for i in range(16):
        start = .25 + i * .25
        dst = int(round(start * rate))
        hat = np.diff(rng.standard_normal(len(t) + 1)) * np.exp(-t * 65) * .035
        part = hat
        expected.append((start, 42))
        if i % 4 == 0:
            part = part + .64 * np.sin((59 * t - .48 * np.exp(-48 * t)) * np.pi * 2) * np.exp(-19 * t)
            expected.append((start, 36))
        if i % 4 == 2:
            part = part + (.24 * np.sin(2 * np.pi * 207 * t) + .12 * rng.standard_normal(len(t))) * np.exp(-21 * t)
            expected.append((start, 38))
        x[dst:dst + len(t)] += part
    return np.column_stack([x, x]), expected


class Music(unittest.TestCase):
    def test_missing_fundamental_is_one_voice_and_an_independent_chord_remains_a_chord(self):
        t = np.arange(polyphony.RATE * 2) / polyphony.RATE
        f = 440. * 2 ** ((50 - 69) / 12)
        signal = sum(.10 * np.sin(t * 2 * np.pi * f * h) for h in (2, 3, 4, 5, 7, 9))
        signal *= (t > .25) & (t < 1.75)
        found, _ = polyphony.transcribe(np.column_stack((signal, signal)).astype("f"), "strings", [])
        held = [n.key for n in found if n.start < 1. and n.stop > 1.]
        self.assertEqual(held, [50])
        separate, _ = polyphony.transcribe(chord([57, 61, 64]), "strings", [])
        self.assertEqual(sorted(n.key for n in separate if n.start < 1. < n.stop), [57, 61, 64])

    def test_independent_octave_survives_a_rich_voicing(self):
        t = np.arange(2 * polyphony.RATE) / polyphony.RATE
        signal = np.zeros_like(t)
        for i, key in enumerate((48, 55, 60, 64)):
            f = 440 * 2 ** ((key - 69) / 12)
            tone = sum(np.sin(2 * np.pi * h * f * t + i) / h for h in range(1, 11))
            signal += .07 * tone * (t >= .3) * (t < 1.25 + i * .08)
        found, _ = polyphony.transcribe(np.column_stack((signal, signal)).astype("f"), "keyboard", [])
        self.assertTrue({48, 55, 60, 64} <= {n.key for n in found if abs(n.start - .3) <= .05})

    def test_bass_rest_before_retrigger_and_legato(self):
        x = chord([36], seconds=2., attack=.20, release=.98)
        x += chord([36], seconds=2., attack=1.14, release=1.94)
        found, _ = polyphony.transcribe(x, "bass", [])
        self.assertEqual([n.key for n in found], [36, 36])
        self.assertAlmostEqual(found[0].stop, .98, delta=.05)
        continuous = chord([36], seconds=2., attack=.20, release=1.94)
        continuous[21000:21400] = 0
        self.assertEqual(polyphony.release_bass(found, continuous), found)

    def test_prior_cannot_span_a_rest_or_interrupt_an_existing_bass(self):
        from .score_rebuild.notes import Note
        strength = np.zeros((180, 128))
        strength[10:45, 43] = .7
        strength[102:149, 43] = .9
        prior = [Note(.1, 1.5, 43, 80)]
        short, _ = polyphony._assist([], prior, strength, strength, 1.8, "bass")
        self.assertEqual(short, [Note(.1, .45, 43, 80)])
        actual = [Note(.11, .55, 31, 88)]
        result, audit = polyphony._assist(actual, prior, strength, strength, 1.8, "bass")
        self.assertEqual(result, actual)
        self.assertEqual(audit["restored"], 0)
        harmony, _ = polyphony._assist(actual, prior, strength, strength, 1.8, "keyboard")
        self.assertEqual(len(harmony), 2)

    def test_chords_are_pitched_and_their_releases_remain_independent(self):
        keys = [48, 55, 64]
        x = chord(keys, side=True)
        events, _ = polyphony.transcribe(x, "keyboard", ())
        played = [(n.start, n.key) for n in events]
        self.assertEqual(compare(played, [(.2, k) for k in keys])["f1"], 1)
        self.assertTrue(all(abs(n.stop - 1.52) < .08 for n in events))
        self.assertEqual(len(set(n.start for n in events)), 1)
        self.assertEqual(len(set(n.key for n in events)), 3)

    def test_bass_does_not_emit_upper_partials_as_a_chord(self):
        x = chord([33], side=True) + .69 * chord([45]) + .45 * chord([52])
        events, _ = polyphony.transcribe(x, "bass", ())
        self.assertEqual([n.key for n in events], [33])

    def test_attack_pair_and_sustained_keys_survive_wav_only_transcription(self):
        x = chord([55, 60], release=1.8) + chord([67], attack=.7, release=1.3)
        events, _ = polyphony.transcribe(x, "guitar", ())
        played = [(n.start, n.key) for n in events]
        self.assertEqual(compare(played, [(.2, 55), (.2, 60), (.7, 67)])["f1"], 1)
        self.assertGreater(next(n.stop for n in events if n.key == 55), 1.7)
        self.assertLess(next(n.stop for n in events if n.key == 67), 1.42)

    def test_per_band_attacks_preserve_simultaneous_kit_hits(self):
        x, expected = groove()
        events, _ = rhythm.transcribe(x, "drums", ())
        self.assertTrue(all(n.key in KIT for n in events))
        self.assertGreater(compare([(n.start, n.key) for n in events], expected)["f1"], .84)
        hats = {n.start for n in events if n.key == 42}
        self.assertEqual(sum(n.start in hats for n in events if n.key == 36), 4)

    def test_spectral_reference_works_on_anti_correlated_stereo(self):
        events = reference.harmonics(chord([48, 55, 64], rate=16000, side=True), "keyboard")
        self.assertGreaterEqual(compare(events, [(.2, k) for k in (48, 55, 64)])["f1"], .85)

    def test_silence_does_not_get_placeholder_notes(self):
        for fn, name in ((polyphony.transcribe, "synth"), (rhythm.transcribe, "percussion")):
            events, _ = fn(np.zeros((44100, 2), dtype="f"), name, ())
            self.assertFalse(events)

    def test_meter_ignores_a_fill_and_a_missing_beat(self):
        from .score_rebuild import meter
        for width in (3, 4):
            field = np.full((2, 1200), -7., dtype="f")
            field[0, ::25] = 8.
            field[1, ::25 * width] = 5.
            field[0, 250:325] = -6.
            field[0, 762:1000:25] = 1.
            actual = meter.fit(field, 24.)
            self.assertEqual(actual.meter, width)
            self.assertAlmostEqual(actual.bpm, 120., places=3)
            self.assertEqual(len(actual.tempi), 48 // width)
            self.assertEqual(len(set(actual.tempi)), 1)

    def test_natural_drift_is_not_quantized_to_a_metronome(self):
        from .score_rebuild import meter
        seconds = np.cumsum(np.linspace(.57, .62, 96))
        self.assertIsNone(meter.steady_grid(seconds, 60., 4))
        self.assertIsNone(meter.fit(np.full((2, 1000), -10.), 20.))

    def test_tempo_map_is_monotonic_and_round_trips_real_seconds(self):
        rate = 12000
        for bpm in (76., 124., 168.):
            t = np.arange(0., 21.9, 60 / bpm)
            x = np.zeros((int(22 * rate), 2), dtype="f")
            for i, stamp in enumerate(t):
                a = round(rate * stamp)
                x[a:a + 24] = 1. if i % 4 == 0 else .25
            clock = beat.infer(x)
            self.assertLess(abs(clock.bpm - bpm), 2)
            self.assertEqual(clock.starts[0], 0)
            self.assertGreaterEqual(clock.starts[-1], 22.)
            for point in np.arange(0., 21.7, .127):
                tick = clock.tick(point)
                self.assertEqual(tick % 2, 0)
                self.assertLess(abs(clock.seconds(tick) - point), .0017)
