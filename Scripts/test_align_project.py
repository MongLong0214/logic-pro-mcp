"""Independent tests of audio-derived conductor recovery and preservation of existing MIDI."""
from fractions import Fraction as Q
from hashlib import sha256
from io import BytesIO
import os
import unittest

import mido
import numpy as np

from .score_performance.align import align_project
from .score_performance.sequence import inspect_song
from .score_performance.timeline import InvalidScore


RATE = 48000


def source(flat=False, straight=False):
    # The MIDI deliberately carries no tempo or meter events.
    pattern = list(map(Q, range(3, 8))) + [Q(i, 2) for i in range(16, 35)]
    events = mido.MidiFile(type=1, ticks_per_beat=960)
    conductor = events.add_track()
    conductor.append(mido.MetaMessage("marker", text="Chorus", time=3840))
    conductor.append(mido.MetaMessage("marker", text="Chorus", time=3840))
    notes = events.add_track("Keys")
    samples = np.zeros((393600, 2))
    at = 0
    for index, q in enumerate(pattern):
        tick = int(q * 960)
        key = 60 + index%4
        notes.append(mido.Message("note_on", note=key, velocity=88, time=tick-at))
        notes.append(mido.Message("note_off", note=key, velocity=22, time=240))
        at = tick + 240
        frame = int((q-3)*24000 if q < 8 else 120000+(q-8)*28800)
        accent = q in (4,8,11,14,17)
        secondary = q >= 8 and (q-8)%3 == Q(3,2)
        volume = .1 if flat else .65 if accent else .31 if secondary and not straight else .12
        t = np.arange(4800) / RATE
        signal = volume * np.exp(-t/.03) * np.cos(2*np.pi*(440*2**((key-69)/12))*t)
        samples[frame:frame+len(t)] = np.column_stack([signal,-signal])
    out = BytesIO()
    events.save(file=out)
    data = out.getvalue()
    baseline = dict(source="original", project="owned", epoch=8, export=sha256(data).hexdigest(),
                    tracks=[dict(slot=1, region="melody", strip="strip-1", epoch=8, part="part-001")])
    return data, samples, baseline


def run(data, samples, baseline):
    return align_project(data, baseline, samples, {"part-001": .7*samples}, RATE,
                         os.environ["SCORE_IO"])


class Alignment(unittest.TestCase):
    def test_recover_from_audio_without_conductor_and_keep_original_events(self):
        data, samples, baseline = source()
        output, plan = run(data, samples, baseline)
        before, after = map(inspect_song, (data, output))
        self.assertEqual(before["tracks"][1:], after["tracks"][1:])
        self.assertEqual(sha256(data).hexdigest(), baseline["export"])
        self.assertEqual(plan["timeline"]["tempi"], [["0",500000], ["8",600000]])
        self.assertEqual(plan["timeline"]["meters"], [["0",4,4],["8",6,8]])
        self.assertEqual(plan["timeline"]["origin"], "3")
        self.assertEqual([s["frame"] for s in plan["timeline"]["sections"]], [24000,120000])
        self.assertEqual(len(set(s["id"] for s in plan["timeline"]["sections"])),2)
        self.assertEqual(plan["timeline"]["evidence"]["downbeat_errors"], [0]*5)
        self.assertEqual(max(plan["timeline"]["evidence"]["beat_errors"]), 0)
        self.assertEqual(len(plan["voices"]),24)
        self.assertTrue(plan["complete"], plan["diagnostics"])
        self.assertEqual({e["tick"] for e in after["tracks"][0] if e["bytes"][1] in (81,88)}, {0,7680})

    def test_no_default_grid_or_meter_for_unaccented_and_compound_ambiguity(self):
        for options in (dict(flat=True), dict(straight=True)):
            with self.subTest(options=options), self.assertRaisesRegex(InvalidScore,"ambiguous_meter"):
                run(*source(**options))

    def test_a_missing_instrument_or_wrong_copy_is_not_a_baseline(self):
        data, samples, baseline = source()
        for changes in [dict(export="changed"), dict(epoch=7), dict(project="original"),
                        dict(tracks=[]),dict(tracks=baseline["tracks"]*2)]:
            with self.subTest(changes=changes), self.assertRaises(InvalidScore):
                run(data, samples, dict(baseline, **changes))
        with self.assertRaisesRegex(InvalidScore, "silent_substitution"):
            align_project(data, baseline, samples, {"part-001": np.zeros_like(samples)}, RATE, os.environ["SCORE_IO"])

    def test_export_uses_slot_identity_when_display_names_repeat(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        song.tracks.append(song.tracks[1].copy())
        buf = BytesIO()
        song.save(file=buf)
        data = buf.getvalue()
        baseline["export"] = sha256(data).hexdigest()
        baseline["tracks"].append(dict(slot=2,region="other",strip="strip-2",epoch=8,part="part-002"))
        output, report = align_project(data,baseline,samples,{"part-001":samples,"part-002":.3*samples},
                                       RATE,os.environ["SCORE_IO"])
        after = inspect_song(output)["tracks"]
        self.assertNotEqual(after[1][0],after[2][0])
        self.assertEqual(after[1][1:],after[2][1:])
        self.assertEqual(len(report["voices"]),48)
        self.assertEqual(len(set(report["track_names"].values())),2)

    def test_leading_silence_beats_and_tick_preservation(self):
        data, samples, baseline = source()
        padded = np.pad(samples, ((2400,0),(0,0)))
        output, plan = run(data,padded,baseline)
        self.assertEqual(plan["timeline"]["origin"],"29/10")
        self.assertEqual(plan["timeline"]["sections"][0]["frame"],26400)
        self.assertEqual(inspect_song(output)["tracks"][1],inspect_song(data)["tracks"][1])

    def test_second_half_time_pulse_must_not_invent_a_grid(self):
        data, samples, baseline = source()
        samples[24000:28800] = 0
        with self.assertRaisesRegex(InvalidScore,"insufficient_pulses|missing_attack"):
            run(data,samples,baseline)

    def test_wrong_octave_is_reported_without_rewriting_the_supplied_notes(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        for message in song.tracks[1]:
            if message.type in ("note_on", "note_off"):
                message.note += 12
                if message.type == "note_off":
                    break
        stream = BytesIO()
        song.save(file=stream)
        changed = stream.getvalue()
        baseline["export"] = sha256(changed).hexdigest()
        result, report = run(changed, samples, baseline)
        self.assertEqual(inspect_song(result)["tracks"][1], inspect_song(changed)["tracks"][1])
        self.assertEqual(report["diagnostics"][0]["reason"], "octave_disagreement")
        self.assertEqual(report["diagnostics"][0]["part"], "part-001")
        self.assertFalse(report["complete"])
