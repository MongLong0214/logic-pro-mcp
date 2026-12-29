"""Shared offline pieces of the frozen pipeline. No song constants."""
import json,math
from pathlib import Path
import numpy as np, soundfile as sf
from scipy.signal import fftconvolve,lfilter
from stock_trials import cuts,portion,note_spans,audio
from stock_distance import lufs  # D is scored only by Analysis/maskcheck/dv11.py (owner rule 12-18); no inspect_bar path
from Scripts.score_rebuild import unattended,inventory,refine
from Scripts.score_rebuild.storage import digest, key, read_json

SR=22050
SHELVES=(-6,0,6)
AMBIENCE=[(0,0)]  # D-v1.1 (12-18): fitted halls were metric fill on inaudible cells; no ambience stage
SEARCH=4

def load(folder,song_dir,source=None):
    folder=Path(folder);song_dir=Path(song_dir)
    import os
    song=refine.bind(source or inventory.collect(song_dir/'Mix.wav',song_dir/'stems'),Path(os.environ['PIPE_MIDI']))
    assert song.digest==folder.name,'song/folder mismatch'
    score=unattended.read_score(folder)
    sj=read_json(folder/'Score/performance.json')['score']
    nb=len(sj['clock']['tempi'])
    parts={}
    for l,lj in zip(score.lines,sj['lines'],strict=True):
        assert l.role==lj['role'] and l.name==lj['name']
        p=song.parts[l.part]
        if l.muted or p.clip is None or p.muted:continue
        parts[l.role]=dict(name=l.name,line=lj,stem=Path(p.clip.path),stemRms=p.clip.rms)
    return song,score,sj,nb,parts

def evidence(folder, source, run, plan):
    """Bind the structural/edit verdict to the inputs, performance, settings and actual WAVs."""
    return dict(source=source.digest, performance=key(read_json(folder / 'Score/performance.json')['score']),
                plan=key(plan), files={p.name: digest(p) for p in run.glob('*.wav')})


def bars_of(sj,lj,nb):return [portion(lj,sj,j) for j in range(nb)]

def panel(ref):
    """Deterministic search split: SEARCH bars evenly spaced over audible stem bars; everything else is held."""
    act=[j for j,x in enumerate(ref) if lufs(x)>-50]
    if len(act)<2*SEARCH:return [],list(range(len(ref)))
    n=len(act);search=sorted({act[min(n-1,int((k+.5)*n/SEARCH))] for k in range(SEARCH)})
    return search,[j for j in range(len(ref)) if j not in search]

def shelf(x,g,f0=3200.):
    if not g:return x
    A=10**(g/40);w=2*math.pi*f0/SR;c,s_=math.cos(w),math.sin(w);al=s_/2*math.sqrt(2)
    b0=A*((A+1)+(A-1)*c+2*math.sqrt(A)*al);b1=-2*A*((A-1)+(A+1)*c);b2=A*((A+1)+(A-1)*c-2*math.sqrt(A)*al)
    a0=(A+1)-(A-1)*c+2*math.sqrt(A)*al;a1=2*((A-1)-(A+1)*c);a2=(A+1)-(A-1)*c-2*math.sqrt(A)*al
    return lfilter([b0/a0,b1/a0,b2/a0],[1,a1/a0,a2/a0],x)

def ambience(x,rt,wet):
    if not wet:return x
    n=int(rt*SR);t=np.arange(n)/SR
    ir=np.random.default_rng(0).standard_normal(n)*10**(-3*t/rt);ir/=np.sqrt((ir**2).sum())
    return (1-wet/100)*x+wet/100*fftconvolve(x,ir)[:len(x)]

def bar(x,y,b,m):
    """D-v1.1 bar measure: D-v1 residual with the mix-masking floor (Analysis/maskcheck/dv11.py)."""
    from dv11 import measure
    return measure(x,y,note_spans(b),m)

