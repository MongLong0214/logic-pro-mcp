from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0,str(Path(__file__).resolve().parent))
from stock_calibrate import alternate, rank
from stock_eval import freeze, summary
from stock_trials import portion, note_spans, read
from rank_stock import write


class SelectionTests(unittest.TestCase):
    def test_tied_dry_query_is_a_miss(self):
        self.assertEqual(rank({1:{'d0':0.},2:{'d0':1e-10}},1,'d0'),2)

    def test_transfer_preserves_percussion_keys(self):
        trial = dict(events=[[100,36,100],[200,36,0]])
        changed = alternate(trial,True)
        self.assertEqual(changed['events'],[[90,36,77],[180,36,0]])
        self.assertEqual(alternate(trial,False)['events'][0][1],38)

    def test_training_outlier_cannot_affect_improvement(self):
        def row(v):
            return dict(d0=v,mean=v,bands=0,quiet=False,passed=False,tolerance=False)
        result = summary([row(999),row(2),row(2)],[1,2],[row(0),row(3),row(3)])
        self.assertEqual(result['interval'],[1.,1.])
        self.assertAlmostEqual(result['relative'],1/3)

    def test_search_bars_never_count_as_held_passes(self):
        def row(ok):
            return dict(d0=1.,mean=1.,bands=24 if ok else 0,quiet=False,passed=ok,tolerance=ok)
        rows = [row(True)]*4+[row(False)]*2
        result = summary(rows,[4,5],rows)
        self.assertEqual((result['passing'],result['fraction'],result['acoustic'],result['bars']),(0,0,0,2))
        self.assertEqual(result['bands'],0)
        self.assertEqual((result['search']['passing'],result['search']['bars']),(4,4))

    def test_held_note_clips_to_bar(self):
        score = dict(clock=dict(meter=4,tempi=[500000]*2,starts=[0,2,4]))
        t = portion(dict(role='bass',rows=[[3800,4800,42,65]]),score,1)
        self.assertEqual(note_spans(t),[(0,11025)])

    def test_freeze_before_opening_reference(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            folder = root/'identity'/'bass'
            folder.mkdir(parents=True)
            for name,wet in [('base',.8),('clap',.9),('mos',.7)]:
                write(folder/(name+'.json'),dict(selected=list(range(20)),bank=list(range(22)),
                      rates={name:dict(dry=dict(top1=.95),wet=dict(top1=wet))}))
            freeze(root,['bass'])
            self.assertEqual(read(root/'frozen.json')['bass']['primary'],'clap')

    def test_two_window_controls(self):
        import numpy as np
        from stock_eval import spectral_windows
        x = np.random.default_rng(0).normal(0,.02,(48000,2))
        for gain in [0,3]:
            result = spectral_windows(x,x*10**(gain/20),[0,.5,1])
            self.assertEqual(result['upperBound'],2 if gain==0 else 0)
            np.testing.assert_allclose(result['windows'],gain,atol=.001)

    def test_repeat_alignment_does_not_fit_gain(self):
        import numpy as np
        from stock_eval import repeat_test
        x = np.random.default_rng(1749).normal(0,.1,44100)
        x[:100] = x[-100:] = 0
        y = np.roll(x,32)
        self.assertTrue(repeat_test([x],[y])['passed'])
        self.assertFalse(repeat_test([x],[y*.5])['passed'])

    def test_repeated_panel_and_family_exclusions(self):
        from types import SimpleNamespace
        import numpy as np
        from rank_stock import sha
        from stock_trials import Panel
        from stock_eval import compare_panel
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            trials = [dict(role='bass',bar=j+1,frames=22050,events=[[0,48,90],[21000,48,0]]) for j in range(2)]
            write(root/'panel.json',trials)
            write(root/'catalog.json',dict(patches=[dict(family=f,hash=str(i))
                  for i,f in enumerate(['bass','bass','synth','bass'])]))
            for take in ['first','second']:
                folder = root/take
                folder.mkdir()
                for i,freq in enumerate([110,220,330,0]):
                    x = (.1*np.sin(np.arange(44100)*freq*(2*np.pi/22050))).astype('<f4')
                    (folder/f'{i}.pcm').write_bytes(x.tobytes())
                    write(folder/f'{i}.json',dict(status='ok',sha=sha(x.tobytes())))
            panel = Panel(root)
            args = SimpleNamespace(workers=1,clap=None)
            result = compare_panel(panel,'bass',panel.samples('bass',2),'d0',args)
            self.assertEqual(result['unrestricted'][0],2)
            self.assertTrue(result['sameDistances'])
            self.assertEqual(result['excludedSilent'],[3])
            self.assertTrue(result['familyChanged'])
            write(root/'rank.json',result)

    def test_isolated_probe_requests_pacing_without_moving_the_note(self):
        from unittest.mock import patch
        import numpy as np
        from stock_coverage import probe

        pcm = np.zeros(22050, dtype='<f4')
        pcm[16538] = 1
        with patch('stock_coverage.render', return_value=[pcm]) as render:
            self.assertFalse(probe(None, {}, 48, {})['sounds'])
            trial, = render.call_args.args[2]
            self.assertEqual(trial['events'], [[0, 48, 96], [16538, 48, 0]])
            self.assertEqual(trial['frames'], 22050)
            self.assertTrue(trial.get('isolatedKeyProbe'))
            pcm[16537] = .01
            self.assertTrue(probe(None, {}, 48, {})['sounds'])

    def test_key_probe_counts_repeated_notes_without_counting_extensions(self):
        from stock_coverage import summarize
        line = dict(role='bass',rows=[[0,1,48,93],[1,2,49,87],[2,3,49,90]])
        row = summarize(line,7,{48:dict(sounds=True,sha='x'),49:dict(sounds=False),
                                50:dict(sounds=False,error='load')})
        self.assertEqual(row['dead'],[49])
        self.assertEqual(row['notesAtMissingKeys'],2)
        self.assertEqual(row['missing'],[49,50])

    def test_played_windows_use_velocity_and_elapsed_time_across_tempo_changes(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        import numpy as np
        from stock_coverage import audit
        from stock_report import report

        clock = dict(meter=4, starts=[0., 2., 6.], tempi=[500000, 1000000])
        rows = [[0, 960, 48, 40], [2880, 4800, 48, 40], [6720, 7680, 48, 90]]
        line = dict(role='bass', muted=False, rows=rows)

        def play(args, item, trials, index):
            trial, = trials
            self.assertTrue(trial['isolatedKeyProbe'])
            if trial['events'][0][2] == 90:
                raise ValueError('timeout')
            self.assertEqual(trial['events'], [[0, 48, 40], [33075, 48, 0]])
            pcm = np.zeros(trial['frames'], dtype='<f4')
            pcm[11025] = .5
            return [pcm]

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            args = SimpleNamespace(out=root, score=root/'score.json', library=root, played_notes=False)
            write(args.score, dict(score=dict(clock=clock, lines=[line])))
            write(root/'catalog.json', dict(patches=[dict(id='Bass')]))
            write(root/'bass-rank.json', dict(family=[0]))
            with patch('stock_coverage.index_samples'), patch('stock_coverage.probe',
                    return_value=dict(sounds=True, sha='x')), patch('stock_coverage.render', side_effect=play) as render:
                audit(args)
                render.assert_not_called()
                args.played_notes = True
                audit(args)
                audit(args)
                self.assertEqual(render.call_count, 2)
            self.assertEqual(read(root/'bass-0-coverage.json')['dead'], [])
            actual = read(root/'bass-0-played.json')
            self.assertEqual(actual['silent'], [0])
            self.assertEqual(actual['unmeasured'], [2])
            self.assertEqual(actual['total'], 3)
            (root/'identity').mkdir()
            write(root/'result.json', dict(proven=False, parts={}, d11={}))
            self.assertIn('| bass | 0 Bass | 2 | 3 | 1 | 1 |', list(report(root)))

    def test_played_windows_do_not_classify_unrenderable_durations_as_silence(self):
        from types import SimpleNamespace
        from stock_coverage import audit_played
        clock = dict(meter=4, starts=[0., 8., 16., 24.], tempi=[2000000] * 3)
        rows = [[0, 11520, 60, 80], [100, 100, 60, 80]]
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            audit_played(SimpleNamespace(out=root), dict(role='keys', rows=rows), clock, 0, {}, {})
            result = read(root/'keys-0-played.json')
            self.assertEqual(result['silent'], [])
            self.assertEqual(result['unmeasured'], [0, 1])

    def test_resume_checks_native_reference_before_reusing_scores(self):
        from types import SimpleNamespace
        from stock_eval import pin_references
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            native = root/'native'
            native.mkdir()
            args = SimpleNamespace(out=root, native=native, stems=root, accompaniment=root/'sum.wav')
            score = dict(lines=[dict(name='Bass', role='bass', muted=False)])
            for path in [root/'Bass.wav', args.accompaniment, native/'Mix.wav', native/'Bass.wav']:
                path.write_bytes(b'original')
            pin_references(args,score)
            pin_references(args,score)
            for path in [native/'Bass.wav', native/'Mix.wav', args.accompaniment, root/'Bass.wav']:
                path.write_bytes(b'changed')
                with self.assertRaises(ValueError):
                    pin_references(args,score)
                path.write_bytes(b'original')
            args.native = None
            with self.assertRaises(ValueError):
                pin_references(args,score)

    def test_freeze_only_controls_cannot_switch_peaq_on_resume(self):
        from stock_eval import pin_controls
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            pin_controls(root,False)
            pin_controls(root,False)
            with self.assertRaises(ValueError):
                pin_controls(root,True)

    def test_resume_keeps_same_take_after_interruption(self):
        from types import SimpleNamespace
        from unittest.mock import patch
        import numpy as np
        from stock_eval import validate
        with tempfile.TemporaryDirectory() as folder:
            args = SimpleNamespace(out=Path(folder),native=None,fx=None,peaq=False)
            line = dict(role='bass',rows=[[0,960,48,90]])
            score = dict(clock=dict(meter=4,tempi=[500000]*3,starts=[0,2,4,6]))
            panel = SimpleNamespace(items=[dict(hash='a')],bars=lambda role:[portion(line,score,0)],
                                    samples=lambda *args:[np.zeros(44100)])
            fit = dict(lag=0,gain=0,params=[0,0,0])
            rank = dict(first=0,baseline=0,allRows={0:fit})
            row = dict(d0=1.,mean=1.,bands=0,quiet=False,passed=False,tolerance=False)
            def run():
                return validate(args,panel,score,line,np.zeros(132300),rank,{})
            first = [np.full(44100,.25,dtype='<f4')]*3
            with patch('stock_eval.optimize',return_value=(fit,[])), \
                 patch('stock_eval.render',return_value=first) as renderer, \
                 patch('stock_eval.checks',side_effect=[[row]*3,[row]*3,InterruptedError()]):
                with self.assertRaises(InterruptedError):
                    run()
                renderer.assert_called_once()
            with patch('stock_eval.optimize',return_value=(fit,[])), \
                 patch('stock_eval.render',side_effect=AssertionError('rendered a new take')), \
                 patch('stock_eval.checks',return_value=[row]*3):
                run()
            for mode in ['baseline','dry','optimized']:
                np.testing.assert_array_equal(np.load(args.out/f'bass-{mode}.npy'),np.concatenate(first))

    def test_changed_take_rejected_even_at_same_size(self):
        from types import SimpleNamespace
        from unittest.mock import patch
        import numpy as np
        from stock_eval import validation_take
        with tempfile.TemporaryDirectory() as folder:
            args = SimpleNamespace(out=Path(folder))
            def load():
                return validation_take(args,dict(hash='preset'),[dict(frames=4)],{},'bass',1)
            with patch('stock_eval.render',return_value=[np.ones(4)]):
                load()
            (args.out/'bass-1-take.pcm').write_bytes(bytes(16))
            with self.assertRaisesRegex(ValueError,'changed input'):
                load()
