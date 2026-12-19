"""Release-0 tail calibration (NOTEFIT_R0) of the template model from the build's own Logic baseline bounce: bisect R0 so the
median energy in the 150 ms after each note-off (model minus Logic, every scored part played at release 0) is 0 dB.
Uses no stem and no D. Prints one JSON line {R0, roles, per_role}. argv: folder song_dir native_run manifest [roles]"""
import sys,json
from pathlib import Path
import numpy as np
def bisect(err,lo=.002,hi=.06,steps=9):
    """Geometric bisection of a model-minus-Logic error that grows with R0; returns R0 at the zero crossing."""
    for _ in range(steps):
        mid=(lo*hi)**.5;lo,hi=(mid,hi) if err(mid)<0 else (lo,mid)
    return (lo*hi)**.5
def main():
    from stock_trials import audio
    import stage_notefit as S
    from notefit import templates as TT
    folder,song,native,man=map(Path,sys.argv[1:5])
    score,sj,nb,parts=S.load_parts(folder,song);lines={l.role:l for l in score.lines}
    roles=sys.argv[5].split(',') if len(sys.argv)>5 else list(parts);SR=22050;db=lambda x:10*np.log10(np.mean(x**2)+1e-20)
    data=[(r,TT.TPart(man,folder,score.clock,lines[r],parts[r]['line'],sj,nb),[tuple(x) for x in parts[r]['line']['rows']],
           audio(native/(parts[r]['name']+'.wav'))) for r in roles]
    def err(r0,which=None):
        TT.CAL.update(C=3.,R0=r0);d=[]
        for r,P,rows,L in data:
            if which and r!=which:continue
            m=P.play(rows);w=int(.15*SR)
            for a,b,k,v in rows:
                e=int(score.clock.seconds(b)*SR)
                if db(L[e:e+w])>-80:d.append(db(m[e:e+w])-db(L[e:e+w]))
        return float(np.median(d))
    R0=bisect(err);print(json.dumps(dict(R0=R0,roles=roles,per_role={r:err(R0,r) for r,*_ in data})))
if __name__=='__main__':main()
