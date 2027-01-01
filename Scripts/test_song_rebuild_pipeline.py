"""Offline tests for the song rebuild pipeline (Scripts/song_rebuild). No Logic: the live stages (live_fx.py,
the logic-run lease in front.py/live_op.py) are only compiled and their offline refusals exercised.
Fixtures are the small synthetic files in Scripts/song_rebuild/fixtures/golden."""
import importlib, json, os, py_compile, runpy, shutil, subprocess, sys, tempfile, unittest
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

ROOT = Path(__file__).resolve().parents[1]
PIPE = ROOT / 'Scripts/song_rebuild'
GOLD = PIPE / 'fixtures/golden'
for p in (ROOT / 'Scripts', PIPE, ROOT):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))
PATH = os.pathsep.join(map(str, (ROOT, PIPE, ROOT / 'Scripts')))

import common  # noqa: E402
import dv11  # noqa: E402
from stock_trials import read  # noqa: E402


def env(**extra):
    e = dict(os.environ, PYTHONPATH=PATH, OPENBLAS_NUM_THREADS='1'); e.update(extra)
    return e


def tmpdir(case):
    t = tempfile.TemporaryDirectory(); case.addCleanup(t.cleanup)
    return Path(t.name).resolve()  # score_rebuild refuses paths that resolve elsewhere (macOS /var -> /private/var)


def script(name, *argv, cwd=PIPE, **extra):
    return subprocess.run([sys.executable, '-B', str(PIPE / name), *map(str, argv)], cwd=cwd, env=env(**extra),
                          capture_output=True, text=True)


def write_build(folder, sj, method='refine'):
    """The score record of a build and how its notes were made ('refine' = by the front end, 'as_is' = supplied, e.g. fitted)."""
    (folder / 'Score').mkdir(parents=True, exist_ok=True)
    (folder / 'Score/performance.json').write_text(json.dumps(dict(score=sj, measurements=dict(
        instruments=[dict(name=l['name'], selection=dict(method=method)) for l in sj['lines']]))))


class Song:
    """A song folder + fake build from the golden fixture: Mix.wav, stems/<Role>.wav, a native render folder."""

    def __init__(self, tmp):
        self.tmp = Path(tmp)
        self.sj = read(GOLD / 'score.json')
        self.nb = len(self.sj['clock']['tempi'])
        self.song = self.tmp / 'song'; (self.song / 'stems').mkdir(parents=True)
        self.folder = self.tmp / 'build'; self.render = self.folder / 'Host/arrangement/native'
        self.render.mkdir(parents=True)
        x, sr = sf.read(GOLD / 'mix.flac'); sf.write(self.song / 'Mix.wav', x, sr)
        self.parts = {}
        for line in self.sj['lines']:
            r, name = line['role'], line['name']
            stem, _ = sf.read(GOLD / f'stem-{r}.flac'); sf.write(self.song / 'stems' / f'{name}.wav', stem, sr)
            y, _ = sf.read(GOLD / f'native-{r}.flac'); sf.write(self.render / f'{name}.wav', y, sr)
            self.parts[r] = dict(name=name, line=line, stem=self.song / 'stems' / f'{name}.wav',
                                 stemRms=float(np.sqrt(np.mean(stem ** 2))))
        edits = [dict(name=v['name'], failures=[]) for v in self.parts.values()]
        (self.folder / 'audit.json').write_text(json.dumps(dict(failures=[], edits=edits, host=dict(arrangement='Host/arrangement/native'))))
        (self.folder / 'Score').mkdir(); write_build(self.folder, self.sj)

    def load(self, folder, song_dir, source=None):
        return None, None, self.sj, self.nb, self.parts


def run_stage(name, argv, fake):
    with mock.patch.object(common, 'load', fake.load), mock.patch.object(sys, 'argv', [name, *map(str, argv)]):
        runpy.run_path(str(PIPE / name), run_name='__main__')


class Golden(unittest.TestCase):
    def test_rescoring_the_archived_fixture_reproduces_the_stored_values_exactly(self):
        r = script('golden.py')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        out = json.loads(r.stdout)
        self.assertTrue(out['ok'])
        self.assertEqual(out['scorer'], read(GOLD / 'expected.json')['scorer'])

    def test_stored_values_separate_a_close_render_from_a_far_one(self):
        v = next(iter(read(GOLD / 'expected.json')['stacks'].values()))
        self.assertTrue(v['cand']['passes'])
        self.assertFalse(v['native']['passes'])

    def test_masking_floor_hides_cells_far_below_the_mix(self):
        rng = np.random.default_rng(0)
        mix = rng.standard_normal(5512)
        stem = 1e-3 * rng.standard_normal(5512)  # 60 dB under the mix: below the -40 dB masking floor
        notes = [(0, 5512)]
        masked = dv11.measure(stem, 0 * stem, notes, mix)
        raw = dv11.measure(stem, 0 * stem, notes, mix, masked=False)
        self.assertLess(masked['mean'], raw['mean'])
        self.assertEqual(dv11.measure(mix, mix, notes, mix)['mean'], 0.0)


@unittest.skipUnless(os.environ.get('LPM_GOLDEN_ARCHIVE'), 'set LPM_GOLDEN_ARCHIVE to a private archived run to re-score it')
class ArchiveGolden(unittest.TestCase):
    """Run before a freeze: the archive's own golden check (<archive>/Pipeline/golden.py, run from <archive>/Stock),
    importing THIS repo's dv11, common and stock modules, must reproduce the archive's stored D-v1.1 values exactly."""

    def test_repo_scorer_reproduces_the_archived_song(self):
        a = Path(os.environ['LPM_GOLDEN_ARCHIVE']).resolve()
        r = subprocess.run([sys.executable, '-B', str(a / 'Pipeline/golden.py')], cwd=a / 'Stock', capture_output=True, text=True,
                           env=env(PYTHONPATH=os.pathsep.join((str(PIPE), PATH))))
        self.assertEqual(r.returncode, 0, r.stdout[-2000:] + r.stderr[-2000:])
        out = json.loads(r.stdout.strip().splitlines()[-1])
        self.assertTrue(out['ok']); self.assertEqual(out['scorer'], common.scorer_id())


