"""The correction loop on a generated band: the stems are the exact Sampler playing the true notes, the build holds notes with known faults."""
import json, sys, tempfile, unittest
from dataclasses import asdict, replace
from pathlib import Path
import numpy as np, soundfile as sf

PIPE = Path(__file__).resolve().parent / 'song_rebuild'
sys.path[:0] = [p for p in (str(PIPE), str(PIPE.parent), str(PIPE.parents[1])) if p not in sys.path]
import improve, renders
from Scripts.score_rebuild.storage import Refuse, key, read_json
from Scripts.test_song_rebuild_edits import build
from Scripts import score_rebuild_metre_song as song

BARS = song.BARS[:2] + song.BARS[9:11] + song.BARS[17:19]      # pickup, verse, 2 chorus, 2 of 6/8

STEM = dict(bass='Bass.wav', drums='Drums.wav', keyboard='Keyboard.wav')


def damage(score):
    """In every bar and part one note of a wrong pitch; in the bass also a late note, an invented one and a lost one."""
    out = []
    for l in score.lines:
        rows = list(l.rows)
        for first, end in zip(score.clock.bars, score.clock.bars[1:]):
            here = [i for i, n in enumerate(rows) if first <= n[0] < end]
            if here:a, b, k, v = rows[here[-1]]; rows[here[-1]] = (a, b, {36: 38, 38: 36, 42: 38}[k] if l.role == 'drums' else k + 12, v)
        if l.role == 'bass':
            a, b, k, v = rows[5]; rows[5] = (a + 60, b, k, v); a, b, k, v = rows[-1]; rows[9:10] = [(a - 400, a - 100, k + 6, 100)]
        out.append(replace(l, rows=tuple(sorted(rows))))
    return replace(score, lines=tuple(out))


