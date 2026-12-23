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
        self.assertEqual((whole['status'], whole['publish']), ('matched', False), whole['bars'])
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

    def test_only_two_equal_passing_runs_replace_the_accepted_version(self):
        out = self.root / 'accept'; reports = []
        for i in range(2):
            run = self.root / 'logic/Host/arrangement' / str(i); run.mkdir(parents=True)
            for l in self.truth.lines:sf.write(str(run / (l.name + '.wav')), renders.part(self.build, self.truth, l)[0], 44100, subtype='PCM_24')
            f = self.root / f'r{i}.json'; f.write_text(json.dumps(dict(PASS=True, folder=str(self.root / 'logic'), result=dict(run=str(i))))); reports.append(f)
        go = lambda *r: improve.accept(self.build, self.song, out, r)
        self.assertEqual(go(*reports), str(run)); now = (out / 'current.json').read_bytes(); bass = run / (self.truth.lines[0].name + '.wav')
        with self.assertRaisesRegex(Refuse, 'two_runs_needed'):go(reports[0], reports[0])
        x, _ = sf.read(str(bass), always_2d=True); good = bass.read_bytes(); other = bass.parents[1] / '0' / bass.name; a, b = (int(self.truth.clock.starts[i] * 44100) for i in (3, 4)); x[a:b] = 0
        sf.write(str(bass), x, 44100, subtype='PCM_24')
        with self.assertRaisesRegex(Refuse, 'runs_differ'):go(*reports)
        other.write_bytes(bass.read_bytes())
        with self.assertRaisesRegex(Refuse, 'failed_bar'):go(*reports)
        for p in (bass, other):p.write_bytes(good)
        reports[1].write_text(json.dumps(dict(PASS=False, folder=str(self.root / 'logic'), result=dict(run='1'))))
        with self.assertRaisesRegex(Refuse, 'fidelity_unmet'):go(*reports)
        self.assertEqual((out / 'current.json').read_bytes(), now)


if __name__ == '__main__':unittest.main()