def rows(ref,full,bars,search,mix):
    """Bar rows of one render against its stem, both from the same start; only the level is matched, on the search bars."""
    from dv11 import level_gain
    raw=cuts(full,bars);gain=level_gain([ref[j] for j in search],[raw[j] for j in search])
    out=[]
    for x,y,b,m in zip(ref,raw,bars,mix):
        r=bar(x,y*10**(gain/20),b,m)
        r['quiet']=bool(max(lufs(x),lufs(y))<-70)   # the render as bounced; golden.py and stage_notefit.bar_rows judge the level-matched one
        out.append(r)
    return out,gain

def choice(search, first, fitted):
    """Compare only the search bars. Equal sums (including two empty sums) preserve the source."""
    a = sum(first[j]['d0'] for j in search)
    b = sum(fitted[j]['d0'] for j in search)
    return dict(search=search, firstD0=float(a), fittedD0=float(b), taken='fitted' if b < a else 'first')


def search_choice(search, bars, ref, mix, first, fitted):
    """Cut and level-match only the requested bars, before any evaluation on the remaining bars."""
    def measure(sound):
        if not search:
            return {}
        subset = lambda values: [values[j] for j in search]
        result, _ = rows(subset(ref), sound, subset(bars), range(len(search)), subset(mix))
        return dict(zip(search, result))
    base = measure(first)
    return choice(search, base, base if fitted is first else measure(fitted))


def made_as_is(folder):
    """True when any part of this build took its notes as supplied (note-fit output) instead of from the front end."""
    f=Path(folder)/'Score/performance.json';d=read_json(f)
    if not d.get('measurements',{}).get('instruments'):raise ValueError(f'{f}: no record of how the notes were made')
    return any((x.get('selection') or {}).get('method')=='as_is' for x in d['measurements']['instruments'])

def reference_build(folder):
    """The build whose notes cut the bars: always the original. A build whose notes the front end made is its own original; an as-is
    build must name the original it was fitted on (LPM_MIDI_BANKS, from <midi_dir>/banks-from). Its own notes never cut its bars."""
    import os
    ref=Path(os.environ.get('LPM_MIDI_BANKS') or folder)
    if made_as_is(ref):raise ValueError(f'original notes unknown: {ref} was itself made from as-is notes; name the build they were fitted on')
    if read_json(ref/'Score/performance.json')['score']['clock']!=read_json(Path(folder)/'Score/performance.json')['score']['clock']:
        raise ValueError(f'{ref} is not the original of {folder}: different bar clock')
    return ref

def reference_lines(folder):
    """{role: score line} of the original (a rebuilt build's fitted notes never set the spans)."""
    sj=read_json(reference_build(folder)/'Score/performance.json')['score']
    return {lj['role']:lj for lj in sj['lines']}

def aggregate(base,cand,held,quiet,nb,unchanged=()):
    """maskcheck.py score(), verbatim semantics: base/cand {role:[bar dict d0,mean]}, held {role:[bar idx]}, quiet {role:[bool]}.
    unchanged: parts whose input is shown to be the baseline's (same_input). Such a part has no veto while its interval is calculation error
    (dv11.CALC_ERROR). vetoBefore and passesBefore are the same result without that exemption."""
    from dv11 import CALC_ERROR
    import math as _m
    from stock_meter import uncertainty
    # Four December songs set the strictest sound limits predicted to hold for 19 in 20 new songs.
    # A close first version leaves little error to remove, so only the two gain tests are waived.
    limits=dict(barDb=10,share=.87,p95=13,median=2,gain=.15,lower=.10,firstShare=.98,firstP95=7)
    matrix=np.zeros((2,nb));errors=[];active=[];ci={}
    first=[];within=0
    for r in base:
        d=np.array([[x['d0'] for x in tr[r]] for tr in (base,cand)]);matrix[:,held[r]]+=d[:,held[r]]
        ci[r]=uncertainty(d[1,held[r]],d[0,held[r]])['gap']
        for q,x,y in zip(quiet[r],base[r],cand[r]):
            first.append(x['mean'])
            if not q and x['mean']<=limits['barDb']:within+=1
            errors.append(y['mean'])
            if not q:active.append(y['mean'])
    idx=((np.random.default_rng(1749).integers(nb,size=(4096,_m.ceil(nb/4),1))+np.arange(4))%nb).reshape(4096,-1)[:,:nb]
    sums=matrix[:,idx].sum(2);lo,hi=np.percentile(1-sums[1]/sums[0],[2.5,97.5])
    med,p95=np.percentile(errors,[50,95]);n=sum(x<=limits['barDb'] for x in active)
    q=dict(median=float(med),p95=float(p95),n=int(n),active=len(active),gain=float(1-matrix[1].sum()/matrix[0].sum()),interval=[float(lo),float(hi)],
           veto=[r for r,v in ci.items() if v[1]<0],family={r:[float(v[0]),float(v[1])] for r,v in ci.items()})
    close=bool(active and within>=limits['firstShare']*len(active) and np.percentile(first,[95])[0]<=limits['firstP95'])
    q.update(limits=limits,gainWaived=close)
    level=(q['median']<=limits['median'] and q['p95']<=limits['p95'] and q['n']>=limits['share']*q['active']
           and (close or (q['gain']>=limits['gain'] and q['interval'][0]>=limits['lower'])))
    q['vetoBefore']=q['veto'];q['veto']=[r for r in q['veto'] if not (r in unchanged and max(map(abs,ci[r]))<=CALC_ERROR)]
    q['passes']=bool(level and not q['veto']);q['passesBefore']=bool(level and not q['vetoBefore'])
    return q

