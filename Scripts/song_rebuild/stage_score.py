"""D-v1.1 (dv11 only) + level/headroom check of a bounced pipeline attempt. argv: folder song_dir attempt_dir out_dir"""
import sys,json,math
from pathlib import Path
import numpy as np, soundfile as sf
from common import *
from stock_meter import uncertainty
folder,song_dir,run,out=map(Path,sys.argv[1:5])
song,score,sj,nb,parts=load(folder,song_dir)
MIX=audio(song_dir/'Mix.wav')
base=json.loads((out/'baseline.json').read_text())
fx=json.loads((run/'fx.json').read_text())
secs=sf.info(str(song_dir/'Mix.wav')).duration
levels={};new={};REF=reference_lines(folder)
for r,p in parts.items():
    x,sr=sf.read(str(run/(p['name']+'.wav')),always_2d=True)
    n=round(secs*sr);levels[r]=round(20*math.log10(max(math.sqrt(float(np.mean(np.square(x[:n],dtype=np.float64)))),1e-12)/p['stemRms']),3)
    bars=bars_of(sj,REF[r],nb);ref=cuts(audio(p['stem']),bars)
    b=base[r];new[r],_,_=rows(ref,audio(run/(p['name']+'.wav')),bars,b['search'] or list(range(nb)),cuts(MIX,bars),lag=b['lag'])
held={r:base[r]['held'] for r in parts};quiet={r:[x['quiet'] for x in base[r]['rows']] for r in parts}
D=aggregate({r:base[r]['rows'] for r in parts},new,held,quiet,nb)
D.update(label='Logic bounce',scorer=scorer_id(),referenceBuild=reference_build(folder).name,nativeRun=next(iter(base.values())).get('baselineRun') or Path(json.loads((folder/'audit.json').read_text())['host']['arrangement']).name,run=run.name,activeBars=D['active'])
audit=json.loads((folder/'audit.json').read_text())
AC=dict(frontEndFailures=audit['failures'],edits=len(audit.get('edits',[])),editFailures=[e['name'] for e in audit.get('edits',[]) if e['failures']],
        mixPeak=fx['mixPeak'],mixResidualPeak=fx['mixResidualPeak'],mixFailures=fx['failures'],levels=levels,
        levelFailures=[r for r,v in levels.items() if abs(v)>.5])
if (run/'Mix Master.wav').exists():   # post-master mix: headroom + master Limiter GR only (levels/additivity are pre-master)
    pre,sr=sf.read(str(run/'Mix.wav'),always_2d=True);post,_=sf.read(str(run/'Mix Master.wav'),always_2d=True)
    AC['master']=gr_stats(pre,post,sr,trim_db=master_trim(fx['master']));AC['master'].update(peak=float(np.abs(post).max()))
    if AC['master']['peak']>=.99999:AC['master']['failures'].append('mix_headroom')
    AC['mixFailures']=AC['mixFailures']+AC['master']['failures']
AC['passes']=not(AC['frontEndFailures'] or AC['editFailures'] or AC['mixFailures'] or AC['levelFailures'])
res=dict(run=run.name,AC=AC,D=D)
(run/'parts.json').write_text(json.dumps({r:p['name'] for r,p in parts.items()}))
(run/'score.json').write_text(json.dumps(res,indent=1))
print(json.dumps(res),flush=True)