class Common(unittest.TestCase):
    def test_panel_takes_four_evenly_spaced_audible_bars(self):
        loud = [np.ones(100)] * 10
        search, held = common.panel(loud)
        self.assertEqual(len(search), common.SEARCH)
        self.assertEqual(sorted(search + held), list(range(10)))
        self.assertEqual(common.panel(loud[:7]), ([], list(range(7))))

    def test_shelf_is_identity_at_zero_and_lifts_highs(self):
        t = np.arange(22050) / common.SR
        hi = np.sin(2 * np.pi * 8000 * t)
        self.assertIs(common.shelf(hi, 0), hi)
        self.assertGreater(np.abs(common.shelf(hi, 6)[2000:]).max(), 1.8)
        self.assertEqual(common.AMBIENCE, [(0, 0)])

    def test_aggregate_applies_every_d_v1_threshold(self):
        nb = 8
        base = {'a': [dict(d0=10., mean=12.) for _ in range(nb)]}
        good = {'a': [dict(d0=5., mean=1.9) for _ in range(nb)]}   # just below the median limit of 2 dB
        held = {'a': list(range(nb))}; quiet = {'a': [False] * nb}
        q = common.aggregate(base, good, held, quiet, nb)
        self.assertTrue(q['passes']); self.assertAlmostEqual(q['gain'], .5)
        self.assertFalse(common.aggregate(base, {'a': [dict(d0=5., mean=2.1) for _ in range(nb)]}, held, quiet, nb)['passes'])
        worse = {'a': [dict(d0=12., mean=4.) for _ in range(nb)]}
        self.assertIn('a', common.aggregate(base, worse, held, quiet, nb)['veto'])
        # An unchanged part does not veto by calculation error; a changed one keeps its veto, however small; so does a larger loss.
        from dv11 import CALC_ERROR
        for loss, unchanged, vetoed in ((.5, ['a'], False), (.5, [], True), (2., ['a'], True)):
            tiny = {'a': [dict(d0=10. + loss * CALC_ERROR, mean=4.) for _ in range(nb)]}
            q = common.aggregate(base, tiny, held, quiet, nb, unchanged)
            self.assertEqual((q['veto'], q['vetoBefore']), (['a'] if vetoed else [], ['a']))
        loud = {'a': [dict(d0=5., mean=11.) for _ in range(nb)]}
        self.assertFalse(common.aggregate(base, loud, held, quiet, nb)['passes'])

    def score(self, stem, render):
        """d0 of every bar of one render, all bars used for the level match. stem/render: six half-second bars at 22.05 kHz."""
        n = 11025; bars = [dict(j=j) for j in range(6)]; clip = lambda x, b: [x[c['j'] * n:(c['j'] + 1) * n].astype('f') for c in b]
        with mock.patch.object(common, 'cuts', clip), mock.patch.object(common, 'note_spans', lambda b: [(500, 9000)]):
            return [r['d0'] for r in common.rows(clip(stem, bars), render, bars, list(range(6)), clip(stem, bars))[0]]

    def tone(self, phase, late=0):
        """A plucked 82 Hz part. phase: the partials start at another phase, as another sampler voice does; late: samples of delay."""
        n = 11025; t = np.arange(n) / 22050; y = np.zeros(6 * n + 4000)
        for b in range(6):
            f = 82.4 * 2 ** ((0, 3, 5, 7, 0, 10)[b] / 12)
            y[b * n:(b + 1) * n] += sum(.2 / k * np.exp(-t * (2 + k)) * np.sin(2 * np.pi * k * f * t + phase * k * 1.3) for k in range(1, 7))
        return np.concatenate([np.zeros(late), y])[:6 * n]

    def test_a_tonal_part_that_is_not_late_is_compared_as_it_is(self):
        import dv11
        stem, render = self.tone(0.), self.tone(1.); n = 11025; cut = lambda x: [x[j * n:(j + 1) * n].astype('f') for j in range(6)]
        g = common.lufs(np.concatenate(cut(stem))) - common.lufs(np.concatenate(cut(render)))
        as_is = [dv11.measure(a, b * 10 ** (g / 20), [(500, 9000)], a)['d0'] for a, b in zip(cut(stem), cut(render))]
        np.testing.assert_allclose(self.score(stem, render), as_is, atol=1e-6)

    def test_a_render_that_is_late_scores_worse_than_one_in_time(self):
        for late in (221, 441, 882):  # 10, 20, 40 ms
            for phase, by in ((0., .5), (1., .2)):
                self.assertGreater(np.mean(self.score(self.tone(0.), self.tone(phase, late))), np.mean(self.score(self.tone(0.), self.tone(phase))) + by, (late, phase))

    def test_a_quiet_bar_is_judged_on_the_render_as_bounced(self):
        # 20 dB too loud, the render is above -70 LUFS as bounced and below it once matched to its stem
        stem = self.tone(0.) * 10 ** (-64 / 20); n = 11025; bars = [dict(j=j) for j in range(6)]; clip = lambda x, b: [x[c['j'] * n:(c['j'] + 1) * n].astype('f') for c in b]
        with mock.patch.object(common, 'cuts', clip), mock.patch.object(common, 'note_spans', lambda b: [(500, 9000)]):
            loud = common.rows(clip(stem, bars), stem * 10, bars, list(range(6)), clip(stem, bars))[0]
            same = common.rows(clip(stem, bars), stem, bars, list(range(6)), clip(stem, bars))[0]
        self.assertTrue(all(r['quiet'] for r in same)); self.assertFalse(any(r['quiet'] for r in loud))

    def test_nothing_in_scoring_or_fitting_moves_audio_in_time(self):
        import ast
        for f in ('common.py', 'dv11.py', 'golden.py', 'stage_fit.py', 'stage_notefit.py', 'stage_score.py'):
            names = {n.id for n in ast.walk(ast.parse((PIPE / f).read_text())) if isinstance(n, ast.Name)}
            self.assertFalse(names & {'shift', 'calibration', 'align', 'fit', 'lag', 'roll'}, f)

    def test_scorer_id_is_the_dv11_file_hash(self):
        import hashlib
        self.assertEqual(common.scorer_id(), hashlib.sha256((PIPE / 'dv11.py').read_bytes()).hexdigest())


