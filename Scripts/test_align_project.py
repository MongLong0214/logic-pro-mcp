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


def source(flat=False, straight=False, first_us=500000):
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
        frame = round(min(q-3, 5) * first_us * RATE / 1_000_000 + max(0,q-8)*28800)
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
    def test_conflicting_meters_with_padded_lengths(self):
        data, samples, baseline = source()
        index = data.index(b"MTrk") + 4
        size = int.from_bytes(data[index:index+4], "big")
        first = bytes.fromhex("00 FF 58 80 04 04 02 18 08")
        for denominator in (2, 3):
            second = bytes.fromhex("00 FF 58 80 04 04") + bytes([denominator, 24, 8])
            chunk = first + second
            raw = data[:index] + (size+len(chunk)).to_bytes(4, "big") + chunk + data[index+4:]
            baseline["export"] = sha256(raw).hexdigest()
            if denominator == 3:
                with self.assertRaisesRegex(InvalidScore, "ambiguous_conductor"):
                    run(raw, samples, baseline)
            else:
                self.assertTrue(run(raw, samples, baseline)[1]["complete"])

    def test_controller_only_rebinding_invalidates_manifest(self):
        from .score_performance import digest

        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        lane = song.add_track("Pedal")
        lane.append(mido.Message("control_change", control=64, value=127, time=2880))
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        binding = dict(baseline["tracks"][0], region="pedal", strip="s2", slot=2)
        baseline["tracks"].append(binding)
        out, first = run(raw, samples, baseline)
        original = digest(first)
        binding.update(region="different", strip="s3")
        again, second = run(raw, samples, baseline)
        self.assertEqual(out, again)
        self.assertNotEqual(original, digest(second))
        self.assertEqual(digest(first), original)
        self.assertEqual(first["bindings"]["2"], dict(slot=2, output_slot=2, region="pedal",
                         strip="s2", part="part-001", epoch=8, track="Pedal"))

    def test_fractional_pickup_rounding_at_the_first_sample(self):
        data, samples, baseline = source(first_us=500071)
        out, plan = run(data, samples, baseline)
        self.assertTrue(plan["complete"], plan["diagnostics"])
        self.assertEqual(plan["timeline"]["origin"], "3")
        self.assertEqual(min(n["start_frame"] for n in plan["voices"].values()), 0)
        self.assertLessEqual(max(plan["timeline"]["evidence"]["beat_errors"]), 1)
        self.assertEqual(inspect_song(out)["tracks"][1], inspect_song(data)["tracks"][1])

    def test_zero_trigger_uses_only_the_matching_acoustic_decay_for_coverage(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        lane = song.tracks[1]
        lane[3].time += lane[2].time
        lane[2].time = 0
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        out, report = run(raw, samples, baseline)
        self.assertTrue(report["complete"], report["diagnostics"])
        trigger = min(report["voices"].values(), key=lambda note: note["start"])
        self.assertEqual(trigger["end_frame"], 0)
        self.assertEqual(trigger["analysis_end_frame"], 4800)
        self.assertEqual(inspect_song(out)["tracks"][1], inspect_song(raw)["tracks"][1])

    def test_a_prefixed_named_rest_keeps_its_track(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        song.tracks.insert(1, mido.MidiTrack([mido.MetaMessage("track_name", name="Rest"),
                                              mido.MetaMessage("channel_prefix", channel=0)]))
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["tracks"][0]["slot"] = 2
        baseline["export"] = sha256(raw).hexdigest()
        out, report = run(raw, samples, baseline)
        self.assertEqual(inspect_song(out)["tracks"][1:], inspect_song(raw)["tracks"][1:])
        self.assertEqual({v["output_slot"] for v in report["voices"].values()}, {2})

    def test_host_epoch_must_be_present_and_valid_on_both_sides(self):
        data, samples, baseline = source()
        for epoch in (None, False, -1, 1 << 64, "", 1.5):
            baseline["epoch"] = baseline["tracks"][0]["epoch"] = epoch
            with self.subTest(epoch=epoch), self.assertRaisesRegex(InvalidScore, "epoch_mismatch"):
                run(data, samples, baseline)
        baseline["epoch"] = 1
        baseline["tracks"][0]["epoch"] = True
        with self.assertRaisesRegex(InvalidScore, "epoch_mismatch"):
            run(data, samples, baseline)

    def test_excluded_wav_changed_between_analysis_and_exit_check(self):
        from pathlib import Path
        import tempfile
        from unittest.mock import patch
        import soundfile as sf
        from .score_performance.align import align_folder
        from .score_inputs import validate, InvalidInput

        data, samples, baseline = source()
        with tempfile.TemporaryDirectory() as directory:
            folder = Path(directory)
            sf.write(folder / "mix.wav", samples, RATE)
            sf.write(folder / "Piano.wav", .7*samples, RATE)
            excluded = folder / "Vocals.wav"
            sf.write(excluded, .1*samples, RATE)
            retained = validate(folder)["digest"]

            def change_after_analysis(*args):
                result = align_project(*args)
                sf.write(excluded, .2*samples, RATE)
                return result

            with patch("Scripts.score_performance.align.align_project", side_effect=change_after_analysis) as wrapped:
                with self.assertRaisesRegex(InvalidInput, "input_changed"):
                    align_folder(folder, retained, data, baseline, os.environ["SCORE_IO"])
                wrapped.assert_called_once()

    def test_unknown_metadata_does_not_erase_delta(self):
        data, samples, baseline = source()
        slot = data.rindex(b"MTrk")
        # Write the fixture as raw bytes. The unknown message has a 96-tick delta.
        event = bytes.fromhex("60 FF 7E 01 41 00 B0 40 00")
        raw = data[slot+8:-4] + event + data[-4:]
        data = data[:slot+4] + len(raw).to_bytes(4, "big") + raw
        baseline["export"] = sha256(data).hexdigest()
        output, plan = run(data, samples, baseline)
        self.assertTrue(plan["complete"])
        for blob in (data, output):
            track = inspect_song(blob)["tracks"][1]
            self.assertEqual(track[-3]["bytes"], [255,126,1,65])
            self.assertEqual(track[-2]["bytes"], [176,64,0])
            self.assertEqual([x["tick"] for x in track[-3:]], [17*960+240+96]*3)
            self.assertIn(event, blob)

    def test_pickup_onsets_between_hops(self):
        data, samples, baseline = source(first_us=501000)
        out, plan = run(data, samples, baseline)
        self.assertEqual(plan["timeline"]["tempi"], [["0",501000], ["8",600000]])
        self.assertEqual(plan["timeline"]["origin"], "3")
        self.assertEqual([s["frame"] for s in plan["timeline"]["sections"]], [24048,120240])
        self.assertEqual(min(v["start_frame"] for v in plan["voices"].values()), 0)
        self.assertEqual(inspect_song(out)["tracks"][1], inspect_song(data)["tracks"][1])

    def test_zero_duration_trigger_preserves_same_tick_and_channel(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        track = song.tracks[1]
        track[1].channel = track[2].channel = 9
        track[3].time += track[2].time
        track[2].time = 0
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        output, plan = run(raw, samples, baseline)
        self.assertEqual(inspect_song(output)["tracks"][1], inspect_song(raw)["tracks"][1])
        trigger = min(plan["voices"].values(), key=lambda n: n["start"])
        self.assertEqual(trigger["start"], trigger["end"])
        self.assertEqual(trigger["channel"], 10)
        self.assertEqual(trigger["start_frame"], trigger["end_frame"])
        self.assertGreater(trigger["analysis_end_frame"], trigger["start_frame"])

    def test_bound_controller_lane_retains_order_without_extra_attacks(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        lane = song.add_track("Pedal")
        lane.append(mido.Message("control_change", control=64, value=127, time=2880))
        lane.append(mido.Message("control_change", control=64, value=0, time=4800))
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        with self.assertRaisesRegex(InvalidScore, "incomplete_parts"):
            run(raw, samples, baseline)
        baseline["tracks"].append(dict(baseline["tracks"][0], region="pedal", strip="pedal", slot=2))
        output, plan = run(raw, samples, baseline)
        self.assertEqual(inspect_song(output)["tracks"][1:], inspect_song(raw)["tracks"][1:])
        self.assertTrue(plan["complete"])
        self.assertEqual(len(plan["voices"]), 24)

    def test_track_name_alone_keeps_rest_slot(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        song.tracks.insert(1, mido.MidiTrack([mido.MetaMessage("track_name", name="Rest")]))
        buf = BytesIO()
        song.save(file=buf)
        raw = buf.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        baseline["tracks"][0]["slot"] = 2
        output, plan = run(raw, samples, baseline)
        self.assertEqual(inspect_song(raw)["tracks"][1:], inspect_song(output)["tracks"][1:])
        self.assertEqual({n["output_slot"] for n in plan["voices"].values()}, {2})

    def test_folder_binds_only_included_parts_and_rechecks_the_digest(self):
        from pathlib import Path
        import tempfile
        import soundfile as sf
        from .score_performance.align import align_folder
        from .score_inputs import validate, InvalidInput

        data, samples, base = source()
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            sf.write(root / "mix.wav", samples, RATE, subtype="PCM_24")
            sf.write(root / "Piano.wav", .7*samples, RATE, subtype="FLOAT")
            sf.write(root / "Backing Vocals.wav", .11*samples, RATE, subtype="PCM_16")
            retained = validate(root)["digest"]

            def align(digest=retained, baseline=base, **roles):
                return align_folder(root, digest, data, baseline, os.environ["SCORE_IO"], **roles)

            result, plan = align()
            self.assertTrue(plan["complete"])
            self.assertEqual(plan["inputs"], retained)
            self.assertEqual(set(plan["coverage"]), {"part-001"})
            self.assertEqual(len(plan["voices"]), 24)
            self.assertEqual(inspect_song(result)["tracks"][1:], inspect_song(data)["tracks"][1:])
            with self.assertRaisesRegex(InvalidScore, "incomplete_parts"):
                align(baseline=dict(base, tracks=[dict(base["tracks"][0], part="part-002")]))
            with self.assertRaisesRegex(InvalidInput, "input_changed"):
                align("0"*64)
            with self.assertRaisesRegex(InvalidInput, "input_changed"):
                align(instrumental_mix=True)
            from unittest.mock import patch

            original = sf.read
            def changed_decode(*args, **kwargs):
                audio, rate = original(*args, **kwargs)
                audio[5,0] *= .9
                return audio, rate

            with patch.object(sf, "read", side_effect=changed_decode), self.assertRaisesRegex(
                    InvalidScore, "input_changed"):
                align()
            sf.write(root / "Piano.wav", .8*samples, RATE, subtype="FLOAT")
            with self.assertRaisesRegex(InvalidInput, "input_changed"):
                align()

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

    def test_reopened_audio_grid_checks_every_release_and_transition(self):
        from .score_rebuild_roundtrip import aligned_export
        raw, plan = run(*source())
        song = mido.MidiFile(file=BytesIO(raw))
        song.ticks_per_beat = 480
        for track in song.tracks:
            for msg in track:
                msg.time //= 2

        def check():
            buf = BytesIO()
            song.save(file=buf)
            return aligned_export(raw, plan, buf.getvalue())

        self.assertEqual(check()["maxTicks"], 0)
        change = next(m for m in song.tracks[0] if m.type == "set_tempo" and m.tempo == 600000)
        change.time += 2
        with self.assertRaisesRegex(InvalidScore, "event_displaced|invalid_smf"):
            check()
        change.time -= 2
        next(m for m in song.tracks[1] if m.type == "note_off").velocity += 1
        with self.assertRaisesRegex(InvalidScore, "changed_event"):
            check()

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
        for duplicate in (samples.copy(), samples + 0.):
            with self.subTest(), self.assertRaisesRegex(InvalidScore, "duplicate_observation"):
                align_project(data, baseline, samples, {"part-001":samples, "part-002":duplicate},
                              RATE, os.environ["SCORE_IO"])

    def test_missing_mix_witness_cannot_turn_compound_into_simple_meter(self):
        data, samples, baseline = source()
        mix = samples.copy()
        mix[163200:168000] = 0
        with self.assertRaisesRegex(InvalidScore, "missing_mix_attack"):
            align_project(data, baseline, mix, {"part-001":.7*samples}, RATE, os.environ["SCORE_IO"])

    def test_single_chunk_multiple_conductors_and_offset_owner_preserve_source_slots(self):
        for layout, slot in (("single", 0), ("multiple", 3), ("offset", 1)):
            with self.subTest(layout=layout):
                data, samples, baseline = source()
                song = mido.MidiFile(file=BytesIO(data))
                conductor, lane = song.tracks
                lane.insert(0, mido.MetaMessage("channel_prefix", channel=0))
                lane.insert(2, mido.MetaMessage("instrument_name", name="Target"))
                header = [mido.MetaMessage("set_tempo", tempo=500000),
                          mido.MetaMessage("time_signature", numerator=4, denominator=4),
                          mido.MetaMessage("key_signature", key="C")]
                if layout == "single":
                    song.type = 0
                    lane[3:3] = header
                    song.tracks = [mido.merge_tracks([lane, conductor])]
                if layout == "multiple":
                    conductor[:0] = header
                    song.tracks[1:1] = [mido.MidiTrack(header), mido.MidiTrack(header)]
                if layout == "offset":
                    lane[0].time = lane[3].time
                    lane[3].time = 0
                    lane.insert(3, mido.Message("control_change", control=110, value=0))
                stream = BytesIO()
                song.save(file=stream)
                raw = stream.getvalue()
                baseline["tracks"][0]["slot"] = slot
                baseline["export"] = sha256(raw).hexdigest()
                result, plan = run(raw, samples, baseline)
                after = inspect_song(result)["tracks"]
                self.assertTrue(plan["complete"])
                self.assertEqual(len(after), 2)
                self.assertEqual({v["slot"] for v in plan["voices"].values()}, {slot})
                self.assertEqual({v["output_slot"] for v in plan["voices"].values()}, {1})
                self.assertEqual([s["frame"] for s in plan["timeline"]["sections"]], [24000, 120000])
                def music(events):
                    return [e for e in events if e["bytes"][0] != 255 or e["bytes"][1] in (4,32)]
                self.assertEqual(music(inspect_song(raw)["tracks"][slot]), music(after[1]))
                self.assertEqual(after[1][0]["tick"], 0)
                self.assertEqual([e["bytes"][1] for e in after[0] if e["bytes"][1] in (81,88)],
                                 [81,88,81,88])
                baseline["tracks"][0]["slot"] = slot + 1
                with self.assertRaisesRegex(InvalidScore, "incomplete_parts"):
                    run(raw, samples, baseline)

    def test_empty_named_region_keeps_its_position_without_becoming_a_conductor(self):
        data, samples, baseline = source()
        song = mido.MidiFile(file=BytesIO(data))
        song.tracks.insert(1, mido.MidiTrack([mido.MetaMessage("track_name", name="Rest"),
                                              mido.MetaMessage("instrument_name", name="Target")]))
        stream = BytesIO()
        song.save(file=stream)
        raw = stream.getvalue()
        baseline["export"] = sha256(raw).hexdigest()
        baseline["tracks"][0]["slot"] = 2
        aligned, report = run(raw, samples, baseline)
        self.assertEqual(inspect_song(raw)["tracks"][1:], inspect_song(aligned)["tracks"][1:])
        self.assertEqual({v["output_slot"] for v in report["voices"].values()}, {2})

    def test_contradictory_conductor_is_not_silently_replaced(self):
        for kind, change in (("set_tempo", dict(tempo=600000)), ("time_signature", dict(numerator=3))):
            data, samples, baseline = source()
            song = mido.MidiFile(file=BytesIO(data))
            song.tracks[0][:0] = [mido.MetaMessage(kind), mido.MetaMessage(kind, **change)]
            stream = BytesIO()
            song.save(file=stream)
            baseline["export"] = sha256(stream.getvalue()).hexdigest()
            with self.subTest(kind=kind), self.assertRaisesRegex(InvalidScore, "ambiguous_conductor"):
                run(stream.getvalue(), samples, baseline)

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

    def test_midi_marker_before_fractional_frame_rounding_is_on_bar_two(self):
        from .score_performance.align import recover_clock

        samples = np.zeros((240320, 2))
        for q in range(10):
            index = round(Q(q*500667*RATE, 1000000))
            samples[index:index+480] = (.7 if q%3 == 0 else .1) * np.exp(-np.arange(480)[:,None]/150)
        clock = recover_clock(RATE, len(samples), samples, {"keys": .7*samples},
                              {"keys": set(map(Q, range(10)))}, [("A", Q(3))])
        self.assertEqual(clock.tempo.us, [500667])
        self.assertEqual(clock.sections[0]["frame"], 72096)
        self.assertEqual(clock.sections[0]["bar"], 2)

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

        from .score_performance import digest, verify_render

        report.update(inputs="take", reference_class="matched_stem_sum")
        renders = {"part-001":"keys", "mix":"mix"}
        measurement = dict(referenceHash="ref", referenceClass=report["reference_class"],
                           comparisons=[dict(id=k, renderHash=v, failed=[], bars=[dict(number=1, failed=[])])
                                        for k,v in renders.items()], **{"pass":True})
        receipt = dict(score=report["sha256"], alignment=digest(report), inputs="take", measurement=measurement)
        retained = digest(receipt)
        for forged in (report, {k:v for k,v in report.items() if k not in ("complete", "diagnostics")},
                       dict(report, complete=True, diagnostics=[])):
            with self.subTest(fields=sorted(forged)), self.assertRaises(InvalidScore):
                verify_render(forged, result, receipt, expected_receipt=retained,
                              reference="ref", renders=renders, bars=1)
