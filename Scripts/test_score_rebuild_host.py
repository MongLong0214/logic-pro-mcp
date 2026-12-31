"""SMF, host round-trip and evidence checks use only generated notes and audio."""
import io
from pathlib import Path
import tempfile
import sys
import unittest

import mido
import numpy as np

from Scripts.score_rebuild import arrange, beat, midi, notes
from Scripts.score_rebuild.storage import Refuse


class TestRoundTrip(unittest.TestCase):
    def setUp(self):
        self.clock = beat.Clock.make([800000, 805000, 805000])
        self.keys = [notes.Note(.25, 1.04, i, 70 + i % 12) for i in (48, 52, 55)]
        self.drums = [notes.Note(.30, .38, i, 102) for i in (36, 42)]
        self.score = arrange.make(self.clock, [
            (0, "keyboard", "keyboard", "", self.keys),
            (1, "drums", "Drums", "", self.drums)
        ], ((0, "Intro"), (7680, "Ending")))

    def test_regularize_keeps_the_full_length_region_anchors(self):
        from Scripts.score_rebuild import refine
        anchors = ((0, 11, 127), (self.clock.end - 2, 11, 127))
        for line in self.score.lines:
            self.assertEqual(line.cc, anchors)
            self.assertEqual(refine.regularize(self.clock, line).cc, anchors)

    def test_host_import_starts_every_music_track_at_tick_zero(self):
        from Scripts.score_rebuild import refine
        from dataclasses import replace
        score = replace(self.score, lines=tuple(refine.regularize(self.clock, l) for l in self.score.lines))
        doc = mido.MidiFile(file=io.BytesIO(midi.host_import(score)))
        regions = {l.region for l in score.lines}
        music = [t for t in doc.tracks if any(m.type == "track_name" and m.name in regions for m in t)]
        self.assertEqual(len(music), len(regions))
        for track in music:
            self.assertTrue(any(m.time == 0 and not m.is_meta for m in track) or
                            next(m for m in track if not m.is_meta).time == 0, track.name)

    def test_a_pickup_a_tempo_change_and_six_eight_survive_the_file_at_both_resolutions(self):
        clock = beat.Clock.make([500000] * 3 + [600000] * 3, [[1, 4], [4, 4], [4, 4], [6, 8], [6, 8], [3, 4]])
        self.assertEqual(clock.bars, (0, 960, 4800, 8640, 11520, 14400, 17280))
        np.testing.assert_allclose(clock.starts, (0, .5, 2.5, 4.5, 6.3, 8.1, 9.9))
        self.assertAlmostEqual(clock.bpm, 18 * 60 / 9.9)
        for tick in range(0, clock.end, 2):
            self.assertEqual(clock.tick(clock.seconds(tick)), tick)
        # a strike on both sides of the change, one held over it, and the same key struck again at once
        music = [notes.Note(4., 5., 48, 90), notes.Note(4.4, 4.5, 60, 70), notes.Note(4.5, 4.7, 60, 80), notes.Note(9.6, 9.9, 60, 81)]
        score = arrange.make(clock, [(0, "keyboard", "keyboard", "", music)], ((0, "Intro"), (8640, "Ending")))
        self.assertIn((7680, 9440, 48, 90), score.lines[0].rows)
        doc = mido.MidiFile(file=io.BytesIO(midi.smf(score)))
        for track in doc.tracks[1:]:
            track.insert(1, mido.MetaMessage("instrument_name", name=score.lines[0].name))
        for ppq in (960, 480):
            tempo, metre = [], []
            half = mido.MidiFile(type=1, ticks_per_beat=ppq)
            for track in doc.tracks:
                half.tracks.append(mido.MidiTrack(e.copy(time=e.time * ppq // 960) for e in track))
            tick = 0
            for e in half.tracks[0]:
                tick += e.time
                tempo += [(tick, e.tempo)] if e.type == "set_tempo" else []
                metre += [(tick, e.numerator, e.denominator)] if e.type == "time_signature" else []
            scale = 960 // ppq
            self.assertEqual(tempo, [(0, 500000), (8640 // scale, 600000)])
            self.assertEqual(metre, [(0, 1, 4), (960 // scale, 4, 4), (8640 // scale, 6, 8), (14400 // scale, 3, 4)])
            out = io.BytesIO()
            half.save(file=out)
            after, proof = midi.verify(score, out.getvalue(), markers_required=True)
            self.assertEqual((after, proof["peakClockErrorMs"]), (score, 0))
        # Logic writes the 4/4 of a new project first when a file starts with another metre.
        half.tracks[0].insert(0, mido.MetaMessage("time_signature", numerator=4, denominator=4))
        out = io.BytesIO()
        half.save(file=out)
        self.assertEqual(midi.verify(score, out.getvalue())[0], score)
        half.tracks[0] = mido.MidiTrack(e for e in half.tracks[0] if e.type != "time_signature" or e.denominator == 4)
        out = io.BytesIO()
        half.save(file=out)
        with self.assertRaisesRegex(Refuse, "meter_changed"):
            midi.verify(score, out.getvalue())

    def test_a_pickup_is_imported_behind_one_bar_that_logic_cuts_out(self):
        clock = beat.Clock.make([500000, 480000, 480000], [[1, 4], [4, 4], [4, 4]])
        score = arrange.make(clock, [(0, "keyboard", "keyboard", "", [notes.Note(.5, 1., 60, 80)])], ((0, "Intro"), (4800, "Ending")))
        self.assertTrue(midi.pickup(clock))
        self.assertFalse(midi.pickup(self.clock))
        plain, moved = [], []
        for content, out, back in ((midi.marker_import(score, channels=[0]), plain, 0), (midi.host_import(score), moved, 3840)):
            for track in mido.MidiFile(file=io.BytesIO(content)).tracks:
                tick, name = 0, track.name
                for e in track:
                    tick += e.time
                    if e.type not in ("track_name", "end_of_track"):
                        out.append((name, tick - back, str(e.copy(time=0))))
        extra = [v for v in moved if v not in plain]
        self.assertEqual([v for v in moved if v in plain], plain)
        self.assertEqual({(name, tick) for name, tick, _ in extra}, {("", -3840), (midi.LEAD, -3840), (midi.LEAD, -2)})

    def test_a_constant_metre_is_one_number_however_it_is_given(self):
        self.assertEqual(beat.Clock.make([500000] * 3, [[3, 4]] * 3), beat.Clock.make([500000] * 3, 3))
        self.assertEqual(beat.Clock.make([500000] * 2, [[6, 8]] * 2).bars, (0, 2880, 5760))
        for metre in (5, [[4, 4]], [[4, 3]] * 2, [[0, 4]] * 2):
            with self.assertRaisesRegex(Refuse, "invalid_meter"):
                beat.Clock.make([500000] * 2, metre)

    def test_track_render_may_end_within_the_bounce_tolerance(self):
        from Scripts.score_rebuild.qualification import shared_frames
        clock = beat.Clock.make([834386] * 69)  # 67e74358: 69 tempi, Logic bounce 30 frames short of 226.4 s
        self.assertEqual(shared_frames(226.4, 44100, 9984210, clock), 9984210)
        self.assertEqual(shared_frames(226.4, 44100, 9990000, clock), 9984240)
        with self.assertRaises(Refuse):
            shared_frames(226.4, 44100, 9984240 - 139, clock)

    def test_edit_study_keys_are_ones_the_bank_voices(self):
        from dataclasses import replace
        from Scripts.score_rebuild import dynamics, probe
        from Scripts.score_rebuild.voices import RATE, hz
        rows = tuple((i * 480, i * 480 + 240, k, 90) for i, k in enumerate([38] * 5 + [50] * 3 + [54] * 2))
        line = arrange.Line(0, "guitar", "guitar", "Guitar", "", "", 0, rows, ())
        bank = dynamics.editing_bank(line)
        self.assertIsNone(probe.choose(line, probe.voiced(bank)))
        # A zone recorded without its fundamental (only the octave partial) cannot pass the study's pitch rule.
        hollow = []
        for z in bank:
            if z.low <= 38 <= z.high:
                t = np.arange(len(z.wave)) / RATE
                tone = .2 * np.sin(2 * np.pi * 2 * hz(z.root) * t)
                z = replace(z, wave=np.column_stack([tone, tone]).astype("f"))
            hollow.append(z)
        ok = probe.voiced(hollow)
        self.assertFalse(ok(38))
        pick = probe.choose(line, ok)
        self.assertEqual(pick[0], 50)
        self.assertTrue(all(ok(k) for k in (pick[0], pick[0] + 12, pick[1], pick[0] + 4)))
        score = replace(self.score, lines=(line,))
        _, plan = probe.design(score, picks={"Guitar": pick})
        self.assertEqual(plan[0]["pitches"], [50, 62, pick[1], 54])
        self.assertEqual(probe.design(score)[1][0]["pitches"][0], 38)
        # The host run rebuilds the study from edit.json: it must be the study prepare published.
        record = dict(lifted=None, picks={"Guitar": list(pick)})
        self.assertEqual(midi.smf(probe.study(score, record)[0]), midi.smf(probe.design(score, None, {"Guitar": pick})[0]))

    def test_as_is_notes_reuse_the_banks_they_were_fitted_on(self):
        import os
        from unittest import mock
        from Scripts.score_rebuild import runner
        lines = self.score.lines
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, LPM_MIDI_ASIS="1", LPM_MIDI_BANKS=d):
            with self.assertRaises(Refuse):
                runner.source_banks(lines)
            for line in lines:
                # A kit keeps the zones of its final source, a pitched part those of the draft.
                bank, mapping = (runner.source_program(Path(d), line) if line.role in runner.UNPITCHED
                                 else runner.program_files(Path(d) / "Draft", line))
                bank.mkdir(parents=True); mapping.parent.mkdir(parents=True, exist_ok=True); mapping.write_text("{}")
            self.assertEqual(runner.source_banks(lines), {
                line.name: runner.program_files(Path(d) / ("" if line.role in runner.UNPITCHED else "Draft"), line) for line in lines})
            os.environ["LPM_MIDI_ASIS"] = "0"
            self.assertIsNone(runner.source_banks(lines))

    def test_fader_labels_above_and_below_unity_are_read_with_their_sign(self):
        from Scripts.score_rebuild import exchange
        self.assertTrue(exchange.level_agrees((175.0, "+0.4 dB")))
        self.assertTrue(exchange.level_agrees((171.0, "-0.4 dB")))
        self.assertFalse(exchange.level_agrees((175.0, "-0.4 dB")))
        self.assertFalse(exchange.level_agrees((175.0, "0.4")))
        self.assertIsNone(exchange.level_label("+0.4"))

    def test_note_writes_to_the_running_session_journal(self):
        import json
        from types import SimpleNamespace
        from Scripts.score_rebuild import logic
        with tempfile.TemporaryDirectory() as d:
            s = SimpleNamespace(root=Path(d)); s.log = lambda e, p: logic.Session.log(s, e, p)
            s.log("initial", {}); logic.note("inspector deviation", "Bass Line", (175.0, "+0.4 dB"))
            rows = [json.loads(x) for x in (Path(d) / "session.jsonl").read_text().splitlines()]
            self.assertEqual(rows[-1]["event"], "note"); self.assertEqual(rows[-1]["payload"][0], "inspector deviation")
        logic._JOURNAL.clear()

    def test_load_patch_accepts_a_non_ascii_workspace(self):
        from Scripts.score_rebuild import instruments
        from Scripts.score_rebuild.dynamics import Zone
        zone = Zone(60, 0, 127, 0, 127, 0, None, np.full((512, 2), .15, "f"))
        directory = "/Users/isaac/작업/Draft/Import/Keys"
        patch = instruments.encode("Keys", [zone], directory=directory)
        self.assertEqual(patch.count(directory.encode()), 1)

    def test_load_patch_changes_only_sample_directory(self):
        from Scripts.score_rebuild import instruments
        from Scripts.score_rebuild.dynamics import Zone
        zone = Zone(60, 0, 127, 0, 127, 0, None, np.full((512, 2), .15, "f"))
        portable = instruments.encode("Keys", [zone])
        with tempfile.TemporaryDirectory() as d:
            directory = str(Path(d).resolve())
            local = instruments.encode("Keys", [zone], directory=directory)
            self.assertEqual(local.count(directory.encode()), 1)
            self.assertEqual(local.replace(directory.encode().ljust(256, b"\0"),
                                           b".".ljust(256, b"\0")), portable)

    @unittest.skipUnless(sys.platform == "darwin", "macOS host adapter")
    def test_edited_after_save_only_matches_own_cleanup_draft(self):
        from unittest.mock import Mock
        from Scripts.score_rebuild import logic

        with tempfile.TemporaryDirectory() as d:
            session = Mock(root=Path(d).resolve(), created=True)
            session.package = session.root / "Release.logicx"
            draft = session.root / "Unfinished Arrangement.logicx"
            self.assertFalse(logic.cleanup_package(session, draft))
            draft.mkdir()
            self.assertTrue(logic.cleanup_package(session, draft))
            self.assertFalse(logic.cleanup_package(session, session.package))
            session.package.mkdir()
            self.assertFalse(logic.cleanup_package(session, draft))

    def test_plain_tracks_require_exact_order_without_groups(self):
        from dataclasses import replace
        from Scripts.score_rebuild import locales, schedule

        lines = tuple(replace(line, stack="") for line in self.score.lines)
        score = replace(self.score, lines=lines)
        receipt = dict(headers=[[line.name, False] for line in lines], groups={})
        self.assertEqual(locales.sections(score), {})
        self.assertEqual(schedule.routing(score, receipt), receipt)
        with self.assertRaisesRegex(Refuse, "unverified_track_order"):
            schedule.routing(score, dict(receipt, headers=receipt["headers"][::-1]))
        with self.assertRaisesRegex(Refuse, "unverified_stack_membership"):
            schedule.routing(score, dict(receipt, groups={"Bus": ["Keys"]}))

    def test_focus_returns_to_music_before_removing_unused_tracks(self):
        from unittest.mock import Mock, call, patch
        from Scripts.score_rebuild import locales

        session = Mock(titles={"Keys": "Piano"})
        session.mapping.return_value = session.titles
        session.rows.side_effect = [([1, 2], []), ([1], [])]
        with patch.dict("sys.modules", {"Scripts.score_rebuild.logic": Mock()}), \
                patch.object(locales, "draft"):
            locales.remove_empty(session)
        session.assert_has_calls([call.focus("Keys"), call.menu("트랙", "사용하지 않는 트랙 삭제")])

    def test_marker_conversion_uses_region_marquee_command_before_deletion(self):
        from unittest.mock import Mock, patch
        from Scripts.score_rebuild import locales

        session = Mock(score=self.score, locale="ko-KR")
        with patch.dict("sys.modules", {"Scripts.score_rebuild.logic": Mock()}), \
                patch.object(locales, "draft"), patch.object(locales, "select") as select, \
                patch.object(locales, "positions", return_value=[]), patch.object(locales.time, "sleep"):
            with self.assertRaisesRegex(Refuse, "incomplete_marker_conversion"):
                locales.markers(session)
        session.focus.assert_called_once_with("Intro")
        select.assert_called_once_with(session, ["Intro", "Ending"])
        session.menu.assert_called_once_with("탐색", "기타", "리전 선택 범위에 대한 마커 생성")

    def test_marker_menu_falls_back_to_the_earlier_label(self):
        from Scripts.score_rebuild import locales
        calls = []

        class S:
            def menu(self, *path):
                calls.append(path)
                if path[-1] == "리전 선택 범위에 대한 마커 생성":
                    raise RuntimeError("리전 선택 범위에 대한 마커 생성 observed 0")

        locales.menu_any(S(), ("탐색", "기타"), locales.MARKERS_FROM_SELECTION)
        self.assertEqual(calls[-1], ("탐색", "기타", "리전/마키의 선택 범위에 대한 마커 생성"))

    def test_marker_menu_refuses_when_no_label_exists(self):
        from Scripts.score_rebuild import locales

        class S:
            def menu(self, *path):
                raise RuntimeError(path[-1] + " observed 0")

        with self.assertRaisesRegex(RuntimeError, "observed 0"):
            locales.menu_any(S(), ("탐색", "기타"), locales.MARKERS_FROM_SELECTION)

    @unittest.skipUnless(sys.platform == "darwin", "macOS host adapter")
    def test_render_range_advances_the_end_bar_only_with_exact_readback(self):
        from unittest.mock import Mock
        from Scripts.score_rebuild import logic

        for start, end, observed, ok in [(1, 5, 5, True), (1, 4, 5, True), (1, 4, 4, False),
                                         (1, 4, 6, False), (2, 4, 5, False), (1, 6, 5, False)]:
            session = Mock()
            session.find.return_value = ["start", "end"]
            session.v.side_effect = [f"{start} 1 1 1", f"{end} 1 1 1", "1 1 1 1", f"{observed} 1 1 1"]
            if ok:
                result = logic.Session.render_bounds(session, "dialog", 5)
                self.assertEqual(result, [["1"] * 4, ["5", "1", "1", "1"]])
            else:
                with self.assertRaises(RuntimeError):
                    logic.Session.render_bounds(session, "dialog", 5)
            if start == 1 and end == 4:
                session.advance_end.assert_called_once_with("dialog", "end", 4)
            else:
                session.advance_end.assert_not_called()

    @unittest.skipUnless(sys.platform == "darwin", "macOS host adapter")
    def test_render_range_leaves_partial_and_ambiguous_positions_alone(self):
        from unittest.mock import Mock
        from Scripts.score_rebuild import logic

        for positions in (["1 1 1 1", "4 1 1 2"], ["1 1 1 1", "4 1 1 1", "4 1 1 1"],
                          ["4 1 1 1"], ["1 1 1 1", "3 1 1 1"]):
            session = Mock()
            session.find.return_value = list(range(len(positions)))
            session.v.side_effect = positions
            with self.assertRaisesRegex(RuntimeError, "expected 1 to 5"):
                logic.Session.render_bounds(session, "dialog", 5)
            session.advance_end.assert_not_called()

    @unittest.skipUnless(sys.platform == "darwin", "macOS host adapter")
    def test_render_end_requires_identifiable_segment_and_finite_position(self):
        from unittest.mock import Mock
        from Scripts.score_rebuild import logic

        for count, description, raw in [(3, "Segment 0", 4.), (4, "Segment 1", 4.),
                                        (4, "Segment 0", float("nan")), (4, "Segment 0", True)]:
            session = Mock()
            session.find.return_value = list(range(count))
            session.v.side_effect = [description, raw]
            with self.assertRaisesRegex(RuntimeError, "ambiguous end bar|invalid end position"):
                logic.Session.advance_end(session, "dialog", "end", 4)
            session.ax.ax.AXUIElementSetAttributeValue.assert_not_called()

    def test_import_avoids_channel_transposition_without_changing_delivery(self):
        from dataclasses import replace
        score = replace(self.score, lines=tuple(
            replace(line, channel=2) if line.role == "keyboard" else line for line in self.score.lines))
        for markers in (score.markers, ()):
            content = midi.host_import(replace(score, markers=markers))
            doc = mido.MidiFile(file=io.BytesIO(content))
            self.assertEqual([{e.channel for e in track if e.type == "note_on"}
                              for track in doc.tracks[1:3]], [{9}, {0}])
        delivered = mido.MidiFile(file=io.BytesIO(midi.smf(score)))
        self.assertEqual({e.channel for e in delivered.tracks[2] if e.type == "note_on"}, {2})

    def test_export_restores_quiet_guides_on_success_and_failure(self):
        from unittest.mock import Mock, call
        from Scripts.score_rebuild import unattended
        baseline = {"Keys": False, "Strings": True}
        for fails in (True, False):
            session = Mock()
            session.mute_state.return_value = baseline
            if fails:
                session.export.side_effect = Refuse("performance_changed")
                with self.assertRaises(Refuse):
                    unattended.complete_export(session, "saved", baseline)
            else:
                unattended.complete_export(session, "reopened", baseline)
            self.assertEqual(session.set_mutes.call_args_list,
                             [call(dict.fromkeys(baseline, False)), call(baseline)])

    def test_marker_layout_is_disposable_and_cannot_pass_as_delivery(self):
        payload = midi.marker_import(self.score)
        doc = mido.MidiFile(file=io.BytesIO(payload))
        self.assertFalse(any(e.type == "marker" for e in doc.tracks[0]))
        self.assertEqual(len(doc.tracks), 1 + len(self.score.lines) + len(self.score.markers))
        for track, (start, label) in zip(doc.tracks[1 + len(self.score.lines):], self.score.markers):
            self.assertEqual(track.name, label)
            self.assertEqual([e.type for e in track if not e.is_meta], ["control_change"] * 2)
            self.assertEqual([e.control for e in track if not e.is_meta], [11, 11])
            self.assertEqual(track[1].time, start)
        with self.assertRaises(Refuse):
            midi.verify(self.score, payload)
        normal = mido.MidiFile(file=io.BytesIO(midi.smf(self.score)))
        self.assertEqual(len(normal.tracks), 1 + len(self.score.lines))

    def test_stack_headers_and_split_bounces_are_independent(self):
        from Scripts.score_rebuild import locales, unattended, schedule
        score = arrange.make(self.clock, [
            (0, "keyboard", "keys", "", self.keys),
            (1, "drums", "kit", "", self.drums),
            (2, "synth", "synth", "Pad", self.keys),
            (2, "synth", "synth", "Lead", self.keys[:1]),
        ], ())
        groups = locales.sections(score)
        self.assertEqual(groups, {"Keys and Synths": ["Keyboard Part", "Pad Harmony", "Lead Melody"]})
        self.assertEqual(locales.header_order(score), [("Drums (Kit)", False), ("Keys and Synths", True),
                                                       ("Keys", False), ("Synth Pad", False), ("Synth Lead", False)])
        self.assertEqual(unattended.stem_passes(score), {"Synth Ensemble 3": ["Pad Harmony", "Lead Melody"]})

        headers = [list(pair) for pair in locales.header_order(score)]
        groups = locales.sections(score)
        self.assertTrue(groups)
        evidence = dict(headers=headers, groups=groups)
        self.assertEqual(schedule.routing(score, evidence), evidence)
        for change in (dict(headers=headers[::-1]), dict(groups={}),
                       dict(headers=[[name, int(stack)] for name, stack in headers])):
            with self.assertRaises(Refuse):
                schedule.routing(score, {**evidence, **change})

    def test_host_evidence_binds_midi_and_every_render(self):
        from Scripts.score_rebuild.unattended import outputs
        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            for label in ["saved.mid", "reopened.mid", "Mix.wav", "Silence.wav"]:
                (root / label).write_bytes(b"fixture")
            self.assertEqual(len(outputs(root, self.score, "edits")), 3)
            with self.assertRaises(FileNotFoundError):
                outputs(root, self.score, "arrangement")
            for line in self.score.lines:
                (root / (line.name + ".wav")).write_bytes(line.name.encode())
            before = outputs(root, self.score, "arrangement")
            self.assertEqual(len(before), 6)
            (root / "Mix.wav").write_bytes(b"replaced")
            self.assertNotEqual(before, outputs(root, self.score, "arrangement"))

    def roundtrip(self, transform=None):
        smf = mido.MidiFile(file=io.BytesIO(midi.smf(self.score)))
        smf.ticks_per_beat //= 2
        for t in smf.tracks:
            for e in t:
                e.time //= 2
        for t, lane in zip(smf.tracks[1:], self.score.lines):
            t.insert(0, mido.MetaMessage("instrument_name", name=lane.name))
        if transform:
            transform(smf)
        file = io.BytesIO()
        smf.save(file=file)
        return file.getvalue()

    def test_sounding_chords_and_gm_notes_survive_480_ppq(self):
        data = self.roundtrip()
        result, proof = midi.verify(self.score, data)
        self.assertEqual(proof["notes"], 5)
        self.assertEqual(result, self.score)
        for line in result.lines:
            self.assertLessEqual(len(line.cc), 2)
            self.assertEqual({c for _, c, _ in line.cc}, {11})
            self.assertEqual(line.channel == 9, line.role == "drums")
            self.assertIn(line.name, {"Keys", "Drums (Kit)"})
            self.assertIn(line.stack, {"Keys and Synths", "Rhythm"})
            self.assertNotEqual(line.name, line.region)
        with tempfile.TemporaryDirectory() as d:
            result = midi.deliver(self.score, data, Path(d).resolve() / "MIDI")
            self.assertEqual(len(result), 2)
            for name, digest in result.items():
                self.assertTrue(name.endswith(".mid"))
                self.assertEqual(len(digest), 64)
                part = mido.MidiFile(str(Path(d) / "MIDI" / name))
                self.assertEqual(len(part.tracks), 2)
                self.assertEqual(part.tracks[1].name + ".mid", name)
                self.assertEqual(sum(e.type == "marker" for e in part.tracks[0]), 2)

    def test_rejects_selection_signals_wrong_patch_and_extra_conductor_notes(self):
        for extra in (
            mido.Message("control_change", control=20, value=3),
            mido.Message("control_change", control=11, value=30),
            mido.Message("aftertouch", value=33),
            mido.Message("note_on", note=117, velocity=49),
            mido.Message("program_change", program=5),
            mido.Message("sysex", data=[8, 2]),
        ):
            for track in (0, 1):
                with self.subTest(extra=extra, track=track), self.assertRaises(Refuse):
                    midi.verify(self.score, self.roundtrip(lambda m: m.tracks[track].insert(0, extra)))
        with self.assertRaises(Refuse):
            midi.verify(self.score, self.roundtrip(lambda m: setattr(m.tracks[1][0], "name", "Other")))

    def test_bad_tempo_pitch_duration_and_velocity_are_not_a_round_trip(self):
        for kind, field, difference in [
            ("set_tempo", "tempo", 100), ("note_on", "velocity", 1),
            ("note_off", "time", 1), ("note_on", "note", 1)
        ]:
            def change(m):
                target = next(e for t in m.tracks for e in t if e.type == kind)
                setattr(target, field, getattr(target, field) + difference)
            with self.subTest(kind=kind, field=field), self.assertRaises(Refuse):
                midi.verify(self.score, self.roundtrip(change))

    def test_ambiguous_or_internal_labels_never_leak_from_input(self):
        lead = [(i, "synth", label, "Lead", self.keys[:1]) for i, label in
                enumerate(("Synth", "Synth", "XYZ88937", "악기", "Tape Delay"))]
        score = arrange.make(self.clock, lead, ())
        self.assertEqual(len({v.name for v in score.lines}), len(lead))
        self.assertTrue(all("Lead" in v.name and "XYZ" not in v.name for v in score.lines))

    def test_gm_and_melodic_ranges_are_enforced(self):
        for role, pitch in [("drums", 82), ("percussion", 29), ("guitar", 120), ("bass", 98)]:
            with self.subTest(role=role, pitch=pitch), self.assertRaises(Refuse):
                arrange.make(self.clock, [(0, role, "", "", [notes.Note(.1, .2, pitch, 80)])], ())

    def test_control_and_note_bounds(self):
        from dataclasses import replace
        with self.assertRaises(Refuse):
            arrange.make(self.clock, [(0, "synth", "Synth", "Lead", self.keys)], ())
        with self.assertRaisesRegex(Refuse, "more_than_16_voices"):
            arrange.make(self.clock, [(0, "keyboard", "Keys", "", [replace(self.keys[0], key=40 + i) for i in range(17)])], ())
        with self.assertRaises(Refuse):
            arrange.make(self.clock, [(0, "keyboard", "Keys", "", self.keys * 2)], ())
        with self.assertRaises(Refuse):
            arrange.make(self.clock, [(0, "drums", "", "", [])], ())

    def test_strict_stereo_peak_at_the_timestamp_inside_a_note(self):
        from Scripts.score_rebuild import qualification
        line = next(line for line in self.score.lines if line.role == "drums")
        rate = 44100
        x = np.zeros((10 * rate, 2))
        a, b, *_ = line.rows[0]
        onset = int(np.ceil(self.clock.seconds(a) * rate - 1.e-7))
        release = int(np.ceil(self.clock.seconds(b) * rate - 1.e-7))
        x[onset - 1] = x[release] = 1
        x[onset, 1] = .001
        self.assertEqual(qualification.audibility(self.clock, line, x, rate)["silent"], 2)
        x[release - 1, 1] = -.001001
        self.assertEqual(qualification.audibility(self.clock, line, x, rate)["silent"], 0)
        with self.assertRaisesRegex(Refuse, "short_track"):
            qualification.audibility(self.clock, line, x[:release - 1], rate)

    def test_polyphony_and_denominators_are_from_host_export(self):
        from Scripts.score_rebuild import qualification
        result, proof = midi.verify(self.score, self.roundtrip())
        counts, errors = qualification.vocabulary(result)
        self.assertEqual(errors, [])
        kit, keys = counts
        self.assertEqual(kit["gm"], 2)
        self.assertEqual(kit["gmRate"], 1)
        self.assertEqual(kit["kickWithHat"], 1)
        self.assertEqual(keys["largestChord"], 3)
        self.assertAlmostEqual(keys["soundingMean"], 3.)
        self.assertEqual(keys["triads"], 1)
        self.assertEqual(keys["controlsPerBar"], 2 / len(self.clock.tempi))
        self.assertIsNone(keys["gmRate"])

    def test_section_markers_order_and_collisions(self):
        clip = np.zeros((beat.INPUT_RATE * 32, 2), "float32")
        clip[beat.INPUT_RATE * 12:] = .1
        grid = beat.Clock.make([500000] * 16)
        tags = arrange.sections(grid, clip)
        self.assertEqual(tags[0][0], 0)
        self.assertGreaterEqual(len(tags), 2)
        self.assertEqual(len(tags), len({name for tick, name in tags}))
        self.assertTrue(all(b[0] - a[0] >= 2 * grid.bars[1] for a, b in zip(tags, tags[1:])))


import os  # noqa: E402
from types import SimpleNamespace as N  # noqa: E402
from unittest import mock  # noqa: E402
from Scripts.score_rebuild import runner, voices  # noqa: E402
from Scripts.score_rebuild.dynamics import Zone  # noqa: E402


class SourceProgramGain(unittest.TestCase):
    def test_one_gain_per_part_at_stem_level(self):
        t=np.arange(voices.RATE)/voices.RATE
        zones=[Zone(60,0,127,1,64,0,None,np.column_stack([.2*np.sin(900*t)]*2).astype('f')),Zone(60,0,127,65,127,0,None,np.column_stack([.7*np.sin(1300*t)]*2).astype('f'))]
        lines=[N(name=n,part=i,muted=False,compressed=False,role='bass') for i,n in enumerate(('A','B'))]
        song=N(mix=N(seconds=1.),parts=[N(clip=N(rms=.6)),N(clip=N(rms=.05))]);score=N(clock=N(starts=[0.,1.]),lines=lines)
        with mock.patch.dict(os.environ,LPM_MIDI_ASIS='1',LPM_MIDI_BANKS='/x'),mock.patch.object(runner.instruments,'load',lambda *a:(zones,None)),\
             mock.patch.object(runner.render,'play',lambda c,l,z:(z[0].wave+z[1].wave,None)):
            peak,banks,gains=runner.balance(song,score,Path('/r'))
        for i,l in enumerate(lines):
            for a,b in zip(zones,banks[l.name]):np.testing.assert_allclose(b.wave,a.wave*gains[l.name],atol=1e-6)
            self.assertAlmostEqual(voices.rms(sum(z.wave for z in banks[l.name])),song.parts[i].clip.rms,4)
        self.assertGreater(peak,1.)
    def test_an_unfitted_part_keeps_its_own_program(self):
        w=np.full((voices.RATE,2),.25,'f');z=[Zone(60,0,127,1,127,0,None,w)];l=[N(name=n,part=0,muted=False,compressed=False,role=n) for n in ('flute','bass')]
        song=N(mix=N(seconds=1.),parts=[N(clip=N(rms=.2503))]);score=N(clock=N(starts=[0.,1.]),lines=l)
        with mock.patch.dict(os.environ,LPM_MIDI_ASIS='1',LPM_MIDI_BANKS='/x',LPM_MIDI_UNFITTED='flute'),mock.patch.object(runner.instruments,'load',lambda *a:(z,None)),mock.patch.object(runner.render,'play',lambda c,l,z:(z[0].wave,None)):
            _,banks,g=runner.balance(song,score,Path('/r'))
        self.assertEqual(g['flute'],1.);self.assertIs(banks['flute'],z);self.assertNotEqual(g['bass'],1.)
    def test_gain_stops_at_sample_full_scale(self):
        w=np.zeros((voices.RATE,2),'f');w[::4000]=.9;z=[Zone(60,0,127,1,127,0,None,w)];l=N(name='A',part=0,muted=False,compressed=False,role='drums')
        song=N(mix=N(seconds=1.),parts=[N(clip=N(rms=.9))]);score=N(clock=N(starts=[0.,1.]),lines=[l])
        with mock.patch.dict(os.environ,LPM_MIDI_ASIS='1',LPM_MIDI_BANKS='/x'),mock.patch.object(runner.instruments,'load',lambda *a:(z,None)),mock.patch.object(runner.render,'play',lambda c,l,z:(z[0].wave,None)):
            _,banks,g=runner.balance(song,score,Path('/r'))
        self.assertAlmostEqual(voices.amplitude(banks['A'][0].wave),.999,5);np.testing.assert_allclose(banks['A'][0].wave,w*g['A'],atol=1e-6)


if __name__ == "__main__":
    unittest.main()
