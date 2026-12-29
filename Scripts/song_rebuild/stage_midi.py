"""Combined MIDI folder: supplied (assisted) MIDI where a part has it; the front end's own audio transcription engines for every other audible part; silent parts get none (refine's silent-part rule mutes them).
An audible part the engines leave empty falls back, in order: (a) pitched families: basic-pitch (pinned, LPM_BASIC_PITCH_PYTHON);
(b) unpitched/effects, or (a) empty: onset-only hits (spectral-flux onsets on audible frames) on one fixed key, played by the part's bank
as one-shots; (c) both empty: no MIDI, listed in <out>-untranscribable.json, and refine mutes it with reason no_transcribable_notes.
argv: song_dir out_dir"""
import sys,shutil,json,os,subprocess,tempfile
from pathlib import Path
import numpy as np
import mido
from Scripts.score_rebuild import inventory,rhythm,polyphony
from Scripts.score_rebuild.notes import UNPITCHED
HERE=Path(__file__).resolve().parent
ONE_SHOT_KEY=dict(drums=38,percussion=39)  # GM snare / hand clap; any other family: middle C (60)
GAP=.06    # s: no two flux onsets closer than a 1/32 note at 125 BPM
SHOT=.25   # s: one-shot length cap
NO_NOTES='no_transcribable_notes'

def marker_path(midi):
    return midi.with_name(midi.name+'-untranscribable.json')

def write_untranscribable(midi,parts):
    marker=marker_path(midi)
    if parts:marker.write_text(json.dumps(dict(reason=NO_NOTES,parts=parts)))
    else:marker.unlink(missing_ok=True)

def write(path,name,ch,notes):
    mf=mido.MidiFile(ticks_per_beat=960);tr=mido.MidiTrack();mf.tracks.append(tr)
    tr.append(mido.MetaMessage('set_tempo',tempo=500000));tr.append(mido.MetaMessage('track_name',name=name))
    ev=[]
    for a,b,k,v in notes:
        ev.append((round(a*1920),1,int(k),max(1,min(127,int(v)))));ev.append((round(b*1920),0,int(k),0))
    ev.sort();t=0
    for tick,on,key,vel in ev:
        tr.append(mido.Message('note_on' if on else 'note_off',channel=ch,note=key,velocity=vel if on else 0,time=tick-t));t=tick
    mf.save(path)

def basic_pitch(part):
    py=os.environ.get('LPM_BASIC_PITCH_PYTHON')
    if not py:return []
    fam={'woodwinds':'lead','brass':'lead','keyboard':'keys'}.get(part.role,part.role)
    r=json.loads((HERE/'norms/physical_ranges.json').read_text()).get(fam,{'low':21,'high':108});lo,hi=r['low'],r['high']
    with tempfile.TemporaryDirectory(dir=os.environ.get('LPM_SCRATCH')) as d:
        r=subprocess.run([py,'-I',str(HERE/'basic_pitch_notes.py'),str(part.clip.path),str(lo),str(hi)],capture_output=True,text=True,
                         env=dict(os.environ,TMPDIR=d,HOME=d))
    if r.returncode:print(part.name,'basic-pitch failed',r.stderr[-300:],flush=True);return []
    return [tuple(n) for n in json.loads(r.stdout.strip().splitlines()[-1])]

def onsets(part,mix):
    """Spectral-flux onsets on the scorer's band grid, kept only where the stem is above the D-v1.1 masking floor."""
    dv11,sd,st=inventory._scorer()
    level=sd.db(sd.bands(sd.power(st.audio(part.clip.path)),40))
    floor=inventory.floor(mix);k=min(len(level),len(floor));level=level[:k]
    audible=(level>=floor[:k]).any(1)
    flux=np.r_[0,np.maximum(np.diff(level,axis=0),0).sum(1)]
    cand=[i for i in range(1,k-1) if audible[i] and flux[i]>=flux[i-1] and flux[i]>flux[i+1] and flux[i]>flux.mean()+2*flux.std()]
    hits,last=[],-1e9
    for i in cand:
        t=i*sd.HOP/sd.RATE
        if t-last>=GAP:hits.append((t,i));last=t
    if not hits:return []
    peak=np.array([level[i].max() for _,i in hits]);lo,hi=peak.min(),peak.max()
    key=ONE_SHOT_KEY.get(part.role,60);out=[]
    for j,(t,i) in enumerate(hits):
        end=min(t+SHOT,hits[j+1][0] if j+1<len(hits) else t+SHOT)
        out.append((t,end,key,40+70*(peak[j]-lo)/max(hi-lo,1e-9)))
    return out

if __name__=='__main__':
    song_dir,out=map(Path,sys.argv[1:3]);out.mkdir(parents=True,exist_ok=True)
    song=inventory.collect(song_dir/'Mix.wav',song_dir/'stems')
    have={inventory.normalized(p.stem):p for p in (song_dir/'assisted').glob('*.mid')}
    empty=[]
    for part in song.parts:
        k=inventory.normalized(part.name)
        if k in have:
            shutil.copyfile(have[k],out/(part.name+'.mid'));print(part.name,part.role,'assisted',flush=True);continue
        if part.clip is None or inventory.silent(part.clip,song.mix):
            print(part.name,part.role,'silent: no MIDI (muted by refine)',flush=True);continue
        eng=rhythm if part.role in UNPITCHED else polyphony
        notes,_=eng.transcribe(inventory.decode(part.clip,eng.RATE),part.role,[])
        rows=[(n.start,n.stop,n.key,n.velocity) for n in notes];how='transcribed'
        if not rows and part.role not in UNPITCHED and part.role!='effects':rows=basic_pitch(part);how='fallback basic-pitch'
        if not rows:rows=onsets(part,song.mix);how='fallback onset-hits'
        if not rows:
            empty.append(part.name);print(part.name,part.role,'no_transcribable_notes: muted, still scored',flush=True);continue
        write(out/(part.name+'.mid'),part.name,9 if part.role in UNPITCHED else 0,rows);print(part.name,part.role,how,len(rows),flush=True)
    write_untranscribable(out,empty)
