"""Analysis-by-synthesis note fit against the part's own sampler (no song constants).
Templates: score_rebuild.render (offline Sampler of the selected stock patch) -- provisional until Logic-rendered
templates exist. Domain: D-v1.1 (40 ERB-like bands x 256-hop frames, floor max(mix-40 dB, -80 dBFS))."""
import math,json
from pathlib import Path
from dataclasses import replace
import numpy as np
from scipy.signal import resample_poly
from stock_distance import level_features,bands,power,db,component,inspect_bar,shift,HOP
from stock_trials import cuts,portion,note_spans,fit,RATE as SR
from Scripts.score_rebuild import render,runner,instruments
from Scripts.score_rebuild.dynamics import VELOCITY,layout
from Scripts.score_rebuild.voices import RATE as HR

GRID=240                     # 1/16 note at 960 PPQ
ALPHAS=(0,.25,.5,.75,1.)     # legato fraction of the gap to the next onset
RELEASES=(.0057,.05,.15,.4,1.,1.5,2.,3.,4.)  # sampler release, seconds (offline default 252 frames = 5.7 ms)
SIGMA=math.log(4)            # log-normal duration prior width
PRIOR=.5                     # dB of D0 per unit squared z of the duration prior
MAX_EXT=2                    # never extend a note by more than 2 bars
VSTEP=8                      # velocity snap (16 steps)
STEM_ONLY_DB=6.
MASK_DB,FLOOR_DB=40.,-80.

def legato(rows,alpha,bar,mono=False,stop=None):
    """Pull each note-off toward the next later onset in the part (never past it, so no new overlap or
    extra polyphony), on the 1/16 grid. Never shortens. stop(b): tick a stretched end may not pass (stem_stop)."""
    if not alpha:return [tuple(r) for r in rows]
    ons=sorted({r[0] for r in rows});out=[]
    for a,b,k,v in rows:
        i=np.searchsorted(ons,a,side='right');nxt=ons[i] if i<len(ons) else None
        if nxt is None or nxt<=b:out.append((a,b,k,v));continue
        cap=min(nxt,b+MAX_EXT*bar)
        e=b+alpha*(cap-b);e=min(cap,int(math.ceil(e/GRID))*GRID)
        if stop:e=min(e,stop(b))
        out.append((a,max(b,e),k,v))
    return out

def stem_stop(stem,mix,clock):
    """stop(b) for legato: the first tick at or after b where the part's own stem is silent, by the lane's silence rule per frame (every
    band under the D-v1.1 masking floor of the mix, as inventory.silent). Reads the input stem in every bar; no score, no parameter."""
    f=np.maximum(db(bands(power(mix),40))-MASK_DB,FLOOR_DB);x=db(bands(power(stem),40));n=min(len(f),len(x))
    quiet=np.flatnonzero(~(x[:n]>=f[:n]).any(1))*HOP/SR
    def stop(b):
        i=np.searchsorted(quiet,clock.seconds(b))
        if i==len(quiet):return math.inf
        t=float(quiet[i]);lo,hi=b,b+1
        while clock.seconds(hi)<t:hi+=hi-b
        while hi-lo>1:
            m=(lo+hi)//2;lo,hi=(m,hi) if clock.seconds(m)<=t else (lo,m)
        return lo
    return stop

PEDAL_DOWN=30                # ticks after the onset/bar line the pedal goes down
def unchanged(rows0,rows,pedal_iv,release,native_release=0.):
    """True when the revised part is the native performance itself (same notes, no pedal, native release): its live render
    is the native render, so the prediction must use the native render on both sides (it cannot regress or gain)."""
    return sorted(map(tuple,rows))==sorted(map(tuple,rows0)) and not pedal_iv and release==native_release
