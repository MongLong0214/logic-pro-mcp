"""python -m unittest notefit.test_core (PYTHONPATH as run.py)."""
import unittest
import numpy as np
from notefit.core import project,release_cap,NORMS,pedal,sounding,legato,stem_stop,prior,snap,nnls_kl,vel_of_gain,GRID
from Scripts.score_rebuild.dynamics import VELOCITY
BAR=3840
class T(unittest.TestCase):
    def test_legato_never_past_next_onset_or_shorter(self):
        rows=[(0,100,40,64),(0,300,47,64),(960,1000,41,64),(5000,5100,42,64)]
        for al in (0,.25,.5,1):
            out=legato(rows,al,BAR)
            for (a,b,k,v),(a1,b1,k1,v1) in zip(rows,out):
                self.assertEqual((a,k,v),(a1,k1,v1));self.assertGreaterEqual(b1,b)
                nxt=min([x[0] for x in rows if x[0]>a],default=None)
                if nxt is not None and b<nxt:self.assertLessEqual(b1,nxt)
        self.assertEqual(legato(rows,1,BAR)[0][1],960)
    def test_legato_stops_where_the_stem_is_silent(self):
        from types import SimpleNamespace
        sr=22050;clock=SimpleNamespace(seconds=lambda t:t/1920);rows=[(0,960,60,80),(7680,8640,62,80)]   # half a second, next onset at 4 s
        t=np.arange(5*sr)/sr;tone=lambda *iv:sum(np.where((t>=a)&(t<b),.2*np.sin(2*np.pi*440*t),0) for a,b in iv).astype('f')
        cut=tone((0,.5),(4,4.5));held=tone((0,4),(4,4.5))
        self.assertEqual(legato(rows,1.,BAR)[0][1],7680)                                    # without the rule it rings on
        end=legato(rows,1.,BAR,stop=stem_stop(cut,cut,clock))[0][1]
        self.assertGreaterEqual(end,960);self.assertLess(clock.seconds(end),.56)              # stem stops: so does the note
        self.assertEqual(legato(rows,1.,BAR,stop=stem_stop(held,held,clock))[0][1],7680)      # a held stem is still followed
        self.assertEqual(legato(rows,0.,BAR,stop=stem_stop(cut,cut,clock)),rows)              # nothing is shortened
        # masked by a loud mix = silent by the same rule; the part's own silence decides, not the mix level
        loud=cut+tone((0,5))*4;self.assertLess(clock.seconds(legato(rows,1.,BAR,stop=stem_stop(cut,loud,clock))[0][1]),.56)
    def test_legato_mono_stays_mono(self):
        rows=[(i*480,i*480+100,40+i,80) for i in range(8)]
        out=sorted(legato(rows,1,BAR))
        self.assertTrue(all(b<=a2 for (a,b,*_),(a2,*_) in zip(out,out[1:])))
    def test_legato_grid_and_cap(self):
        out=legato([(0,100,40,64),(10*BAR,10*BAR+10,40,64)],.5,BAR)
        self.assertEqual(out[0][1]%GRID,0);self.assertLessEqual(out[0][1],100+2*BAR)
    def test_prior_zero_when_unchanged(self):
        r=[(0,100,1,1)];self.assertEqual(prior(r,r),0.);self.assertGreater(prior(r,[(0,400,1,1)]),0)
    def test_snap_and_velocity_inverse(self):
        self.assertEqual(snap(61),64);self.assertEqual(snap(200),127);self.assertEqual(snap(2),8)
        for v in (20,64,100):self.assertLessEqual(abs(vel_of_gain(VELOCITY[v])-v),1)
    def test_nnls_recovers_and_zeroes(self):
        rng=np.random.default_rng(0);T=rng.random((3,200))+.01;w=np.array([2.,.5,0.])
        est=nnls_kl(w@T,T,iters=2000);self.assertTrue(np.allclose(est[:2],w[:2],rtol=.05));self.assertLess(est[2],.05)
    def test_pedal_onset_sustains_to_next_onset_only(self):
        rows=[(0,100,60,64),(0,200,64,64),(960,1000,62,64)]
        iv=pedal(rows,'onset',BAR);out=sounding(rows,iv)
        self.assertEqual([b for a,b,*_ in out],[960,960,1000])
        self.assertEqual(sounding(rows,pedal(rows,'none',BAR)),rows)
    def test_pedal_bar_lifts_at_bar_line(self):
        rows=[(0,100,60,64),(BAR+10,BAR+100,62,64)]
        self.assertEqual([b for a,b,*_ in sounding(rows,pedal(rows,'bar',BAR))],[BAR,2*BAR])
    def test_project_feasible(self):
        for fam in NORMS:
            v=project([-20,1,3,64,127,200],fam);b=NORMS[fam]['bands']
            self.assertGreaterEqual(min(v),8);self.assertLessEqual(max(v),127)
            self.assertLessEqual(max(v)-min(v),b['vel_range']['p99']);self.assertLessEqual(len(set(v)),17)
    def test_release_cap_from_decay(self):
        sr=1000;t=np.arange(10*sr)/sr;x=np.zeros_like(t)
        offs=[1.,3.,5.,7.]
        for o in offs:x[(t>=o-.5)&(t<o)]=1;x[(t>=o)&(t<o+1)]=10**(-(t[(t>=o)&(t<o+1)]-o)*60/.5/20)  # RT60 .5 s
        cap,n=release_cap(x,offs,[(0,10)],sr);self.assertEqual(n,4);self.assertAlmostEqual(cap,.5,delta=.08)
    def test_fx_stem_is_scored_for_effects(self):
        import tempfile
        from pathlib import Path
        from dv11 import stem_path
        with tempfile.TemporaryDirectory() as d:
            d=Path(d);(d/'FX.wav').write_bytes(b'');(d/'Bass.wav').write_bytes(b'')
            self.assertEqual(stem_path(d,'effects'),d/'FX.wav');self.assertEqual(stem_path(d,'bass'),d/'Bass.wav')
            (d/'Effects.wav').write_bytes(b'');self.assertEqual(stem_path(d,'effects'),d/'Effects.wav')
    def test_unchanged_part_is_the_native_render(self):
        from notefit.core import unchanged
        rows=[(0,480,40,80),(480,960,42,90)]
        self.assertTrue(unchanged(rows,list(reversed(rows)),[],0.))
        self.assertFalse(unchanged(rows,[(0,480,40,81),rows[1]],[],0.))   # velocity changed
        self.assertFalse(unchanged(rows,rows,[(0,960)],0.))               # pedal added
        self.assertFalse(unchanged(rows,rows,[],.144))                    # release changed
    def test_r0_calibration_bisects_to_the_zero_crossing_and_env_sets_it(self):
        import os
        from notefit.calib_r0 import bisect
        from notefit.templates import r0_setting
        self.assertAlmostEqual(bisect(lambda r:20*np.log10(r/.0134)),.0134,delta=.0005)
        old=os.environ.pop('NOTEFIT_R0',None)
        try:
            self.assertEqual(r0_setting(),.005)
            os.environ['NOTEFIT_R0']='0.011';self.assertEqual(r0_setting(),.011)
        finally:
            os.environ.pop('NOTEFIT_R0',None)
            if old is not None:os.environ['NOTEFIT_R0']=old
    def test_r0_is_calibrated_by_default_and_override_wins(self):
        from notefit.calib_r0 import choose
        calls=[]
        def cal():calls.append(1);return .0134,{'drums':0.}
        self.assertEqual(choose(None,cal,[]),dict(R0=.0134,source='calibrated',perRole={'drums':0.}));self.assertEqual(len(calls),1)
        self.assertEqual(choose('0.011',cal,['missing.wav']),dict(R0=.011,source='override'));self.assertEqual(len(calls),1)
        with self.assertRaises(SystemExit):choose('',cal,['Drums.wav'])
    def test_rule5_proof_and_note_fit_take_r0_from_the_same_resolver(self):
        import inspect
        from pathlib import Path
        from notefit import calib_r0
        here=Path(calib_r0.__file__).resolve().parent
        fit=(here.parent/'stage_notefit.py').read_text();proof=(here/'validate_templates.py').read_text()
        self.assertIn('calib_r0.resolve(folder,song_dir,native,TPL)',fit)
        self.assertIn('calib_r0.resolve(folder,sys.argv[4],sys.argv[5],man)',proof)
        self.assertNotIn('calib_r0.choose(',fit+proof)   # no second R0 path
        self.assertIn('native',inspect.signature(calib_r0.resolve).parameters)
if __name__=='__main__':unittest.main()
