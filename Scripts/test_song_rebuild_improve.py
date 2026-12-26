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

    def test_protected_edit_rejects_global_bass_and_mix_changes(self):
        import shutil
        home = self.root/'intentional'
        score = build(home,BARS)
        line = next(l for l in score.lines if l.role=='bass')
        before = self.root/'immediate'
        before.mkdir()
        for l in score.lines:
            shutil.copyfile(self.song/'stems'/STEM[l.role],before/(l.name+'.wav'))
        shutil.copyfile(self.song/'Mix.wav',before/'Mix.wav')
        after = self.root/'global'
        shutil.copytree(before,after)
        improve.put_json(home/'edits.json',dict(requests=[dict(changes=[dict(region=line.region,after=line.rows[-1])])]))
        self.assertTrue(improve.preserved(home,before,after,score))
        for name in ('Mix',line.name):
            path = after/(name+'.wav')
            with sf.SoundFile(path,'r+') as f:f.write(np.ones((10,2))*.25)
            self.assertFalse(improve.preserved(home,before,after,score))
            shutil.copyfile(before/path.name,path)

    def test_stream_boundaries_and_isolation_restore(self):
        path = self.root/'stream.wav'
        sf.write(path,np.random.default_rng(21).normal(0,.04,(190003,2)),48000)
        source = improve.inventory.audio(path)
        self.assertTrue(np.array_equal(improve.read_audio(source,22050,mono=True),improve.common.audio(path)))
        self.assertTrue(np.array_equal(improve.read_audio(source,11025),improve.inventory.decode(source,11025)))
        mode = path.stat().st_mode
        with self.assertRaises(TimeoutError):
            with improve.disconnected([path]):
                self.assertEqual(path.stat().st_mode & 0o777,0)
                raise TimeoutError()
        self.assertEqual(path.stat().st_mode,mode)

    def test_clock_plan_and_combined_memory(self):
        from unittest.mock import patch
        import os
        clock = self.truth.clock
        changes,wanted = improve.tempo_plan([dict(tick=0,bpm=90),dict(tick=39000,bpm=80)],clock)
        self.assertIn('tempo_delete',{c['field'] for c in changes})
        self.assertIn('tempo_add',{c['field'] for c in changes})
        self.assertEqual(wanted[0]['bpm'],60e6/clock.tempi[0])
        pid = os.getpid()
        with patch.object(improve.subprocess,'check_output',return_value=f'{pid} 1 100 python\n81 {pid} 300 scorer\n82 1 400 /App/Logic Pro\n83 81 200 child'):
            self.assertEqual(improve.resident(),1000*1024)

    def test_candidate_note_readback_and_study(self):
        from Scripts.test_song_rebuild_edits import Server
        from unittest.mock import patch
        import project_edits
        root = self.root/'copy-test'
        score = build(root,BARS)
        server = Server(score,[])
        project = server.project(root/'Original.logicx')
        line = score.lines[0]
        bar = score.clock.bar_at(line.rows[0][0])+1
        for restart in range(3):
            proposal = next(improve.note_choices(score,line,bar,restart,set()))
            self.assertNotEqual(proposal['before'],proposal['after'])
        improve.put_json(root/'edit.json',{})
        version = improve.version(root,self.root/'new-copy',proposal)
        expected = improve.unattended.read_score(version)
        self.assertEqual((version/'Edit Study.mid').read_bytes(),improve.midi.smf(improve.probe.study(expected,{})[0]))
        dest = root/'Changed.logicx'
        with patch.object(project_edits,'effects',return_value=[]):
            improve.apply_copy(server,project,dest,score,expected)
        rows,_ = project_edits.notes(read_json(project_edits.data(dest)),line.region)
        self.assertEqual(sorted(r[:4] for r in rows),sorted((38400+a,b-a,k,v) for a,b,k,v in expected.lines[0].rows))

    def test_qualification_rejects_silent_and_level(self):
        from unittest.mock import patch
        import shutil
        root = self.root/'qualify'
        root.mkdir()
        source = improve.inventory.collect(self.song/'Mix.wav',self.song/'stems')
        for l in self.truth.lines:
            shutil.copyfile(self.song/'stems'/STEM[l.role],root/(l.name+'.wav'))
        with patch.object(improve.schedule,'audit_mix'),patch.object(improve.common,'edit_gate',return_value=[]):
            line = self.truth.lines[0]
            path = root/(line.name+'.wav')
            samples,sr = sf.read(path)
            sf.write(path,0*samples,sr)
            result = improve.qualification_checks(self.build,root,self.truth,source,[])
            self.assertFalse(result['passes'])
            self.assertIn('silent_note',result['frontEndFailures'])
            self.assertIn(line.name,result['levelFailures'])

    def test_alias_and_split_groups(self):
        import shutil
        song = self.root/'aliases'
        shutil.copytree(self.song,song)
        (song/'stems/Keyboard.wav').rename(song/'stems/Piano.wav')
        source = improve.inventory.collect(song/'Mix.wav',song/'stems')
        score,_,_,parts = improve.load_parts(self.build,song,source)
        self.assertEqual(parts['keyboard']['stem'].name,'Piano.wav')
        line = next(l for l in score.lines if l.role=='keyboard')
        split = replace(score,lines=(*score.lines,replace(line,region='Pad',name='Pad')))
        _,_,stems = improve.strict_parts(split,source)
        self.assertEqual(len(stems),3)
        self.assertIn(next(iter(improve.unattended.stem_passes(split))),{s['id'] for s in stems})

    def test_busy_retry_reuses_preflight(self):
        from unittest.mock import patch
        from Scripts.score_rebuild.storage import put_json
        folder = self.root/'busy'
        calls = []
        def busy(home,kind,name,**kwargs):
            calls.append(name)
            if len(calls)==1:raise Refuse('host_busy')
            put_json(home/'Host'/kind/name/'host.json',dict(completed=True,reopenedWithBankDetached=True))
        with patch.object(improve.unattended,'one_session',busy):
            with self.assertRaisesRegex(Refuse,'host_busy'):improve.attempt(folder,'arrangement','a')
            improve.attempt(folder,'arrangement','a')
        self.assertEqual(calls,[calls[0]]*2)

    def test_rank_prioritizes_structure_and_the_single_worst_bar(self):
        def rank(values, cost=1, structural=False):
            bars = [dict(number=i+1,worstRatio=x,failed=['silence'] if structural else ['short_db'] if x>1 else []) for i,x in enumerate(values)]
            return improve.rank(dict(comparisons=[dict(id='mix',failed=[],worstRatio=0,bars=bars)]),cost)
        self.assertLess(rank([4]),rank([1],structural=True))
        self.assertLess(rank([2,2]),rank([2.1,0]))
        self.assertLess(rank([2]),rank([2,1.1]))
        self.assertLess(rank([2,1.1],9),rank([2,1.2],1))
        self.assertLess(rank([2],1),rank([2],2))

    def test_journal_recovers_lost_response_and_refuses_partial_or_stale_attempt(self):
        from unittest.mock import patch
        from Scripts.score_rebuild.storage import put_json
        import shutil
        folder = self.root/'lost'
        shutil.copytree(self.build,folder)
        calls = []
        def lost(home,kind,name,**kwargs):
            calls.append(name)
            put_json(home/'Host'/kind/name/'host.json',dict(completed=True,reopenedWithBankDetached=True))
            raise TimeoutError()
        with patch.object(improve.unattended,'one_session',lost):
            with self.assertRaises(TimeoutError):improve.attempt(folder,'arrangement','input')
            path = improve.attempt(folder,'arrangement','input')
            self.assertEqual(calls,[path.name])
            with self.assertRaisesRegex(Refuse,'stale_target'):improve.attempt(folder,'arrangement','other')
            (path/'host.json').unlink()
            with self.assertRaisesRegex(Refuse,'uncertain_attempt'):improve.attempt(folder,'arrangement','input')
            self.assertEqual(calls,[path.name])

    def test_sound_search_changes_only_the_selected_zone_and_checks_memory(self):
        line = next(l for l in self.truth.lines if l.role=='bass')
        zones,_ = improve.instruments.load(*improve.runner.program_files(self.build,line))
        altered = improve.adjust(zones,dict(parameter='shelf',step=3,zone=0))
        self.assertFalse(np.array_equal(zones[0].wave,altered[0].wave))
        self.assertTrue(all(a is b for a,b in zip(zones[1:],altered[1:])))
        with self.assertRaisesRegex(Refuse,'resource_exhausted'):improve.memory(8*1024**3+1)

    def test_checkpoint_after_twenty_four_even_without_gain(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        line = next(l for l in self.truth.lines if l.role=='bass')
        voice = SimpleNamespace(rows=list(line.rows),protected=set(),triggers=set(),P=SimpleNamespace(clock=self.truth.clock),
                                attempt=Mock(return_value=None),candidates=lambda j:(('force',[(*line.rows[0][:3],v)]) for v in range(1,52)))
        checkpoints = []
        self.assertEqual(improve.visit(voice,0,checkpoint=checkpoints.append),(51,None))
        self.assertEqual(checkpoints,[24,48])
        voice.protected.add(line.rows[-1])
        self.assertEqual(improve.visit(voice,0),(0,None))

    def test_quiet_or_missing_inputs_and_forged_pass_cannot_advance(self):
        import shutil
        song = self.root/'incomplete'
        shutil.copytree(self.song,song)
        (song/'stems/Keyboard.wav').unlink()
        with self.assertRaisesRegex(Refuse,'incomplete_part'):
            improve.run(self.build,song,self.root/'missing',visits=0,say=lambda *_:None)
        from Scripts.score_rebuild.storage import digest
        wav = self.song/'Mix.wav'
        report = {'pass':True,'scorerVersion':'instrumental-v1+issue1750',
                  'comparisons':[dict(id='mix',renderHash=digest(wav),failed=[],bars=[dict(number=1,failed=['level_lu'])])]}
        with self.assertRaisesRegex(Refuse,'invalid_measurement'):
            improve.validate_matrix(report,dict(mix=wav),1)

    def test_held_out_sections_keep_dynamics_and_stereo_metrics_private(self):
        line = self.truth.lines[0]
        report = dict(referenceHash='abc',referenceClass='matched_stem_sum',comparisons=[
            dict(id=line.name,renderHash='xyz',failed=[],bars=[dict(number=1,levelLU=.2,balanceDB=.4,shortDB=1.,failed=[])])])
        summary = improve.by_section(self.truth,report)
        self.assertEqual(summary[0]['role'],line.role)
        self.assertEqual(summary[0]['section'],'Opening')
        self.assertEqual(summary[0]['bars'][0]['balanceDB'],.4)
        self.assertNotIn(str(self.root),json.dumps(summary))

    def test_cycle_retains_best_after_three_stalls_and_replays_without_a_second_write(self):
        from unittest.mock import patch
        from Scripts.score_rebuild.storage import put_json, digest
        import shutil
        base = self.root/'populated'
        shutil.copytree(self.build,base)
        (base/'Arrangement.mid').write_bytes(improve.midi.smf(self.wrong))
        put_json(base/'settings.json',improve.runner.revision())
        original = base/'Host/arrangement/0'
        original.mkdir(parents=True)
        project = original/(read_json(base/'request.json')['project']+'.logicx')
        project.mkdir()
        def bounce(root):
            for l in self.truth.lines:
                shutil.copyfile(self.song/'stems'/STEM[l.role],root/(l.name+'.wav'))
            shutil.copyfile(self.song/'Mix.wav',root/'Mix.wav')
        bounce(original)
        out = self.root/'job'
        put_json(out/'current.json',dict(accepted='prior'))
        calls = []
        def session(home,kind,name,**kwargs):
            calls.append(name)
            root = home/'Host'/kind/name
            bounce(root)
            put_json(root/'host.json',dict(completed=True,reopenedWithBankDetached=True,referenceDetached=True))
        def scores(job):
            def cell(name,path):
                bars = [dict(number=i+1,failed=['short_db'] if i==2 else [],worstRatio=2 if i==2 else 0) for i in range(len(BARS))]
                return dict(id=name,renderHash=digest(Path(path)),failed=[],worstRatio=0,bars=bars)
            return [{'pass':False,'referenceHash':'frozen','referenceClass':'matched_stem_sum','scorerVersion':'instrumental-v1+issue1750',
                     'comparisons':[cell(k,v) for k,v in m.items()]} for m in job['runs']]
        def coordinate(folder,result,restart):
            yield dict(part='Bass',bar=3,parameter='shelf',step=restart+1)
        with patch.object(improve,'wav_clock',return_value=self.truth.clock),patch.object(improve,'resident',return_value=1024), \
             patch.object(improve,'check_run',return_value={'digest':'same'}),patch.object(improve,'scorer_path',return_value=Path(__file__).resolve()), \
             patch.object(improve,'strict_scores',scores),patch.object(improve,'coordinates',coordinate),patch.object(improve.unattended,'one_session',session), \
             patch.object(improve,'run',return_value=dict(midi=str(base),corrections={})),patch.object(improve,'corrected',return_value=base):
            for _ in range(2):
                result = improve.cycle(base,self.song,out,project)
                self.assertEqual((result['status'],result['restarts'],result['publish']),('fidelity_unmet',3,False))
                self.assertEqual(len(calls),4)
                self.assertEqual(result['best']['failures'][0]['bar'],3)
                self.assertTrue((Path(result['best']['folder'])/'Arrangement.mid').exists())
                self.assertEqual(read_json(out/'current.json'),{'accepted':'prior'})

            # Every completed region is resumable even on a short final batch.
            checkpoints = list(out.glob('Jobs/*/Regions/*.json'))
            self.assertEqual(len(checkpoints),3)
            for path in checkpoints:
                record = read_json(path)
                self.assertEqual(record['remaining'],[])
                self.assertEqual(record['best'],result['best'])
                self.assertEqual(record['failures'],result['best']['failures'])
                self.assertEqual(record['rendered'],1)
            improve.save(path,dict(record,cursor=2))
            with self.assertRaisesRegex(Refuse,'stale_checkpoint'):
                improve.cycle(base,self.song,out,project)

    def test_replay_never_rewrites_a_prior_midi_revision(self):
        out = self.root/'immutable'
        def run():return improve.run(self.build,self.song,out,visits=0,say=lambda *_:None)
        first = run()
        path = next(Path(first['midi']).glob('*.mid'))
        snapshot = lambda:(path.stat().st_ino,path.stat().st_mtime_ns,path.read_bytes())
        saved = snapshot()
        self.assertEqual(run()['midi'],first['midi'])
        self.assertEqual(snapshot(),saved)
        path.write_bytes(b'changed')
        with self.assertRaises(Refuse):run()
        self.assertEqual(path.read_bytes(),b'changed')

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
