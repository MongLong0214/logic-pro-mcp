"""Note fit (analysis-by-synthesis against the part's own sampler), fit on SEARCH bars only.
Per pitched part: legato (keys also: sustain pedal none/onset/bar) fraction (note-off pulled toward the next onset on the 1/16 grid, log-normal prior around the
original length) x sampler release, chosen by the D-v1.1 d0 on search bars with stem-only cells (sum stems > mix +6 dB)
excluded. Every part: per-note KL-NNLS activations with fixed templates on search-bar notes -> velocity curve
(linear in velocity, shrunk to identity, kept only if the search objective improves), snapped to 16 steps.
Writes revised MIDI + notefit.json, then evaluates offline D-v1.1 on held bars.
argv: folder song_dir native_run_dir out_dir [panel.json|baseline.json]
Scoring = Analysis/maskcheck/dv11.measure with maskcheck.py's score() (reference D-v1.1 scorer)."""
import sys,json,math,subprocess
from pathlib import Path
import numpy as np, mido
from common import panel,gain_at
from stock_distance import calibration
from stock_distance import lufs
from Scripts.score_rebuild import unattended
from stock_trials import audio,cuts,note_spans,fit
from stock_distance import shift,bands,power
from stock_meter import uncertainty
from Scripts.score_rebuild.notes import UNPITCHED
from Scripts.score_rebuild.dynamics import VELOCITY
from notefit.core import *
sys.path.insert(0,str(Path(__file__).resolve().parent));from dv11 import measure,stem_path
SR_=22050
CHECK=Path(__file__).resolve().parent/'norms/check_midi.py'
FAMILY=dict(bass='bass',drums='drums',percussion='drums',guitar='guitar',keyboard='keys',synth='synth',woodwinds='lead',strings='strings',brass='lead',fx='synth')

def objective(P,rows,rel,ref,mix,keep,search,win):
    raw=cuts(P.play(rows,rel,win),[P.bars[j] for j in search])
    _,lag,g=fit(ref,raw)
    return float(np.mean([cells(x,shift(y,lag)*10**(g/20),note_spans(P.bars[j]),m,k) for x,y,j,m,k in zip(ref,raw,search,mix,keep)])),lag,g

# Guitar and synth keep their written note lengths and velocities: four search bars did not carry either choice to the other bars.
# Frozen 2026-12-22 as no harm on one held-out song, not as a gain; synth could not be tested there (#1749).
AS_WRITTEN=frozenset({'guitar','synth'})
def velocity_fit(P,rows,rel,ref,keep,search,lag,g):
    """Per-note KL-NNLS on search bars with fixed single-note templates. Returns {row index: fitted velocity (or 0 = delete)}."""
    B=[P.bars[j] for j in search];t0=[b['start'] for b in B];t1=[b['start']+b['frames']/SR_ for b in B]
    idx=[i for i,(a,b,k,v) in enumerate(rows) if any(P.clock.seconds(a)<e and P.clock.seconds(b)+rel+.5>s for s,e in zip(t0,t1))]
    if len(idx)<3:return {}
    def feat(x):
        return np.concatenate([bands(power(shift(y,lag)*10**(g/20)),40)[kk] for y,kk in zip(cuts(x,B),keep)])
    V=np.concatenate([bands(power(x),40)[kk] for x,kk in zip(ref,keep)])
    T=np.array([feat(P.play([rows[i]],rel,list(zip(t0,t1)))) for i in idx])
    alive=T.sum(1)>0;w=np.zeros(len(idx))
    if alive.sum()<3:return {}
    w[alive]=nnls_kl(V,T[alive],l1=1e-3*float(np.median(T[alive].sum(1))))
    r=np.sqrt(np.maximum(w,0));med=float(np.median(r[alive & (r>0)])) if (r[alive]>0).any() else 1.
    out={}
    for i,ri,al in zip(idx,r,alive):
        if not al:continue
        out[i]=0 if ri<1e-2*med else vel_of_gain(VELOCITY[rows[i][3]]*ri/med)
    return out

def curve(rows,fitted):
    """Velocity map v' = v + s*(v - mean) + c, shrunk to identity by 0.5 (smoothness / few search notes)."""
    pts=[(rows[i][3],v) for i,v in fitted.items() if v>0]
    if len(pts)<4:return 0.,0.
    x,y=np.array(pts,float).T;A=np.c_[x-x.mean(),np.ones_like(x)]
    (s,c),*_=np.linalg.lstsq(A,y-x,rcond=None)
    return .5*float(s),.5*float(c),float(x.mean())

