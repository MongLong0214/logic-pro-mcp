"""Template renderer: synthesize a part from Logic-rendered single-note templates (manifest from the live template job).
note(key, vel, dur, release) = template(key, layer(key,vel))[:dur] (a looped zone held past the template's note-off
continues its sustain, see sustain()), then after note-off the same sample continues under a
release envelope env(t) = 10^(-3 t / T60), T60 = C*release + R0 (fitted to the Logic release-ladder bounces), times the
velocity gain from the part's ladder (cubic velocity curve with per-layer offsets removed, relative to the template's velocity).
Missing (key, layer): nearest templated key of the same layer, resampled by the pitch ratio. Round-robin: cycle 0 only.
Same play() interface as core.Part."""
import json
from pathlib import Path
import numpy as np, soundfile as sf
from scipy.signal import resample_poly
from Scripts.score_rebuild import runner,instruments
from Scripts.score_rebuild.dynamics import layout
from notefit.core import program_files
from stock_trials import portion,RATE as SR
HR=44100
CAL={'C':1.,'R0':.01}   # parametric fallback: T60 seconds = C*release + R0
def r0_setting(default=.005):
    """Release-0 tail time R0 (s): NOTEFIT_R0, measured per build from its own Logic baseline by notefit/calib_r0.py."""
    import os
    v=os.environ.get('NOTEFIT_R0');return float(v) if v else default
ENV={}                  # per quantised Logic release value (s): (k,p) with env dB(t) = -k*(t/release)**p (fitted to Logic bounces)
def env_db(t,release):
    if release in ENV:k,p=ENV[release];return -k*(t/release)**p
    return -60*t/(CAL['C']*release+CAL['R0'])
def tail_s(release):
    if release in ENV:k,p=ENV[release];return min(release*(100/k)**(1/p),8.)
    return min(CAL['C']*release+CAL['R0'],8.)
SUSTAIN_S,XFADE_S=.5,.05
def sustain(w,hn,frames):
    """A looped zone held past the template's note-off (hn frames): the template's last SUSTAIN_S before note-off repeats with
    XFADE_S equal-power crossfades up to the note length (frames). The release part w[hn:] follows it."""
    seg=w[hn-int(SUSTAIN_S*HR):hn].astype('f');x=int(XFADE_S*HR);fi=np.sin(np.linspace(0,np.pi/2,x))**2;fo=1-fi
    body=[w[:hn].astype('f')];need=frames-hn
    while need>0:
        s=seg.copy();s[:x]=s[:x]*fi+body[-1][-x:]*fo;body[-1]=body[-1][:-x]
        body.append(s);need-=len(s)-x
    return np.concatenate(body)[:frames]
class Bank:
    def __init__(self,manifest,folder,line):
        m=json.loads(Path(manifest).read_text());notes=[n for n in m['notes'] if n['track']==line.name]
        self.zones,_=instruments.load(*program_files(folder,line));self.map=layout(self.zones)
        x,sr=sf.read(notes[0]['render'],always_2d=True);assert sr==HR;x=x.mean(1).astype('f')
        cut=lambda n:x[round(n['start_s']*HR):round((n['stop_s']+n['tail_s'])*HR)]
        self.T={};self.hold={}
        for n in notes:
            if n['kind']!='template':continue
            z=int(self.map[0,n['pitch'],n['velocity']]);self.T[n['pitch'],z]=(cut(n),n['velocity']);self.hold[n['pitch'],z]=n['stop_s']-n['start_s']
        lad=[n for n in notes if n['kind']=='ladder']
        self.lkey=lad[0]['pitch'];lv=np.array([n['velocity'] for n in lad],float)
        ll=np.array([20*np.log10(np.sqrt(np.mean(cut(n)[:int(.3*HR)]**2))+1e-9) for n in lad])
        o=np.argsort(lv);lv,ll=lv[o],ll[o]
        # velocity curve without layer jumps: ll = cubic(v) + per-layer offset (layers of the ladder key), least squares
        seg=np.array([int(self.map[0,self.lkey,int(v)]) for v in lv]);us=sorted(set(seg))
        X=np.c_[np.stack([(lv/127)**p for p in (1,2,3)],1),np.stack([seg==u for u in us],1).astype(float)]
        self.coef=np.linalg.lstsq(X,ll,rcond=None)[0][:3];self.lv,self.ll=lv,ll
        self.val=[n for n in notes if n['kind']=='validation'];self.wave=x;self.miss=0
    def curve(self,v):return float(sum(c*(v/127)**p for c,p in zip(self.coef,(1,2,3))))
    def gain_db(self,v,vt):return self.curve(v)-self.curve(vt)
    def template(self,k,v):
        z=int(self.map[0,k,v])
        if (k,z) in self.T:return self.T[k,z]
        self.miss+=1;zz=self.zones[z]
        same=[(kk,t) for (kk,zi),t in self.T.items() if self.zones[zi].hard==zz.hard and self.zones[zi].soft==zz.soft] or [(kk,t) for (kk,zi),t in self.T.items()]
        kk,(w,vt)=min(same,key=lambda e:abs(e[0]-k))
        if kk==k:return w,vt
        pos=np.arange(int(len(w)/2**((k-kk)/12)))*2**((k-kk)/12);return np.interp(pos,np.arange(len(w)),w).astype('f'),vt
    def note(self,k,v,frames,release):
        w,vt=self.template(k,v);tail=int(tail_s(release)*HR)+1
        z=int(self.map[0,k,v]);hold=self.hold.get((k,z))
        if hold is None:   # missed key: shortest template hold of the same layer
            same=[h for (kk,zi),h in self.hold.items() if self.zones[zi].soft==self.zones[z].soft] or list(self.hold.values());hold=min(same)
        hn=int(hold*HR)
        if self.zones[z].loop and frames>hn>int(SUSTAIN_S*HR):y=np.concatenate([sustain(w,hn,frames),w[hn:hn+tail].astype('f')])
        else:y=w[:frames+tail].copy()
        if len(y)>frames:
            t=np.arange(len(y)-frames)/HR;y[frames:]*=10**(env_db(t,release)/20)
        return y*10**(self.gain_db(v,vt)/20)
class TPart:
    """Drop-in for core.Part using a template Bank."""
    def __init__(self,manifest,folder,clock,line,lj,sj,nb):
        self.line,self.lj,self.sj,self.nb,self.clock=line,lj,sj,nb,clock;self.bank=Bank(manifest,folder,line)
        self.bar=sj['clock']['meter']*960;self.bars=[portion(lj,sj,j) for j in range(nb)];self.size=round(clock.starts[-1]*HR)
    def play(self,rows,release=0.,window=None):
        out=np.zeros(self.size,'f');t60=tail_s(release)
        for a,b,k,v in rows:
            s=round(self.clock.seconds(a)*HR);e=round(self.clock.seconds(b)*HR)
            if window and not any(s<=w1*HR and e+t60*HR>=w0*HR for w0,w1 in window):continue
            y=self.bank.note(k,v,max(1,e-s),release);n=min(len(y),self.size-s)
            if n>0:out[s:s+n]+=y[:n]
        return resample_poly(out,SR,HR)
