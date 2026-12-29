"""Independent SMF event checks and a disk-backed fake for the scratch session."""
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import mido

from . import score_rebuild as package, score_rebuild_roundtrip as trip
from .score_rebuild import midi, proof, unattended
from .score_rebuild.storage import Refuse, private_dir, read_json


def encode(doc):
    stream = io.BytesIO()
    doc.save(file=stream)
    return stream.getvalue()


def fake_export(raw):
    doc = mido.MidiFile(file=io.BytesIO(raw))
    doc.ticks_per_beat = 480
    for track in doc.tracks:
        for e in track:
            e.time //= 2
            if not e.is_meta:
                e.channel = 0
    for track, line in zip(doc.tracks[1:], trip.fixture().lines):
        track.insert(1, mido.MetaMessage("instrument_name", name=line.name))
    return doc


class Roundtrip(unittest.TestCase):
    def setUp(self):
        self.score = trip.fixture()
        self.raw = midi.smf(self.score)

    def test_only_a_ramp_between_supplied_expression_values_is_logics_own(self):
        given = [(0, "cc", 11, 10, 0), (960, "cc", 11, 14, 0)]
        ends = [(0, "cc", 11, 10, 0), (480, "cc", 11, 14, 0)]
        ramp = [(120, "cc", 11, 11, 0), (240, "cc", 11, 12, 0), (360, "cc", 11, 13, 0)]
        self.assertEqual(trip.without_ramps(given, ends[:1] + ramp + ends[1:]), (ends, 3))
        for odd in ((240, "cc", 11, 15, 0), (600, "cc", 11, 12, 0), (240, "cc", 64, 12, 0), (240, "note", 60, 90, 0)):
            self.assertEqual(trip.without_ramps(given, ends + [odd]), (ends + [odd], 0))
        back = [(120, "cc", 11, 13, 0), (240, "cc", 11, 12, 0)]
        self.assertEqual(trip.without_ramps(given, back), (back, 0))
        for altered in (ramp[:1], [ramp[0], (121, *ramp[1][1:]), ramp[2]]):
            rows = ends[:1] + altered + ends[1:]
            self.assertEqual(trip.without_ramps(given, rows), (rows, 0))
        large = [(0, "cc", 11, 10, 0), (960, "cc", 11, 100, 0)]
        stray = [large[0], (240, "cc", 11, 90, 0), (480, "cc", 11, 100, 0)]
        self.assertEqual(trip.without_ramps(large, stray), (stray, 0))
        self.assertEqual(trip.without_ramps(given, ends[:1])[0], ends[:1])

    def test_mido_reads_every_source_event(self):
        doc = mido.MidiFile(file=io.BytesIO(self.raw))
        self.assertEqual((doc.type, doc.ticks_per_beat, len(doc.tracks)), (1, 960, 4))
        conductor = []
        tick = 0
        for msg in doc.tracks[0]:
            tick += msg.time
            if msg.type == "set_tempo":
                conductor.append((tick, msg.tempo))
        self.assertEqual(conductor, [(0, 500000), (7680, 600000)])
        self.assertEqual(trip.events(self.raw)[2], [(0, 1, 4), (960, 4, 4), (4800, 3, 4), (7680, 4, 4)])
        for line, track in zip(self.score.lines, doc.tracks[1:]):
            self.assertEqual(track.name, line.region)
            tick, rows, controls, bends, held = 0, [], [], [], {}
            for msg in track:
                tick += msg.time
                if msg.is_meta:
                    continue
                self.assertEqual(msg.channel, line.channel)
                if msg.type == "note_on":
                    self.assertNotIn(msg.note, held)
                    held[msg.note] = (tick, msg.velocity)
                elif msg.type == "note_off":
                    start, v = held.pop(msg.note)
                    rows.append((start, tick, msg.note, v))
                    self.assertEqual(msg.velocity, 64)
                elif msg.type == "control_change":
                    controls.append((tick, msg.control, msg.value))
                elif msg.type == "pitchwheel":
                    bends.append((tick, msg.pitch))
                else:
                    self.fail(msg)
            self.assertFalse(held)
            self.assertEqual(tuple(rows), line.rows)
            self.assertEqual(tuple(controls), line.cc)
            self.assertEqual(tuple(bends), getattr(line, "bends", ()))
            self.assertEqual(tick, self.score.clock.end)

    def test_recover_bends_and_refuse_unrequested_or_changed_wheel(self):
        doc = fake_export(self.raw)
        restored, _ = midi.verify(self.score, encode(doc))
        self.assertEqual(restored, self.score)
        with self.assertRaisesRegex(Refuse, "bends_changed"):
            midi.verify(trip.plain(self.score), encode(doc))
        next(m for m in doc.tracks[1] if m.type == "pitchwheel").pitch += 1
        with self.assertRaisesRegex(Refuse, "bends_changed"):
            midi.verify(self.score, encode(doc))

    def test_release_velocity_and_foreign_expression_are_not_interpolation(self):
        doc = fake_export(self.raw)
        next(m for m in doc.tracks[1] if m.type == "note_off").velocity += 1
        with self.assertRaisesRegex(Refuse, "event_changed"):
            trip.compare(self.raw, encode(doc))
        points = [(0, "cc", 11, 10, 0), (960, "cc", 11, 14, 0)]
        extra = [(120, "cc", 11, 11, 5)]
        self.assertEqual(trip.without_ramps(points, extra), (extra, 0))

    def test_missing_extra_and_displaced(self):
        doc = fake_export(self.raw)
        track = doc.tracks[3]
        pedal = next(m for m in track if m.type == "control_change" and m.control == 64)
        i = track.index(pedal)
        track.insert(i+1, pedal.copy(time=0))
        with self.assertRaisesRegex(Refuse, "event_count"):
            trip.compare(self.raw, encode(doc))
        track.pop(i+1)
        pedal.time += 1
        self.assertEqual(trip.compare(self.raw, encode(doc))["maxTicks"], 1)
        pedal.time += 1
        with self.assertRaisesRegex(Refuse, "displaced"):
            trip.compare(self.raw, encode(doc))
        track.pop(i)
        with self.assertRaisesRegex(Refuse, "event_count"):
            trip.compare(self.raw, encode(doc))

    @unittest.skipUnless(trip.BASE.is_dir(), "local pickup build required")
    def test_fake_session(self):
        def session(folder, work):
            base = unattended.read_score(folder)
            root = private_dir(folder / "Host/arrangement/1")
            s = Mock(own=None, lost_front=False)
            s.windows.return_value = []
            s.mute_state.return_value = {line.region: False for line in base.lines}
            s.doc.side_effect = lambda _: s.path
            order = []

            def create(path):
                doc = mido.MidiFile(path)
                self.assertEqual(doc.tracks.pop().name, midi.LEAD)
                del doc.tracks[0][:2]
                doc.tracks[0][0].time -= 3840
                for track in doc.tracks[1:]:
                    track[1].time -= 3840
                s.trimmed = encode(doc)
                order.append("import")

            def save(path, collect):
                self.assertTrue(collect)
                path.mkdir()
                (path / "ProjectData").write_bytes(s.trimmed)
                s.path = path
                order.append("save")

            def reopen(path):
                self.assertNotEqual(path, root / "Source.logicx")
                s.path = path
                order.append("reopen")

            def export(label):
                raw = (s.path / "ProjectData").read_bytes()
                payload = encode(fake_export(raw))
                (root / (label + ".mid")).write_bytes(payload)
                order.append("export")
                return midi.verify(s.score, payload)[1]

            s.create, s.save_as, s.reopen, s.export = create, save, reopen, export
            ui = Mock()
            ui.assemble.return_value = ui.verify_headers.return_value = ["bass", "drums", "keys"]
            with patch.object(package, "exchange", Mock(), create=True), patch.object(package, "locales", ui, create=True):
                work(s, folder, "arrangement", base, root / "Source.logicx", proof.expected(folder, base))
            self.assertEqual(order, ["import", "save", "reopen", "export"])
            self.assertEqual(s.close.call_count, 2)
            return read_json(root / "result.json")

        with tempfile.TemporaryDirectory() as tmp:
            result = trip.run(Path(tmp).resolve(), session)
            self.assertEqual(result["maxTicks"], 0)
            self.assertEqual(result["tempo"][1], [3840, 600000])
            self.assertEqual(result["ppq"], 480)
