"""Regression cases for supplied performances and wet tails."""

import tempfile
import unittest
from pathlib import Path

import mido
import numpy as np

from .score_rebuild import inventory, refine, storage
from .score_rebuild.notes import Note


class RefineTests(unittest.TestCase):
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

    def test_quiet_restrike_with_energy_survives_but_tail_and_noise_do_not(self):
        x = np.zeros((24000, 2), "f")
        for start, volume in [(0.1, 0.6), (0.67, 0.16)]:
            t = np.arange(6000) / 24000
            i = round(start * 24000)
            x[i : i + 6000] = (volume * np.sin(2 * np.pi * 440 * t))[:, None]
        supplied = [
            Note(0.1, 0.6, 69, 90),
            Note(0.42, 0.56, 69, 38),
            Note(0.56, 0.565, 52, 83),
            Note(0.67, 0.91, 69, 38),
        ]
        events, _ = refine.repair(x, "keyboard", supplied)
        self.assertEqual([n.key for n in events], [69, 69])
        self.assertLess(events[0].stop, 0.5)
        self.assertAlmostEqual(events[1].start, 0.67, delta=0.025)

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
            self.assertFalse(score.lines[0].cc)
            self.assertEqual(score.lines[0].channel, 9)
            path = root / "Result.mid"
            events = inventory.events(inventory.File(path, storage.publish(path, midi.smf(score))))
            self.assertEqual({n.key for n in events}, {36, 42, 49})
            source.write_bytes(fixture("drums", 5))
            with self.assertRaisesRegex(storage.Refuse, "input_changed"):
                inventory.verify(song)

    def test_bass_echo_cannot_replace_a_simultaneous_direct_attack(self):
        x = np.zeros((24000, 2), "f")
        t = np.arange(10000) / 24000
        x[6000:16000] = (0.35 * np.sin(2 * np.pi * 110 * t))[:, None]
        rows = [Note(0.25, 0.55, 45, 90), Note(0.25, 0.34, 50, 35)]
        events, _ = refine.repair(x, "bass", rows)
        self.assertEqual([n.key for n in events], [45])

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
