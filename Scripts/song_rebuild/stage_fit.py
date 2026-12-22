"""Fit per-part shelf and ambience on search bars only, write plan.json + baseline.json. argv: folder song_dir render_dir out_dir [baseline_render_dir]
baseline_render_dir: Logic dry bounce of the ORIGINAL front-end MIDI on the same banks (held-reduction baseline, CTO 12-18); default = render_dir."""
import sys,json,math
from pathlib import Path
import numpy as np, soundfile as sf
from common import *
CEIL=-1.0  # Limiter only catches peaks (ceiling near 0 dBFS, Gain 0); levels come from the post-limiter Gain trim (stage_level).
folder,song_dir,render,out=map(Path,sys.argv[1:5]);BASE=Path(sys.argv[5]) if len(sys.argv)>5 else render
song,score,sj,nb,parts=load(folder,song_dir)
MIX=audio(song_dir/'Mix.wav')
plan={};base={};REF=reference_lines(folder)
for r,p in parts.items():
    bars=bars_of(sj,REF[r],nb)   # reference (original) note spans, also when this build plays fitted notes
    ref=cuts(audio(p['stem']),bars);mix=cuts(MIX,bars);full=audio(render/(p['name']+'.wav'))
    search,held=panel(ref)
    native,lag,_=rows(ref,full if BASE==render else audio(BASE/(p['name']+'.wav')),bars,search or list(range(nb)),mix)
    base[r]=dict(search=search,held=held,rows=native,lag=lag,baselineRun=BASE.name)  # lag: reused for every candidate
    best=(None,0,0,0)
    if search:
        for g in SHELVES:
            y0=shelf(full,g)
            for rt,w in AMBIENCE:
                y=ambience(y0,rt,w);raw=cuts(y,bars)
                _,lag,gain=fit([ref[j] for j in search],[raw[j] for j in search])
                e=float(np.mean([bar(ref[j],shift(raw[j],lag)*10**(gain/20),bars[j],mix[j])['mean'] for j in search]))
                if best[0] is None or e<best[0]:best=(e,g,rt,w)
    stem_peak=float(np.abs(sf.read(str(p['stem']))[0]).max())
    ceil=round(20*math.log10(max(stem_peak,1e-9))-2,1)
    plan[r]=dict(shelf=best[1],rt=best[2],wet=best[3],eq=0.0,ceil=CEIL if ceil>=-10 else None,gain=(0.0 if ceil>=-10 else None),post=0.0,searchError=best[0])
    print(r,plan[r],'search',search,flush=True)
out.mkdir(parents=True,exist_ok=True)
(out/'plan-0.json').write_text(json.dumps(plan,indent=1))
(out/'baseline.json').write_text(json.dumps(base))
