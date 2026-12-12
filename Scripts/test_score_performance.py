"""Synthetic score fixtures and an independent MIDI reader. No device access."""
from dataclasses import replace
from fractions import Fraction as Q
from io import BytesIO
import json
import os
import subprocess
import unittest

import mido

from .score_performance.performance import (Control, Evidence, Note, accuracy, ordered_pairs,
                                            reconcile, source_notes, validate_coverage)
from .score_performance.sequence import compare_export, document, export_score, inspect_song
from .score_performance.timeline import InvalidScore, Timeline, tick


def phrase():
    rate = 48000
    clock = Timeline(rate, 379200, [(0, 500000), (8, 600000)], [(0, 4, 4), (8, 6, 8)],
                     origin=3, sections=[("PICKUP", 0), ("CHORUS", 24000), ("CHORUS", 206400)])
    left = (Control(0, 11, 93), Control(18000, 64, 127), Control(23000, -1, 2035),
            Control(36000, 64, 0), Control(37000, 11, 81), Control(37000, 11, 81))
    right = (Control(23000, -1, -1351), Control(25000, -1, 0))
    keys = [Note("first", 12000, 24000, 61, 91, "native", controls=left, release=23),
            Note("second", 24000, 48000, 61, 88, "native", controls=left, zero_off=True),
            Note("counter", 12000, 36000, 65, 71, "native", controls=right),
            Note("return", 206400, 235200, 61, 86, "native")]
    sweep = [Note("rise", 120000, 206400, 48, 96, "envelope", controls=(Control(120000, 11, 40),
                                                                       Control(175000, 11, 114)))]
    proof = [Evidence("piano", "midi", "v1", "keys", tuple(keys), (12000, 24000, 206400),
                      ((12000, 48000), (206400, 235200))),
             Evidence("sweep", "noise", "v1", "air", tuple(sweep), (120000,), ((120000, 206400),))]
    return clock, proof, dict(piano=keys, sweep=sweep)


