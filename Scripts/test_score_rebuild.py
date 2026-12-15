"""Synthetic-only checks for local recording ingestion and independent event accounting."""
import json
from pathlib import Path
import tempfile
import unittest

import mido
import numpy as np
import soundfile as sf

from .score_rebuild import inventory, notes, storage


class Stems(unittest.TestCase):
    def setUp(self):
        space = tempfile.TemporaryDirectory()
        self.addCleanup(space.cleanup)
        self.folder = Path(space.name).resolve()
        self.stems = self.folder / "parts"
        self.stems.mkdir()
        self.master = self.folder / "Take 8.wav"
        self.tone(self.master)
        self.tone(self.stems / "01 Bass.wav")
        self.tone(self.stems / "02 Keys.wav")

    def tone(self, file, count=96000, rate=48000, level=.5):
        phase = np.arange(count) * 2 * np.pi * 220 / rate
        sf.write(file, level * np.column_stack([np.sin(phase), np.cos(phase)]), rate, subtype="FLOAT")

    def take(self, filename, note=48):
        song = mido.MidiFile(type=1, ticks_per_beat=240)
        track = song.add_track()
        track.append(mido.MetaMessage("set_tempo", tempo=750000, time=0))
        track.append(mido.Message("note_on", note=note, velocity=76, time=240))
        track.append(mido.Message("note_off", note=note, velocity=11, time=120))
        song.save(self.stems / filename)

    def test_discovery_is_order_invariant_and_keeps_midi_optional(self):
        self.take("bass-2.mid")
        self.take("Bass-1.mid")
        self.tone(self.stems / "Backing Vocals.wav")
        self.tone(self.stems / "Lead Voice Echo.wav")
        source = inventory.collect(self.master, self.stems)
        self.assertEqual([t.role for t in source.parts], ["bass", "keyboard"])
        self.assertEqual(len(source.excluded), 2)
        self.assertEqual([len(t.midi) for t in source.parts], [2, 0])
        self.assertEqual(source.title, "Take 8")
        original = source.digest
        inventory.verify(source)
        self.assertEqual(inventory.collect(self.master, self.stems).digest, original)
        entry, = inventory.events(source.parts[0].midi[0])
        self.assertEqual((entry.start, entry.stop, entry.key, entry.velocity), (.75, 1.125, 48, 76))
        self.take("Bass-1.mid", 52)
        with self.assertRaisesRegex(storage.Refuse, "input_changed"):
            inventory.verify(source)

    def test_numeric_suffix_does_not_route_one_recording_to_another(self):
        self.tone(self.stems / "Reverse Bass.wav")
        self.take("bass-2.mid")
        self.take("Reverse Bass.mid")
        source = inventory.collect(self.master, self.stems)
        names = {t.clip.path.stem: [p.path.name for p in t.midi] for t in source.parts}
        self.assertEqual(names["01 Bass"], ["bass-2.mid"])
        self.assertEqual(names["Reverse Bass"], ["Reverse Bass.mid"])
        self.assertTrue(all(not t.midi for t in source.parts if t.role == "keyboard"))

    def test_audio_only_does_not_mix_vocals_or_silently_crop(self):
        other = self.stems / "Fiddle.wav"
        self.tone(other, count=48000)
        with self.assertRaisesRegex(storage.Refuse, "duration_mismatch"):
            inventory.collect(self.master, self.stems)
        self.tone(other, count=88200, rate=44100)
        song = inventory.collect(self.master, self.stems)
        self.assertTrue(all(not t.midi for t in song.parts))
        self.assertEqual(len(song.parts), 3)
        self.assertEqual(inventory.decode(song.parts[-1].clip, 44100).shape, (88200, 2))

    def test_exclude_broken_or_misdirected_sources(self):
        sym = self.stems / "link.wav"
        sym.symlink_to(self.master)
        with self.assertRaises(storage.Refuse):
            inventory.collect(self.master, self.stems)
        sym.unlink()
        with self.assertRaises(storage.Refuse):
            storage.prepare(self.stems / "output", [self.stems, self.master])
        self.assertFalse((self.stems / "output").exists())
        bad = self.stems / "nan.wav"
        sf.write(bad, np.full(96000, np.nan), 48000, subtype="FLOAT")
        with self.assertRaises(storage.Refuse):
            inventory.collect(self.master, self.stems)

    def test_private_checkpoint_cannot_overwrite_foreign_file(self):
        dest = self.folder / "state.json"
        storage.put_json(dest, {"a": [1, 2]})
        self.assertEqual(json.loads(dest.read_bytes()), {"a": [1, 2]})
        with self.assertRaises(storage.Refuse):
            storage.put_json(dest, {"a": [1, 3]})
        self.assertEqual(json.loads(dest.read_bytes()), {"a": [1, 2]})
        dest.unlink()
        dest.symlink_to(self.master)
        with self.assertRaises(storage.Refuse):
            storage.put_json(dest, {"a": [1, 4]})

    def test_same_audio_with_another_title_gets_distinct_delivery_names(self):
        first = inventory.collect(self.master, self.stems)
        other = self.master.with_name("Take 9.wav")
        other.write_bytes(self.master.read_bytes())
        second = inventory.collect(other, self.stems)
        self.assertNotEqual(first.title, second.title)
        self.assertNotEqual(first.digest, second.digest)


class Accounting(unittest.TestCase):
    def test_exact_pitch_one_to_one_inclusive_boundaries(self):
        r = [(0., 60), (.09, 60), (.30, 60), (.30, 61)]
        m = [(.05, 60), (.13, 60), (.3, 62), (.349, 60), (.31, 60)]
        v = notes.compare(m, r)
        self.assertEqual((v["matched"], v["missing"], v["extra"]), (3, 1, 2))
        self.assertAlmostEqual(v["f1"], 6 / 9)
        self.assertEqual(notes.compare([(.05001, 60)], [(0., 60)])["matched"], 0)
        self.assertIsNone(notes.compare([], [])["f1"])

    def test_overlapping_lengths_are_not_simultaneous_key_downs(self):
        gaps = [(0, 300, 60, 101), (10, 201, 64, 80), (20, 130, 67, 82)]
        stats = notes.polyphony(gaps, 400)
        self.assertEqual(stats["maximum"], 3)
        self.assertEqual(stats["largestChord"], 1)
        self.assertEqual(stats["attacksTogether"], 0)
        self.assertAlmostEqual(stats["mean"], (300 + 191 + 110) / 400)
        self.assertAlmostEqual(stats["soundingMean"], (300 + 191 + 110) / 300)
        full = [(0, 160, 42, 71), (0, 160, 36, 100), (160, 200, 36, 80)]
        values = notes.polyphony(full, 400)
        self.assertEqual((values["maximum"], values["largestChord"], values["attacksTogether"]), (2, 2, 1))

    def test_drum_map_is_a_bijection_with_a_closed_family_set(self):
        self.assertEqual(sorted(notes.KIT), list(range(35, 82)))
        self.assertEqual(len(set(notes.KIT.values())), 47)
        self.assertEqual([notes.KIT[k] for k in (36, 38, 42, 46, 49)],
                         ["Kick", "Snare", "Closed Hat", "Open Hat", "Crash 1"])
        for bad in (12, 34, 82, 114, 117, 120):
            self.assertNotIn(bad, notes.KIT)