def scorer_id():
    import hashlib,dv11
    return hashlib.sha256(Path(dv11.__file__).read_bytes()).hexdigest()

# DONE_CRITERIA 'A-C master bus': master Limiter gain reduction from the pre-master and post-master mixes (same clock).
GR_MAX,GR_FRAMES=3.,.02
def master_trim(m):
    """Level change Logic's Limiter applies below its ceiling: Output Level is a post-gain (LB-18: Gain 0 / Output -1 dB
    is a flat -1.00 dB), so the net is ceil+gain; the master runs Gain +1 to make that 0 dB."""
    return m['ceil']+m['gain']
UNTOUCHED=dict(untouched=True,shelf=0,rt=0,wet=0,eq=0.0,ceil=None,gain=None,post=0.0)   # a plan entry with no effect on the part
def part_input(build,role):
    """sha256 of everything the build puts into this part: notes (onsets, lengths, keys, velocities), controllers, the program with its samples
    and settings, and the mapping. None when any of it is missing or unreadable."""
    import hashlib
    try:
        l=next(l for l in json.loads((Path(build)/'Score/performance.json').read_text())['score']['lines'] if l['role']==role);h=hashlib.sha256(json.dumps([l['name'],l['rows'],l.get('cc')]).encode())
        for f in [*sorted((Path(build)/'Instruments'/l['name']).iterdir()),Path(build)/'Mappings'/(l['name']+'.json')]:h.update(f.name.encode()+b'\0'+hashlib.sha256(f.read_bytes()).digest())
        return h.hexdigest()
    except (OSError,StopIteration,KeyError,ValueError):return None
def same_input(folder,reference,plan,roles):
    """{role: the hash both builds share} for the parts that go into the scored bounce exactly as into the baseline: equal input, and a plan
    entry without any effect, release or level. Where that cannot be shown the part is not listed."""
    pairs={r:(part_input(folder,r),part_input(reference,r)) for r in roles if plan.get(r)==UNTOUCHED}
    return {r:a for r,(a,b) in pairs.items() if a and a==b}
def untouched_parts(folder,reference,roles):
    """The parts the note fit skipped (<midi>/unfitted.json) that still are the original: same notes (onsets, lengths, keys, velocities)
    and byte-identical program as in the build the MIDI was fitted on. If either differs the part counts as fitted."""
    def lines(b):return {l['role']:l for l in json.loads((b/'Score/performance.json').read_text())['score']['lines']}
    def program(b,n):return {str(f.relative_to(b)):f.read_bytes() for f in [*sorted((b/'Instruments'/n).iterdir()),b/'Mappings'/(n+'.json')]}
    a,c=lines(reference),lines(folder)
    return [r for r in roles if r in a and r in c and a[r]['name']==c[r]['name'] and a[r]['rows']==c[r]['rows'] and a[r].get('cc')==c[r].get('cc') and program(reference,a[r]['name'])==program(folder,c[r]['name'])]