class TimelineTests(unittest.TestCase):
    def test_pickup_meter_and_sections_have_exact_inverse_positions(self):
        clock, _, _ = phrase()
        self.assertEqual(tick(clock.quarter(0)), 1440)
        self.assertEqual(tick(clock.quarter(24000)), 1920)
        self.assertEqual(clock.position(clock.quarter(120000)), (3, 1))
        self.assertEqual(clock.frame(clock.at(3, 2)), 134400)
        for frame in [0, 1, 23999, 24000, 120000, 206399, 206400, 379200]:
            q = clock.quarter(frame)
            self.assertEqual(clock.at(*clock.position(q)), q)
            self.assertEqual(clock.frame(q), frame)
        self.assertEqual([s["id"] for s in clock.manifest()["sections"]],
                         ["PICKUP_01", "CHORUS_01", "CHORUS_02"])
        with self.assertRaisesRegex(InvalidScore, "meter_mid_bar"):
            Timeline(48000, 400000, [], [(0, 4, 4), (7, 6, 8)])

    def test_fractional_frame_marker_uses_exact_midi_position(self):
        clock = Timeline(48000, 160000, [(0, 500667)], [(0, 3, 4)],
                         sections=[("Chorus", 72096, Q(3))])
        self.assertLess(clock.quarter(72096), 3)
        self.assertEqual(clock.manifest()["sections"][0]["bar"], 2)
        self.assertEqual(clock.frame(clock.at(2)), 72096)
        with self.assertRaisesRegex(InvalidScore, "invalid_section"):
            Timeline(48000, 160000, [(0, 500667)], [(0, 3, 4)], sections=[("A", 72096, Q(4))])

    def test_span_can_use_the_next_interval_but_cannot_bridge_a_gap(self):
        clock = Timeline(1000, 500, [], [(0, 4, 4)])
        keys = [Note("a", 100, 200, 62, 84, "source"), Note("b", 260, 430, 65, 77, "source")]
        played = dict(keys=keys)
        proof = Evidence("keys", "tonal", "v1", "take", (keys[0], replace(keys[1], start=230)),
                         (100, 230), ((100, 200), (230, 430)))
        with self.assertRaisesRegex(InvalidScore, "unaccounted_span"):
            validate_coverage(clock, "v1", played, [replace(proof, spans=((100, 430),))], played)
        self.assertEqual(validate_coverage(clock, "v1", played, [proof], played)["keys"]["spans"], 2)

    def test_compare_single_track_logic_reexport(self):
        clock = Timeline(48000, 48000, [], [(0,4,4)])
        score = dict(keys=[Note("c", 12000, 18000, 60, 90, "native")])
        expected, _ = document(clock, score)
        data = subprocess.check_output([os.environ["SCORE_IO"], "encode"], input=json.dumps(expected).encode())
        song = mido.MidiFile(file=BytesIO(data))
        song.type = 0
        song.tracks = [mido.merge_tracks(song.tracks)]
        raw = BytesIO()
        song.save(file=raw)
        actual = inspect_song(raw.getvalue())
        self.assertEqual(compare_export(expected, actual), 0)
        next(e for e in actual["tracks"][0] if e["bytes"][0] == 144)["bytes"][1] += 1
        with self.assertRaisesRegex(InvalidScore, "changed_event"):
            compare_export(expected, actual)

    def test_only_the_metronome_hint_can_change(self):
        import copy

        clock, _, score = phrase()
        original, _ = document(clock, score)
        other = copy.deepcopy(original)
        meter = other["tracks"][0][1]["bytes"]
        self.assertEqual(meter, [255,88,4,4,2,24,8])
        meter[5] = 36
        self.assertEqual(compare_export(original, other), 0)
        meter[5:] = [24, 4]
        with self.assertRaisesRegex(InvalidScore, "changed_event"):
            compare_export(original, other)

    def test_source_channel_is_kept_for_every_channel_message(self):
        clock = Timeline(48000, 48000, [], [(0,4,4)])
        for channel in (0, 9, 15):
            with self.subTest(channel=channel):
                song = mido.MidiFile(type=0, ticks_per_beat=480)
                lane = song.add_track()
                lane.extend([mido.Message("pitchwheel", pitch=112, channel=channel),
                             mido.Message("note_on", note=60, velocity=89, channel=channel),
                             mido.Message("control_change", control=64, value=127, time=480, channel=channel),
                             mido.Message("note_off", note=60, velocity=17, channel=channel)])
                notes = source_notes(song, clock.rate, "take")
                proof = Evidence("keys", "midi", "v1", "take", tuple(notes), (0,), ((0,24000),))
                out, plan = export_score(os.environ["SCORE_IO"], clock, "v1", ["keys"], [proof], dict(keys=notes))
                wire = [e["bytes"] for e in inspect_song(out)["tracks"][1] if e["bytes"][0] != 255]
                self.assertEqual(wire, [[176+channel,11,127], *[msg.bytes() for msg in lane], [176+channel,11,127]])
                self.assertEqual(plan["voices"][notes[0].uid]["channel"], channel+1)

    def test_pedal_and_both_note_boundaries_retain_source_order(self):
        clock = Timeline(48000, 48000, [], [(0,4,4)])
        for pedal_first in (True, False):
            song = mido.MidiFile(type=0, ticks_per_beat=480)
            lane = song.add_track()
            attack = mido.Message("note_on", note=60, velocity=89)
            off = mido.Message("note_off", note=60, velocity=17)
            pedal = mido.Message("control_change", control=64, value=127)
            bend = mido.Message("pitchwheel", pitch=112)
            first = [bend, attack] if pedal_first else [attack, bend]
            last = [pedal, off] if pedal_first else [off, pedal]
            last[0].time = 480
            lane.extend(first + last)
            notes = source_notes(song, clock.rate, "take")
            proof = Evidence("keys", "midi", "v1", "take", tuple(notes), (0,), ((0, 24000),))
            data, _ = export_score(os.environ["SCORE_IO"], clock, "v1", ["keys"], [proof], dict(keys=notes))
            events = inspect_song(data)["tracks"][1]
            actual = [e["bytes"] for e in events if e["bytes"][0] != 255 and e["bytes"][:2] != [176,11]]
            with self.subTest(pedal_first=pedal_first):
                self.assertEqual(actual, [msg.bytes() for msg in lane])

    def test_independent_beat_evidence_and_time_changes(self):
        beats = [(i*.5 if i < 8 else 4+(i-8)*.6, i%4+1) for i in range(17)]
        attacks = [round(t*48000) for t, _ in beats]
        clock = Timeline.recover(48000, 470000, dict(meter=[4,4], tempo=120), beats, attacks)
        self.assertEqual(clock.grid_evidence["chosen"], "variable")
        self.assertEqual(clock.frame(16), attacks[-1])
        with self.assertRaisesRegex(InvalidScore, "missing_meter"):
            Timeline.recover(48000, 48000, dict(tempo=120), beats, attacks)

    def test_source_maps_are_integrated_per_file(self):
        def notes(tempo):
            song = mido.MidiFile(type=1, ticks_per_beat=960)
            song.add_track().append(mido.MetaMessage("set_tempo", tempo=tempo, time=960))
            song.add_track().extend([mido.Message("note_on", note=48, velocity=70, time=960),
                                     mido.Message("pitchwheel", pitch=-745),
                                     mido.Message("control_change", control=64, value=127),
                                     mido.Message("note_off", note=48, velocity=3, time=960)])
            return source_notes(song, 48000, "local")[0]
        self.assertEqual(notes(500000).end, 48000)
        self.assertEqual(notes(600000).end, 52800)
        self.assertEqual([p.value for p in notes(600000).controls], [-745, 127])
        self.assertEqual(notes(600000).release, 3)

    def test_unsupported_edits_and_incomplete_inputs_are_diagnosable(self):
        clock, proof, score = phrase()
        def check(rows=proof, played=score):
            return validate_coverage(clock, "v1", score, rows, played)
        for mutation, reason in [(dict(recording="air"), "duplicate_observation"),
                                 (dict(epoch="old"), "epoch_mismatch"), (dict(spans=()), "silent_substitution"),
                                 (dict(attacks=(80100,)), "missing_attack"),
                                 (dict(spans=((40000, 200000),)), "unaccounted_span")]:
            with self.subTest(reason=reason), self.assertRaisesRegex(InvalidScore, reason):
                check([replace(proof[0], **mutation), proof[1]])
        changed = [replace(score["piano"][0], key=73)] + score["piano"][1:]
        with self.assertRaisesRegex(InvalidScore, "octave_disagreement"):
            check(played=dict(score, piano=changed))
        with self.assertRaisesRegex(InvalidScore, "incomplete_parts"):
            check(proof[:1])

    def test_ordered_matching_preserves_flam_and_separate_audio_evidence(self):
        self.assertEqual(ordered_pairs([0, 7, 30, 400], [1, 8, 100, 403], 20), [(0,0),(1,1),(3,3)])
        self.assertEqual(ordered_pairs([0, 10], [5], 20), [])
        _, proof, score = phrase()
        candidate = replace(score["piano"][0], uid="candidate", start=12100)
        octave = replace(score["piano"][1], uid="octave", key=49)
        result, rejected = reconcile(proof[0], [candidate, candidate, octave], 48000)
        self.assertEqual(len(result), 4)
        self.assertEqual(sum(n.uid == "candidate" for n in result), 1)
        self.assertEqual(rejected, [dict(event="octave", reason="octave_disagreement")])

    def test_two_observed_attacks_need_two_distinct_performed_onsets(self):
        clock, proof, score = phrase()
        # The first chord has two pitches at the same time. Neither of those
        # notes can account for the subsequent strike 15 ms later.
        extra = replace(proof[0], attacks=(12000, 12720, 24000, 206400))
        with self.assertRaisesRegex(InvalidScore, "missing_attack"):
            validate_coverage(clock, "v1", score, [extra, proof[1]], score)
        new = replace(score["piano"][0], uid="flam", start=12720)
        changed = dict(score, piano=[*score["piano"], new])
        extra = replace(extra, notes=tuple(changed["piano"]))
        validate_coverage(clock, "v1", score, [extra, proof[1]], changed)

    def test_swift_exchange_preserves_the_entire_performance(self):
        clock, proof, score = phrase()
        score["piano"].append(replace(score["piano"][0], uid="air-layer", layer="air", parent="first"))
        tool = os.environ["SCORE_IO"]
        data, plan = export_score(tool, clock, "v1", score, proof, score)
        original = inspect_song(data)
        self.assertEqual(original, json.loads(subprocess.check_output([tool, "decode"], input=data)))
        self.assertNotEqual(plan["voices"]["first"]["track"], plan["voices"]["counter"]["track"])
        self.assertEqual(plan["voices"]["air-layer"]["parent"], "first")
        # Re-encode independently, changing the resolution and using running status.
        song = mido.MidiFile(file=BytesIO(data))
        song.ticks_per_beat = 480
        for lane in song.tracks:
            for msg in lane:
                self.assertEqual(msg.time % 2, 0)
                msg.time //= 2
                self.assertNotEqual(msg.type, "program_change")
        stream = BytesIO()
        song.save(file=stream)
        exported = inspect_song(stream.getvalue())
        self.assertEqual(compare_export(original, exported), 0)
        for score_file, at in ((original, 7680), (exported, 3840)):
            changes = [e["bytes"] for e in score_file["tracks"][0] if e["tick"] == at]
            self.assertEqual(changes, [[255,81,3,9,39,192], [255,88,4,6,3,24,8]])
        track = exported["tracks"][plan["voices"]["first"]["slot"]]
        self.assertEqual([e["bytes"] for e in track if e["tick"] == 1920], [[128,61,23], [144,61,88]])
        self.assertEqual(sum(e["bytes"] == [176,11,81] for e in track), 3)
        track.pop(1)
        with self.assertRaisesRegex(InvalidScore, "changed_event_count"):
            compare_export(original, exported)


