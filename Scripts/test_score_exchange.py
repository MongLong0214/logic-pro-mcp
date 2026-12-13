"""Round-trip tests for the complete score, including optional marker strips."""
from io import BytesIO
from unittest import TestCase

import mido

from .score_project.exchange import Observation, verify_exchange
from .score_project.package import Incomplete


SECTIONS = ((0, "Entry"), (3840, "Return"))


def score(*, helpers=True, ppq=960, fault=""):
    song = mido.MidiFile(type=1, ticks_per_beat=ppq)
    clock = song.add_track()
    clock.extend([
        mido.MetaMessage("set_tempo", tempo=800000),
        mido.MetaMessage("time_signature", numerator=4, denominator=4),
        mido.MetaMessage("marker", text="Entry"),
        mido.MetaMessage("time_signature", numerator=5 if fault == "meter" else 3,
                         denominator=4, time=4*ppq),
        mido.MetaMessage("marker", text="Return", time=2 if fault == "marker" else 0),
        mido.MetaMessage("end_of_track", time=3*ppq),
    ])
    for channel in (1, 2):
        lane = song.add_track("Keys")
        lane.extend([
            mido.Message("control_change", control=7, channel=channel,
                         value=79 if fault == "controller" and channel == 2 else 80),
            mido.Message("note_on", note=60+channel, velocity=110, channel=channel, time=ppq),
            mido.Message("note_off", note=60+channel, velocity=10, channel=channel, time=ppq),
            mido.MetaMessage("end_of_track", time=5*ppq),
        ])
    if fault == "duplicate":
        song.tracks.append(song.tracks[-1].copy())
    if helpers:
        lane = song.add_track("Return" if fault != "name" else "Keys")
        lane.append(mido.Message("control_change", control=11, value=100, time=4*ppq))
        if fault == "sounding":
            lane.append(mido.Message("note_on", note=81, velocity=31))
        lane.append(mido.Message("control_change", control=11, value=100, time=3*ppq-1))
        lane.append(mido.MetaMessage("end_of_track", time=1))
    data = BytesIO()
    song.save(file=data)
    return data.getvalue()


def observation(helpers=True, *, sections=SECTIONS, fault="", ppq=960):
    markers = tuple((t*ppq//960, label) for t, label in sections)
    return Observation(score(helpers=helpers, fault=fault, ppq=ppq), markers,
                       (3,) if helpers else ())


class Exchange(TestCase):
    def check(self, first, clean, opened, *, expected=None, slots=(3,)):
        return verify_exchange(score(helpers=False), expected or score(), slots,
                               before_cleanup=first, after_cleanup=clean, reopened=opened)

    def test_every_stage_has_two_independent_parts_and_the_same_conductor(self):
        for keep in (False, True):
            result = self.check(observation(), observation(keep), observation(keep, ppq=480))
            self.assertEqual(result["retained_helpers"], (3,) if keep else ())
            self.assertEqual(result["markers"], SECTIONS)
            self.assertEqual(result["parts"], 2)
        take = observation(False)
        self.assertEqual(self.check(take, take, take, expected=take.midi, slots=())["parts"], 2)

    def test_missing_or_changed_markers_or_music_fails_at_each_stage(self):
        for stage in range(3):
            for fault in ("duplicate", "meter", "controller", "marker", "sounding", "name"):
                frames = [observation() for _ in range(3)]
                frames[stage] = observation(fault=fault)
                with self.subTest(stage=stage, fault=fault), self.assertRaises(Incomplete):
                    self.check(*frames)
            for sections in (SECTIONS[:1], SECTIONS[::-1], ((False, "Entry"), SECTIONS[-1])):
                frames = [observation() for _ in range(3)]
                frames[stage] = Observation(score(), sections, (3,))
                with self.subTest(stage=stage, markers=sections), self.assertRaises(Incomplete):
                    self.check(*frames)

    def test_isolation_declarations_cannot_hide_music_or_change_after_cleanup(self):
        take = observation()
        bare = observation(False)
        for slots in ((1,), (2,), (3, 3), (True,), (5,), (-1,)):
            with self.subTest(slots=slots), self.assertRaises(Incomplete):
                self.check(take, take, take, slots=slots)
        for frames in ((take, bare, take), (take, take, bare),
                       (Observation(take.midi, SECTIONS, ()), take, take),
                       (take, bare, Observation(b"short", SECTIONS, ()))):
            with self.assertRaises(Incomplete):
                self.check(*frames)

    def test_helper_must_be_silent_even_when_the_plan_and_all_exports_agree(self):
        for fault in ("sounding", "name"):
            take = observation(fault=fault)
            with self.subTest(fault=fault), self.assertRaises(Incomplete):
                self.check(take, take, take, expected=take.midi)
