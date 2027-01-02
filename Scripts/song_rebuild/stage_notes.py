"""New front-end notes for a song that is already built, on that build's own programs, so that run.py can bounce them and the scorer can
compare them with the original: refine.repair on the supplied MIDI, the grid, velocities fitted to the stem on the draft programs, the
human norms, then the drums' levels fitted on the final programs. Unpitched edits and damping require stem evidence.
argv: original_build_folder song_dir supplied_midi_dir out_dir -> out_dir/MIDI for `run.py song out2 out_dir/MIDI`"""
import hashlib,json,sys
from dataclasses import replace
from math import gcd
from pathlib import Path
import mido
import numpy as np
import soundfile as sf
from scipy.signal import resample_poly
import common
from stage_midi import NO_NOTES,write_untranscribable
from Scripts.score_rebuild import inventory
from Scripts.score_rebuild.storage import private_dir
from stage_notefit import audio,load_parts,stem_path,write_mid
from Scripts.score_rebuild import conform,dynamics,fading,instruments,kit,refine,render,runner,voices
from Scripts.score_rebuild.notes import Note, UNPITCHED
from notefit.sampler import Clock, Part
from notefit import sampler
import strike

KIT=True      # two sounds on one kit key become two keys (score_rebuild/kit.py)
FADES=('strings',)      # part types whose looped notes end where the held recording leaves the stem: the ones that met it on known truth

def supplied(path):
    """(start, stop, key, velocity) in seconds; two notes of one key at one moment are one."""
    out={};on={};t=0
    for m in mido.MidiFile(path):
        t+=m.time
        if m.type=='note_on' and m.velocity:on.setdefault(m.note,[]).append((t,m.velocity))
        elif m.type in('note_on','note_off') and on.get(m.note):
            a,v=on[m.note].pop(0);o=out.get((a,m.note));b=max(t,a+1e-3)
            out[a,m.note]=Note(a,b,m.note,max(v,1)) if o is None else Note(a,max(b,o.stop),m.note,max(v,o.velocity))
    return tuple(sorted(out.values()))