class WithheldAudioTests(unittest.TestCase):
    rate = 48000

    def pitched(self, role, groups):
        import numpy as np
        from .score_performance.sound import infer

        samples = np.zeros((2*self.rate, 2))
        expected = []
        for onset, length, keys in groups:
            t = np.arange(length) / self.rate
            for key in keys:
                frequency = 440 * 2**((key-69)/12)
                shape = np.minimum(1, t/.003) * np.minimum(1, (length/self.rate-t)/.008)
                x = shape * sum(w*np.sin(2*np.pi*h*frequency*t)
                                for h, w in [(1,.104), (2,.069), (3,.023), (4,.016)])
                samples[onset:onset+length] += np.stack((x, -.8*x), axis=1)
                expected.append(Note(str(len(expected)), onset, onset+length, key, 94, "author"))
        result = infer(samples, self.rate, "part", role, "one")
        report = accuracy(expected, result.notes, self.rate)
        self.assertEqual(report["matches"], len(expected), (report, [(n.key, n.start) for n in result.notes]))
        self.assertEqual(report["precision"], 1.0, report)
        self.assertEqual(report["recall"], 1.0)
        self.assertFalse(any(n.origin != "audio" for n in result.notes))

    def test_withheld_bass_octaves_and_retriggers(self):
        self.pitched("bass", [(4800, 18400, [36]), (24000, 18000, [36]), (47520, 19000, [48]),
                              (72000, 14880, [40])])

    def test_withheld_chord_inner_voices(self):
        self.pitched("tonal", [(2400, 25200, [60,64,67]), (31800, 27840, [57,60,65]),
                               (64800, 24000, [59,62,67])])

    def test_withheld_drums_and_choke(self):
        import numpy as np
        from scipy.signal import butter, sosfilt
        from .score_performance.sound import infer

        rng = np.random.default_rng(193)
        samples = np.zeros((96000, 2))
        expected = []
        for onset, key, decay in [(4800,36,.05), (24000,38,.045), (38400,42,.018),
                                  (48000,36,.055), (60000,46,.19), (76800,42,.016)]:
            count = 16800 if key == 46 else 9600
            t = np.arange(count)/self.rate
            noise = rng.normal(size=count)
            if key == 36:
                source = np.sin(2*np.pi*(58*t + 2*(1-np.exp(-80*t))))
            else:
                band = [480, 3400] if key == 38 else [6800, 14000]
                source = sosfilt(butter(4, band, fs=self.rate, btype="bandpass", output="sos"), noise)
            x = .15 * np.exp(-t/decay) * source
            samples[onset:onset+count] += np.stack((x, -x), axis=1)
            expected.append(Note(str(onset), onset, onset+count, key, 100, "author"))
        result = infer(samples, self.rate, "drums", "drums", "one")
        report = accuracy(expected, result.notes, self.rate, drums=True)
        self.assertEqual(report, dict(matches=6, expected=6, inferred=6, precision=1, recall=1),
                         [(n.start, n.key) for n in result.notes])
        opened = next(n for n in result.notes if n.key == 46)
        self.assertLessEqual(opened.end, result.notes[-1].start)

    def test_stereo_noise_sweep_becomes_an_editable_note(self):
        import numpy as np
        from .score_performance.sound import infer

        x = np.random.default_rng(41).normal(size=48000) * np.linspace(.001, .1, 48000)
        result = infer(np.stack([x, -x], axis=1), self.rate, "wind", "noise", "one")
        self.assertEqual(len(result.notes), 1)
        self.assertTrue({11, 74}.issubset({p.number for p in result.notes[0].controls}))


