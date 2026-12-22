"""Note fit: how long the notes of each part last, read from its stem on the SEARCH bars (notefit/ends.py), nothing chosen by score.
A part gets one hold (time past the written note ends) and one release (the Sampler's); onsets, keys and velocities stay as written.
What the search bars do not settle stays as written too. Writes the MIDI, release.json and notefit.json, then predicts D-v1.1 on the
other bars with the exact Sampler (notefit/sampler.py).
argv: folder song_dir native_run_dir out_dir [panel.json|baseline.json]"""
import sys,json,math,subprocess
from pathlib import Path
import numpy as np, mido
import common
from common import panel
from stock_distance import lufs
from Scripts.score_rebuild import unattended
from stock_trials import audio,cuts,note_spans,portion
from stock_meter import uncertainty
from Scripts.score_rebuild.arrange import VOICES
from Scripts.score_rebuild.conform import _voices
from notefit import ends
from notefit.core import unchanged
from notefit.sampler import Part
sys.path.insert(0,str(Path(__file__).resolve().parent));from dv11 import measure,stem_path,level_gain
SR_=22050
CHECK=Path(__file__).resolve().parent/'norms/check_midi.py'
READ_RELEASE={'bass','drums','guitar','keyboard'}   # part types whose release is read back right (docs/logic-sampler-laws.md); others keep the original
KEEP={'percussion'}                                 # neither value ever settles: both stay as written
FAMILY=dict(bass='bass',drums='drums',percussion='drums',guitar='guitar',keyboard='keys',synth='synth',woodwinds='lead',strings='strings',brass='lead',fx='synth')

def lengthen(rows,hold,clock,cap=None):
    """Written ends + hold seconds. A note yields where the front end would cut it: at the next strike of its key and, beyond the part's
    voices, at a new onset (score_rebuild.refine.as_is; the earliest note goes first). Never shorter than written."""
    if not hold:return [tuple(r) for r in rows]
    rows=sorted(tuple(r) for r in rows);end=[]
    for a,b,k,v in rows:end.append(clock.tick_at(clock.seconds(b)+hold))
    for i,(a,b,k,v) in enumerate(rows):
        again=[r[0] for r in rows if r[2]==k and r[0]>a]
        if again:end[i]=min(end[i],min(again))
    if cap:
        for i,(a,b,k,v) in enumerate(rows):
            on=[j for j in range(i) if rows[j][0]<a<end[j]]
            for j in on[:max(0,len(on)+sum(r[0]==a for r in rows)-cap)]:end[j]=a
    return [(a,max(b,e),k,v) for (a,b,k,v),e in zip(rows,end)]

def write_mid(path,rows,lj,sj):
    mf=mido.MidiFile(ticks_per_beat=960);tr=mido.MidiTrack();mf.tracks.append(tr);bar=sj['clock']['meter']*960
    ev=[];last=None
    for i,t in enumerate(sj['clock']['tempi']):
        if t!=last:ev.append((i*bar,-1,'tempo',t));last=t
    ev+=[(b,0,k,0) for a,b,k,v in rows]+[(a,1,k,v) for a,b,k,v in rows]
    ev.sort(key=lambda e:(e[0],e[1]));tr.append(mido.MetaMessage('track_name',name=lj['name']));now=0;ch=lj['channel']
    for tick,on,k,v in ev:
        d=tick-now;now=tick
        if on==-1:tr.append(mido.MetaMessage('set_tempo',tempo=int(v),time=d))
        else:tr.append(mido.Message('note_on' if on else 'note_off',channel=ch,note=int(k),velocity=int(v) if on else 0,time=d))
    mf.save(path)