def stem(path,rate):
    w,sr=sf.read(str(path),always_2d=True);g=gcd(rate,sr)
    return resample_poly(w,rate//g,sr//g,axis=0).astype('f') if sr!=rate else w.astype('f')
def bank(folder,sub,name):
    return instruments.load(folder/sub/'Instruments'/name,folder/sub/'Mappings'/(name+'.json'))[0]
def sounds(score,line,zones,target,mono):
    """two clearly different sounds of one kit key get two keys, then the levels are fitted again -> (line, zones or None when nothing changed, report)"""
    clock=score.clock;rows,Z,split=kit.split(clock,target,line,zones)
    if not split:return line,None,split
    (line,_),=render.expression(clock,target,[(replace(line,rows=tuple(rows)),Z)],tiers=True);line,_=conform.line(score,line,lambda:mono)
    return line,Z,split
def decide(score, original, proposal, zones, target, other, split, program):
    clock = Clock(score.clock.tempi, score.clock.meter)
    bleed = resample_poly(other, voices.RATE//gcd(voices.RATE,refine.RATE),
                         refine.RATE//gcd(voices.RATE,refine.RATE),axis=0).mean(1)
    bleed = np.pad(bleed[:len(target)], (0,max(0,len(target)-len(bleed))))
    # A split may supply a new recording on an unused key. Never replace a
    # baseline hit's sample behind the back of the paired comparison.
    used = {q[2] for q in original.rows}
    mates = {v['to']: k for k,v in split.items() if v['to'] not in used}
    # A split collapses the destination layers into one. Do not transfer
    # the first layer's articulation to a different prior on the same key.
    mates = {dst:src for dst,src in mates.items()
             if len({(z.oneshot,z.choke) for z in zones if z.root==dst})==1}
    bank = zones
    if mates:
        bank = [z for z in zones if z.root not in mates]
        for z in program:
            if z.root in mates:
                prior = next(p for p in zones if p.root == z.root)
                bank.append(replace(z, oneshot=prior.oneshot, choke=prior.choke))
        bank.sort(key=lambda z:(z.cycle,z.root,z.soft))
    rows, chosen, record = strike.choose(clock, original.rows, proposal.rows, bank,
                                         target.mean(1), bleed, mates)
    result = replace(original,rows=rows)
    if rows != original.rows and conform.line(score,result)[0].rows != rows:
        # The front end would otherwise introduce new, untested edits.
        rows, chosen, record = strike.choose(clock, original.rows, original.rows, zones,
                                             target.mean(1), bleed)
        result = replace(original,rows=rows)
        record['rejected'] = 'would require further conformance edits'
    unused = set(mates) - {q[2] for q in rows}
    if unused:
        chosen = [z for z in chosen if z.root not in unused] + [z for z in zones if z.root in unused]
        chosen.sort(key=lambda z:(z.cycle,z.root,z.soft))
        record['zones'] = [v for v in record['zones'] if v['root'] not in unused]
        record['zones'].extend(strike.keep_report([z for z in zones if z.root in unused])['zones'])
        record['zones'].sort(key=lambda v:(v['cycle'],v['root'],v['soft']))
    # No replacement mapping for note-only edits or an abstention.
    if len(chosen)==len(zones) and set(map(id,chosen))==set(map(id,zones)):
        chosen = None
    return result,chosen,record

def expand_pitched(part, rows):
    """Approximate transposed pitched notes by linear interpolation for dry comparison only."""
    index = part.map.copy()
    zones = list(part.zones)
    expanded = {}
    for a,b,k,v in rows:
        i = int(part.map[0,k,v])
        z = part.zones[i]
        if k == z.root:
            continue
        n = part.clock.sample(b)-part.clock.sample(a)+sampler.release_samples(0)+2
        expanded[i,k] = max(n,expanded.get((i,k),0))
    for (i,k),n in expanded.items():
        z = zones[i]
        pos = np.arange(n)*2**((k-z.root)/12)
        if z.loop:
            a,b = z.loop
            pos = np.where(pos>=b,a+(pos-a)%(b-a),pos)
        ok = pos < len(z.wave)-1
        j = pos[ok].astype(int)
        f = (pos[ok]-j)[:,None]
        wave = np.zeros((n,2))
        wave[ok] = z.wave[j]*(1-f)+z.wave[j+1]*f
        index[0,k,part.map[0,k]==i] = len(zones)
        zones.append(replace(z,root=k,wave=wave,loop=None))
    part.zones,part.map = zones,index
    return len(expanded)


def predict(part, proposal, native):
    """Dry prediction on the proposed program, using the earlier trial's pitched approximation."""
    if 'skipped' in proposal or ('program' not in proposal and tuple(proposal['rows']) == part.line.rows):
        return native
    if 'program' in proposal:
        part.zones = proposal['program']
        part.map = dynamics.layout(part.zones)
    if part.line.role not in UNPITCHED:
        expand_pitched(part, proposal['rows'])
    return part.play(proposal['rows'])


def select(proposal, decision):
    proposal['choice'] = decision
    if decision['taken'] == 'first':
        proposal['rows'] = proposal['line']['rows']
        proposal.pop('program', None)
        proposal.setdefault('skipped', 'no improvement on search bars')


def notes(folder, song, midi, *, native=None, evaluate=None):
    score, sj, made = proposals(folder, song, midi)
    nb = len(sj['clock']['tempi'])
    mix = audio(song/'Mix.wav')
    if native is None:
        native = folder/common.read_json(folder/'audit.json')['host']['arrangement']
    for line in score.lines:
        r = line.role
        if r not in made:
            continue
        q = made[r]
        part = Part(folder, line, q['line'], sj, nb)
        ref = common.cuts(audio(stem_path(song/'stems',r)), part.bars)
        mx = common.cuts(mix, part.bars)
        search, held = common.panel(ref)
        first = audio(native/(line.name+'.wav'))
        fitted = predict(part, q, first) if search else first
        decision = common.search_choice(search, part.bars, ref, mx, first, fitted)
        select(q, decision)
        if evaluate:
            evaluate(r, part.bars, ref, mx, first, fitted, decision, held)
    return score, sj, made


def proposals(folder,song,midi):
    score,sj,nb,parts=load_parts(folder,song);clock=score.clock;lines={l.role:l for l in score.lines if l.role in parts};out={}
    W={r:stem(p['stem'],refine.RATE) for r,p in parts.items()};n=min(map(len,W.values()))
    for r,p in parts.items():
        path=stem_path(midi,r).with_suffix('.mid')
        if not path.exists():
            if r not in UNPITCHED:
                out[r]=dict(line=p['line'],skipped='no supplied MIDI')
            else:
                zones=bank(folder,'',p['name'])
                out[r]=dict(line=p['line'],rows=lines[r].rows,skipped='no supplied MIDI',
                            info=dict(strike=strike.keep_report(zones,'no supplied MIDI')))
            continue
        given=tuple(q for q in supplied(path) if q.start<n/refine.RATE);target=stem(p['stem'],voices.RATE);mono=audio(p['stem'])
        other=sum((W[k][:n] for k in W if k!=r),np.zeros_like(W[r][:n]))
        made,info=refine.repair(W[r][:n],r,given,other)
        program=None
        line=replace(lines[r],compressed=False,rows=tuple((clock.tick(m.start),clock.tick(m.stop),m.key,m.velocity) for m in made))
        line=refine.regularize(clock,line);draft=bank(folder,'Draft',p['name'])
        (line,_),=render.expression(clock,target,[(line,draft)],tiers=True)
        if lines[r].compressed:line=replace(line,rows=runner.compress_kit(line.rows,draft))  # the final program's layers were moved the same way
        line,_=conform.line(score,line,lambda:mono)
        if r=='drums':
            zones=bank(folder,'',p['name'])
            (line,_),=render.expression(clock,target,[(line,zones)],tiers=True)
            line,_=conform.line(score,line,lambda:mono)
            if KIT:line,program,info['split']=sounds(score,line,zones,target,mono)
        if r in UNPITCHED:
            line,program,info['strike']=decide(score,lines[r],line,bank(folder,'',p['name']),
                                               target,other,info.get('split',{}),program)
        if r in FADES:
            zones=bank(folder,'',p['name']);index=dynamics.layout(zones)[0];sec=clock.seconds
            held=[(sec(a),sec(b),k,v) for a,b,k,v in line.rows]
            stops=fading.ends(W[r][:n],sum(W[k][:n] for k in W if k!=r),held,lambda k,v:zones[int(index[k,v])])
            line,_=conform.line(score,replace(line,rows=tuple((a,b if u==h[1] else max(a+30,clock.tick(u)),k,v) for (a,b,k,v),h,u in zip(line.rows,held,stops))),lambda:mono)
        out[r]=dict(line=p['line'],rows=[tuple(map(int,q)) for q in line.rows],info=info)
        if program is not None:out[r]['program']=program
        elif r in UNPITCHED and tuple(out[r]['rows'])==lines[r].rows:
            out[r]['skipped']='unchanged performance and program'
    return score,sj,out
def untranscribable(folder,song):
    # Empty takes have no score line. Their part numbers index inventory.collect's stem order.
    rows=common.read_json(folder/'Score/performance.json')['measurements']['instruments']
    empty=[r for r in rows if r.get('n')==0 and (r.get('selection') or {}).get('reason')==NO_NOTES]
    if not empty:return []
    parts=inventory.collect(song/'Mix.wav',song/'stems').parts
    names=[]
    for row in empty:
        i=row['part']
        if not 0<=i<len(parts) or parts[i].role!=row['role']:raise ValueError(f'original part {i} does not match stems')
        receipt=folder/'Score'/f'source-{i:03d}.json'
        if receipt.exists() and common.read_json(receipt)['source']['audio']!=parts[i].clip.sha:
            raise ValueError(f'original audio changed for part {i}')
        names.append(parts[i].name)
    return names

def main():
    folder,song,midi,out=map(Path,sys.argv[1:5])
    if common.made_as_is(folder):raise SystemExit(f'{folder} was itself made from as-is notes; name the original build')
    empty=untranscribable(folder,song)
    score,sj,made=notes(folder,song,midi);d=out/'MIDI';d.mkdir(parents=True,exist_ok=False)
    write_untranscribable(d,empty)
    for r,q in made.items():
        write_mid(d/(q['line']['name']+'.mid'),q.get('rows') or q['line']['rows'],q['line'],sj)
        print(r,len(q['line']['rows']),'->',len(q.get('rows') or q['line']['rows']),q.get('info') or q['skipped'],flush=True)
        if 'program' in q:instruments.save(q['line']['name'],q['program'],private_dir(d.resolve()/'programs/Instruments'/q['line']['name']),private_dir(d.resolve()/'programs/Mappings')/(q['line']['name']+'.json'))
    (d/'banks-from').write_text(str(folder.resolve()))
    (d/'unfitted.json').write_text(json.dumps([r for r,q in made.items() if 'skipped' in q]))
    (out/'choices.json').write_text(json.dumps({r:q['choice'] for r,q in made.items()},indent=1,allow_nan=False))
    (out/'strike.json').write_text(json.dumps(
        {r:q['info']['strike'] for r,q in made.items() if 'strike' in q.get('info',{})},
        default=lambda x:x.item(), allow_nan=False))
    (out/'notes.json').write_text(json.dumps({r:q.get('rows') for r,q in made.items()}))
    print('sha256',hashlib.sha256((out/'notes.json').read_bytes()).hexdigest())
if __name__=='__main__':main()