def edit_gate(edits,names):
    """Edit-study failures; an active part without its study row was never judged, so it fails."""
    return [e['name'] for e in edits if e['failures']]+['missing:'+n for n in sorted(set(names)-{e['name'] for e in edits})]
# Failures another bounce of the same plan or a level step cannot change: the run stops at the first one.
STRUCTURAL=('mix_missing','mix_unreadable','mix_peak_changed','master_missing','master_unreadable','master_length','master_unverified',
            'master_not_in_plan','nonadditive_output')
def same_plan(a,b):
    """The same settings on every strip and the master: another bounce would repeat this one (predictedGR is only a report)."""
    strip=lambda p:{r:{k:x for k,x in q.items() if k!='predictedGR'} for r,q in p.items()}
    return strip(a)==strip(b)
def structural(ac):
    return [f for f in ac['mixFailures'] if f in STRUCTURAL]
def master_gate(run,fx,plan):
    """Headroom verdict on the final Logic mix. The PLAN decides which file is judged, never which file happens to exist:
    with a master Limiter ('_master') it is 'Mix Master.wav' (headroom + Limiter GR), without one it is 'Mix.wav' itself, at the same
    peak limit. Missing, unreadable or contradicting evidence fails. Levels and additivity are judged pre-master elsewhere."""
    def read(name):
        try:x,sr=sf.read(str(run/name),always_2d=True)
        except (OSError,RuntimeError):return None,0,'missing' if not (run/name).exists() else 'unreadable'
        p=float(np.abs(x).max()) if x.size else 0.
        return x,sr,None if math.isfinite(p) and p>0 else 'unreadable'
    m=plan.get('_master');bad=[];pre,sr,why=read('Mix.wav')
    if why:return None,['mix_'+why]
    peak=float(np.abs(pre).max())
    if abs(peak-fx['mixPeak'])>1e-6:bad.append('mix_peak_changed')
    if not m:
        if fx.get('master') or (run/'Mix Master.wav').exists():bad.append('master_not_in_plan')
        if peak>=.99999:bad.append('mix_headroom')
        return None,bad
    got=fx.get('master') or {}
    if any(got.get(k)!=m[k] for k in ('ceil','gain')):bad.append('master_unverified')
    post,s2,why=read('Mix Master.wav')
    if why:return None,bad+['master_'+why]
    if s2!=sr or post.shape!=pre.shape:return None,bad+['master_length']
    g=gr_stats(pre,post,sr,trim_db=master_trim(m));g['peak']=float(np.abs(post).max())
    if g['peak']>=.99999:g['failures'].append('mix_headroom')
    return g,bad+g['failures']
def gr_stats(pre,post,sr,frame_s=.01,trim_db=0.):
    """Per 10 ms frame: GR = 20*log10(peak(pre)/peak(post)), frames with pre peak above -80 dBFS. -> dict(maxDb, pctOver05, failures).
    trim_db: a constant output level after the limiter (Logic's Limiter Output Level, e.g. -1) is removed first; it is gain,
    not limiting (2026-12-19: an uncompensated -1 dB trim read as >=1 dB GR on 99.9% of frames)."""
    L=min(len(pre),len(post));n=min(int(sr*frame_s),L);m=L//n*n
    a=np.abs(np.asarray(pre[:m])).reshape(m//n,-1).max(1);b=np.abs(np.asarray(post[:m])).reshape(m//n,-1).max(1)*10**(-trim_db/20)
    live=a>1e-4;g=np.maximum(0.,20*np.log10(a[live]/np.maximum(b[live],1e-12))) if live.any() else np.zeros(1)
    mx=float(g.max());pct=float(np.mean(g>.5))
    return dict(maxDb=round(mx,3),pctOver05=round(100*pct,3),failures=(['master_gr'] if mx>GR_MAX or pct>GR_FRAMES else []))
