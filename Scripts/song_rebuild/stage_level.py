"""Automatic level step (no song constants). Reads the last attempt's per-part bounces and level errors (stem-RMS
relative, score.json) and writes the next plan.
The Limiter only catches peaks: Output Level CEIL (-1 dB) and Gain 0, never driven harder to gain level. Levels come only
from the stock Gain plug-in after the Limiter (linear, so the next bounce is the current one scaled):
every part goes to the highest common level T in [-0.45,-0.15] dB whose summed peak <= SAFE; if none fits, T is lowered
until it does (the level check then reports the miss). A plan whose Limiter is not yet at (CEIL, 0) is moved there and
the expected level change CEIL-(ceil+gain) is taken out of the trim (approximate; the next pass is exact).
argv: plan_in run_dir plan_out"""
import sys,json
from pathlib import Path
import numpy as np, soundfile as sf
CEIL=-1.0;POST=(-20.,20.);SAFE=.995
clamp=lambda v,r:min(max(v,r[0]),r[1])
def step(p,lv,X):
    """p: plan, lv: {part: level error dB}, X: {part: bounce samples}. Returns (new plan, info)."""
    p=json.loads(json.dumps(p));shift={}
    for r in lv:
        q=p[r]
        if q['ceil'] is not None and (q['ceil'],q['gain'])!=(CEIL,0.):
            shift[r]=CEIL-(q['ceil']+q['gain']);q['ceil'],q['gain']=CEIL,0.
        else:shift[r]=0.
    peak=lambda T:float(np.abs(sum(X[r]*10**((T-e)/20) for r,e in lv.items())).max())
    T=next((t/100 for t in range(-15,-46,-1) if peak(t/100)<=SAFE),None)
    if T is None:
        lo,hi=-60.,-.45
        for _ in range(40):
            m=(lo+hi)/2
            if peak(m)<=SAFE:lo=m
            else:hi=m
        T=lo
    old={r:p[r].get('post',0.) for r in lv}
    for k in range(200):  # Gain steps are 0.1 dB: lower the common level by a step until the rounded plan's exact peak fits
        dd={}
        for r,e in lv.items():
            p[r]['post']=round(clamp(old[r]+T-k/10-e-shift[r],POST),1);dd[r]=p[r]['post']-old[r]+shift[r]
        ex=float(np.abs(sum(X[r]*10**(dd[r]/20) for r in lv)).max())
        if ex<=SAFE:break
    return p,dict(mode='trim',level=T,exactPeak=ex,exact=not any(shift.values()),predictedLevels={r:round(e+dd[r],3) for r,e in lv.items()})
if __name__=='__main__':
    pin,run,pout=map(Path,sys.argv[1:4])
    p=json.loads(pin.read_text());lv=json.loads((run/'score.json').read_text())['AC']['levels']
    names=json.loads((run/'parts.json').read_text())
    X={r:sf.read(str(run/(names[r]+'.wav')),always_2d=True)[0] for r in lv}
    p,info=step(p,lv,X);pout.write_text(json.dumps(p,indent=1))
    print(json.dumps(dict(info,plan={r:(v['eq'],v['ceil'],v['gain'],v.get('post',0.)) for r,v in p.items()})),flush=True)