def apply_vel(rows,cv,fitted=None,family='synth'):
    """Smooth curve for every note; a search-bar note's own fit only pulls it SHRINK of the way (<= MAXDEV);
    then projection onto the A7 velocity norms (feasible by construction)."""
    if not fitted:return [tuple(r) for r in rows]   # nothing fitted: the written velocities, not their projection
    s,c,mu=cv if len(cv)==3 else (0.,0.,0.);keep=[];vel=[]
    for i,(a,b,k,v) in enumerate(rows):
        c0=v+s*(v-mu)+c
        if fitted and i in fitted:
            if fitted[i]==0:continue
            c0+=float(np.clip(SHRINK*(fitted[i]-c0),-MAXDEV,MAXDEV))
        keep.append((a,b,k));vel.append(c0)
    return [(a,b,k,v) for (a,b,k),v in zip(keep,project(vel,family))] if keep else []

def write_mid(path,rows,lj,sj,iv=()):
    mf=mido.MidiFile(ticks_per_beat=960);tr=mido.MidiTrack();mf.tracks.append(tr);bar=sj['clock']['meter']*960
    ev=[];last=None
    for i,t in enumerate(sj['clock']['tempi']):
        if t!=last:ev.append((i*bar,-1,'tempo',t));last=t
    ev+=[(d,-2,'cc',127) for d,u in iv]+[(u,-3,'cc',0) for d,u in iv]
    ev+=[(b,0,k,0) for a,b,k,v in rows]+[(a,1,k,v) for a,b,k,v in rows]
    ev.sort(key=lambda e:(e[0],e[1]));tr.append(mido.MetaMessage('track_name',name=lj['name']));now=0;ch=lj['channel']
    for tick,on,k,v in ev:
        d=tick-now;now=tick
        if on==-1:tr.append(mido.MetaMessage('set_tempo',tempo=int(v),time=d))
        elif on in(-2,-3):tr.append(mido.Message('control_change',channel=ch,control=64,value=v,time=d))
        else:tr.append(mido.Message('note_on' if on else 'note_off',channel=ch,note=int(k),velocity=int(v) if on else 0,time=d))
    mf.save(path)

def bar_rows(P,y,ref,mx,search,trust,lag):
    """Rows of one render at the part's baseline lag (common.rows): only the gain is fitted per render."""
    raw=cuts(y,P.bars);g=gain_at([ref[j] for j in trust],[raw[j] for j in trust],lag)
    out=[]
    for x,r,b,m in zip(ref,raw,P.bars,mx):
        y=shift(r,lag)*10**(g/20);q=measure(x,y,note_spans(b),m);q['quiet']=bool(max(lufs(x),lufs(y))<-70);out.append(q)
    return out

def stats(base,cand,held,nb):
    """Exactly Analysis/maskcheck/maskcheck.py score(): errors = every bar of every part; active = bars not quiet on NATIVE."""
    matrix=np.zeros((2,nb));errors=[];active=[];ci={}
    for r in base:
        d=np.array([[x['d0'] for x in t] for t in (base[r],cand[r])]);matrix[:,held[r]]+=d[:,held[r]]
        ci[r]=uncertainty(d[1,held[r]],d[0,held[r]])['gap']
        for q,y in zip(base[r],cand[r]):
            errors.append(y['mean'])
            if not q['quiet']:active.append(y['mean'])
    idx=((np.random.default_rng(1749).integers(nb,size=(4096,math.ceil(nb/4),1))+np.arange(4))%nb).reshape(4096,-1)[:,:nb]
    sums=matrix[:,idx].sum(2);lo,hi=np.percentile(1-sums[1]/sums[0],[2.5,97.5])
    med,p95=np.percentile(errors,[50,95]);n=sum(x<=10 for x in active)
    q=dict(median=float(med),p95=float(p95),n=int(n),active=len(active),gain=float(1-matrix[1].sum()/matrix[0].sum()),interval=[float(lo),float(hi)],
           veto=[r for r,v in ci.items() if v[1]<0],family={r:[float(a),float(b)] for r,(a,b) in ci.items()})
    q['passes']=bool(q['median']<=6 and q['p95']<=18 and q['n']>=.6*q['active'] and q['gain']>=.15 and q['interval'][0]>=.10 and not q['veto'])
    return q

