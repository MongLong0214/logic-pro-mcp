"""Logic note-template request (owner rule 5, minimal). Per part (its own Sampler patch):
- templates: one long note per unique (pitch, velocity layer) the note-fit MIDI reaches, played at the layer's top velocity,
  held past the part's longest used duration, then note-off and a recorded tail. Shorter durations and Release are built offline
  from this note + the live release-calibration curve. Round-robin cycles are not rendered separately (cycle 0 only).
- velocity ladder: one key (the part's most used pitch), every 8 velocities across 1..127 plus each layer edge -> gain per velocity
  within a layer (no per-velocity templates).
- validation: 10 random real notes from the note-fit MIDI over all parts (seed 1749), at their real length/velocity,
  for predicted-vs-Logic-bounce comparison.
Dry, no FX, fader 0 dB, Release 0.05 s; one bounce per part; notes separated by the tail time. argv: folder notefit_out"""
import sys,json,random
from collections import Counter
from pathlib import Path
from Scripts.score_rebuild import unattended,runner,instruments
from Scripts.score_rebuild.dynamics import layout
TAIL_S=4.;MARGIN_S=.5;RELEASE=.05
def main():
    folder,out=map(Path,sys.argv[1:3]);score=unattended.read_score(folder);R=json.loads((out/'notefit-rows.json').read_text())
    req=json.loads((out/'live-request.json').read_text()) if (out/'live-request.json').exists() else {};T={};pool=[]
    for l in score.lines:
        if l.role not in R:continue
        d,m=runner.program_files(folder,l);zones,_=instruments.load(d,m);mp=layout(zones);rows=R[l.role]['rows']
        sec=lambda a,b:score.clock.seconds(b)-score.clock.seconds(a)
        hold=round(max(sec(a,b) for a,b,_,_ in rows)+MARGIN_S,2)
        pairs=sorted({(k,zones[int(mp[0,k,v])].soft,zones[int(mp[0,k,v])].hard) for _,_,k,v in rows})
        key=Counter(k for _,_,k,_ in rows).most_common(1)[0][0]
        edges=sorted({max(1,z.soft) for z in zones if z.low<=key<=z.high}|{z.hard for z in zones if z.low<=key<=z.high})
        ladder=sorted(set(range(8,128,8))|set(edges)|{1})
        n_t=len(pairs);n_l=len(ladder)
        minutes=round((n_t*(hold+TAIL_S)+n_l*(1+TAIL_S))/60,1)
        T[l.role]=dict(track=l.name,patch=str((d/(l.name+'.exs')).resolve()),release_s=RELEASE,
                       templates=dict(count=n_t,hold_s=hold,tail_s=TAIL_S,notes=[dict(pitch=k,velocity=h,layer=[s,h]) for k,s,h in pairs]),
                       velocity_ladder=dict(pitch=key,velocities=ladder,hold_s=1.,tail_s=TAIL_S,count=n_l),
                       renders=n_t+n_l,est_minutes=minutes)
        pool+=[(l.role,l.name,a,b,k,v) for a,b,k,v in rows]
    val=random.Random(1749).sample(pool,10)
    V=[dict(part=r,track=n,pitch=k,velocity=v,start_tick=a,length_s=round(score.clock.seconds(b)-score.clock.seconds(a),4),tail_s=TAIL_S) for r,n,a,b,k,v in val]
    vmin=round(sum(x['length_s']+TAIL_S for x in V)/60,1)
    req['templates']=dict(purpose='Logic-rendered templates for the note fit (replace the provisional offline renderer); minimal set per owner',
        render='dry, no FX, fader 0 dB, Sampler amp Release 0.05 s (read back); one bounce per part; notes back to back with tail gaps',
        parts=T,validation=dict(notes=V,est_minutes=vmin,use='predict each from templates+ladder+release curve, compare with Logic bounce (rule 5)'),
        total_renders=sum(v['renders'] for v in T.values())+len(V),total_est_minutes=round(sum(v['est_minutes'] for v in T.values())+vmin,1))
    (out/'live-request.json').write_text(json.dumps(req,indent=1))
    print({r:(v['templates']['count'],v['velocity_ladder']['count'],v['est_minutes']) for r,v in T.items()},'validation',len(V),vmin,'total',req['templates']['total_renders'],req['templates']['total_est_minutes'])
if __name__=='__main__':main()