def bar_rows(P,y,ref,mx,search,trust):
    """Rows of one render as in common.rows: same start and clock as the stem, only the level is matched."""
    raw=cuts(y,P.bars);g=level_gain([ref[j] for j in trust],[raw[j] for j in trust])
    out=[]
    for x,r,b,m in zip(ref,raw,P.bars,mx):
        y=r*10**(g/20);q=measure(x,y,note_spans(b),m);q['quiet']=bool(max(lufs(x),lufs(y))<-70);out.append(q)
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
ONLY=set(filter(None,os.environ.get('NOTEFIT_ONLY','').split(',')))
PLAN=json.loads(Path(os.environ['NOTEFIT_PLAN']).read_text()) if os.environ.get('NOTEFIT_PLAN') else None
FXRUN=Path(os.environ['NOTEFIT_FXRUN']) if os.environ.get('NOTEFIT_FXRUN') else None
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
    if common.made_as_is(folder):raise SystemExit(f'original notes unknown: {folder} was itself made from as-is notes; fit on the original build')
    score,sj,nb,parts=load_parts(folder,song_dir)
    mixa=audio(song_dir/'Mix.wav')
    lines={l.role:l for l in score.lines if l.role in parts};res={};ev={};allrows={}
    (out/'MIDI').mkdir(parents=True,exist_ok=True)
    (out/'MIDI'/'banks-from').write_text(str(folder.resolve()))  # run.py renders this MIDI on these banks
    for r,p in parts.items():
        if r in CAND:p['line']=dict(p['line'],candRows=cand_rows(CAND[r],sj,score.clock))
        P=Part(folder,lines[r],p['line'],sj,nb);rows0=[tuple(x) for x in p['line'].get('candRows',p['line']['rows'])]
        stem_a=audio(p['stem']);ref=cuts(stem_a,P.bars);mx=cuts(mixa,P.bars)
        search=base[r] if r in base else panel(ref)[0];held=[j for j in range(nb) if j not in search]
        info=dict(search=search,notes=len(rows0))
        hold,rel=0.,0.
        if ONLY and r not in ONLY or not search:info.update(skipped='not fitted (no search bars or not in NOTEFIT_ONLY)')
        else:
            spans=[]
            for j in sorted(search):
                a=P.clock.seconds(j*P.bar);b=P.clock.seconds((j+1)*P.bar) if j+1<nb else len(stem_a)/SR_
                if spans and spans[-1][1]==a:spans[-1]=(spans[-1][0],b)
                else:spans.append((a,b))
            info['read']=q=ends.read(P.held,stem_a,P.clock,rows0,spans);hold=0. if r in KEEP else float(ends.HOLDS[-1]) if q['hold']=='held' else q['hold'] or 0.;rel=q['release'] or 0. if r in READ_RELEASE else 0.
        new=lengthen(rows0,hold,P.clock,VOICES)
        try:P.play(new,rel)
        except ValueError as e:   # what Logic drops beyond 16 voices is not measured: such a release cannot be predicted
            info['releaseNotUsed']=[rel,str(e)];rel=0.
        mid=out/'MIDI'/(p['name']+'.mid')
        for used,cand_ in (('read',new),('original',list(rows0))):   # the MIDI must stay editable (norms/check_midi.py)
            write_mid(mid,cand_,p['line'],sj)
            chk=subprocess.run([sys.executable,'-I',str(CHECK),str(mid),'--family',FAMILY.get(r,'synth'),'--json'],capture_output=True,text=True)
            fails=[f for x in json.loads(chk.stdout) for f in x.get('fails',[])] if chk.returncode==1 else []
            if chk.returncode in (0,1) and not _voices(fails)[0]:new=cand_;break   # more voices than a human track: a warning, no reason to drop the read notes
        long=[(n[1]-n[0])/(o[1]-o[0]) for o,n in zip(sorted(rows0),new)]
        info.update(hold=float(hold),release=float(rel),A=dict(rc=chk.returncode,used=used,out=chk.stdout[-3000:]+chk.stderr[-500:]),lengthened=sum(x>1 for x in long),medianLength=float(np.median(long)) if long else 1.)
        # offline held eval as in common.rows: level matched per render, no time shift
        trust=search or list(range(nb))
        nat=audio(native/(p['name']+'.wav'))
        ev[r]=dict(held=held,native=bar_rows(P,nat,ref,mx,search,trust),
                   offline0=bar_rows(P,P.play(rows0),ref,mx,search,trust),
                   offline1=bar_rows(P,P.play(new,rel),ref,mx,search,trust))
        if unchanged(rows0,new,rel):ev[r]['offline1']=ev[r]['native'];info['unchanged']=True  # live = native render
        if PLAN:
            from common import shelf
            q=PLAN[r]
            def fx(x):
                # pipeline chain: Channel EQ shelf (+eq master gain) -> Limiter (gain, then clip at the output ceiling); post trim is level-only
                y=shelf(x,q['shelf'])*10**(q.get('eq',0.)/20)
                if q.get('ceil') is not None:y=np.clip(y*10**((q['gain'] or 0.)/20),-10**(q['ceil']/20),10**(q['ceil']/20))
                return y
            ev[r]['pred0']=bar_rows(P,fx(P.play(rows0)),ref,mx,search,trust);ev[r]['pred1']=bar_rows(P,fx(P.play(new,rel)),ref,mx,search,trust)
        if FXRUN:ev[r]['fx']=bar_rows(P,audio(FXRUN/(p['name']+'.wav')),ref,mx,search,trust)
        res[r]=info;print(r,json.dumps({k:v for k,v in info.items() if k!='A'}),'A rc',chk.returncode,flush=True)
        allrows[r]=dict(release=rel,rows=new);(out/'notefit-rows.json').write_text(json.dumps(allrows))
    (out/'MIDI'/'unfitted.json').write_text(json.dumps([r for r,i in res.items() if 'skipped' in i]))  # run.py leaves these parts as they are
    (out/'MIDI'/'release.json').write_text(json.dumps({r:i['release'] for r,i in res.items() if i['release']}))  # run.py sets the Sampler's Release; Logic takes the nearest step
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
              renderer='notefit/sampler.py',fxRun=FXRUN.name if FXRUN else None,fitted=sorted(ONLY) if ONLY else 'all')
    (out/'notefit.json').write_text(json.dumps(dict(meta=meta,parts=res,eval=E),indent=1));print(json.dumps(E),flush=True)

if __name__=='__main__':main()