def load_parts(folder,song_dir):
    """Score lines that are not muted and have a stem <Role>.wav (same membership as maskcheck.py)."""
    score=unattended.read_score(folder);sj=json.loads((folder/'Score/performance.json').read_text())['score'];nb=len(sj['clock']['tempi'])
    parts={}
    for l,lj in zip(score.lines,sj['lines'],strict=True):
        stem=stem_path(song_dir/'stems',l.role)
        if lj['muted'] or not stem.exists() or not lj['rows']:continue
        parts[l.role]=dict(name=lj['name'],line=lj,stem=stem)
    return score,sj,nb,parts

def read_panel(path):
    """baseline.json {role:{search:[0-based]}} or v4 panel.json [{role,bar 1-based}]."""
    if not path:return {}
    d=json.loads(Path(path).read_text())
    if isinstance(d,list):
        o={}
        for x in d:o.setdefault(x['role'],[]).append(x['bar']-1)
        return {r:sorted(v) for r,v in o.items()}
    return {r:v['search'] for r,v in d.items()}

import os
TPL=os.environ.get('NOTEFIT_TEMPLATES');ONLY=set(filter(None,os.environ.get('NOTEFIT_ONLY','').split(',')))
PLAN=json.loads(Path(os.environ['NOTEFIT_PLAN']).read_text()) if os.environ.get('NOTEFIT_PLAN') else None
FXRUN=Path(os.environ['NOTEFIT_FXRUN']) if os.environ.get('NOTEFIT_FXRUN') else None
if TPL:
    from notefit import templates as TT
    RELEASES=tuple(float(x) for x in os.environ.get('NOTEFIT_RELEASES','0,0.046,0.144,1.351').split(','))   # values the Logic slider can set
    TT.CAL.update(C=3.,R0=TT.r0_setting())   # R0: NOTEFIT_R0 from notefit/calib_r0.py (per build, Logic baseline); release_cal.json: env dB(t) = -20 t/R  (k=20, p=1) on Logic release-ladder bounces
CAND=dict(x.split('=',1) for x in filter(None,os.environ.get('NOTEFIT_CAND','').split(',')))
def cand_rows(path,sj,clock):
    """Candidate MIDI (absolute seconds via its own tempo map) -> score ticks on this song's clock; GM drums channel kept as-is."""
    c=sj['clock'];bar=c['meter']*960;out=[];on={}
    def tick(t):
        i=max(0,min(len(c['starts'])-1,int(np.searchsorted(c['starts'],t,side='right'))-1))
        return max(0,int(round(i*bar+(t-c['starts'][i])/(c['tempi'][i]*1e-6)*960)))
    t=0.
    for m in mido.MidiFile(path):
        t+=m.time
        if m.type=='note_on' and m.velocity>0:on.setdefault(m.note,[]).append((t,m.velocity))
        elif m.type in('note_off','note_on') and on.get(m.note):
            a,v=on[m.note].pop(0);ta,tb=tick(a),tick(t)
            if tb>ta:out.append((ta,tb,m.note,max(1,min(127,v))))
    return sorted(out)