def pedal(rows,mode,bar):
    """Sustain-pedal candidate (CC64) as (down,up) tick intervals. 'onset': re-pedal at each new onset (up at the next onset);
    'bar': down after each bar line, up at the next bar line. None/'none': no pedal."""
    if mode in (None,'none') or not rows:return []
    end=max(b for a,b,k,v in rows)
    if mode=='onset':
        ons=sorted({r[0] for r in rows});return [(o+PEDAL_DOWN,n) for o,n in zip(ons,ons[1:]+[end]) if n>o+PEDAL_DOWN]
    if mode=='bar':
        js=sorted({a//bar for a,b,k,v in rows});return [(j*bar+PEDAL_DOWN,(j+1)*bar) for j in js]
    raise ValueError(mode)

def sounding(rows,iv):
    """What the sampler hears: a note released while the pedal is down sounds until the pedal goes up."""
    out=[]
    for a,b,k,v in rows:
        e=next((u for d,u in iv if d<=b<u),b);out.append((a,max(b,e),k,v))
    return out

def prior(rows0,rows1):
    z=[math.log((b1-a1)/(b0-a0))/SIGMA for (a0,b0,_,_),(a1,b1,_,_) in zip(rows0,rows1)]
    return PRIOR*float(np.mean(np.square(z))) if z else 0.

def vel_of_gain(g):
    """Velocity whose sampler gain is closest to g (VELOCITY is monotone)."""
    return int(np.clip(np.searchsorted(VELOCITY,g),1,127))

def snap(v):return int(np.clip(VSTEP*round(v/VSTEP),VSTEP,127))

NORMS=json.loads((Path(__file__).resolve().parents[1]/'norms/norms.json').read_text())['families']
SHRINK=.5;MAXDEV=16   # per-note smoothness prior: half way to the curve, at most +-16 from it
def project(vels,family):
    """Project snapped velocities onto the A7 feasible set by construction: >= VSTEP (no silent notes), range <= the
    family's human p99 vel_range (compress toward the top), <= p99 distinct values (16 steps)."""
    b=NORMS[family]['bands'];rmax=b['vel_range']['p99'];v=np.array(vels,float)
    lo=max(VSTEP,v.max()-rmax)
    if v.max()-v.min()>rmax:v=v.max()-(v.max()-v)*(v.max()-lo)/max(v.max()-v.min(),1e-9)
    out=[snap(x) for x in v];top=max(out)
    return [max(x,VSTEP if top-VSTEP<=rmax else top-int(rmax//VSTEP)*VSTEP) for x in out]

DEFAULT_REL_CAP=1.
def release_cap(stem,offs_s,windows,sr):
    """Plausible upper bound on sampler release from the stem's own decay after note-offs in SEARCH windows:
    drop over 250 ms after each note-off that starts a >=250 ms gap -> RT60-equivalent = 60*0.25/drop, median, clipped to [.05,4] s."""
    w=int(.05*sr);rt=[]
    for t in offs_s:
        if not any(a<=t and t+.3<=b for a,b in windows):continue
        i=int(t*sr);e0=np.mean(stem[i:i+w]**2);e1=np.mean(stem[i+int(.25*sr):i+int(.25*sr)+w]**2)
        if e0<=1e-10:continue
        drop=max(10*math.log10(e0/max(e1,1e-12)),.1);rt.append(60*.25/drop)
    return (float(np.clip(np.median(rt),.05,4.)),len(rt)) if len(rt)>=3 else (DEFAULT_REL_CAP,len(rt))

def gaps_off(rows,clock,min_gap=.25):
    iv=sorted((clock.seconds(a),clock.seconds(b)) for a,b,k,v in rows);seg=[]
    for a,b in iv:
        if seg and a<=seg[-1][1]:seg[-1][1]=max(seg[-1][1],b)
        else:seg.append([a,b])
    return [seg[i][1] for i in range(len(seg)-1) if seg[i+1][0]-seg[i][1]>=min_gap]

import os,hashlib
_VERIFIED={}
def program_files(folder,line):
    """Bank files. With NOTEFIT_BANKS=<Instruments.snapshot dir> read ONLY from that read-only snapshot, after verifying every file
    against its sha256 manifest (manifest*.json in the snapshot: {relpath: sha} or [{path|file, sha256}])."""
    snap=os.environ.get('NOTEFIT_BANKS')
    if not snap:return runner.program_files(folder,line)
    snap=Path(snap)
    if snap not in _VERIFIED:
        man,=[m for m in snap.glob('*.json') if 'manifest' in m.name.lower() or 'sha256' in m.name.lower()] or [snap/'manifest.json']
        d=json.loads(man.read_text());items=d.get('files',d) if isinstance(d,dict) else d
        pairs=list(items.items()) if isinstance(items,dict) else [(x.get('path') or x.get('file'),x.get('sha256') or x.get('sha')) for x in items]
        bad=[f for f,h in pairs if hashlib.sha256((snap/f).read_bytes()).hexdigest()!=h]
        assert pairs and not bad,f'bank snapshot hash mismatch: {bad[:5]}'
        _VERIFIED[snap]=len(pairs);print('bank snapshot verified',snap,len(pairs),'files',flush=True)
    i,m=runner.program_files(folder,line)
    cand=[snap/i.name,snap/'Instruments'/i.name];inst=next((c for c in cand if c.exists()),cand[0])
    mp=next((c for c in (snap/'Mappings'/m.name,snap/m.name,m) if c.exists()),m)
    return inst,mp

class Part:
    def __init__(self,folder,clock,line,lj,sj,nb):
        self.line,self.lj,self.sj,self.nb,self.clock=line,lj,sj,nb,clock
        self.zones,_=instruments.load(*program_files(folder,line));self.map=layout(self.zones)
        self.bar=sj['clock']['meter']*960
        self.bars=[portion(lj,sj,j) for j in range(nb)]   # reference note spans stay the ORIGINAL ones
        self.size=round(clock.starts[-1]*HR)
    def play(self,rows,release=RELEASES[0],window=None):
        """Offline render at 22.05 kHz mono. window=[(t0,t1),...] seconds renders only notes sounding in one of them."""
        out=np.zeros(self.size,'f');cnt={};rel=max(1,round(release*HR))
        for a,b,k,v in rows:
            c=cnt.get(k,0);cnt[k]=c+1
            s=round(self.clock.seconds(a)*HR);e=round(self.clock.seconds(b)*HR)
            if window and not any(s<=w1*HR and e+rel>=w0*HR for w0,w1 in window):continue
            z=self.zones[int(self.map[c%len(self.map),k,v])]
            y=render.note(z,k,v,max(1,e-s),release=rel).mean(1);n=min(len(y),self.size-s)
            if n>0:out[s:s+n]+=y[:n]
        return resample_poly(out,SR,HR)

def cells(x,y,notes,mix,keep=None):
    """D-v1.1 d0 (dv11.measure, masked) with optional stem-only exclusion: cells where keep is False are set to the floor on both sides."""
    a,b=level_features(x,notes),level_features(y,notes)
    f=np.maximum(db(bands(power(mix),40))-MASK_DB,FLOOR_DB)
    A,B=np.maximum(a[0],f),np.maximum(b[0],f)
    if keep is not None:A=np.where(keep,A,f);B=np.where(keep,B,f)
    return component((A,a[1]),(B,b[1]))

def stem_only(stems_bar,mix_bar):
    s=sum(bands(power(x),40) for x in stems_bar);m=bands(power(mix_bar),40)
    return db(s)-db(m)<=STEM_ONLY_DB   # True = fit this cell

def nnls_kl(V,T,iters=200,l1=0.):
    """Activations w>=0 minimizing KL(V||sum w_n T_n) + l1*sum w (fixed templates, multiplicative updates).
    V: (cells,), T: (notes,cells)."""
    w=np.ones(len(T));S=T.sum(1)+l1+1e-12
    for _ in range(iters):
        R=V/np.maximum(w@T,1e-12);w*=(T@R)/S
    return w
