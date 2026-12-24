"""Automatic level step (no song constants). Reads the last attempt's per-part bounces and level errors (stem-RMS
relative, score.json) and writes the next plan.
The Limiter only catches peaks: Output Level CEIL (-1 dB) and Gain 0, never driven harder to gain level. Levels come only
from the stock Gain plug-in after the Limiter (linear, so the next bounce is the current one scaled):
every part goes to the highest common level T in [-0.45,-0.15] dB whose summed peak <= SAFE; if none fits, parts stay
at -0.15 dB and the plan gets '_master': ONE peak-only Limiter on the output (Output -1 dB, Gain +1: unity below the ceiling, LB-18), with its gain
reduction predicted offline (limiter model) for the report (DONE_CRITERIA 'A-C master bus'). A plan whose Limiter is not yet at (CEIL, 0) is moved there and
the expected level change CEIL-(ceil+gain) is taken out of the trim (approximate; the next pass is exact).
argv: plan_in run_dir plan_out"""
import sys,json
from pathlib import Path
import numpy as np, soundfile as sf
CEIL=-1.0;POST=(-20.,20.);SAFE=.995
MASTER=dict(ceil=-1.0,gain=1.0);MASTER_LOOK=2.;SR_BOUNCE=44100   # Logic Limiter defaults: Lookahead 2 ms
clamp=lambda v,r:min(max(v,r[0]),r[1])
def step(p,lv,X):
    """p: plan, lv: {part: level error dB}, X: {part: bounce samples}. Returns (new plan, info)."""
    p=json.loads(json.dumps(p));shift={};keep={r for r in lv if p[r].get('untouched')}   # unfitted parts: in the sum as they are, never trimmed
    for r in lv:
        q=p[r]
        if q['ceil'] is not None and (q['ceil'],q['gain'])!=(CEIL,0.):
            shift[r]=CEIL-(q['ceil']+q['gain']);q['ceil'],q['gain']=CEIL,0.
        else:shift[r]=0.
    peak=lambda T:float(np.abs(sum(X[r]*(1. if r in keep else 10**((T-e)/20)) for r,e in lv.items())).max())
    T=next((t/100 for t in range(-15,-46,-1) if peak(t/100)<=SAFE),None)
    master=T is None
    if master:T=-.15   # levels stay stem-matched; ONE peak-only master Limiter catches the sum (DONE_CRITERIA 'A-C master bus')
    old={r:p[r].get('post',0.) for r in lv}
    for k in range(1 if master else 200):  # Gain steps are 0.1 dB: lower the common level by a step until the rounded plan's exact peak fits
        dd={}
        for r,e in lv.items():
            if r in keep:dd[r]=0.;continue
            p[r]['post']=round(clamp(old[r]+T-k/10-e-shift[r],POST),1);dd[r]=p[r]['post']-old[r]+shift[r]
        pre=sum(X[r]*10**(dd[r]/20) for r in lv);ex=float(np.abs(pre).max())
        if ex<=SAFE:break
    p.pop('_master',None);info=dict(mode='trim',level=T,exactPeak=ex,exact=not any(shift.values()),predictedLevels={r:round(e+dd[r],3) for r,e in lv.items()})
    if master:
        from common import gr_stats,master_trim
        from notefit import limiter
        post=np.stack([limiter.limit(pre[:,c],master_trim(MASTER),MASTER['ceil'],look_ms=MASTER_LOOK) for c in range(pre.shape[1])],1)
        p['_master']=dict(MASTER,predictedGR=gr_stats(pre,post,SR_BOUNCE));info['master']=p['_master']
    return p,info
if __name__=='__main__':
    pin,run,pout=map(Path,sys.argv[1:4])
    p=json.loads(pin.read_text());lv=json.loads((run/'score.json').read_text())['AC']['levels']
    names=json.loads((run/'parts.json').read_text())
    X={r:sf.read(str(run/(names[r]+'.wav')),always_2d=True)[0] for r in lv}
    p,info=step(p,lv,X);pout.write_text(json.dumps(p,indent=1))
    print(json.dumps(dict(info,plan={r:(v['eq'],v['ceil'],v['gain'],v.get('post',0.)) for r,v in p.items() if r!='_master'})),flush=True)
