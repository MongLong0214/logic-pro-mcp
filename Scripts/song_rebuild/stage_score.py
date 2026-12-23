"""D-v1.1 (dv11 only) + level/headroom check of a bounced pipeline attempt. argv: folder song_dir attempt_dir out_dir plan.json"""
import sys,json,math
from pathlib import Path
import numpy as np, soundfile as sf
from common import *
from stock_meter import uncertainty
folder,song_dir,run,out,planf=map(Path,sys.argv[1:6])
source=inventory.collect(song_dir/'Mix.wav',song_dir/'stems')
song,score,sj,nb,parts=load(folder,song_dir,source)
MIX=audio(song_dir/'Mix.wav')
base=json.loads((out/'baseline.json').read_text())
fx=json.loads((run/'fx.json').read_text())
secs=sf.info(str(song_dir/'Mix.wav')).duration
levels={};new={};REF=reference_lines(folder)
for r,p in parts.items():
    x,sr=sf.read(str(run/(p['name']+'.wav')),always_2d=True)
    n=round(secs*sr);levels[r]=round(20*math.log10(max(math.sqrt(float(np.mean(np.square(x[:n],dtype=np.float64)))),1e-12)/p['stemRms']),3)
    bars=bars_of(sj,REF[r],nb);ref=cuts(audio(p['stem']),bars)
    b=base[r];new[r],_=rows(ref,audio(run/(p['name']+'.wav')),bars,b['search'] or list(range(nb)),cuts(MIX,bars))
held={r:base[r]['held'] for r in parts};quiet={r:[x['quiet'] for x in base[r]['rows']] for r in parts}
plan=json.loads(planf.read_text());same=same_input(folder,reference_build(folder),plan,parts)
D=aggregate({r:base[r]['rows'] for r in parts},new,held,quiet,nb,same);D['unchanged']=same
D.update(label='Logic bounce',scorer=scorer_id(),referenceBuild=reference_build(folder).name,nativeRun=next(iter(base.values())).get('baselineRun') or Path(json.loads((folder/'audit.json').read_text())['host']['arrangement']).name,run=run.name,activeBars=D['active'])
audit=json.loads((folder/'audit.json').read_text())
AC=dict(frontEndFailures=audit['failures'],edits=len(audit.get('edits',[])),editFailures=edit_gate(audit.get('edits',[]),[p['name'] for p in parts.values()]),
        mixPeak=fx['mixPeak'],mixResidualPeak=fx['mixResidualPeak'],mixFailures=fx['failures'],levels=levels,
        levelFailures=[r for r,v in levels.items() if abs(v)>.5])
m,bad=master_gate(run,fx,plan)
if m:AC['master']=m
AC['mixFailures']=sorted({*AC['mixFailures'],*bad})
AC['levelFailures']+=[r for r,v in levels.items() if not math.isfinite(v)]
# A family whose interval cannot be computed was not judged: no pass.
D['unjudged']=[r for r in parts if not all(math.isfinite(x) for x in D['family'].get(r,[math.nan]))]
D['passes']=bool(D['passes'] and not D['unjudged']);D['passesBefore']=bool(D['passesBefore'] and not D['unjudged'])
AC['passes']=not(AC['frontEndFailures'] or AC['editFailures'] or AC['mixFailures'] or AC['levelFailures'])
inventory.verify(source)
res=dict(run=run.name,AC=AC,D=D,evidence=evidence(folder,source,run,plan))
(run/'parts.json').write_text(json.dumps({r:p['name'] for r,p in parts.items()}))
(run/'score.json').write_text(json.dumps(res,indent=1))
print(json.dumps(res),flush=True)
