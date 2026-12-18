"""A7 conformance: identity on passing lines, minimal edits on failing ones."""
from collections import Counter
import unittest

from .score_rebuild import conform
from .score_rebuild.arrange import Clock, Line, Score


def _score(role, rows):
    bars = 1 + max(b for _, b, _, _ in rows) // 3840
    line = Line(0, role, role, role.title(), role.title(), "", 0, tuple(sorted(rows)), ())
    return Score(Clock.make([500000] * (bars + 1)), (line,), ()), line


class ConformTests(unittest.TestCase):
    def test_passing_line_is_returned_unchanged(self):
        gaps = [480, 480, 240, 720] * 16
        starts = [sum(gaps[:i]) for i in range(64)]
        rows = [(a, a + 200, 40 + (i % 5), 70 + (i % 9)) for i, a in enumerate(starts)]
        score, line = _score("bass", rows)
        self.assertEqual(conform.check(score, line)[2], [])
        new, report = conform.conform(score)
        self.assertIs(new, score)
        self.assertEqual(report[0]["edits"], {})

    def test_cap_keeps_the_loudest_and_deletes_only_inside_a_wide_chord(self):
        count = Counter()
        rows = [(0, 960, 60, 50), (0, 960, 64, 90), (0, 960, 67, 70), (480, 960, 72, 100)]
        out = conform.cap(rows, 2, count)
        self.assertEqual(sorted(out), [(0, 480, 67, 70), (0, 960, 64, 90), (480, 960, 72, 100)])
        self.assertEqual(count, Counter(deleted=1, shortened=1))

    def test_dense_brass_is_brought_into_the_lead_band(self):
        rows = [(i * 240, i * 240 + 1900, 50 + (i * 7) % 24, 40 + (i * 13) % 60) for i in range(128)]
        score, line = _score("brass", rows)
        self.assertTrue(any(f.startswith("max_poly") for f in conform.check(score, line)[2]))
        new, report = conform.conform(score)
        self.assertEqual(report[0]["after"], [])
        self.assertEqual(conform.check(new, new.lines[0])[2], [])
        self.assertGreater(report[0]["edits"].get("shortened", 0), 0)

    def test_a3_lift_raises_only_sub_floor_notes_just_past_the_floor(self):
        import numpy as np
        from .score_rebuild import runner
        from .score_rebuild.dynamics import Zone

        zone = Zone(60, 0, 127, 0, 127, 0, None, np.full((9000, 2), .0016, "f"))
        rows = [(0, 960, 60, 20), (960, 1920, 60, 127)]
        score, line = _score("strings", rows)
        new, record = runner.lift(score.clock, line, [zone])
        self.assertEqual(record["count"], 1)
        self.assertEqual(new.rows[1], rows[1])
        self.assertGreater(new.rows[0][3], 20)
        _, response = runner.render.play(score.clock, new, [zone])
        self.assertTrue(all(p > runner.A3_FLOOR for _, p in response))
        self.assertGreater(record["dB"][0], 0)

    def test_edit_study_soft_note_is_lifted_past_the_floor_and_replayed_by_design(self):
        import numpy as np
        from .score_rebuild import probe, runner
        from .score_rebuild.dynamics import Zone

        zone = Zone(60, 0, 127, 0, 127, 0, None, np.full((30000, 2), .003, "f"))
        score, _ = _score("strings", [(0, 960, 60, 88)])
        study, plan = probe.design(score)
        soft = [i for i, r in enumerate(study.lines[0].rows) if r[3] == 42]
        new, record = runner.lift(study.clock, study.lines[0], [zone])
        self.assertEqual([i for i, _ in record["rows"]], soft)
        lifted = {study.lines[0].name: record}
        again, _ = probe.design(score, lifted)
        self.assertEqual(again.lines[0].rows, new.rows)
        loud = max(r[3] for r in new.rows)
        self.assertTrue(all(new.rows[i][3] < loud for i in soft))  # soft stays softer than loud
        pcm, _ = runner.render.play(study.clock, new, [zone])
        recs = probe.measure(np.vstack([pcm, np.zeros((8 * 44100, 2), "f")]), runner.voices.RATE, plan)
        self.assertNotIn("soft_silent", recs[0]["failures"])

    def test_octave_fold_needs_stem_evidence(self):
        import numpy as np
        from collections import Counter

        rows = [(0, 960, 100, 80), (960, 1920, 100, 80)]  # far above the strings range
        score, line = _score("strings", rows)
        t = np.arange(22050 * 2) / 22050
        f = 440 * 2 ** ((88 - 69) / 12)
        low = np.sin(2 * np.pi * f * t)
        count = Counter()
        self.assertEqual([r[2] for r in conform.fold(score, rows, "strings", low, count)], [88, 88])
        self.assertEqual(count["octave_folded"], 2)
        high = np.sin(2 * np.pi * 2 * f * t)  # energy only at the written pitch: no fold
        count = Counter()
        self.assertEqual([r[2] for r in conform.fold(score, rows, "strings", high, count)], [100, 100])
        self.assertEqual(count["octave_folded"], 0)


if __name__ == "__main__":
    unittest.main()