class Improve(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(); cls.root = Path(cls.tmp.name).resolve(); cls.build = cls.root / 'build'; cls.truth = build(cls.build, BARS)
        cls.song = cls.root / 'song'; (cls.song / 'stems').mkdir(parents=True); mix = 0
        for l in cls.truth.lines:
            x, _ = renders.part(cls.build, cls.truth, l); mix = mix + x; sf.write(str(cls.song / 'stems' / STEM[l.role]), x, 44100, subtype='PCM_24')
        sf.write(str(cls.song / 'Mix.wav'), mix, 44100, subtype='FLOAT')
        wrong = damage(cls.truth); f = cls.build / 'Score/performance.json'
        f.write_text(json.dumps(dict(score=asdict(wrong), measurements=dict(performance=key(asdict(wrong)), instruments=[dict(selection=dict(method='refine'))])))); cls.wrong = wrong
        cls.before = {p: p.read_bytes() for p in cls.build.rglob('*') if p.is_file()}

    @classmethod
    def tearDownClass(cls):cls.tmp.cleanup()

    def test_wrong_notes_are_put_right_and_a_stop_in_the_middle_changes_nothing(self):
        whole = improve.run(self.build, self.song, self.root / 'whole', say=lambda s: None); bass = next(l for l in self.truth.lines if l.role == 'bass').rows
        self.assertEqual((whole['status'], whole['publish']), ('improved', False), whole['bars'])
        for l in self.truth.lines:
            c = whole['corrections'][l.role]; now = set(next(x for x in self.wrong.lines if x.role == l.role).rows) - set(map(tuple, c['removed'])) | set(map(tuple, c['added']))
            near = [n for n in l.rows if any(n[2] == m[2] and abs(n[0] - m[0]) <= 24 for m in now)]
            self.assertGreaterEqual(len(near), .85 * len(l.rows), l.role); self.assertLessEqual(abs(len(now) - len(l.rows)), 2, l.role)
        for n in range(200):
            r = improve.run(self.build, self.song, self.root / 'parts', visits=7, say=lambda s: None)
            self.assertFalse(r['publish'])
            if r['stopped'] == 'every bar tried':break
        self.assertGreater(n, 1); self.assertEqual({k: r[k] for k in ('status', 'visits', 'D', 'corrections')}, {k: whole[k] for k in ('status', 'visits', 'D', 'corrections')})
        journal = lambda d: [p.read_text() for p in sorted((self.root / d / 'Visits').glob('*/*.json'))]
        self.assertEqual(journal('parts'), journal('whole')); self.assertEqual({p: p.read_bytes() for p in self.before}, self.before)

    def test_one_bar_that_no_note_explains_blocks_the_whole_song(self):
        import shutil
        song = self.root / 'burst'; shutil.copytree(self.song, song); p = song / 'stems/Bass.wav'; x, _ = sf.read(str(p), always_2d=True)
        a, b = (int(self.truth.clock.starts[i] * 44100) for i in (3, 4)); x[a:b] += .2 * np.random.default_rng(1).standard_normal((b - a, 2)); sf.write(str(p), x, 44100, subtype='PCM_24')
        m, _ = sf.read(str(song / 'Mix.wav'), always_2d=True); m[a:b] += .2 * np.random.default_rng(1).standard_normal((b - a, 2)); sf.write(str(song / 'Mix.wav'), m, 44100, subtype='FLOAT')
        r = improve.run(self.build, song, self.root / 'unmet', say=lambda s: None); self.assertEqual((r['status'], r['publish']), ('fidelity_unmet', False))
        self.assertEqual([(b['part'], b['bar']) for b in r['bars'] if b['blocks']], [('bass', 4)]); self.assertGreater(r['bars'][0]['candidates'], 24)
        self.assertEqual(read_json(self.root / 'unmet/latest.json')['status'], 'fidelity_unmet'); self.assertFalse((self.root / 'unmet/current.json').exists())

    def test_the_corrected_version_is_built_and_logic_is_compared_with_the_forecast(self):
        from Scripts.score_rebuild import midi, runner, unattended
        r = improve.run(self.build, self.song, self.root / 'logic-of', say=lambda s: None); new = improve.corrected(self.build, Path(r['midi']).parent, self.root / 'logic-build')
        self.assertEqual(improve.corrected(self.build, Path(r['midi']).parent, self.root / 'logic-build'), new); fixed = unattended.read_score(new); self.assertEqual(read_json(new / 'settings.json'), runner.revision())
        self.assertEqual((new / 'Arrangement.mid').read_bytes(), midi.smf(fixed)); self.assertEqual({p: p.read_bytes() for p in self.before}, self.before); folders = []
        for name, b, s in (('before', self.build, self.wrong), ('after', new, fixed)):
            folders.append(self.root / 'bounces' / name); folders[-1].mkdir(parents=True)
            for l in s.lines:sf.write(str(folders[-1] / (l.name + '.wav')), renders.part(b, s, l)[0], 44100, subtype='PCM_24')
        f = improve.follow(self.build, self.song, new, *folders); self.assertGreater(f['offline']['gain'], .3); self.assertAlmostEqual(f['logic']['gain'], f['offline']['gain'], places=3)
        self.assertTrue(all(e['rms'] < -130 for p in f['parts'].values() for e in p['logicAgainstSampler'])); self.assertEqual(f['failedBars']['logic1'], 0); bass = folders[1] / (self.truth.lines[0].name + '.wav'); x, _ = sf.read(str(bass), always_2d=True)
        x[30000:] = np.roll(x[30000:], 3000, axis=0); sf.write(str(bass), x, 44100, subtype='PCM_24'); g = improve.follow(self.build, self.song, new, *folders)
        self.assertLess(g['logic']['gain'], f['logic']['gain']); self.assertGreater(g['parts']['bass']['logicAgainstSampler'][1]['rms'], -80); self.assertEqual(g['parts']['drums'], f['parts']['drums'])

    def test_two_stem_only_runs_never_publish_even_with_legacy_pass(self):
        reports = []
        for i in range(2):
            run = self.root / 'logic/Host/arrangement' / str(i)
            run.mkdir(parents=True)
            for line in self.truth.lines:
                sf.write(run / (line.name + '.wav'), renders.part(self.build, self.truth, line)[0], 44100, subtype='PCM_24')
            path = self.root / f'r{i}.json'
            path.write_text(json.dumps(dict(PASS=True, folder=str(self.root / 'logic'), result=dict(run=str(i)))))
            reports.append(path)
        out = self.root / 'legacy'
        with self.assertRaises(Refuse):
            improve.accept(self.build, self.song, out, reports)
        self.assertFalse((out / 'current.json').exists())


class Publication(unittest.TestCase):
    """Two synthetic runs through the actual release ScoreSong executable."""

    def setUp(self):
        from Scripts.score_rebuild.beat import Clock
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.song = self.root / 'song'
        (self.song / 'stems').mkdir(parents=True)
        self.build = self.root / 'build'
        (self.build / 'Score').mkdir(parents=True)
        self.out = self.root / 'out'
        self.runs = [self.build / 'Host/arrangement' / str(i) for i in range(2)]
        for run in self.runs: run.mkdir(parents=True)
        clock = Clock.make([250000], 4)
        from Scripts.score_rebuild.notes import Note
        score = improve.arrange.make(clock, [(0, 'bass', 'bass', '', [Note(.1, .4, 48, 90)])], ((0, 'Start'),))
        self.name = score.lines[0].name + '.wav'
        record = dict(score=asdict(score), measurements=dict(performance=key(asdict(score))))
        (self.build / 'Score/performance.json').write_text(json.dumps(record))
        t = np.arange(48000) % 24000 - 4800
        phase = 2 * np.pi * 440 * t / 48000
        x = .15 * np.clip(np.minimum(t, 14400 - t) / 240, 0, 1) * (np.sin(phase) + .4 * np.sin(3 * phase))
        self.x = np.column_stack([x, x / 2])
        for path in (self.song / 'Mix.wav', self.song / 'stems/Bass.wav'):
            sf.write(path, self.x, 48000, subtype='FLOAT')
        self.reports = [self.root / f'{i}.json' for i in range(2)]

    def prepare(self, mix, part, improved=True):
        source = improve.inventory.collect(self.song / 'Mix.wav', self.song / 'stems')
        for run, path in zip(self.runs, self.reports):
            for name, samples in [('Mix.wav', mix), (self.name, part)]:
                if samples is None: (run / name).unlink(missing_ok=True)
                else: sf.write(run / name, samples, 48000, subtype='FLOAT')
            result = dict(run=run.name, AC=dict(passes=True), D=dict(passes=improved),
                          evidence=improve.common.evidence(self.build, source, run, {}))
            (run / 'score.json').write_text(json.dumps(result))
            path.write_text(json.dumps(dict(improved=improved, publish=False, folder=str(self.build),
                                            song=str(self.song), plan={}, result=result)))

    def accept(self):
        return improve.accept(self.build, self.song, self.out, self.reports)

    def test_gain_fit_cannot_publish_and_identity_needs_no_relative_win(self):
        self.prepare(self.x, self.x, improved=False)
        self.assertEqual(self.accept(), str(self.runs[1]))
        current = self.out / 'current.json'
        accepted = current.read_bytes()
        scores = json.loads(accepted)['scores']
        self.assertEqual(len(scores), 2)
        self.assertTrue(all(r['pass'] and len(r['comparisons']) == 2 for r in scores))
        for mix, part in [(self.x * .7, self.x), (self.x, self.x * .7), (self.x, self.x * 0)]:
            self.prepare(mix, part)
            with self.assertRaisesRegex(Refuse, 'fidelity_unmet'): self.accept()
            self.assertTrue(all(not r['pass'] for r in read_json(self.out / 'scores.json')))
            self.assertEqual(current.read_bytes(), accepted)

    def test_both_matrices_must_be_complete_and_bound(self):
        for bad in (None, self.x[:-1], np.pad(self.x, ((0, 1), (0, 0)))):
            for mix, part in [(bad, self.x), (self.x, bad)]:
                self.prepare(mix, part)
                with self.assertRaisesRegex(Refuse, 'incomplete_output'): self.accept()
        self.prepare(self.x, self.x)
        with self.assertRaisesRegex(Refuse, 'two_runs_needed'):
            improve.accept(self.build, self.song, self.out, self.reports[:1] * 2)
        (self.runs[0] / self.name).unlink()
        with self.assertRaisesRegex(Refuse, 'incomplete_output'): self.accept()
        self.prepare(self.x, self.x)
        sf.write(self.runs[1] / self.name, self.x * .8, 48000, subtype='FLOAT')
        with self.assertRaisesRegex(Refuse, 'input_changed'): self.accept()
        report = read_json(self.reports[1])
        result = report['result']
        result['evidence']['files'][self.name] = improve.digest(self.runs[1] / self.name)
        self.reports[1].write_text(json.dumps(report))
        (self.runs[1] / 'score.json').write_text(json.dumps(result))
        with self.assertRaisesRegex(Refuse, 'runs_differ'): self.accept()
        sf.write(self.song / 'stems/Keys.wav', self.x * .001, 48000, subtype='FLOAT')
        with self.assertRaisesRegex(Refuse, 'incomplete_part'): self.accept()
        self.assertFalse((self.out / 'current.json').exists())


if __name__ == '__main__':unittest.main()
