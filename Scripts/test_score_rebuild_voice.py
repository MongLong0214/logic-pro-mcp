"""Synthetic voices, keyboard coverage, dynamic range and portable file integrity."""
from dataclasses import replace
from pathlib import Path
import struct
import tempfile
import unittest

import numpy as np

from .score_rebuild import arrange, beat, dynamics, instruments, notes, render, voices
from .score_rebuild.storage import Refuse

F = voices.RATE


def tone(k, size=F, gain=.1):
    t = np.arange(size) / F
    pcm = gain * np.sin(2 * np.pi * voices.hz(k) * t)
    return np.column_stack((pcm, .75 * pcm)).astype("f")


def sine_response(x, k):
    window = x[len(x) // 5:4 * len(x) // 5]
    phase = np.arange(len(window)) * 2 * np.pi * voices.hz(k) / F
    a = (window[:, 0] * np.hanning(len(phase)) * np.exp(-1j * phase)).sum()
    return 4 * np.abs(a) / len(phase)


def chord():
    keys = [53, 60, 64]
    clock = beat.Clock.make([500000, 500000])
    events = [notes.Note(.25, 2.25, k, 93) for k in keys]
    x = np.zeros((4 * F, 2), "f")
    x[F // 4:9 * F // 4] = sum(tone(k, 2 * F) for k in keys)
    score = arrange.make(clock, [(0, "keyboard", "Keys", "", events)], ())
    return x, score


class Voices(unittest.TestCase):
    def test_typical_decay_beats_loud_choked_outlier(self):
        hits = [voices.Strike(70, 84, 0, n, n, tone(70, n, gain))
                for n, gain in [(900, .5), (9000, .1), (9400, .11), (8800, .095)]]
        for order in (hits, hits[::-1]):
            self.assertGreater(dynamics._representative_hits(order, 84)[0].stop, 8000)

    def test_sustained_hits_can_be_shortened_by_note_off(self):
        hits = [voices.Strike(46, 84, 0, n, n, tone(70, n, .1))
                for n in (2200, 2200, 2200, 2200, 11500, 12100)]
        ranked = dynamics._representative_hits(hits, 84)
        self.assertGreater(len(ranked[0].audio), 10000)
        self.assertCountEqual([id(s) for s in ranked], [id(s) for s in hits])

    def test_local_register_consensus_does_not_flatten_a_velocity_layer(self):
        def zone(k, soft, hard, harmonic):
            return dynamics.Zone(k, k, k, soft, hard, 0, None,
                                 tone(k + 12 * harmonic, F // 3))
        bank = [zone(k, 0, 64, int(k == 57)) for k in range(54, 61)]
        bank.extend(zone(k, 65, 127, 1) for k in range(54, 61))
        result = dynamics.consistent(bank)
        self.assertEqual([j for j, (a, b) in enumerate(zip(bank, result)) if a is not b], [3])
        self.assertGreater(sine_response(result[3].wave, 57), .06)
        self.assertGreater(sine_response(bank[3].wave, 69), .06)
        self.assertEqual(result[3].root, 57)
        self.assertEqual(result[3].hard, 64)

    def test_individual_keys_do_not_replay_a_chord(self):
        x, score = chord()
        line, = score.lines
        isolated = voices.isolate(score.clock, score.lines, x)[line.name]
        self.assertEqual(len(isolated), 3)
        for hit in isolated:
            self.assertLessEqual(len(hit.audio), voices.LIMIT)
            fundamental = sine_response(hit.audio, hit.key)
            self.assertGreater(fundamental, .080)
            for other in isolated:
                if other.key != hit.key:
                    self.assertLess(sine_response(hit.audio, other.key), fundamental * .035)

    def test_new_notes_octaves_and_louder_velocities(self):
        x, score = chord()
        line, = score.lines
        samples = voices.isolate(score.clock, score.lines, x)[line.name]
        zones = dynamics.multisample("keyboard", samples)
        lookup = dynamics.layout(zones)
        self.assertEqual(lookup.shape, (1, 128, 128))
        self.assertTrue(np.all(lookup >= 0))
        for k in (41, 52, 53, 57, 60, 61, 64, 65, 72, 76):
            low, high = (render.note(zones[lookup[0, k, v]], k, v, 2 * F) for v in (41, 102))
            for y in (low, high):
                self.assertGreater(sine_response(y[:F], k), .005)
                self.assertGreater(sine_response(y[F:2 * F], k), .005)
                self.assertLess(sine_response(y[:F], k - 2), .0025)
            self.assertGreater(voices.rms(high), 2 * voices.rms(low))

    def test_expression_does_not_turn_a_quiet_strike_into_velocity_one(self):
        clock = beat.Clock.make([500000, 500000])
        hits = [notes.Note(.2, .7, 60, 24)]
        line, = arrange.make(clock, [(0, "keyboard", "Keys", "", hits)], ()).lines
        bank = [dynamics.Zone(60, 0, 127, 0, 127, 0, None, tone(60))]
        target = render.play(clock, line, bank)[0] * .01
        (updated, _), = render.expression(clock, target, [(line, bank)])
        self.assertEqual(updated.rows, (line.rows[0][:3] + (2,),))

    def test_expression_cannot_swap_samples_or_move_a_note(self):
        clock = beat.Clock.make([500000, 500000])
        hits = [notes.Note(.2, .7, 60, 62), notes.Note(1.2, 1.7, 60, 67)]
        line, = arrange.make(clock, [(0, "keyboard", "Keys", "", hits)], ()).lines
        bank = [dynamics.Zone(60, 0, 127, a, b, 0, None, tone(60))
                for a, b in [(0, 64), (65, 127)]]
        target = render.play(clock, line, bank)[0]
        target[:F] *= 3.
        target[F:] *= .1
        (updated, same), = render.expression(clock, target, [(line, bank)])
        self.assertIs(same, bank)
        self.assertEqual([v for a, b, k, v in updated.rows], [64, 65])
        self.assertEqual([row[:3] for row in updated.rows], [row[:3] for row in line.rows])

    def test_loud_bleed_does_not_replace_an_absent_low_note(self):
        x, score = chord()
        line, = score.lines
        y = np.zeros_like(x)
        y[F // 4:9 * F // 4] = tone(89, 2 * F, .4)
        with self.assertRaisesRegex(Refuse, "no_audible_samples"):
            dynamics.multisample("keyboard", voices.isolate(score.clock, score.lines, y * 0)[line.name])

    def test_digest_and_relative_references_survive_pcm_round_trip(self):
        x, score = chord()
        line, = score.lines
        samples = voices.isolate(score.clock, score.lines, x)[line.name]
        zones = dynamics.multisample("keyboard", samples)
        with tempfile.TemporaryDirectory() as raw:
            base = Path(raw).resolve()
            folder, receipt = base / "Bank", base / "Patch.json"
            record = instruments.save("Keys", zones, folder, receipt)
            patch = (folder / record["patch"]).read_bytes()
            self.assertEqual(patch[16:20], b"TBOS")
            self.assertEqual(struct.unpack_from("<4I", patch, 88), (len(zones), 0, len(zones), 0))
            self.assertEqual(patch.count(b"TBOS"), 1 + 2 * len(zones))
            self.assertNotIn(str(base).encode(), patch)
            restored, result = instruments.load(folder, receipt)
            self.assertEqual(restored, zones)
            a, responses = render.play(score.clock, line, restored)
            self.assertEqual(len(responses), 3)
            self.assertGreater(min(v for i, v in responses), .001)
            self.assertGreater(voices.amplitude(a), .09)
            self.assertEqual(record, result)
            with open(folder / record["samples"][0]["name"], "ab") as out:
                out.write(b"alteration")
            with self.assertRaisesRegex(Refuse, "sample_modified"):
                instruments.load(folder, receipt)

    def test_all_velocities_and_takes_are_covered_once(self):
        strikes = [voices.Strike(60, v, 0, F, i, tone(60, gain=v / 800.))
                   for i, v in enumerate(range(30, 114, 8))]
        zones = dynamics.multisample("keyboard", strikes, cycles=2)
        lookup = dynamics.layout(zones)
        self.assertEqual(len(lookup), 2)
        self.assertNotEqual(lookup[0, 60, 20], lookup[0, 60, 120])
        self.assertTrue(np.all(lookup[0] != lookup[1]))
        for invalid in (zones[:-1], zones + [zones[0]], [replace(zones[0], hard=1)] + zones[1:]):
            with self.assertRaises(Refuse):
                dynamics.layout(invalid)
        raw = instruments.encode("Keys", zones)
        self.assertEqual(struct.unpack_from("<I", raw, 92)[0], 2)

    def test_gm_extension_keys_and_edges_are_playable(self):
        hits = [voices.Strike(k, 83, 0, F // 4, i, dynamics._percussion_pad(k))
                for i, k in enumerate((36, 38, 42))]
        zones = dynamics.multisample("drums", hits)
        table = dynamics.layout(zones)
        for k in range(23, 94):
            patch = zones[table[0, k, 80]]
            y = render.note(patch, k, 80, F // 5)
            self.assertGreater(voices.amplitude(y), .001)
            if k in notes.KIT:
                self.assertEqual(patch.root, k)


if __name__ == "__main__":
    unittest.main()