class RenderBindingTests(unittest.TestCase):
    def test_only_bound_complete_sound_evidence_can_qualify(self):
        from hashlib import sha256
        from .score_performance import digest, verify_render

        clock, proof, score = phrase()
        midi, plan = export_score(os.environ["SCORE_IO"], clock, "v1", score, proof, score)
        plan.update(inputs="take", reference_class="matched_stem_sum")
        hashes = {name: sha256(name.encode()).hexdigest() for name in ("mix","piano","sweep")}
        report = dict(referenceHash="frozen", referenceClass="matched_stem_sum", **{"pass": True},
                      comparisons=[dict(id=key, renderHash=value, failed=[],
                                        bars=[dict(number=bar, failed=[]) for bar in range(1,5)])
                                   for key, value in hashes.items()])
        plan.update(project="owned")
        receipt = dict(inputs="take", score=plan["sha256"], alignment=digest(plan), measurement=report)
        retained = digest(receipt)

        def check(data=midi, manifest=plan, proof=receipt, expected=retained, recordings=hashes):
            return verify_render(manifest, data, proof, expected_receipt=expected, reference="frozen",
                                 renders=recordings, bars=4)

        self.assertTrue(check())
        for field in ("complete", "diagnostics"):
            with self.subTest(field=field), self.assertRaisesRegex(InvalidScore, "incomplete_score"):
                check(manifest={k:v for k,v in plan.items() if k != field})
        for changes in (dict(project="another"), dict(epoch="v2"),
                        dict(coverage=dict(plan["coverage"], piano={})), dict(timeline={})):
            with self.subTest(changes=changes), self.assertRaisesRegex(InvalidScore, "changed_receipt"):
                check(manifest=dict(plan, **changes))
        altered = dict(plan, epoch="v2")
        with self.assertRaisesRegex(InvalidScore, "changed_receipt"):
            check(manifest=altered, proof=dict(receipt, alignment=digest(altered)))
        with self.assertRaisesRegex(InvalidScore, "changed_score"):
            check(data=midi + b"changed")
        with self.assertRaisesRegex(InvalidScore, "sound_failed"):
            check(recordings=dict(hashes, sweep="changed"))
        # Even an authentic measurement cannot qualify a missing or failing bar.
        incomplete = dict(receipt, measurement=dict(report, comparisons=report["comparisons"][:2]))
        with self.assertRaisesRegex(InvalidScore, "missing_render"):
            check(proof=incomplete, expected=digest(incomplete))
        report["comparisons"][1]["bars"][2]["failed"].append("level")
        with self.assertRaisesRegex(InvalidScore, "changed_receipt"):
            check()
        with self.assertRaisesRegex(InvalidScore, "sound_failed"):
            check(expected=digest(receipt))

    def test_endpoints_and_late_same_key_overlap_keep_distinct_voices(self):
        clock, _, _ = phrase()
        first = Note("a", 10000, 18000, 64, 78, "native")
        second = replace(first, uid="b", start=10300, end=10301)
        tracks, mapping = document(clock, dict(chords=[first,second]))
        self.assertEqual(len(tracks["tracks"]), 3)
        self.assertEqual(mapping["b"]["end"]-mapping["b"]["start"], 2)
        self.assertNotEqual(mapping["a"]["track"], mapping["b"]["track"])
