"""Automatic level/headroom step (no song constants). Reads the last attempt's per-part bounces and level errors
(stem-RMS relative, score.json) and writes the next plan.
Prediction: every part scaled to its target level (-0.15 dB; parts within +-0.45 dB keep their level) and, if limited,
clipped at its current output ceiling; then summed.
Headroom: if that sum exceeds 0.95, every active part's output ceiling is lowered by the same dB X (bisection on the
clip-simulated sum). Equal-dB reduction keeps gain reduction even across parts (a common absolute ceiling over-limits
high-crest parts such as drums). Ceiling = Limiter Output Level (Logic range -10..0 dB) + stock Gain after it for the rest.
Logic's Limiter Output Level is an output trim on the 0 dBFS-limited signal, so lowering a ceiling by k dB needs k dB more input gain.
Makeup: total input gain is split into Limiter Gain (Logic range -20..+20 dB) and Channel EQ master gain (pre-limiter).
Once the mix is clean, levels are set in closed form with a linear post-limiter Gain trim (exact prediction).
argv: plan_in run_dir plan_out"""
import sys,json,math
from pathlib import Path
import numpy as np, soundfile as sf
TARGET=-.15;TOL=.45;PEAK=.95
OUT=(-10.,0.);LGAIN=(-20.,20.);EQ=(-20.,20.);POST=(-20.,20.);LO=-.45;SAFE=.995
clamp=lambda v,r:min(max(v,r[0]),r[1])
pin,run,pout=map(Path,sys.argv[1:4])
p=json.loads(pin.read_text());res=json.loads((run/'score.json').read_text());lv=res['AC']['levels']
names=json.loads((run/'parts.json').read_text())
db=lambda v:20*math.log10(max(v,1e-9))
D={r:(0. if abs(e)<=TOL else TARGET-e) for r,e in lv.items()}
E={r:(p[r]['ceil']+p[r].get('post',0.) if p[r]['ceil'] is not None else None) for r in lv}
if not res['AC']['mixFailures']:
    # Closed form once the mix is clean: a post-limiter stock Gain trim is linear, so the next bounce is exactly
    # the current one scaled. Put every part at the highest common level T in [-0.45,-0.15] dB whose exact summed peak <= SAFE.
    X={r:sf.read(str(run/(names[r]+'.wav')),always_2d=True)[0] for r in lv}
    peak=lambda T:float(np.abs(sum(X[r]*10**((T-e)/20) for r,e in lv.items())).max())
    T=next((t/100 for t in range(-15,-46,-1) if peak(t/100)<=SAFE),None)
    if T is not None:
        dd={}
        for r,e in lv.items():
            q=p[r];old=q.get('post',0.);q['post']=round(clamp(old+T-e,POST),1);dd[r]=q['post']-old
        ex=float(np.abs(sum(X[r]*10**(dd[r]/20) for r in lv)).max());lev={r:round(e+dd[r],3) for r,e in lv.items()}
        pout.write_text(json.dumps(p,indent=1))
        print(json.dumps(dict(mode='trim',level=T,exactPeak=ex,predictedLevels=lev,plan={r:(v['eq'],v['ceil'],v['gain'],v.get('post',0.)) for r,v in p.items()})),flush=True)
        sys.exit(0)
ys={}
for r in lv:
    x,_=sf.read(str(run/(names[r]+'.wav')),always_2d=True);y=x*10**(D[r]/20)
    ys[r]=np.clip(y,-10**(E[r]/20),10**(E[r]/20)) if E[r] is not None else y
pk={r:float(np.abs(y).max()) for r,y in ys.items()}
def summed(X):
    g=10**(-X/20);return float(np.abs(sum(np.clip(y,-pk[r]*g,pk[r]*g) for r,y in ys.items())).max())
S=summed(0.);X=0.
if S>PEAK:
    lo,hi=0.,30.
    for _ in range(40):
        m=(lo+hi)/2
        if summed(m)<=PEAK:hi=m
        else:lo=m
    X=hi
for r in lv:
    q=p[r];post0=q.get('post',0.)
    total=(q['gain'] or 0.)+q['eq']+D[r]
    if X>0:
        e=db(pk[r])-X;ceil=clamp(e,OUT);post=clamp(e-ceil,POST)
        total+=(E[r] or 0.)-(ceil+post)  # Logic Limiter: Output Level (and Gain after it) scale the limited signal, so makeup = ceiling drop
        q['ceil'],q['post']=round(ceil,1),round(post,1)
    if q['ceil'] is not None:
        g=clamp(total,LGAIN);q['gain']=round(g,1);q['eq']=round(clamp(total-g,EQ),1)
    else:q['eq']=round(clamp(total,EQ),1)
pout.write_text(json.dumps(p,indent=1))
print(json.dumps(dict(predictedPeak=S,reduceDb=X,limitedPeak=summed(X),partPeaks=pk,plan={r:(v['eq'],v['ceil'],v['gain'],v.get('post',0.)) for r,v in p.items()})),flush=True)
