"""Regression cases for supplied performances and wet tails."""

import tempfile
import unittest
from pathlib import Path

import mido
import numpy as np

from .score_rebuild import inventory, refine, storage
from .score_rebuild.notes import Note


class RefineTests(unittest.TestCase):
    def test_a_part_dropped_for_no_transcribable_notes_stays_muted_downstream(self):
        from types import SimpleNamespace
        from .score_rebuild import qualification, transcribe
        parts = (inventory.Part("FX", "effects", SimpleNamespace(peak=.01), ()),
                 inventory.Part("Bass", "bass", SimpleNamespace(peak=.5), ()))
        song = inventory.Song("Test", None, parts, (), (), Path("."), "input")
        measured = dict(instruments=[dict(part=0, n=0, muted=True, selection=dict(reason="no_transcribable_notes")),
                                     dict(part=1, n=3, muted=False, selection={})])
        settled = transcribe.settle(song, measured)
        self.assertEqual([p.muted for p in settled.parts], [True, False])
        score = SimpleNamespace(lines=())
        with self.assertRaises(storage.Refuse):
            qualification.compare_source(score, song.parts[:1], None)
        self.assertEqual(qualification.compare_source(score, settled.parts[:1], None), [dict(part=0, silentSource=True)])

    def test_combined_uses_global_tempo_and_track_ownership(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d).resolve() / "Combined.mid"
            doc = mido.MidiFile(ticks_per_beat=480)
            doc.add_track().append(mido.MetaMessage("set_tempo", tempo=750000))
            for name, key in [("01 Bass", 45), ("02 Guitar", 57)]:
                tr = doc.add_track(name)
                tr.append(mido.Message("note_on", note=key, time=480))
                tr.append(mido.Message("note_off", note=key, time=240))
            doc.save(path)
            lanes = inventory.lanes(inventory.File(path, storage.digest(path)))
            self.assertEqual(lanes["01 Bass"], [Note(0.75, 1.125, 45, 64)])
            self.assertEqual(lanes["02 Guitar"][0].key, 57)

    def test_short_gm_chord_survives_without_signal_keys(self):
        x = np.zeros((24000, 2), "f")
        x[6000:6500] = 0.5
        events, _ = refine.repair(x, "drums", [Note(0.25, 0.255, k, 90) for k in [36, 42, 90]])
        self.assertEqual({n.key for n in events}, {36, 42})
        self.assertEqual(len({n.start for n in events}), 1)

    def test_steady_beats_do_not_discard_pickup_phase(self):
        from .score_rebuild import meter

        field = np.full((2, 1200), -7.0, dtype="f")
        field[0, ::25] = 8.0
        field[1, 25::100] = 6.0
        clock = meter.fit(field, 24.0)
        self.assertAlmostEqual(clock.starts[6], 12.5, delta=0.025)

    def test_folder_and_combined_route_the_same_notes_and_reject_ambiguity(self):
        import io

        from .score_rebuild_synthetic import fixture

        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            inputs = root / "Parts"
            inputs.mkdir()
            parts = []
            doc = mido.MidiFile(ticks_per_beat=960)
            for role, name in [("bass", "04 베이스"), ("keyboard", "06 키보드")]:
                raw = fixture(role, 1)
                (inputs / (name + ".mid")).write_bytes(raw)
                parts.append(inventory.Part(role, role, None, ()))
                doc.tracks.append(mido.MidiFile(file=io.BytesIO(raw)).tracks[0])
            doc.save(root / "Combined.mid")
            song = inventory.Song("Test", None, tuple(parts), (), (), root, "input")
            folder = refine.bind(song, inputs)
            combined = refine.bind(song, root / "Combined.mid")
            self.assertEqual(folder.supplied, combined.supplied)
            (inputs / "Keyboard.mid").write_bytes(raw)
            with self.assertRaisesRegex(storage.Refuse, "ambiguous_midi_part"):
                refine.bind(song, inputs)

    def test_refine_write_cannot_fall_back_to_an_audio_take(self):
        from unittest.mock import patch

        import soundfile as sf

        from .score_rebuild import beat, midi, qualification, transcribe
        from .score_rebuild_synthetic import fixture

        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            stems = root / "Stems"
            stems.mkdir()
            x = np.zeros(24000, "f")
            x[15000:16000] = 0.4
            for path in (root / "Mix.wav", stems / "Drums.wav"):
                sf.write(path, x, 24000)
            source = root / "Drums.mid"
            source.write_bytes(fixture("drums", 4))
            song = refine.bind(inventory.collect(root / "Mix.wav", stems), source)
            with (
                patch.object(transcribe.meter, "track", return_value=beat.Clock.make([500000])),
                patch.object(transcribe.rhythm, "transcribe", side_effect=AssertionError),
            ):
                score, _ = transcribe.write(song, root / "Output", "revision")
            self.assertFalse(qualification.vocabulary(score)[1])
            self.assertEqual(score.lines[0].cc, ((0, 11, 127), (score.clock.end - 2, 11, 127)))
            self.assertEqual(score.lines[0].channel, 9)
            path = root / "Result.mid"
            events = inventory.events(inventory.File(path, storage.publish(path, midi.smf(score))))
            self.assertEqual({n.key for n in events}, {36, 42, 49})
            part, = storage.read_json(root / "Output" / "correspondence.json")
            self.assertEqual([v["source"] for v in part["notes"]], [[n.start, n.stop, n.key, n.velocity] for n in song.supplied[0]])
            self.assertEqual(sorted(v["score"] for v in part["notes"] if "score" in v), sorted(map(list, score.lines[0].rows)))
            self.assertTrue(all(v["score"][2] == v["source"][2] if "score" in v else v["dropped"] for v in part["notes"]))
            source.write_bytes(fixture("drums", 5))
            with self.assertRaisesRegex(storage.Refuse, "input_changed"):
                inventory.verify(song)

    def test_part_file_can_have_many_unnamed_or_duplicate_subtracks(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            doc = mido.MidiFile(ticks_per_beat=960)
            for channel, key in enumerate([48, 52, 55]):
                track = doc.add_track("" if not channel else "layer")
                track.append(mido.Message("note_on", channel=channel, note=key))
                track.append(mido.Message("note_off", channel=channel, note=key, time=240))
            doc.save(root / "05 기타.mid")
            part = inventory.Part("Guitar", "guitar", None, ())
            song = inventory.Song("Test", None, (part,), (), (), root, "input")
            self.assertEqual([n.key for n in refine.bind(song, root).supplied[0]], [48, 52, 55])
            with self.assertRaisesRegex(storage.Refuse, "ambiguous_track_names"):
                refine.bind(song, root / "05 기타.mid")

    def test_layers_of_one_instrument_merge_before_density_limits(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            doc = mido.MidiFile()
            for channel in (0, 1):
                t = doc.add_track("Synth")
                t.append(mido.Message("note_on", note=60, channel=channel, velocity=70 + channel))
                t.append(mido.Message("note_off", note=60, channel=channel, time=240))
            doc.save(root / "Combined.mid")
            part = inventory.Part("Synth", "synth", None, ())
            song = inventory.Song("Test", None, (part,), (), (), root, "input")
            bound = refine.bind(song, root / "Combined.mid")
            self.assertEqual(bound.supplied, ((Note(0., .25, 60, 71),),))
            self.assertEqual(bound.doubled, ((Note(0., .25, 60, 71),),))

    def test_duration_tiers_preserve_strums_and_adjacent_retriggers(self):
        from .score_rebuild import arrange, beat
        clock = beat.Clock.make([500000])
        events = [Note(clock.seconds(a), clock.seconds(b), k, v) for a, b, k, v in
                  [(238, 362, 60, 79), (362, 488, 60, 81), (530, 670, 63, 82)]]
        line, = arrange.make(clock, [(0, "keyboard", "Keys", "", events)], ()).lines
        result = refine.regularize(clock, line)
        self.assertEqual(result.rows, ((240, 360, 60, 80), (360, 480, 60, 80), (530, 670, 63, 80)))
        self.assertEqual(result.cc, line.cc)

    def test_a_wide_chord_keeps_every_key(self):
        from unittest.mock import patch

        x = np.ones((24000, 2), "f")
        power = np.zeros((101, 128))
        power[20:60, 60:68] = .3
        notes = [Note(.2, .6, k, 30 + 8 * (k - 60)) for k in range(60, 68)]
        with patch.object(refine.polyphony, "_partials", return_value=(None, power)):
            for role in ("keyboard", "strings", "synth", "effects"):
                events, _ = refine.repair(x, role, notes)
                self.assertEqual([n.key for n in events], list(range(60, 68)))

    def test_tier_rounding_cannot_change_the_sample_layer(self):
        from .score_rebuild import arrange, beat, dynamics, render, voices

        clock = beat.Clock.make([500000])
        hits = [Note(.1, .4, 60, 64), Note(.6, .9, 60, 72)]
        line, = arrange.make(clock, [(0, "keyboard", "Keys", "", hits)], ()).lines
        bank = [dynamics.Zone(60, 0, 127, a, b, 0, None, np.full((voices.RATE, 2), .1, "f"))
                for a, b in [(0, 66), (67, 127)]]
        target = render.play(clock, line, bank)[0]
        target[:voices.RATE // 2] *= 2
        target[voices.RATE // 2:] *= .1
        (updated, _), = render.expression(clock, target, [(line, bank)], tiers=True)
        self.assertEqual([row[3] for row in updated.rows], [64, 67])

    def test_earlier_attack_does_not_overlap_the_previous_release(self):
        from .score_rebuild import arrange, beat
        clock = beat.Clock.make([500000])
        hits = [Note(clock.seconds(a), clock.seconds(b), 60, 80)
                for a, b in [(42, 242), (246, 480)]]
        line, = arrange.make(clock, [(0, "keyboard", "Keys", "", hits)], ()).lines
        rows = refine.regularize(clock, line).rows
        self.assertLessEqual(rows[0][1], rows[1][0])

    def test_slow_chord_preserves_an_offbeat_restrike(self):
        from .score_rebuild import arrange, beat

        clock = beat.Clock.make([500000])
        hits = [Note(clock.seconds(a), clock.seconds(b), k, 80)
                for a, b, k in [(202, 378, 60), (202, 490, 64), (382, 550, 60)]]
        for role in ("strings", "synth"):
            line, = arrange.make(clock, [(0, role, role, "", hits)], ()).lines
            rows = refine.regularize(clock, line).rows
            self.assertEqual([r[0] for r in rows], [200, 200, 384])
            self.assertLessEqual(rows[0][1], rows[2][0])

    def test_sparse_phrase_keeps_a_dense_fill_and_quiet_endpoints(self):
        from .score_rebuild import arrange, beat

        clock = beat.Clock.make([500000] * 3)
        fill = [Note(.1 * i, .1 * i + .07, 60, 88) for i in range(1, 20)]
        for role in ("strings", "synth", "effects"):
            phrase = [Note(0, .08, 48, 24), *fill, Note(3.875, 4, 72, 24)]
            line, = arrange.make(clock, [(0, role, role, "", phrase)], ()).lines
            self.assertEqual(len(refine.regularize(clock, line).rows), len(phrase))

        # No density limit: a run is removed only when its stem does not sound it.
        dense = [Note(0, .08, 48, 24), *fill, *(Note(n.start + 2, n.stop + 2, 61, 88) for n in fill[:-1]), Note(3.875, 4, 72, 24)]
        line, = arrange.make(clock, [(0, "strings", "Strings", "", dense)], ()).lines
        self.assertEqual(len(refine.regularize(clock, line).rows), len(dense))


class SoundingTests(unittest.TestCase):
    """Which supplied notes stay: the stem decides by what sounds, not by an attack."""
    RATE = refine.RATE
    KEYS = (50, 53, 57, 55, 52, 48)

    def tone(self, x, start, stop, key, level=.2, partials=8):
        t = np.arange(round((stop - start) * self.RATE)) / self.RATE
        f = 440 * 2 ** ((key - 69) / 12)
        wave = sum(np.sin(2 * np.pi * f * h * t + h) / h for h in range(1, partials + 1)) * level
        edge = np.minimum(1, np.minimum(t, t[::-1]) / .004)
        i = round(start * self.RATE)
        x[i:i + len(t)] += (wave * edge)[:, None]

    def line(self, seconds=16., length=.42):
        """A stem with one note every half second, its notes, and all but silent other stems."""
        x = np.zeros((round(seconds * self.RATE), 2), "f")
        notes = [Note(.5 * i + .05, .5 * i + .05 + length, self.KEYS[i % 6], 80) for i in range(int(seconds * 2) - 1)]
        for n in notes:
            self.tone(x, n.start, n.stop, n.key)
        return x, notes, np.random.default_rng(1).normal(0, 1e-5, x.shape).astype("f")

    def test_a_tied_note_stays_and_notes_that_do_not_sound_go(self):
        x, notes, rest = self.line(length=.44)
        tied = [Note(n.start, n.start + .2, n.key, 80) for n in notes[:4]] + [Note(n.start + .2, n.stop, n.key, 80) for n in notes[:4]]
        false = [Note(notes[8].start, notes[8].stop, notes[8].key + 1, 80), Note(notes[14].start, notes[14].stop, 60, 80)]
        kept, info = refine.repair(x, "synth", sorted(tied + notes[4:] + false), rest)
        near = lambda q: any(abs(n.start - q.start) < .04 and n.key == q.key for n in kept)
        self.assertTrue(all(map(near, tied + notes[4:])))
        self.assertFalse(any(map(near, false)))
        self.assertEqual(info["absent"], 2)

    def test_what_leaks_from_another_stem_is_no_evidence(self):
        x, notes, rest = self.line()
        ghost = Note(notes[10].start, notes[10].stop, 59, 80)
        self.tone(rest, ghost.start, ghost.stop, 59, 2.)
        for i in range(1, 30, 3):      # the other stem also plays where this part has nothing
            self.tone(rest, .5 * i, .5 * i + .4, 71, 2.)
        kept, _ = refine.repair(x + rest * 10 ** (-25 / 20), "synth", sorted(notes + [ghost]), rest)
        self.assertNotIn(59, [n.key for n in kept])
        self.assertEqual(len(kept), len(notes))

    def test_too_little_to_judge_keeps_everything(self):
        x, notes, rest = self.line(2.)
        supplied = sorted(notes + [Note(.05, .4, 61, 80)])
        kept, info = refine.repair(x, "synth", supplied, rest)
        self.assertEqual(len(kept), len(supplied))
        self.assertNotIn("absent", info)

    def test_an_octave_error_goes_down_and_a_played_octave_stays(self):
        x, notes, rest = self.line()
        wrong = notes[9]
        supplied = [Note(n.start, n.stop, n.key + 12, 80) if n is wrong else n for n in notes]
        kept, info = refine.repair(x, "guitar", supplied, rest)
        self.assertEqual([n.key for n in kept], [n.key for n in notes])
        self.assertEqual(info["octaveDown"], 1)
        self.tone(x, wrong.start, wrong.stop, wrong.key + 12)      # now both octaves sound
        for with_low in (False, True):
            with self.subTest(both_supplied=with_low):
                both = sorted(supplied + [wrong] * with_low)
                kept, _ = refine.repair(x, "guitar", both, rest)
                self.assertEqual([n.key for n in kept], [n.key for n in both])

    def test_a_note_ends_where_its_pitch_stops(self):
        x, _, rest = self.line(32.)
        notes = [Note(1. * i + .05, 1. * i + .95, self.KEYS[i % 6], 80) for i in range(31)]
        x[:] = 0
        for i, n in enumerate(notes):
            self.tone(x, n.start, n.start + .4 if i % 5 == 2 else n.stop, n.key)
        for role, moved in (("guitar", True), ("synth", False)):      # the rule was not right for synths: they keep the written end
            with self.subTest(role=role):
                kept, _ = refine.repair(x, role, notes, rest)
                self.assertEqual(len(kept), len(notes))
                for i, (a, b) in enumerate(zip(notes, kept)):
                    self.assertAlmostEqual(b.stop, a.start + .4 if moved and i % 5 == 2 else a.stop, delta=.06)

    def test_a_drum_hit_without_a_sound_goes(self):
        rng = np.random.default_rng(2)
        x = np.zeros((16 * self.RATE, 2), "f")
        hits = [Note(.5 * i + .1, .5 * i + .11, 38, 90) for i in range(31)]
        for n in hits:
            i = round(n.start * self.RATE)
            x[i:i + 2400] += (rng.normal(0, .2, 2400) * np.exp(-np.arange(2400) / 500))[:, None]
        x += rng.normal(0, 1e-4, x.shape)
        kept, info = refine.repair(x, "drums", sorted(hits + [Note(3.35, 3.36, 38, 90), Note(9.35, 9.36, 42, 90)]))
        self.assertEqual(len(kept), len(hits))
        self.assertEqual(info["absent"], 2)

    def test_a_key_sounds_once_at_a_time_and_sixteen_voices_at_most(self):
        from collections import Counter
        self.assertEqual(refine._fit_voices([Note(0, 2, 40, 80), Note(1, 1.5, 40, 60), Note(1.2, 1.4, 52, 50)], Counter()),
                         ([Note(0, 1, 40, 80), Note(1, 1.5, 40, 60), Note(1.2, 1.4, 52, 50)], [0, 1, 2]))
        self.assertEqual(refine._fit_voices([Note(0, 1, 40, 80), Note(.004, 2, 40, 90), Note(1, 2, 52, 50)], Counter()),
                         ([Note(.004, 2, 40, 90), Note(1, 2, 52, 50)], ["same_strike", 0, 1]))
        count = Counter()
        kept, _ = refine._fit_voices([Note(0, 2, 40 + i, 60 + i) for i in range(16)] + [Note(1, 2, 70, 90)], count)
        self.assertEqual((len(kept), kept[0], count["voiceLimit"]), (17, Note(0, 1, 40, 60), 1))

    def test_a_bass_line_may_hold_two_notes(self):
        from .score_rebuild import arrange, beat, qualification
        score = arrange.make(beat.Clock.make([500000] * 2), [(0, "bass", "Bass", "", [Note(0, 1, 40, 80), Note(.5, 1, 52, 80)])], ())
        self.assertEqual(qualification.vocabulary(score)[1], [])


class KitTests(unittest.TestCase):
    """A drum hit rings to the end of its recording, hats end each other, and the fit finds each hit's level."""

    def kit(self):
        from .score_rebuild import dynamics
        t = np.arange(20000) / 44100
        zones = []
        for key, low, high, f in ((36, 0, 41, 60), (42, 42, 45, 7000), (46, 46, 127, 4000)):
            wave = (.5 * np.sin(2 * np.pi * f * t) * np.exp(-t * 6))[:, None].repeat(2, 1).astype("f")
            zones.append(dynamics.Zone(key, low, high, 0, 127, 0, None, wave, **dynamics.struck(key)))
        return zones

    def test_the_program_says_one_shot_and_exclusive_and_loads_back(self):
        from .score_rebuild import instruments
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            (root / "Kit").mkdir(mode=0o700)
            instruments.save("Kit", self.kit(), root / "Kit", root / "Kit.json")
            back, _ = instruments.load(root / "Kit", root / "Kit.json")
            patch = (root / "Kit" / "Kit.exs").read_bytes()
        self.assertEqual([(z.oneshot, z.choke) for z in back], [(True, 0), (True, 1), (True, 1)])
        at = [i for i in range(len(patch) - 84) if patch[i + 16:i + 20] == b"TBOS"]
        zones = [i for i in at if patch[i + 3] & 15 == 1]
        groups = [i for i in at if patch[i + 3] & 15 == 2]
        self.assertEqual([patch[i + 84] for i in zones], [9, 9, 9])                                      # velocity range + one shot
        self.assertEqual([int.from_bytes(patch[i + 172:i + 176], "little") for i in zones], [0, 1, 2])   # group of each zone
        self.assertEqual([patch[i + 88] for i in groups], [0, 1, 1])                                     # exclusive number of each group

    def test_a_short_note_rings_out_and_a_hat_ends_a_hat(self):
        from .score_rebuild import beat, dynamics, render
        clock, zones = beat.Clock.make([500000] * 2), self.kit()
        frames = lambda rows: [q[2] for q in render.spans(clock, rows, zones, dynamics.layout(zones))]
        # The closed hat ends the open one; strikes of one key ring on together, also those of a hat.
        self.assertEqual(frames(((0, 100, 36, 100), (0, 100, 46, 100), (480, 580, 42, 100), (960, 1060, 36, 100))), [20000, 11025, 20000, 20000])
        self.assertEqual(frames(((0, 100, 46, 100), (480, 580, 46, 100))), [20000, 20000])
        self.assertEqual(frames(((0, 100, 42, 100), (0, 100, 46, 100))), [1, 20000])
        # Eight strikes of one key sound at once; the ninth ends the oldest.
        self.assertEqual(frames(tuple((i * 48, i * 48 + 20, 36, 100) for i in range(10))), [8820, 8820] + [20000] * 8)

    def test_the_level_of_every_hit_is_found_from_the_stem(self):
        from dataclasses import replace
        from .score_rebuild import arrange, beat, render
        clock, zones = beat.Clock.make([500000] * 8), self.kit()
        hits = [(i * 480 + 2, i * 480 + 60, (36, 42, 36, 46)[i % 4], (120, 30, 60, 90, 20)[i % 5]) for i in range(60)]
        hits = sorted(hits + [(a, b, 42, 50) for a, b, k, _ in hits if k == 36])      # a hat with every kick
        line = arrange.Line(0, "drums", "", "Kit", "Kit", "", 9, tuple(hits), ())
        target = render.play(clock, line, zones)[0]
        (found, _), = render.expression(clock, target, [(replace(line, rows=tuple((a, b, k, 80) for a, b, k, _ in hits)), zones)], tiers=True)
        error = [abs(v - w) for (*_, v), (*_, w) in zip(found.rows, hits)]
        self.assertLessEqual(np.median(error), 2)
        self.assertLessEqual(np.percentile(error, 90), 12)


class StemLevelTests(unittest.TestCase):
    def test_keep_quiet_and_missing_parts_but_report_silent_unused_stem(self):
        import soundfile as sf
        from .score_rebuild_synthetic import fixture

        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            stems = root / "Stems"
            stems.mkdir()
            parts = root / "Parts"
            parts.mkdir()
            for name, level in [("Mix", .1), ("Woodwinds", .004), ("Strings", .0002), ("Brass", 0)]:
                sf.write((root if name == "Mix" else stems) / (name + ".wav"),
                         np.full(48000, level, dtype="f"), 24000, subtype="FLOAT")
            for name in ("10 목관", "09 스트링", "11 효과음", "02 Chorus"):
                (parts / (name + ".mid")).write_bytes(fixture("keyboard", 1))
            song = refine.bind(inventory.collect(root / "Mix.wav", stems), parts)
            inventory.verify(song)
            self.assertEqual([p.role for p in song.parts], ["brass", "strings", "woodwinds", "effects"])
            self.assertEqual([p.muted for p in song.parts], [True, True, False, True])
            self.assertEqual(song.skipped, ("Brass",))
            self.assertFalse(song.supplied[0])
            self.assertTrue(all(song.supplied[1:]))
            (parts / "10 목관.mid").unlink()
            with self.assertRaisesRegex(storage.Refuse, "missing_midi_part"):
                refine.bind(inventory.collect(root / "Mix.wav", stems), parts)

    def test_edit_only_keeps_pitch_and_velocity_without_audible_reference(self):
        rows = [Note(.1, .35, 62, 80), Note(.1, .35, 65, 72)]
        self.assertEqual(refine.edit_only(rows, "strings", 1.)[0], rows)

    def test_guide_is_playable_but_muted_only_in_saved_arrangement(self):
        from .score_rebuild import arrange, beat, dynamics, render, unattended

        score = arrange.make(beat.Clock.make([500000]), [
            (0, "strings", "Strings", "", [Note(.1, .5, 60, 80)]),
            (1, "woodwinds", "Woodwinds", "", [Note(.2, .4, 69, 88)]),
        ], ())
        from dataclasses import replace
        guide = replace(score.lines[0], muted=True)
        score = replace(score, lines=(guide, score.lines[1]))
        self.assertEqual(unattended.project_mutes(score, "arrangement"),
                         {"String Part": True, "Woodwind Melody": False})
        self.assertFalse(any(unattended.project_mutes(score, "edits").values()))
        zones = dynamics.editing_bank(guide)
        self.assertTrue(np.all(dynamics.layout(zones) >= 0))
        self.assertEqual(render.safety(score.clock, guide, zones)[1]["silentVoices"], 0)

    def test_kit_curve_preserves_every_sample_choice(self):
        from dataclasses import replace
        from .score_rebuild import dynamics, runner

        zone = dynamics.Zone(60, 0, 127, 0, 127, 0, None, np.full((100, 2), .1, "f"))
        zones = [replace(zone, soft=a, hard=b) for a, b in [(0, 38), (39, 47), (48, 118), (119, 127)]]
        before = dynamics.layout(zones)[0]
        after = dynamics.layout(runner.kit_layers(zones))[0]
        rows = [(0, 10, 60, velocity) for velocity in range(1, 128)]
        for old, new in zip(rows, runner.compress_kit(rows, zones)):
            self.assertEqual(before[60, old[3]], after[60, new[3]])

    def test_level_fit_uses_original_duration_and_limits_shared_peaks(self):
        from types import SimpleNamespace
        from .score_rebuild import arrange, beat, dynamics, runner, voices

        clock = beat.Clock.make([500000])
        score = arrange.make(clock, [(0, "strings", "Strings", "", [
            Note(.1, .3, 60, 80), Note(.5, .7, 60, 80)])], ())
        line = score.lines[0]
        zones = dynamics.editing_bank(line)
        envelopes = [np.ones(len(z.wave), "f") for z in zones]
        song = SimpleNamespace(parts=[SimpleNamespace(clip=SimpleNamespace(rms=.04))],
                               mix=SimpleNamespace(seconds=1.))
        pcm, _, _ = runner.fit_level(song, clock, line, zones, envelopes, 1.)
        self.assertAlmostEqual(voices.rms(pcm[:voices.RATE]), .04, delta=.00012)
        ratio = np.ones(len(pcm), "f")
        ratio[round(.15 * voices.RATE)] = .5
        runner.limit_layers(clock, line, zones, envelopes, ratio)
        i = dynamics.layout(zones)[0, 60, 80]
        self.assertAlmostEqual(envelopes[i][round(.05 * voices.RATE)], .5)
        self.assertEqual(envelopes[i][0], 1.)

    def test_accompaniment_includes_quiet_stems_without_vocals_or_normalization(self):
        import soundfile as sf

        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            stems = root / "Stems"
            stems.mkdir()
            for name, value in [("Mix", .3), ("Bass", .8), ("Guitar", .5), ("FX", .0004), ("Vocals", .7)]:
                dest = root if name == "Mix" else stems
                sf.write(dest / (name + ".wav"), np.full(8000, value), 8000, subtype="FLOAT")
            song = inventory.collect(root / "Mix.wav", stems)
            result = inventory.accompaniment(song)
            self.assertEqual(result.shape, (8000, 2))
            np.testing.assert_allclose(result, 1.3004, atol=1e-7)
            inventory.freeze_accompaniment(song, root)
            self.assertEqual(sf.info(root / "Accompaniment.wav").subtype, "FLOAT")

    def _song(self, root, stems):
        import soundfile as sf

        (root / "Stems").mkdir()
        sf.write(root / "Mix.wav", stems.pop("Mix"), 8000, subtype="FLOAT")
        for name, x in stems.items():
            sf.write(root / "Stems" / (name + ".wav"), x, 8000, subtype="FLOAT")
        return inventory.collect(root / "Mix.wav", root / "Stems")

    def test_stem_a_few_ms_short_is_padded_to_the_mix_and_a_long_gap_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            song = self._song(root, {"Mix": np.full(8000, .3), "Bass": np.full(8000 - 200, .5)})  # 25 ms short
            clip = song.parts[0].clip
            self.assertEqual((clip.frames, clip.span), (7800, 8000))
            x = inventory.decode(clip, 8000)
            self.assertEqual(x.shape, (8000, 2))
            np.testing.assert_allclose(x[-200:], 0)
            self.assertEqual(len(inventory.decode(clip, 16000)), 16000)
            self.assertEqual(inventory.accompaniment(song).shape, (8000, 2))
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            song = self._song(root, {"Mix": np.full(8000, .3), "Bass": np.full(8000 + 300, .5)})  # 37.5 ms long
            self.assertEqual(len(inventory.decode(song.parts[0].clip, 8000)), 8000)
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            with self.assertRaises(Exception) as caught:
                self._song(root, {"Mix": np.full(8000, .3), "Bass": np.full(8000 - 480, .5)})  # 60 ms short
            self.assertIn("duration_mismatch", str(caught.exception))
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            song = self._song(root, {"Mix": np.full(8000, .3), "Bass": np.full(8000, .5)})
            self.assertEqual(song.parts[0].clip.span, 0)  # exact length: unchanged record

    def test_silent_part_follows_the_dv11_masking_floor_not_rms(self):
        rng = np.random.default_rng(0)
        mix = .05 * rng.standard_normal(64000)
        hits = np.zeros(64000)
        hits[4000:4010] = .05 * rng.standard_normal(10)  # sparse audible hit: RMS far below -60 dB
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            song = self._song(root, {"Mix": mix, "Hits": hits, "Hum": 1e-6 * rng.standard_normal(64000)})
            clips = {p.name: p.clip for p in song.parts}
            self.assertLess(clips["Hits"].rms, .001)
            self.assertFalse(inventory.silent(clips["Hits"], song.mix))
            self.assertTrue(inventory.silent(clips["Hum"], song.mix))

    def test_sustained_layer_balance_measures_the_loop_and_keeps_the_hard_take(self):
        from dataclasses import replace
        from .score_rebuild import dynamics, render, runner, voices

        soft = dynamics.Zone(60, 59, 61, 0, 63, 0, (200, 800), np.full((900, 2), .2, "f"))
        hard = replace(soft, soft=64, hard=127, loop=None, wave=np.full((900, 2), .3, "f"))
        other = replace(soft, cycle=1)
        adjusted, loud, independent = runner.balance_layers([soft, hard, other], kit=False)
        self.assertIs(loud, hard)
        self.assertIs(independent, other)
        self.assertEqual(adjusted.loop, soft.loop)
        self.assertAlmostEqual(float(soft.wave[0, 0]), .2)
        for frames in (voices.RATE * 3 // 10, voices.RATE // 2):
            def strength(zone):
                return np.linalg.norm(render.note(zone, 60, 100, frames, release=0))
            self.assertGreater(strength(soft), 1.5 * strength(hard))
            self.assertLessEqual(strength(adjusted), 1.251 * strength(hard))

    def test_drum_layers_bound_energy_loss_across_velocity_edits(self):
        from dataclasses import replace
        from .score_rebuild import dynamics, runner

        # A short, high-peak hard hit can carry less energy than a quiet long hit.
        base = dynamics.Zone(42, 42, 42, 0, 63, 0, None, np.full((4000, 2), .3, "f"))
        other = replace(base, root=44, low=44, high=44)
        hard = replace(base, soft=64, hard=127, wave=np.full((160, 2), .4, "f"))
        banks = [hard, other, base]
        result = runner.balance_layers(banks, kit=True)
        self.assertEqual(result, banks)
        self.assertIs(result[1], other)
        self.assertIs(result[0], hard)
        self.assertLessEqual(np.linalg.norm(result[2].wave), 1.26 * np.linalg.norm(hard.wave))
        self.assertAlmostEqual(float(base.wave[0, 0]), .3)


class ExportInventoryTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.parts = self.root / "Parts"
        self.parts.mkdir()
        stems = self.root / "Stems"
        stems.mkdir()
        import soundfile as sf

        for path in (self.root / "Mix.wav", stems / "Bass.wav"):
            sf.write(path, np.full(8000, .1, "f"), 8000)
        self.song = inventory.collect(self.root / "Mix.wav", stems)

    def write(self, path, tracks, charset="latin1"):
        doc = mido.MidiFile(ticks_per_beat=480, charset=charset)
        for name, pitch in tracks:
            track = doc.add_track(name)
            track.append(mido.Message("note_on", note=pitch, velocity=85))
            track.append(mido.Message("note_off", note=pitch, time=240))
        doc.save(path)
        return path

    def test_exact_stem_names_are_reserved_before_family_matching(self):
        import soundfile as sf

        sf.write(self.song.folder / "Upright Bass.wav", np.zeros(8000), 8000)
        song = inventory.collect(self.song.mix.path, self.song.folder)
        tracks = [("01 베이스", 43), ("02 Upright Bass", 38)]
        for name, pitch in tracks:
            self.write(self.parts / (name + ".mid"), [("", pitch)])
        combined = self.root / "Combined.mid"
        for source in (self.parts, self.write(combined, tracks, "utf-8"),
                       self.write(self.root / "Reverse.mid", tracks[::-1], "utf-8")):
            result = refine.bind(song, source)
            self.assertEqual([(part.name, part.muted, notes[0].key)
                              for part, notes in zip(result.parts, result.supplied)],
                             [("Bass", False, 43), ("Upright Bass", True, 38)])

        # A second take must not claim another instrument by elimination.
        self.write(combined, [("Bass", 43), ("Bass Take 2", 44)])
        with self.assertRaisesRegex(storage.Refuse, "ambiguous_midi_part"):
            refine.bind(song, combined)

    def test_family_assignment_still_refuses_multiple_remaining_stems_or_takes(self):
        import soundfile as sf

        for name in ("Upright Bass", "Electric Bass"):
            sf.write(self.song.folder / (name + ".wav"), np.zeros(8000), 8000)
        song = inventory.collect(self.song.mix.path, self.song.folder)
        tracks = [("Upright Bass", 38), ("베이스", 43)]
        for inputs in (tracks, tracks + [("Electric Bass", 42), ("Subbass", 39)]):
            path = self.write(self.root / "Combined.mid", inputs, "utf-8")
            with self.assertRaisesRegex(storage.Refuse, "ambiguous_midi_part"):
                refine.bind(song, path)

    def test_chorus_qualified_instrument_stem_is_kept(self):
        import soundfile as sf

        for name in ("Chorus Guitar", "Chorus"):
            sf.write(self.song.folder / (name + ".wav"), np.full(8000, .1, "f"), 8000)
        song = inventory.collect(self.song.mix.path, self.song.folder)
        self.assertEqual(sorted(part.name for part in song.parts), ["Bass", "Chorus Guitar"])
        self.assertEqual([f.path.stem for f in song.excluded], ["Chorus"])

    def test_single_track_named_after_a_stem_keeps_the_exact_match(self):
        import soundfile as sf

        stems = self.root / "Celesta Stems"
        stems.mkdir()
        sf.write(stems / "Celesta.wav", np.full(8000, .1, "f"), 8000)
        song = inventory.collect(self.song.mix.path, stems)
        path = self.write(self.root / "Keys.mid", [("Celesta", 72)])
        result = refine.bind(song, path)
        self.assertEqual([(part.name, part.muted) for part in result.parts], [("Celesta", False)])
        self.assertEqual(result.supplied, ((Note(0, .25, 72, 85),),))

    def test_muted_drums_without_kit_notes_abstain_instead_of_refusing(self):
        notes, decision = refine.edit_only([Note(0, .25, 20, 90)], "drums", 4.)
        self.assertEqual((notes, decision["reason"]), ([], "no_editable_notes"))

    def test_near_silent_percussion_stem_has_finite_attacks(self):
        x = np.zeros((10 * refine.RATE, 2), "f")
        x[1000] = 1e-4
        with np.errstate(divide="raise", invalid="raise"):
            refine._attacks(x, refine.RATE, True)

    def test_combined_with_only_one_played_track_uses_its_name(self):
        path = self.write(self.root / "Combined.mid", [("04 Bass", 43)])
        self.assertEqual(refine.bind(self.song, path).supplied, ((Note(0, .25, 43, 85),),))

    def test_single_vocal_track_cannot_supply_a_mislabeled_instrument(self):
        path = self.write(self.root / "Bass.mid", [("Backing Vocals", 55)])
        with self.assertRaisesRegex(storage.Refuse, "missing_midi_part"):
            refine.bind(self.song, path)

    def test_per_part_merges_anonymous_channels_without_embedded_chorus(self):
        self.write(self.parts / "Bass.mid", [("", 40), ("Chorus", 60), ("", 43)])
        notes, = refine.bind(self.song, self.parts).supplied
        self.assertEqual([n.key for n in notes], [40, 43])

    def test_utf8_combined_routes_korean_names_and_excludes_vocal_parts(self):
        path = self.write(self.root / "Combined.mid",
                          [("01 보컬", 65), ("02 코러스", 60), ("04 베이스", 43)], "utf-8")
        self.assertEqual(refine.bind(self.song, path).supplied, ((Note(0, .25, 43, 85),),))

    def test_decomposed_chorus_cannot_enter_numbered_instrument(self):
        import unicodedata

        chorus = unicodedata.normalize("NFD", "코러스")
        self.write(self.parts / "Bass.mid", [("", 40), (chorus, 60)], "utf-8")
        self.assertEqual(refine.bind(self.song, self.parts).supplied, ((Note(0, .25, 40, 85),),))

    def test_numbered_vocals_excluded_from_combined_and_stem_sum(self):
        import soundfile as sf

        names = ["BackingVocals2", "LeadVox1", "02코러스3", "메인보컬1"]
        for name in names:
            sf.write(self.song.folder / (name + ".wav"), np.full(8000, .2, "f"), 8000)
        song = inventory.collect(self.song.mix.path, self.song.folder)
        self.assertEqual(len(song.excluded), len(names))
        np.testing.assert_array_equal(inventory.accompaniment(song), inventory.accompaniment(self.song))
        self.assertEqual([part.name for part in song.parts], ["Bass"])
        path = self.write(self.root / "Combined.mid", [("Bass", 43)] + [(n, 60) for n in names],
                          "utf-8")
        self.assertEqual(refine.bind(song, path).supplied, ((Note(0, .25, 43, 85),),))
        for name in ("Brass", "Trap Kit", "Vocoder", "ChorusPad", "Voiceover FX"):
            self.assertIsNone(inventory.VOCAL.search(name))

    def test_empty_excluded_file_is_still_fingerprinted(self):
        self.write(self.parts / "Bass.mid", [("Bass", 43)])
        path = self.write(self.parts / "01 Vocals.mid", [])
        song = refine.bind(self.song, self.parts)
        self.assertEqual(song.supplied, ((Note(0, .25, 43, 85),),))
        self.write(path, [("Vocals", 60)])
        with self.assertRaisesRegex(storage.Refuse, "input_changed"):
            inventory.verify(song)

    def test_legacy_latin_track_name_survives_decoding(self):
        path = self.write(self.root / "Combined.mid", [("Café Bass", 42)])
        lanes = inventory.lanes(inventory.File(path, storage.digest(path)))
        self.assertEqual(list(lanes), ["Café Bass"])

    def test_new_part_during_processing_invalidates_the_folder_only(self):
        path = self.write(self.parts / "Bass.mid", [("Bass", 42)])
        folder = refine.bind(self.song, self.parts)
        single = refine.bind(self.song, path)
        self.write(self.parts / ".ignored.mid", [("FX", 70)])
        inventory.verify(folder)
        self.write(self.parts / "Strings.MIDI", [("Strings", 64)])
        inventory.verify(single)
        with self.assertRaisesRegex(storage.Refuse, "input_changed"):
            inventory.verify(folder)


class AsIsTests(unittest.TestCase):
    """LPM_MIDI_ASIS keeps keys, onsets and velocities; only stops are trimmed."""

    def setUp(self):
        from .score_rebuild import beat
        self.clock = beat.Clock.make([500000] * 4)  # 8 s

    def score(self, role, notes):
        from .score_rebuild import arrange
        return arrange.make(self.clock, [(0, role, role.title(), "", notes)], ())

    def test_each_normalisation_is_counted_and_the_score_is_accepted(self):
        cases = [
            ("keyboard", [Note(1, 9, 60, 80)], [Note(1, 8, 60, 80)], "trimmedAtEnd"),
            ("keyboard", [Note(1, 2.001, 60, 80), Note(2, 3, 60, 70)],
             [Note(1, 2, 60, 80), Note(2, 3, 60, 70)], "trimmedAtRetrigger"),
            ("strings", [Note(1, 3, 40 + i, 80) for i in range(16)] + [Note(2, 3, 60, 80)],
             [Note(1, 2, 40, 80)] + [Note(1, 3, 41 + i, 80) for i in range(15)] + [Note(2, 3, 60, 80)],
             "trimmedAtVoiceCap"),
        ]
        for role, rows, expected, counter in cases:
            with self.subTest(counter=counter, role=role):
                with self.assertRaises(storage.Refuse):
                    self.score(role, rows)
                notes, decision = refine.as_is(rows, role, self.clock, 8.)
                self.assertEqual(sorted(notes), sorted(expected))
                self.assertEqual(decision["normalised"], {counter: 1})
                self.assertEqual(decision["emitted"], len(rows))
                self.score(role, notes)

    def test_notes_that_cannot_be_kept_refuse_with_a_specific_reason(self):
        for role, rows, reason in [
            ("bass", [Note(1, 2, 100, 80)], "as_is_illegal_pitch"),
            ("keyboard", [Note(8.5, 9, 60, 80)], "as_is_onset_after_end"),
            ("bass", [Note(1, 2, 40, 80), Note(1, 2, 40, 70)], "as_is_note_too_short"),
        ]:
            with self.subTest(reason=reason):
                with self.assertRaisesRegex(storage.Refuse, reason):
                    refine.as_is(rows, role, self.clock, 8.)

    def test_clean_input_is_unchanged(self):
        rows = [Note(1, 2, 40, 80), Note(2, 3, 43, 70)]
        self.assertEqual(refine.as_is(rows, "bass", self.clock, 8.),
                         (rows, dict(method="as_is", supplied=2, emitted=2, normalised={}, fate=[0, 1])))


class BassEvidenceTests(unittest.TestCase):
    def test_sustained_tone_checks_an_octave_and_nearby_wrong_keys(self):
        x = np.zeros((24000, 2), "f")
        t = np.arange(10000) / 24000
        x[6000:16000] = (.35 * np.sin(2 * np.pi * 110 * t))[:, None]
        for key in (57, 44, 47, 45):
            events, info = refine.repair(x, "bass", [Note(.25, .55, key, 90)])
            self.assertEqual([n.key for n in events], [45])
            self.assertEqual(info.get("pitchCorrections", 0), int(key != 45))

    def test_uncertain_bass_pitch_never_changes_the_supplied_note(self):
        for key, span, prior, original in [(45, 6, 0, 0), (45, 16, .2, 0),
                                             (45, 16, 0, .1), (69, 16, 0, 0),
                                             (60, 16, 0, 0), (58, 11, 0, 0)]:
            power = np.zeros((100, 128))
            power[:20, key] = prior
            power[23:23 + span, key] = .3
            power[23:39, 57] = original
            note = Note(.2, .5, 57, 88)
            with self.subTest(key=key, span=span, prior=prior, original=original):
                self.assertEqual(refine.bass_pitch(note, power, power), note.key)

    def test_strong_octave_requires_a_lower_fundamental_and_odd_harmonic(self):
        note = Note(.2, .5, 57, 88)
        power = np.zeros((100, 128))
        power[23:39, 45] = .21
        power[23:39, 57] = .25
        self.assertEqual(refine.bass_pitch(note, power, power), 57)
        power[23:39, 64] = .06
        self.assertEqual(refine.bass_pitch(note, power, power), 45)
        power[:20, 45] = .2
        self.assertEqual(refine.bass_pitch(note, power, power), 57)
