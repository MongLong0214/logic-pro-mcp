"""Combined MIDI folder: supplied (assisted) MIDI where a part has it; the front end's own audio transcription engines for every other audible part; near-silent parts get none (refine's silent-part rule mutes them). argv: song_dir out_dir"""
import sys,shutil
from pathlib import Path
import mido
from Scripts.score_rebuild import inventory,rhythm,polyphony
from Scripts.score_rebuild.notes import UNPITCHED
song_dir,out=map(Path,sys.argv[1:3]);out.mkdir(parents=True,exist_ok=True)
song=inventory.collect(song_dir/'Mix.wav',song_dir/'stems')
have={inventory.normalized(p.stem):p for p in (song_dir/'assisted').glob('*.mid')}
for part in song.parts:
    k=inventory.normalized(part.name)
    if k in have:
        shutil.copyfile(have[k],out/(part.name+'.mid'));print(part.name,part.role,'assisted',flush=True);continue
    if part.clip is None or inventory.silent(part.clip,song.mix):
        print(part.name,part.role,'silent: no MIDI (muted by refine)',flush=True);continue
    eng=rhythm if part.role in UNPITCHED else polyphony
    notes,_=eng.transcribe(inventory.decode(part.clip,eng.RATE),part.role,[])
    mf=mido.MidiFile(ticks_per_beat=960);tr=mido.MidiTrack();mf.tracks.append(tr)
    tr.append(mido.MetaMessage('set_tempo',tempo=500000));tr.append(mido.MetaMessage('track_name',name=part.name))
    ch=9 if part.role in UNPITCHED else 0
    ev=[]
    for n in notes:
        ev.append((round(n.start*1920),1,n.key,max(1,min(127,int(n.velocity)))));ev.append((round(n.stop*1920),0,n.key,0))
    ev.sort();t=0
    for tick,on,key,vel in ev:
        tr.append(mido.Message('note_on' if on else 'note_off',channel=ch,note=int(key),velocity=vel if on else 0,time=tick-t));t=tick
    mf.save(out/(part.name+'.mid'));print(part.name,part.role,'transcribed',len(notes),flush=True)
