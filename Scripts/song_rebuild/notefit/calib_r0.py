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
def after_off_error(data,clock,r0,which=None):
    """Median dB (model minus Logic) in the 150 ms after every note-off; data = [(role, TPart, rows, logic_audio)]."""
    from notefit import templates as TT
    TT.CAL.update(C=3.,R0=r0);d=[];SR=22050;db=lambda x:10*np.log10(np.mean(x**2)+1e-20);w=int(.15*SR)
    for r,P,rows,L in data:
        if which and r!=which:continue
        m=P.play(rows)
        for a,b,k,v in rows:
            e=int(clock.seconds(b)*SR)
            if db(L[e:e+w])>-80:d.append(db(m[e:e+w])-db(L[e:e+w]))
    return float(np.median(d))
def calibrate(data,clock):
    R0=bisect(lambda r:after_off_error(data,clock,r));return R0,{r:after_off_error(data,clock,R0,r) for r,*_ in data}
def choose(env_value,run_calibration,missing):
    """R0 used by the note fit: NOTEFIT_R0 overrides; otherwise calibrated on the build's own baseline, which must exist."""
    if env_value:return dict(R0=float(env_value),source='override')
    if missing:raise SystemExit('R0 calibration: baseline render missing '+', '.join(missing))
    R0,per=run_calibration();return dict(R0=R0,source='calibrated',perRole=per)
def resolve(folder,song_dir,native,manifest):
    """The R0 the template model uses for this build (one function for the note fit AND the rule-5 proof): NOTEFIT_R0 if set,
    else calibrated on the build's own Logic baseline run `native` (never on validation notes). Sets templates.CAL."""
    import os
    from stock_trials import audio
    import stage_notefit as S
    from notefit import templates as TT
    folder,song_dir,native=Path(folder),Path(song_dir),Path(native)
    score,sj,nb,parts=S.load_parts(folder,song_dir);lines={l.role:l for l in score.lines}
    miss=[str(native/(p['name']+'.wav')) for p in parts.values() if not (native/(p['name']+'.wav')).is_file()]
    def run_cal():
        data=[(r,TT.TPart(manifest,folder,score.clock,lines[r],p['line'],sj,nb),[tuple(x) for x in p['line']['rows']],audio(native/(p['name']+'.wav'))) for r,p in parts.items()]
        return calibrate(data,score.clock)
    r=choose(os.environ.get('NOTEFIT_R0'),run_cal,miss);TT.CAL.update(C=3.,R0=r['R0']);r.update(baseline=native.name);return r
def main():
    from stock_trials import audio
    import stage_notefit as S
    from notefit import templates as TT
    folder,song,native,man=map(Path,sys.argv[1:5])
    score,sj,nb,parts=S.load_parts(folder,song);lines={l.role:l for l in score.lines}
    roles=sys.argv[5].split(',') if len(sys.argv)>5 else list(parts);SR=22050;db=lambda x:10*np.log10(np.mean(x**2)+1e-20)
    data=[(r,TT.TPart(man,folder,score.clock,lines[r],parts[r]['line'],sj,nb),[tuple(x) for x in parts[r]['line']['rows']],
           audio(native/(parts[r]['name']+'.wav'))) for r in roles]
    R0,per=calibrate(data,score.clock);print(json.dumps(dict(R0=R0,roles=roles,per_role=per)))
if __name__=='__main__':main()