def main():
    folder,song_dir,native,out=map(Path,sys.argv[1:5]);base=read_panel(sys.argv[5] if len(sys.argv)>5 else None)
    score,sj,nb,parts=load_parts(folder,song_dir)
    mixa=audio(song_dir/'Mix.wav');stems=[audio(p) for p in sorted((song_dir/'stems').glob('*.wav'))]
    lines={l.role:l for l in score.lines if l.role in parts};res={};ev={};allrows={}
    (out/'MIDI').mkdir(parents=True,exist_ok=True)
    r0=None
    if TPL:   # template model: release-0 tail R0 from this build's own Logic baseline (NOTEFIT_R0 overrides)
        from notefit import calib_r0
        r0=calib_r0.resolve(folder,song_dir,native,TPL)
        print('R0',json.dumps(r0),flush=True)
    (out/'MIDI'/'banks-from').write_text(str(folder.resolve()))  # run.py renders this MIDI on these banks
    for r,p in parts.items():
        if r in CAND:p['line']=dict(p['line'],candRows=cand_rows(CAND[r],sj,score.clock))
        P=(TT.TPart(TPL,folder,score.clock,lines[r],p['line'],sj,nb) if TPL else Part(folder,score.clock,lines[r],p['line'],sj,nb));rows0=[tuple(x) for x in p['line'].get('candRows',p['line']['rows'])]
        stem_a=audio(p['stem']);ref=cuts(stem_a,P.bars);mx=cuts(mixa,P.bars)
        search=base[r] if r in base else panel(ref)[0];held=[j for j in range(nb) if j not in search]
        info=dict(search=search,notes=len(rows0))
        if ONLY and r not in ONLY:search_fit=False
        else:search_fit=bool(search)
        if search_fit:
            sref=[ref[j] for j in search];smx=[mx[j] for j in search]
            keep=[stem_only([cuts(st,[P.bars[j]])[0] for st in stems],mx[j]) for j in search]
            win=[(P.bars[j]['start']-.05,P.bars[j]['start']+P.bars[j]['frames']/SR_) for j in search]
            alphas=(0.,) if r in UNPITCHED or r in AS_WRITTEN else ALPHAS;modes=('none','onset','bar') if r=='keyboard' else ('none',);grid={}
            def ev_(rm,mode,rel):
                e,lag,g=objective(P,sounding(rm,pedal(rm,mode,P.bar)),rel,sref,smx,keep,search,win);return e+prior(rows0,rm),e,lag,g
            cap,ngaps=release_cap(stem_a,gaps_off(rows0,P.clock),[(a,b+.05) for a,b in win],SR_)
            rels=sorted({x for x in RELEASES if x<=cap} or {min(RELEASES)}) if TPL else sorted({x for x in RELEASES if x<cap}|{round(cap,3)})
            for mode in modes:
                for al in alphas:
                    rows=legato(rows0,al,P.bar)
                    for rel in rels:grid[mode,al,rel]=ev_(rows,mode,rel)
            (mode,al,rel),(e,e0,lag,g)=min(grid.items(),key=lambda kv:kv[1][0])
            rows=legato(rows0,al,P.bar)
            fitted={} if r in AS_WRITTEN else velocity_fit(P,sounding(rows,pedal(rows,mode,P.bar)),rel,sref,keep,search,lag,g)
            cv=curve(rows,fitted) if fitted else (0.,0.)
            # re-choose the release AFTER the velocity snap (with and without the fitted velocities)
            final={}
            for tag,rm in (('fitted',apply_vel(rows,cv,fitted,FAMILY.get(r,'synth'))),('snap',apply_vel(rows,(0.,0.),None,FAMILY.get(r,'synth')))):
                for rl in rels:final[tag,rl]=(ev_(rm,mode,rl)[0],rm)
            (tag,rel),(ef,new)=min(final.items(),key=lambda kv:kv[1][0]);used=tag=='fitted'
            info.update(releaseCap=cap,capGaps=ngaps,alpha=al,release=rel,pedal=mode,searchObjective={'native-offline':grid['none',alphas[0],rels[0]][0],'grid':e,'final':ef},
                        velocityCurve=list(cv) if used else None,velocityUsed=used,
                        grid={f'{m}/{a}/{b}':round(v[0],3) for (m,a,b),v in grid.items()})
        else:
            rel=RELEASES[0];new=list(rows0);mode='none';info.update(skipped='not fitted (no search bars or not in NOTEFIT_ONLY)')
        # A must pass: fall back to fitted durations with original velocities, then to the original notes
        mid=out/'MIDI'/(p['name']+'.mid');fallback=None
        for tag,cand_ in (('fit',new),('original-velocity',None),('original',list(rows0))):
            if cand_ is None:
                o={(a,k):v for a,b,k,v in rows0};cand_=[(a,b,k,o.get((a,k),v)) for a,b,k,v in legato(rows0,info.get('alpha',0.),P.bar)]
            iv=pedal(cand_,mode,P.bar);write_mid(mid,cand_,p['line'],sj,iv)
            chk=subprocess.run([sys.executable,'-I',str(CHECK),str(mid),'--family',FAMILY.get(r,'synth'),'--json'],capture_output=True,text=True)
            if chk.returncode==0:new=cand_;break
            fallback=tag
        info['A']=dict(rc=chk.returncode,fallbackFrom=fallback,used=tag,out=chk.stdout[-3000:]+chk.stderr[-500:])
        n0={(a,k):(b,v) for a,b,k,v in rows0};n1={(a,k):(b,v) for a,b,k,v in new}
        common_=[x for x in n0 if x in n1];dv=[n1[x][1]-n0[x][1] for x in common_];dl=[(n1[x][0]-n0[x][0])/GRID for x in common_]
        info.update(deleted=len(n0)-len(common_),added=0,onsetShifted=0,
                    velocityDelta=dict(mean=float(np.mean(dv)) if dv else 0.,absMean=float(np.mean(np.abs(dv))) if dv else 0.,changed=int(np.count_nonzero(dv))),
                    durationDelta16=dict(mean=float(np.mean(dl)) if dl else 0.,extended=int(np.count_nonzero(dl)),median_ratio=float(np.median([(n1[x][0]-x[0])/(n0[x][0]-x[0]) for x in common_])) if common_ else 1.))
        # offline held eval as in common.rows: lag fitted once on the native render, gain per render at that lag
        trust=search or list(range(nb))
        nat=audio(native/(p['name']+'.wav'));nraw=cuts(nat,P.bars);lag,_=calibration([ref[j] for j in trust],[nraw[j] for j in trust])
        ev[r]=dict(held=held,native=bar_rows(P,nat,ref,mx,search,trust,lag),
                   offline0=bar_rows(P,P.play(rows0),ref,mx,search,trust,lag),
                   offline1=bar_rows(P,P.play(sounding(new,iv),rel),ref,mx,search,trust,lag))
        if unchanged(rows0,new,iv,rel,RELEASES[0]):ev[r]['offline1']=ev[r]['native'];info['unchanged']=True  # live = native render
        if PLAN:
            from common import shelf
            q=PLAN[r]
            def fx(x):
                # pipeline chain: Channel EQ shelf (+eq master gain) -> Limiter (gain, then clip at the output ceiling); post trim is level-only
                y=shelf(x,q['shelf'])*10**(q.get('eq',0.)/20)
                if q.get('ceil') is not None:y=np.clip(y*10**((q['gain'] or 0.)/20),-10**(q['ceil']/20),10**(q['ceil']/20))
                return y
            ev[r]['pred0']=bar_rows(P,fx(P.play(rows0)),ref,mx,search,trust,lag);ev[r]['pred1']=bar_rows(P,fx(P.play(sounding(new,iv),rel)),ref,mx,search,trust,lag)
        if FXRUN:ev[r]['fx']=bar_rows(P,audio(FXRUN/(p['name']+'.wav')),ref,mx,search,trust,lag)
        info['templateMisses']=getattr(getattr(P,'bank',None),'miss',None);res[r]=info;print(r,json.dumps({k:v for k,v in info.items() if k not in('grid','A')}),'A rc',chk.returncode,flush=True)
        allrows[r]=dict(release=rel,rows=new,pedal=iv);(out/'notefit-rows.json').write_text(json.dumps(allrows))
    (out/'MIDI'/'unfitted.json').write_text(json.dumps([r for r,i in res.items() if 'skipped' in i]))  # run.py leaves these parts as they are
    held={r:v['held'] for r,v in ev.items()};nat={r:v['native'] for r,v in ev.items()}
    (out/'bars.json').write_text(json.dumps(ev))
    E=dict(native=stats(nat,nat,held,nb),offlineRevised_vs_offlineOriginal=stats({r:v['offline0'] for r,v in ev.items()},{r:v['offline1'] for r,v in ev.items()},held,nb),
           offlineRevised_vs_native=stats({r:v['native'] for r,v in ev.items()},{r:v['offline1'] for r,v in ev.items()},held,nb),
           offlineOriginal_vs_native=stats({r:v['native'] for r,v in ev.items()},{r:v['offline0'] for r,v in ev.items()},held,nb))
    pick=lambda k:{r:v[k] for r,v in ev.items()}
    if PLAN:E.update(pipelineOriginal_pred=stats(nat,pick('pred0'),held,nb),pipelineNotefit_pred=stats(nat,pick('pred1'),held,nb))
    if PLAN and FXRUN:   # unfitted parts are unchanged: take them from the Logic pipeline bounce itself
        fitted={r for r,i in res.items() if 'skipped' not in i}
        E['pipelineNotefit_pred_hybrid']=stats(nat,{r:(v['pred1'] if r in fitted else v['fx']) for r,v in ev.items()},held,nb)
    if FXRUN:E['pipelineOriginal_logic']=stats(nat,pick('fx'),held,nb)
    import hashlib
    for v in E.values():v['label']='offline estimate'
    meta=dict(label='offline estimate (not pass/fail; predictions to be checked against a Logic bounce)',
              scorer_sha256=hashlib.sha256((Path(__file__).resolve().parent/'dv11.py').read_bytes()).hexdigest(),
              reference_build=f'{folder.parent.name[:8]}/{folder.name[:8]}',native_run=native.name,active_bars=E['native']['active'],
              renderer=('Logic templates '+TPL) if TPL else 'score_rebuild.render offline Sampler (provisional, not Logic templates)',fxRun=FXRUN.name if FXRUN else None,releases=list(RELEASES),fitted=sorted(ONLY) if ONLY else 'all',r0=r0)
    (out/'notefit.json').write_text(json.dumps(dict(meta=meta,parts=res,eval=E),indent=1));print(json.dumps(E),flush=True)

if __name__=='__main__':main()