class Stages(unittest.TestCase):
    def setUp(self):
        self.t = tmpdir(self)
        self.s = Song(self.t); self.out = self.t / 'out'

    def fit(self):
        run_stage('stage_fit.py', [self.s.folder, self.s.song, self.s.render, self.out], self.s)
        return read(self.out / 'plan-0.json'), read(self.out / 'baseline.json')

    def attempt(self, failures=()):
        run = self.s.folder / 'Host/arrangement/1'; shutil.copytree(self.s.render, run)
        mix = np.zeros((4410, 2), 'f'); mix[0] = .8; sf.write(run / 'Mix.wav', mix, 44100, subtype='FLOAT')
        (run / 'fx.json').write_text(json.dumps(dict(mixPeak=.8, mixResidualPeak=.01, failures=list(failures))))
        return run

    def test_stage_fit_searches_only_parts_with_enough_audible_bars(self):
        plan, base = self.fit()
        self.assertEqual(set(plan), {'bass', 'keys'})
        self.assertEqual(len(base['bass']['search']), common.SEARCH)
        self.assertEqual(base['keys']['search'], [])  # 7 audible bars < 2*SEARCH: nothing to fit on
        self.assertIn(plan['bass']['shelf'], common.SHELVES)
        self.assertIsNone(plan['keys']['searchError'])
        for q in plan.values():
            self.assertEqual((q['rt'], q['wet'], q['eq']), (0, 0, 0.0))
            if q['ceil'] is not None:
                self.assertEqual((q['ceil'], q['gain'], q['post']), (-1.0, 0.0, 0.0))  # peak-only Limiter

    def test_stage_score_reports_levels_and_d(self):
        self.fit(); run = self.attempt()
        run_stage('stage_score.py', [self.s.folder, self.s.song, run, self.out, self.out / 'plan-0.json'], self.s)
        res = read(run / 'score.json')
        self.assertEqual(read(run / 'parts.json'), {'bass': 'Bass', 'keys': 'Keys'})
        self.assertIn('Mix.wav', res['evidence']['files'])
        self.assertEqual(res['evidence']['source'], common.inventory.collect(self.s.song / 'Mix.wav', self.s.song / 'stems').digest)
        ac, d = res['AC'], res['D']
        self.assertAlmostEqual(ac['levels']['bass'], -6.0, delta=.3)  # the native render is the stem at half level
        self.assertEqual(ac['levelFailures'], ['bass', 'keys']); self.assertFalse(ac['passes'])
        self.assertEqual(d['scorer'], common.scorer_id())
        self.assertEqual(d['gain'], 0.0)  # the attempt is the native render itself

    def test_bars_use_the_reference_builds_note_spans(self):
        # A rebuilt build plays fitted notes; its bars are still cut on the reference (original) build's spans.
        refb = self.t / 'reference'
        rsj = json.loads(json.dumps(self.s.sj)); [l.update(tag='reference') for l in rsj['lines']]
        write_build(refb, rsj)
        seen = []; orig = common.bars_of
        def spy(sj, lj, nb):
            seen.append(lj.get('tag')); return orig(sj, lj, nb)
        with mock.patch.dict(os.environ, LPM_MIDI_BANKS=str(refb)), mock.patch.object(common, 'bars_of', spy):
            self.fit(); run = self.attempt()
            run_stage('stage_score.py', [self.s.folder, self.s.song, run, self.out, self.out / 'plan-0.json'], self.s)
        self.assertEqual(seen, ['reference'] * 4)  # 2 parts x (stage_fit, stage_score)
        self.assertEqual(read(run / 'score.json')['D']['referenceBuild'], 'reference')

    def test_fitted_notes_never_change_the_bars_of_the_same_bounce(self):
        def judged(out, **extra):
            with mock.patch.dict(os.environ, **extra):
                run_stage('stage_fit.py', [self.s.folder, self.s.song, self.s.render, out], self.s)
                run = self.s.folder / 'Host/arrangement/1'
                if not run.exists(): self.attempt()
                run_stage('stage_score.py', [self.s.folder, self.s.song, run, out, out / 'plan-0.json'], self.s)
            d = read(run / 'score.json')['D']; d.pop('referenceBuild')
            return read(out / 'plan-0.json'), read(out / 'baseline.json'), d
        original = json.loads(json.dumps(self.s.sj)); want = judged(self.t / 'o')
        bars = lambda sj: [repr(common.bars_of(sj, l, self.s.nb)) for l in sj['lines']]
        refb = self.t / 'original'; write_build(refb, original)
        moved = lambda rows: [[a + 240, b + 240, *r] for a, b, *r in rows]
        merged = lambda rows: [[min(r[0] for r in rows), max(r[1] for r in rows), *rows[0][2:]]]
        longer = lambda rows: [[a, b + 1920, *r] for a, b, *r in rows]
        for name, change in dict(moved=moved, merged=merged, longer=longer).items():
            with self.subTest(name):
                for l, o in zip(self.s.sj['lines'], original['lines']): l['rows'] = change(o['rows'])
                write_build(self.s.folder, self.s.sj, 'as_is')
                self.assertNotEqual(bars(self.s.sj), bars(original))  # its own notes would have cut other bars
                self.assertEqual(judged(self.t / name, LPM_MIDI_BANKS=str(refb)), want)

    def test_as_is_notes_without_a_known_original_are_refused(self):
        self.fit(); run = self.attempt(); write_build(self.s.folder, self.s.sj, 'as_is')
        fitted = self.t / 'fitted'; write_build(fitted, self.s.sj, 'as_is')
        other = self.t / 'other'; sj = json.loads(json.dumps(self.s.sj)); sj['clock']['tempi'][0] += 1; write_build(other, sj)
        unknown = self.t / 'unknown'; (unknown / 'Score').mkdir(parents=True)
        (unknown / 'Score/performance.json').write_text(json.dumps(dict(score=self.s.sj)))
        for banks, why in ((None, 'original notes unknown'), (self.s.folder, 'original notes unknown'), (fitted, 'original notes unknown'),
                           (other, 'different bar clock'), (unknown, 'no record')):
            env_ = {} if banks is None else dict(LPM_MIDI_BANKS=str(banks))
            for stage, argv in (('stage_fit.py', [self.s.render, self.t / 'x']), ('stage_score.py', [run, self.out, self.out / 'plan-0.json'])):
                with self.subTest(stage=stage, why=why, banks=str(banks)), mock.patch.dict(os.environ, env_), self.assertRaisesRegex(ValueError, why):
                    run_stage(stage, [self.s.folder, self.s.song, *argv], self.s)
        self.assertFalse((run / 'score.json').exists())
        r = script('stage_notefit.py', self.s.folder, self.s.song, self.s.render, self.t / 'nf')
        self.assertNotEqual(r.returncode, 0); self.assertIn('original notes unknown', r.stderr)

    def test_run_stops_before_logic_when_the_original_is_unknown(self):
        midi = self.t / 'asis'; midi.mkdir()
        def go(out):
            r = subprocess.run([sys.executable, '-B', str(PIPE / 'run.py'), str(self.s.song), str(self.t / out), str(midi)], cwd=self.t,
                               env=env(LPM_COORD_DIR=str(self.t), LPM_PYTHON='/usr/bin/false'), capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0); self.assertNotIn('$ ', r.stdout)  # no stage started
            return r.stderr
        self.assertIn('without a known original', go('a'))
        fitted = self.t / 'fitted'; write_build(fitted, self.s.sj, 'as_is'); (midi / 'banks-from').write_text(str(fitted))
        self.assertIn('original notes unknown', go('b'))

    def level(self, failures):
        self.fit(); run = self.attempt(failures)
        run_stage('stage_score.py', [self.s.folder, self.s.song, run, self.out, self.out / 'plan-0.json'], self.s)
        r = script('stage_level.py', self.out / 'plan-0.json', run, self.out / 'plan-1.json')
        self.assertEqual(r.returncode, 0, r.stderr)
        return read(self.out / 'plan-1.json'), json.loads(r.stdout)

    def test_stage_level_trims_a_clean_mix_in_closed_form(self):
        plan, info = self.level([])
        self.assertEqual(info['mode'], 'trim')
        self.assertLessEqual(info['exactPeak'], .995)
        for r, v in info['predictedLevels'].items():
            self.assertTrue(-.5 <= v <= -.1, (r, v))  # T in [-0.45,-0.15] dB, post trim rounded to 0.1 dB
            self.assertTrue(-20 <= plan[r]['post'] <= 20)

    def test_stage_level_never_drives_the_limiter_when_the_mix_clips(self):
        plan, info = self.level(['mix_clipped'])
        self.assertEqual(info['mode'], 'trim'); self.assertLessEqual(info['exactPeak'], .995)
        for q in plan.values():
            if q['ceil'] is not None:
                self.assertEqual((q['ceil'], q['gain']), (-1.0, 0.0), q)
            self.assertTrue(-20 <= q['eq'] <= 20 and -20 <= q.get('post', 0) <= 20, q)

    def test_d11_keeps_only_scalar_fields(self):
        stub = self.t / 'stub'; stub.mkdir()
        (stub / 'stock_eval.py').write_text("def mix_report(a,score):return {'native':{'passes':True,'db':1.5,'bands':[1,2]}}\n")
        run = self.attempt()
        r = subprocess.run([sys.executable, '-B', str(PIPE / 'd11.py'), self.s.folder, run], env=env(PYTHONPATH=f'{stub}{os.pathsep}{PATH}'),
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(read(run / 'd11.json'), {'passes': True, 'db': 1.5})

    def test_stage_midi_copies_supplied_midi_and_skips_silent_parts(self):
        sf.write(self.s.song / 'stems/Pad.wav', np.zeros(sf.info(self.s.song / 'Mix.wav').frames), 22050)
        (self.s.song / 'assisted').mkdir()
        for name in ('Bass', 'Keys'):
            (self.s.song / 'assisted' / f'{name}.mid').write_bytes(b'MThd' + bytes([0, 0, 0, 6, 0, 0, 0, 1, 1, 224]) + b'MTrk' + bytes([0, 0, 0, 4, 0, 255, 47, 0]))
        r = script('stage_midi.py', self.s.song, self.out / 'MIDI', cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(sorted(p.name for p in (self.out / 'MIDI').iterdir()), ['Bass.mid', 'Keys.mid'])
        self.assertIn('silent: no MIDI', r.stdout)

    def test_run_resumes_from_files_and_writes_the_report_without_logic(self):
        b = self.out / 'Build/x' / self.s.folder.name; b.parent.mkdir(parents=True); shutil.copytree(self.s.folder, b)
        self.out.mkdir(exist_ok=True)
        (self.out / 'plan-0.json').write_text(json.dumps({'bass': dict(eq=0.)}))
        AC = dict(levels={'bass': .1}, mixFailures=[], mixPeak=.9, passes=True)
        (self.out / 'score-0.json').write_text(json.dumps(dict(run='native', AC=AC, D=dict(passes=True))))
        asis = self.t / 'asis'; asis.mkdir(); (asis / 'release.json').write_text('{"bass": 0.144}')
        (asis / 'banks-from').write_text(str(self.s.folder))
        r = subprocess.run([sys.executable, '-B', str(PIPE / 'run.py'), self.s.song, self.out, asis], capture_output=True, text=True,
                           env=env(LPM_COORD_DIR=str(self.t), LPM_SCORER_PYTHON=sys.executable, LPM_HEAVY=''))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        rep = read(self.out / 'report.json')
        self.assertTrue(rep['improved']); self.assertFalse(rep['publish']); self.assertNotIn('PASS', rep); self.assertEqual(rep['iterations'], 1)
        self.assertEqual(rep['plan']['bass']['release'], .144)  # supplied Sampler release reaches the plan
        self.assertTrue((self.out / 'MIDI/release.json').exists())


class LiveGuards(unittest.TestCase):
    """The offline parts of the live stages: they refuse before any Logic operation."""

    def setUp(self):
        self.t = tmpdir(self)

    def test_live_scripts_compile(self):
        for f in ('live_fx.py', 'front.py', 'run.py', 'precheck.py'):
            py_compile.compile(str(PIPE / f), doraise=True, cfile=os.path.join(str(self.t), f + 'c'))

    def test_owner_away_overrides_only_the_idle_reading(self):
        import owner_away
        from Scripts.score_rebuild import logic
        with mock.patch.dict(os.environ, LPM_OWNER_AWAY='0'), mock.patch.object(logic, 'idle', lambda: 3):
            self.assertFalse(owner_away.apply()); self.assertEqual(logic.idle(), 3)
            os.environ['LPM_OWNER_AWAY'] = '1'
            self.assertTrue(owner_away.apply()); self.assertGreaterEqual(logic.idle(), 122)

    def test_lane_wait_joins_the_queue_or_gives_up(self):
        import lane_wait
        ex = lane_wait.exclusive
        with mock.patch.object(ex, 'competing_now', lambda: dict(readable=True, value=[])):
            self.assertTrue(lane_wait.wait(max_s=1))
        busy = lambda: dict(readable=True, value=[dict(kind='server')])
        with mock.patch.object(ex, 'competing_now', busy), mock.patch.dict(os.environ, LOGIC_LOCK=str(self.t / 'none')):
            self.assertFalse(lane_wait.wait(max_s=0))
            lock = self.t / 'logic.lock'; Path(str(lock) + '.owner').write_text('1 lane-1749 normal')
            os.environ['LOGIC_LOCK'] = str(lock)
            self.assertTrue(lane_wait.wait(max_s=1))

    def test_live_op_refuses_a_changed_build_before_taking_the_lock(self):
        with mock.patch.dict(os.environ, LPM_COORD_DIR=str(self.t)):
            import live_op; live_op = importlib.reload(live_op)
        folder = self.t / 'b'; folder.mkdir(); (folder / 'settings.json').write_text('{"stale": true}')
        rc, why = live_op.run('test op', [sys.executable, '-c', 'pass'], folder)
        self.assertEqual((rc, why), (99, 'settings_changed'))
        self.assertIn('refused:settings_changed (precheck, no lock) test op', (self.t / 'logic-run.log').read_text())

    def test_precheck_requires_a_selfcheck_stamp_for_the_current_code(self):
        import precheck
        with mock.patch.object(precheck, 'P', self.t), mock.patch.object(sys, 'argv', ['precheck']):
            with self.assertRaises(SystemExit) as e:
                precheck.main()
        self.assertEqual(e.exception.code, 1)
        self.assertEqual(len(precheck.code_hash()), 64)

    def test_precheck_forecast_gate_lists_predicted_a_c_failures(self):
        import precheck
        self.assertEqual(precheck.forecast_failures(self.t), []); self.assertEqual(precheck.forecast_failures(None), [])
        fc = dict(forecastPeak=.9, edits=[dict(name='Bass', failures=[])],
                  programs=[dict(name='Bass', muted=False, silentVoices=0, quietestNotePeak=.04)])
        (self.t / 'preview.json').write_text(json.dumps(dict(forecast=fc)))
        self.assertEqual(precheck.forecast_failures(self.t), [])
        fc['edits'].append(dict(name='Strings', failures=['soft_silent']))
        fc['programs'] += [dict(name='FX', muted=False, silentVoices=0, quietestNotePeak=.0009),
                           dict(name='Brass', muted=True, silentVoices=2, quietestNotePeak=0.)]
        (self.t / 'preview.json').write_text(json.dumps(dict(forecast=fc)))
        got = precheck.forecast_failures(self.t)
        self.assertEqual(got[0], 'edit Strings soft_silent'); self.assertEqual(len(got), 2); self.assertIn('FX note below', got[1])

    def test_front_routes_live_sessions_through_the_lease(self):
        from Scripts.score_rebuild import unattended
        original = unattended.launch
        try:
            g = runpy.run_path(str(PIPE / 'front.py'), run_name='front')
            self.assertIs(unattended.launch, g['launch'])
        finally:
            unattended.launch = original


class Freeze(unittest.TestCase):
    def test_freeze_hashes_every_executed_file_including_the_scorer(self):
        with tempfile.TemporaryDirectory() as t:
            r = script('freeze.py', Path(t) / 'f.json')
            self.assertEqual(r.returncode, 0, r.stderr)
            f = read(Path(t) / 'f.json')
        names = {Path(k).name for k in f['files']}
        self.assertTrue({'dv11.py', 'run.py', 'run.sh', 'stock_trials.py', 'refine.py'} <= names)
        self.assertEqual(f['constants']['SEARCH'], common.SEARCH)


class MasterBus(unittest.TestCase):
    """DONE_CRITERIA 'A-C master bus': levels stay stem-matched; one peak-only output Limiter only when the sum clips."""
    def test_master_limiter_is_added_only_when_the_stem_matched_sum_clips(self):
        import stage_level as L
        x = np.zeros((4410, 2)); x[100] = .6; x[3000] = .3
        plan = {'a': dict(eq=0., ceil=-1., gain=0., post=0.), 'b': dict(eq=0., ceil=None, gain=None, post=0.)}
        q, info = L.step(plan, {'a': 0., 'b': 0.}, {'a': x, 'b': x})
        self.assertEqual(info['level'], -.15)
        self.assertEqual((q['_master']['ceil'], q['_master']['gain']), (-1., 1.))
        self.assertGreater(q['_master']['predictedGR']['maxDb'], 0)
        q2, info2 = L.step(q, {'a': 0., 'b': 0.}, {'a': x / 4, 'b': x / 4})
        self.assertNotIn('_master', q2)

    def test_gr_stats_fails_above_3_db_or_2_percent_of_frames(self):
        pre = np.full((44100, 2), .5); post = pre.copy(); post[:441 * 3] *= 10 ** (-4 / 20)
        g = common.gr_stats(pre, post, 44100)
        self.assertAlmostEqual(g['maxDb'], 4); self.assertEqual((g['pctOver05'], g['failures']), (3., ['master_gr']))
        post = pre.copy(); post[:441] *= 10 ** (-1 / 20)
        self.assertEqual(common.gr_stats(pre, post, 44100)['failures'], [])

    def test_gr_stats_removes_a_constant_limiter_output_trim(self):
        # Logic's Limiter Output Level -1 dB lowers every sample by 1 dB; that is gain, not gain reduction.
        pre = np.full((44100, 2), .5); post = pre * 10 ** (-1 / 20); post[:441] *= 10 ** (-1.5 / 20)
        self.assertEqual(common.gr_stats(pre, post, 44100)['failures'], ['master_gr'])
        g = common.gr_stats(pre, post, 44100, trim_db=-1.)
        self.assertAlmostEqual(g['maxDb'], 1.5); self.assertEqual((g['pctOver05'], g['failures']), (1., []))


    def test_master_gain_and_score_trim_go_together(self):
        # LB-18: Logic's Limiter at Gain 0 / Output -1 dB is a flat -1 dB; Gain +1 makes sub-ceiling material unity,
        # so the scorer's trim is ceil+gain = 0 and a quiet passage reads 0 dB GR.
        import stage_level as L
        self.assertEqual(common.master_trim(L.MASTER), 0.)
        self.assertEqual(common.master_trim(dict(ceil=-1., gain=0.)), -1.)
        pre = np.full((44100, 2), .1); post = pre.copy(); post[:441] *= 10 ** (-1.5 / 20)
        g = common.gr_stats(pre, post, 44100, trim_db=common.master_trim(L.MASTER))
        self.assertAlmostEqual(g['maxDb'], 1.5); self.assertEqual(g['failures'], [])
        self.assertIn('trim_db=master_trim(m)', (PIPE / 'common.py').read_text())
        self.assertIn('master_gate(run,fx,', (PIPE / 'stage_score.py').read_text())

    def test_a_missing_or_partial_master_fails_instead_of_skipping(self):
        import numpy as np,soundfile as sf
        from common import master_gate,edit_gate
        x=np.full((44100,2),.5);x[1000:1200]=1.2;M=dict(ceil=-1.,gain=1.)
        def go(post=None,pre=x,plan=M,fx=0,peak=None):
            with tempfile.TemporaryDirectory() as t:
                t=Path(t)
                for n,y in (('Mix.wav',pre),('Mix Master.wav',post)):
                    if isinstance(y,bytes):(t/n).write_bytes(y)
                    elif y is not None:sf.write(t/n,y,44100,subtype='FLOAT')
                p=float(np.abs(pre).max()) if peak is None and isinstance(pre,np.ndarray) else peak or 0.
                return master_gate(t,dict(mixPeak=p,master=plan if fx==0 else fx),dict(_master=plan) if plan else {})[1]
        ok=np.minimum(x,.9);q=x/2
        # the plan has a Limiter: 'Mix Master.wav' is judged, and must exist, be readable, full length and made by that Limiter
        assert go(ok)==[]
        assert go()==['master_missing'] and go(b'RIFF')==['master_unreadable'] and go(ok*0)==['master_unreadable'] and go(ok[:-441])==['master_length']
        assert 'mix_headroom' in go(np.minimum(x,1.)) and go(np.minimum(x,.8))==['master_gr']
        assert go(ok,fx=None)==['master_unverified'] and go(ok,fx=dict(ceil=0.,gain=1.))==['master_unverified'] and go(ok,peak=.9)==['mix_peak_changed']
        # no Limiter in the plan: the final mix itself is judged at the same peak limit
        assert go(pre=q,plan=None)==[] and go(plan=None)==['mix_headroom'] and go(pre=np.full((99,2),1.),plan=None)==['mix_headroom']
        assert go(pre=None,plan=None)==['mix_missing'] and go(pre=b'RIFF',plan=None)==['mix_unreadable'] and go(pre=q*0,plan=None)==['mix_unreadable'] and go(pre=q*np.nan,plan=None)==['mix_unreadable']
        from common import structural   # a missing file stops the run; headroom and levels go to the next level step
        assert structural(dict(mixFailures=go()))==['master_missing'] and structural(dict(mixFailures=['mix_headroom','master_gr']))==[]
        # which file exists never decides
        assert go(q,pre=q,plan=None)==['master_not_in_plan']
        e=[dict(name='Bass',failures=[]),dict(name='Keys',failures=['x'])]
        assert edit_gate(e[:1],['Bass'])==[] and edit_gate(e,['Bass','Keys','Drums'])==['Keys','missing:Drums'] and edit_gate([],['Bass'])==['missing:Bass']


class FxAttempt(unittest.TestCase):
    def test_attempt_folder_is_the_one_its_session_and_readers_use(self):
        # The front's take may be Host/balanced/<id> (a fader pass ran); the FX attempt must still be Host/arrangement/<id>.
        from Scripts.score_rebuild.storage import check_dir, private_dir
        src = (PIPE / 'live_fx.py').read_text()
        line = next(x for x in src.splitlines() if x.startswith('root='))
        for take in ('arrangement', 'balanced'):
            with tempfile.TemporaryDirectory() as t:
                folder = Path(t).resolve() / 'build'
                for d in (folder, folder / 'Host', folder / 'Host' / take, folder / 'Host' / take / '1'):
                    d.mkdir(mode=0o700)
                ns = dict(private_dir=private_dir, folder=folder, origin=folder / 'Host' / take / '1', attempt='2')
                exec(line, ns)
                self.assertEqual(ns['root'], check_dir(folder / 'Host' / 'arrangement' / '2'))  # one_session(folder, 'arrangement', attempt)
        self.assertIn("u.one_session(folder,'arrangement',attempt)", src)
        self.assertIn("folder/'Host/arrangement/*/fx.json'", (PIPE / 'run.py').read_text())


class RepeatedPlan(unittest.TestCase):
    def test_a_plan_that_did_not_change_is_not_bounced_again(self):
        a = dict(bass=dict(post=-.1, ceil=-1.), _master=dict(ceil=-1., gain=1., predictedGR=dict(maxDb=3.3)))
        b = json.loads(json.dumps(a)); b['_master']['predictedGR']['maxDb'] = 3.4
        self.assertTrue(common.same_plan(a, b))
        b['bass']['post'] = -.2
        self.assertFalse(common.same_plan(a, b))
        self.assertFalse(common.same_plan(a, dict(bass=a['bass'])))  # the master Limiter came or went
        src = (PIPE / 'run.py').read_text()
        self.assertLess(src.index("'stage_level.py'"), src.index('if same_plan('))


class RunAlone(unittest.TestCase):
    def test_run_starts_with_an_empty_import_path_and_resumes_from_a_score(self):
        with tempfile.TemporaryDirectory() as t:
            t = Path(t).resolve(); out = t / 'out'; folder = out / 'Build/rev/id'; (folder / 'Host/arrangement/7').mkdir(parents=True)
            (out / 'MIDI').mkdir(); (t / 'song/stems').mkdir(parents=True)
            (folder / 'audit.json').write_text(json.dumps(dict(failures=[], edits=[], host=dict(arrangement='Host/balanced/1'))))
            plan = dict(bass=dict(post=0.0, ceil=-1.0, gain=0.0))
            for i in (0, 1):
                (out / f'plan-{i}.json').write_text(json.dumps(plan))
            ac = dict(passes=False, mixFailures=['mix_headroom'], levels=dict(bass=0.0), mixPeak=1.2)
            (out / 'score-0.json').write_text(json.dumps(dict(run='7', AC=ac, D=dict(passes=True))))
            e = {k: x for k, x in os.environ.items() if k != 'PYTHONPATH'}
            other = dict(LPM_MIDI_ASIS='1', LPM_MIDI_BANKS=str(t / 'another-build'), LPM_MIDI_UNFITTED='bass')  # left in the caller's shell
            for path in ({}, dict(PYTHONPATH=''), other):
                (out / 'report.json').unlink(missing_ok=True)
                r = subprocess.run([sys.executable, '-B', str(PIPE / 'run.py'), str(t / 'song'), str(out)], cwd=t,
                                   env=dict(e, LPM_COORD_DIR=str(t), LPM_HEAVY='', **path), capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-800:])
                self.assertIn('resume 0 7', r.stdout)
                self.assertIn('stopped: the next plan is identical', r.stdout)
                self.assertFalse(json.loads((out / 'report.json').read_text())['improved'])


class UnfittedParts(unittest.TestCase):
    """A part the note fit skipped leaves the pipeline exactly as the original."""

    def build(self, root, rows, wave=b'w', mapping=b'{}'):
        (root / 'Score').mkdir(parents=True); (root / 'Mappings').mkdir()
        lines = []
        for r, x in rows.items():
            (root / 'Instruments' / r).mkdir(parents=True); (root / 'Instruments' / r / 'a.wav').write_bytes(wave if r == 'flute' else b'b')
            (root / 'Mappings' / (r + '.json')).write_bytes(mapping); lines.append(dict(role=r, name=r, rows=x, cc=[], muted=False))
        write_build(root, dict(lines=lines))
        return root

    def test_a_skipped_part_is_untouched_only_while_notes_and_program_are_the_original(self):
        notes = dict(flute=[[0, 960, 60, 80]], bass=[[0, 960, 40, 80]])
        with tempfile.TemporaryDirectory() as t:
            t = Path(t); ref = self.build(t / 'ref', notes)
            same = self.build(t / 'same', notes)
            self.assertEqual(common.untouched_parts(same, ref, ['flute']), ['flute'])  # bass was not skipped by the fit
            plan = dict(flute=dict(common.UNTOUCHED), bass=dict(common.UNTOUCHED, post=.5))      # the veto's proof of the same input
            self.assertEqual(list(common.same_input(same, ref, plan, ['flute', 'bass', 'none'])), ['flute'])
            for name, x, k in (('onset', [2, 960, 60, 80], {}), ('length', [0, 958, 60, 80], {}), ('velocity', [0, 960, 60, 81], {}),
                               ('sample', [0, 960, 60, 80], dict(wave=b'v')), ('mapping', [0, 960, 60, 80], dict(mapping=b'{"a":1}'))):
                other = self.build(t / name, dict(notes, flute=[x]), **k)
                self.assertEqual(common.untouched_parts(other, ref, ['flute']), [], name)
                self.assertEqual(common.same_input(other, ref, plan, ['flute']), {}, name)

    def test_the_plan_has_no_action_for_it_and_the_level_step_adds_none(self):
        import stage_level
        self.assertEqual({k: v for k, v in common.UNTOUCHED.items() if v}, dict(untouched=True))
        self.assertNotIn('release', common.UNTOUCHED)
        x = np.zeros((4410, 2)); x[100] = .3; X = dict(bass=x, flute=x * .1); lv = dict(bass=-1., flute=-.02)
        fitted = dict(shelf=6, rt=0, wet=0, eq=0., ceil=-1., gain=0., post=0., release=.144)
        old, _ = stage_level.step(dict(bass=fitted, flute=dict(fitted, shelf=0, ceil=None, gain=None, release=0.)), lv, X)
        new, info = stage_level.step(dict(bass=fitted, flute=dict(common.UNTOUCHED)), lv, X)
        self.assertEqual(new['flute'], common.UNTOUCHED)
        self.assertEqual(json.dumps(new['bass']), json.dumps(old['bass']))
        self.assertEqual(info['predictedLevels']['flute'], -.02)

    def test_run_takes_the_action_out_of_the_plan(self):
        notes = dict(flute=[[0, 960, 60, 80]], bass=[[0, 960, 40, 80]])
        with tempfile.TemporaryDirectory() as t:
            t = Path(t).resolve(); out = t / 'out'; ref = self.build(t / 'ref', notes); folder = self.build(out / 'Build/rev/id', notes)
            (out / 'MIDI').mkdir(); (t / 'song/stems').mkdir(parents=True); (out / 'MIDI/banks-from').write_text(str(ref))
            (out / 'MIDI/unfitted.json').write_text('["flute"]'); (out / 'MIDI/release.json').write_text('{"bass": 0.144, "flute": 0.0}')
            (folder / 'audit.json').write_text(json.dumps(dict(failures=[], edits=[], host=dict(arrangement='Host/arrangement/1'))))
            strip = dict(shelf=0, rt=0, wet=0, eq=0.0, ceil=-1.0, gain=0.0, post=0.0, searchError=None)
            (out / 'plan-0.json').write_text(json.dumps(dict(bass=strip, flute=strip)))
            after = dict(bass=dict(strip, release=.144), flute=common.UNTOUCHED); (out / 'plan-1.json').write_text(json.dumps(after))
            (out / 'score-0.json').write_text(json.dumps(dict(run='1', AC=dict(passes=False, mixFailures=['mix_headroom'], levels={}, mixPeak=1.), D=dict(passes=True))))
            r = subprocess.run([sys.executable, '-B', str(PIPE / 'run.py'), str(t / 'song'), str(out), str(out / 'MIDI')], cwd=t,
                               env=dict(os.environ, LPM_COORD_DIR=str(t), LPM_HEAVY=''), capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr[-600:])
            self.assertEqual(json.loads((out / 'plan-0.json').read_text()), after)


class NativeFormat(unittest.TestCase):
    def test_an_untouched_part_is_handed_over_in_the_format_of_its_take(self):
        import ast
        from Scripts.score_rebuild.logic import ensure
        src = (PIPE / 'live_fx.py').read_text()
        ns = dict(ensure=ensure)
        exec(ast.unparse(next(n for n in ast.parse(src).body if isinstance(n, ast.FunctionDef) and n.name == 'native_format')), ns)
        x = np.random.default_rng(0).uniform(-.5, .5, (4410, 2)); cut = np.floor(x * 2 ** 23) / 2 ** 23
        with tempfile.TemporaryDirectory() as t:
            t = Path(t)
            sf.write(t / 'Flute.wav', x.astype('f'), 44100, subtype='FLOAT'); sf.write(t / 'Flute 24-bit.wav', cut, 44100, subtype='PCM_24')
            sf.write(t / 'take.wav', cut, 44100, subtype='PCM_24')
            ns['native_format'](t, 'Flute')
            self.assertTrue(np.array_equal(sf.read(t / 'Flute.wav')[0], sf.read(t / 'take.wav')[0]))
            self.assertEqual(sf.info(t / 'Flute float.wav').subtype, 'FLOAT')
            sf.write(t / 'Oboe.wav', x.astype('f'), 44100, subtype='FLOAT'); sf.write(t / 'Oboe 24-bit.wav', cut * .999, 44100, subtype='PCM_24')
            with self.assertRaisesRegex(RuntimeError, '24-bit bounce differs Oboe'):
                ns['native_format'](t, 'Oboe')
        order = [src.index(k) for k in ("s.bounce('Silence',depth=F)", "s.bounce(l.name+' 24-bit')", 'schedule.audit_mix(', 'native_format(root,l.name)', "r['tracks']=", "s.bounce('Mix Master')")]
        self.assertEqual(order, sorted(order))


class LaneEnv(unittest.TestCase):
    def test_live_ops_carry_the_logic_run_label_check_owner_compares(self):
        import live_op
        self.assertEqual(live_op.live_env({})['LPM_LOGIC_LANE'], live_op.LANE)
        r = subprocess.run([sys.executable, '-B', str(PIPE / 'ownercheck.py')], capture_output=True, text=True,
                           env=dict(os.environ, PYTHONPATH=PATH), cwd=ROOT)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class NoteFit(unittest.TestCase):
    def test_stats_is_the_same_score_as_common_aggregate(self):
        import stage_notefit as S
        rng = np.random.default_rng(3); nb = 8
        base = {r: [dict(d0=float(a), mean=float(b), quiet=bool(q)) for a, b, q in zip(rng.uniform(5, 15, nb), rng.uniform(2, 14, nb), rng.random(nb) < .2)] for r in 'ab'}
        cand = {r: [dict(x, d0=x['d0'] * .7, mean=x['mean'] * .6) for x in v] for r, v in base.items()}
        held = {r: [1, 2, 3, 5, 6] for r in base}
        quiet = {r: [x['quiet'] for x in v] for r, v in base.items()}
        self.assertEqual(json.dumps(S.stats(base, cand, held, nb)), json.dumps(common.aggregate(base, cand, held, quiet, nb)))

    def test_read_panel_accepts_both_formats(self):
        import stage_notefit as S
        with tempfile.TemporaryDirectory() as t:
            a, b = Path(t) / 'a.json', Path(t) / 'b.json'
            a.write_text(json.dumps([dict(role='bass', bar=3), dict(role='bass', bar=1)]))
            b.write_text(json.dumps(dict(bass=dict(search=[0, 2], held=[1]))))
            self.assertEqual(S.read_panel(a), {'bass': [0, 2]}); self.assertEqual(S.read_panel(b), {'bass': [0, 2]})
        self.assertEqual(S.read_panel(None), {})

    def test_human_midi_check_runs_on_a_written_file(self):
        import mido
        with tempfile.TemporaryDirectory() as t:
            m = mido.MidiFile(ticks_per_beat=960); tr = mido.MidiTrack(); m.tracks.append(tr)
            for i in range(32):
                tr.append(mido.Message('note_on', note=40 + i % 5, velocity=80 + i % 3 * 8, time=0 if i == 0 else 240))
                tr.append(mido.Message('note_off', note=40 + i % 5, velocity=0, time=240))
            m.save(Path(t) / 'Bass.mid')
            r = subprocess.run([sys.executable, '-I', str(PIPE / 'norms/check_midi.py'), str(Path(t) / 'Bass.mid'), '--family', 'bass', '--json'],
                               capture_output=True, text=True)
        self.assertIn(r.returncode, (0, 1), r.stderr)
        self.assertIsInstance(json.loads(r.stdout), (dict, list))


from notefit.test_core import T as NoteFitCore  # noqa: E402,F401  (the working copy's own note-fit unit tests)


class Sync(unittest.TestCase):
    def test_port_replaces_by_shape_and_reports_a_pattern_that_no_longer_matches(self):
        import sync
        text, missing = sync.port("C=Path.home()/'a/b/c'\n", [(r"Path\.home\(\)/'[^']*'", 'X'), ('nope', 'Y')])
        self.assertEqual(text, 'C=X\n'); self.assertEqual(missing, ['nope'])

    def test_every_synced_file_is_in_the_repo_and_names_no_private_folder(self):
        import sync
        for _, _, dst, _ in sync.FILES:
            body = (PIPE / dst).read_text()
            self.assertNotIn('worktrees', body, dst); self.assertNotIn('.hermes', body, dst)


class LogicSampler(unittest.TestCase):
    """notefit/sampler.py against Logic's own bounce: subtracting the two leaves the rounding of the 24-bit file."""
    F = PIPE / 'fixtures/sampler'

    def setUp(self):
        from types import SimpleNamespace
        from notefit import sampler
        self.S = sampler; self.d = read(self.F / 'part.json'); self.take, _ = sf.read(self.F / 'logic.flac', always_2d=True)
        self.zones = [SimpleNamespace(root=z['root'], loop=z['loop'], wave=sf.read(self.F / z['file'], always_2d=True)[0]) for z in self.d['zones']]
        self.map = np.full((1, 128, 128), -1)
        for i, z in enumerate(self.d['zones']): self.map[0, z['low']:z['high'] + 1, z['soft']:z['hard'] + 1] = i
        self.clock = sampler.Clock(self.d['tempi'], self.d['meter'])

    def left(self, **change):
        a = self.d['first']; y = self.S.render(self.clock, self.d['rows'], self.zones, self.map, a + len(self.take), **change)[a:]
        return 10 * np.log10(np.mean((self.take - y) ** 2)), np.abs(self.take - y).max()

    def test_logic_bounce_is_reproduced_to_the_file_rounding(self):
        rms, worst = self.left()
        self.assertLess(rms, -140); self.assertLess(worst, 2e-6)   # 24-bit rounding is -143 dBFS rms; loud note ends keep up to -115 dBFS peak (cause not measured)

    def test_every_law_is_needed(self):
        S = self.S
        self.assertGreater(self.left(phase=-12)[0], -110)                              # grid of the release table
        for name, value in (('ORIGIN', 0), ('GRID', 1), ('beat_us', lambda us: us), ('gain', lambda v: (v / 127) ** 2)):
            with self.subTest(name), mock.patch.object(S, name, value):
                clock = self.clock; self.clock = S.Clock(self.d['tempi'], self.d['meter'])
                self.assertGreater(self.left()[0], -120); self.clock = clock

    def test_clock(self):
        S = self.S
        self.assertAlmostEqual(6e7 / S.beat_us(344828), 173.9998); self.assertAlmostEqual(6e7 / S.beat_us(850944), 70.51)
        same = S.Clock([344828] * 100, 4); self.assertEqual(same.sample(99 * 3840), int(.5612 + 99 * 4 * 60 / 173.9998 * 44100))  # one tempo: no rounding per bar
        up = S.Clock([500000, 400000], 4); self.assertEqual(up.start[1] % 1, 0)

    def test_release_lengths_and_table(self):
        S = self.S
        self.assertEqual([S.release_samples(x) for x in (0, .004, .144, 1.351)], [580, 580, 20955, 196610])
        self.assertAlmostEqual(20 * np.log10(S.level(np.array([580 / 66 * 10.]), 580)[0]), -10, places=6); self.assertEqual(S.level(np.array([580]), 580)[0], 0)

    def test_what_was_not_measured_is_refused(self):
        S = self.S; z = self.zones[0]
        with self.assertRaisesRegex(ValueError, 'transposed'): S.sample(z, z.wave, z.root + 1, 10)

    def test_the_17th_voice_ends_the_quietest_one(self):
        # Measured on Logic 13.0.1: with 16 voices sounding, a new note takes the voice of the lowest velocity.
        S = self.S; k, v = self.d['rows'][0][2:]; layout = np.zeros((1, 128, 128), int)
        rows = [(960 + 2 * i, 9600, k, v - (i == 5)) for i in range(17)]; ends = S.key_ups(self.clock, rows, self.zones, layout)
        whole = S.voice_stops(self.clock, rows[:16], self.zones, layout, ends[:16], 0)
        stops = S.voice_stops(self.clock, rows, self.zones, layout, ends, 0)
        self.assertEqual(stops[5], self.clock.sample(rows[16][0]))
        self.assertEqual([s for i, s in enumerate(stops[:16]) if i != 5], [s for i, s in enumerate(whole) if i != 5])
        self.assertGreater(whole[5], stops[5])


class MetreChange(unittest.TestCase):
    """A one-beat pickup, two bars of 4/4 at 120, two of 6/8 at 100, one of 3/4."""
    METER = [[1, 4], [4, 4], [4, 4], [6, 8], [6, 8], [3, 4]]; TEMPI = [500000] * 3 + [600000] * 3
    BARS = [0, 960, 4800, 8640, 11520, 14400, 17280]

    def test_bars_start_where_their_own_metre_puts_them(self):
        from notefit.sampler import Clock
        c = Clock(self.TEMPI, self.METER)
        self.assertEqual(c.bars, self.BARS)
        self.assertEqual([round(c.seconds(t), 3) for t in self.BARS], [0, .5, 2.5, 4.5, 6.3, 8.1, 9.9])
        self.assertEqual([c.tick_at(c.seconds(t)) for t in range(0, 17280, 777)], list(range(0, 17280, 777)))
        same, four = Clock([500000] * 6, self.METER), Clock([500000] * 6, 4)   # at one tempo the metre moves no note
        self.assertEqual([same.sample(t) for t in range(0, 17280, 101)], [four.sample(t) for t in range(0, 17280, 101)])

    def test_a_note_is_cut_on_the_real_bar_line_and_the_file_keeps_the_tempo_there(self):
        import mido, stage_notefit as N
        from stock_trials import portion
        rows = [(8640 - 480, 8640 + 480, 60, 90)]
        starts = [0, .5, 2.5, 4.5, 6.3, 8.1, 9.9]
        sj = dict(clock=dict(tempi=self.TEMPI, meter=self.METER, starts=starts)); lj = dict(role='bass', name='Bass', channel=0, rows=rows)
        cut = [portion(lj, sj, i) for i in range(6)]
        self.assertEqual([len(b['events']) for b in cut], [0, 0, 2, 2, 0, 0])
        self.assertEqual([round(b['frames'] / 22050, 3) for b in cut], [.5, 2, 2, 1.8, 1.8, 1.8])
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / 'x.mid'; N.write_mid(p, rows, lj, sj); t = 0; tempo = []
            for e in mido.MidiFile(p).tracks[0]:
                t += e.time
                if e.type == 'set_tempo':tempo.append((t, e.tempo))
            self.assertEqual(tempo, [(0, 500000), (8640, 600000)]); self.assertEqual(N.cand_rows(p, sj, None), rows)


class NoteEnds(unittest.TestCase):
    """notefit/ends.py: hold and release put into a part with the exact Sampler are read back from its sound."""
    F = PIPE / "fixtures/sampler"; setUp = LogicSampler.setUp

    def part(self):
        P = object.__new__(self.S.Part); P.clock, P.zones, P.map = self.clock, self.zones, self.map; P.bar = self.clock.bar; return P

    def read(self, hold, release, noise=0.):
        import stage_notefit as F
        from notefit import ends
        P = self.part(); keys = sorted({(r[2], r[3]) for r in self.d['rows']}); rng = np.random.default_rng(5); rows = []; t = 960
        while t < 4 * P.bar - 1900:
            k, v = keys[rng.integers(len(keys))]; n = int(rng.integers(200, 700)); rows.append((t, t + n, k, v)); t += n + int(rng.integers(100, 1500))
        size = self.clock.sample(4 * P.bar - 1) + 1
        y = self.S.render(self.clock, F.lengthen(rows, hold, self.clock), self.zones, self.map, size, release, mono=True)
        x = self.S.resample_poly(y, 1, 2); x = x + noise * np.sqrt(np.mean(x ** 2)) * rng.standard_normal(len(x))
        return ends.read(P.held, x, self.clock, rows, [(0., len(x) / 22050)], draws=40)

    def test_known_hold_and_release_are_read_back_and_told_apart(self):
        for hold, release in ((0., .144), (.25, .046), (.25, .5)):
            with self.subTest(hold=hold, release=release):
                r = self.read(hold, release, noise=.01)
                self.assertAlmostEqual(r['hold'], hold, delta=.03); self.assertLess(abs(np.log(r['release'] / release)), np.log(1.25))

    def test_nothing_is_guessed(self):
        from notefit import ends
        P = self.part(); k, v = self.d['rows'][0][2:]
        r = ends.read(P.held, np.zeros(22050 * 4), self.clock, [(960, 1920, k, v)] * 1, [(0., 4.)])
        self.assertIsNone(r['hold']); self.assertIsNone(r['release']); self.assertIn('fewer than 5 notes', r['why'])

    def test_a_longer_note_yields_where_the_front_end_cuts_it(self):
        import stage_notefit as F
        rows = [(0, 480, 40, 80), (960, 1440, 40, 80), (1920, 2400, 43, 80)]
        out = F.lengthen(rows, 10., self.clock)
        self.assertEqual(out[0], (0, 960, 40, 80)); self.assertGreater(out[1][1], 1920)          # next strike of the same key
        self.assertEqual(F.lengthen(rows, 10., self.clock, cap=1)[1], (960, 1920, 40, 80))      # one voice
        self.assertEqual(F.lengthen(rows, 0., self.clock), rows)

    def test_onsets_keys_and_velocities_never_change(self):
        import stage_notefit as F
        out = F.lengthen(self.d['rows'], .3, self.clock)
        self.assertEqual([(a, k, v) for a, b, k, v in out], [(a, k, v) for a, b, k, v in sorted(map(tuple, self.d['rows']))])


class PackageFiles(unittest.TestCase):
    """Save As moves the save preview (LB-29) and removes Logic's Autosave folder (LB-30); nothing else may change."""

    def test_only_the_save_preview_is_ignored(self):
        import package_files
        with tempfile.TemporaryDirectory() as d:
            pkg = Path(d) / 'Song.logicx'
            alt = pkg / 'Alternatives' / '000'
            alt.mkdir(parents=True)
            for name, data in (('ProjectData', b'p'), ('MetaData.plist', b'm'), ('PreviewMovie.mp4', b'v')):
                (alt / name).write_bytes(data)
            before = package_files.files(pkg)
            (alt / 'PreviewMovie.mp4').unlink()
            self.assertEqual(package_files.files(pkg), before)
            (alt / 'ProjectData').write_bytes(b'p2')
            self.assertNotEqual(package_files.files(pkg), before)
            (alt / 'ProjectData').write_bytes(b'p')
            (alt / 'MetaData.plist').write_bytes(b'm2')
            self.assertNotEqual(package_files.files(pkg), before)
            (alt / 'MetaData.plist').write_bytes(b'm')
            (alt / 'Extra.plist').write_bytes(b'x')
            self.assertNotEqual(package_files.files(pkg), before)
            (alt / 'Extra.plist').unlink()
            (pkg / 'Media').mkdir()
            (pkg / 'Media' / 'PreviewMovie.mp4').write_bytes(b'v')
            self.assertNotEqual(package_files.files(pkg), before)
            (pkg / 'Media' / 'PreviewMovie.mp4').unlink()
            (alt / 'Autosave').mkdir()
            for name in ('2026-12-19 17:37:30Z.songData', '.dummy'):
                (alt / 'Autosave' / name).write_bytes(b'a')
            self.assertEqual(package_files.files(pkg), before)  # Logic's 30 s autosave while open (LB-30)
            shutil.rmtree(alt / 'Autosave')
            self.assertEqual(package_files.files(pkg), before)  # and Save As removes it
            (pkg / 'Media' / 'Autosave').mkdir()
            (pkg / 'Media' / 'Autosave' / 'x').write_bytes(b'a')
            self.assertNotEqual(package_files.files(pkg), before)

if __name__ == '__main__':
    unittest.main()
