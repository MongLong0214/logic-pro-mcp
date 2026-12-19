"""Logic-rendered note templates (owner rule 5) on a certified build's own Sampler banks, in one arrangement session.
Builds a template score (same lines/banks, 120 bpm clock long enough for the request) from live-request.json['templates'],
runs the standard verified arrangement session on it (create from MIDI, banks, save/reopen, reopened-MIDI check, one solo
bounce per part), then writes manifest.json (part, kind, pitch, velocity, rr, start/stop s, render sha256 of the part bounce).
Sampler amp Release is the generated-project default (0 ms); the release curve comes from the RelCal ladder.
Round robin: on patches whose zone layout alternates samples, every template note is repeated once per RR slot.
argv: folder live-request.json"""
import signal;signal.signal(signal.SIGINT,signal.default_int_handler)  # logic-run starts ops in the background, where SIGINT arrives ignored; restore it so SIGINT stops an op through its finally blocks (2026-12-18 23:10)
import sys,json,math,hashlib
from dataclasses import replace
from pathlib import Path
from Scripts.score_rebuild import unattended as u,midi,runner,instruments
from Scripts.score_rebuild.beat import Clock
from Scripts.score_rebuild.dynamics import layout
from Scripts.score_rebuild.storage import read_json
folder=Path(sys.argv[1]).resolve(strict=True);_r=json.loads(Path(sys.argv[2]).read_text())
if 'rows_from' in _r:  # baseline mode: render another score's notes (same song clock) on this build's banks
    _src=json.loads(Path(_r['rows_from']).read_text())['score']
    _r={'parts':{}};BASE={l['role']:tuple(map(tuple,l['rows'])) for l in _src['lines'] if not l['muted']};BASE_CLOCK=_src['clock']
else:BASE=None
req=_r['templates'] if 'templates' in _r else dict(parts={k:dict(templates=v) for k,v in _r['parts'].items()})  # supplementary format: parts.<role>={notes,hold_s,tail_s}
TPS=1920  # ticks per second at 120 bpm, 960 ppq
orig_read=u.read_score
manifest=[]
def template_score(score):
    if BASE is not None:
        assert list(score.clock.tempi)==list(BASE_CLOCK['tempi']),'baseline score has a different clock'
        lines=[replace(l,rows=BASE.get(l.role,()) if not l.muted else (),cc=()) for l in score.lines]
        for l in lines:
            for a,b,k,v in l.rows:manifest.append(dict(part=l.role,track=l.name,kind='baseline',pitch=k,velocity=v,rr=0,start_s=None,stop_s=None,tail_s=0))
        return replace(score,lines=tuple(lines))
    lines=[];end=0.
    for l in score.lines:
        P=req['parts'].get(l.role)
        if l.muted:lines.append(replace(l,rows=(),cc=()));continue
        if not P:  # 2026-12-18 22:18: subset drops parts with nothing to render; the active track still needs its pad
            print('template part not requested, pad only:',l.role,file=sys.stderr);P={'templates':{'notes':[]}}
        rr=layout(instruments.load(*runner.program_files(folder,l))[0]).shape[0] if P['templates']['notes'] else 1
        t=1.;rows=[]
        def add(kind,k,v,hold,tail,slot=0):
            nonlocal t
            a,b=2*round(t*TPS/2),2*round((t+hold)*TPS/2);rows.append((a,b,int(k),int(v)))  # host import requires even ticks
            manifest.append(dict(part=l.role,track=l.name,kind=kind,pitch=int(k),velocity=int(v),rr=slot,start_s=a/TPS,stop_s=b/TPS,tail_s=tail))
            t+=hold+tail
        T=P['templates']
        for n in T['notes']:
            for slot in range(rr):add('template',n['pitch'],n['velocity'],T['hold_s'],T['tail_s'],slot)
        L=P.get('velocity_ladder')
        if L:
            for v in L['velocities']:add('ladder',L['pitch'],v,L['hold_s'],L['tail_s'])
        for n in req.get('validation',{}).get('notes',[]):
            if n['part']==l.role:add('validation',n['pitch'],n['velocity'],n['length_s'],n['tail_s'])
        if not rows:  # a requested-but-empty part still gets one silent-velocity pad so every active track has a region
            k0=next(iter(sorted({r[2] for r in l.rows})),60);rows=[(960,1200,k0,1)]
            manifest.append(dict(part=l.role,track=l.name,kind='pad',pitch=k0,velocity=1,rr=0,start_s=960/TPS,stop_s=1200/TPS,tail_s=0))
        lines.append(replace(l,rows=tuple(sorted(rows)),cc=()));end=max(end,t)
    # Logic's bounce range ends where the last region ends; a short velocity-1 pad note after every tail keeps the
    # last real note's tail inside the range (manifest kind 'pad', excluded from templates).
    bars=math.ceil((end+.5)/2.)+1
    i=max(range(len(lines)),key=lambda j:max((r[1] for r in lines[j].rows),default=0))
    l=lines[i];k=l.rows[0][2];a=bars*3840-480;rows=tuple(sorted(l.rows+((a,a+480,k,1),)))  # pad ends exactly at the clock end = Logic's bounce end
    lines[i]=replace(l,rows=rows);manifest.append(dict(part=l.role,track=l.name,kind='pad',pitch=k,velocity=1,rr=0,start_s=a/TPS,stop_s=(a+480)/TPS,tail_s=0))
    # midi._read refuses an exported line with no notes (invalid_exported_line, 22:18): every active line carries rows.
    assert all(l.rows for l in lines if not l.muted),'active template line without notes'
    return replace(score,clock=Clock.make([500000]*bars,4),lines=tuple(lines),markers=())
_cache={}
def read_score(f):
    s=orig_read(f)
    if Path(f).resolve()==folder:
        if 'T' not in _cache:_cache['T']=template_score(s)
        return _cache['T']
    return s
u.read_score=read_score
if _r.get('depth') or BASE is not None:  # baseline bounces as 32-bit float (CTO DEC 1749.master.flow: same format as pre-master runs)
    from Scripts.score_rebuild import logic as _lg
    _b=_lg.Session.bounce;_d=_r.get('depth','32비트 부동소수')
    _lg.Session.bounce=lambda self,name,mode='render',depth=None:_b(self,name,mode,depth or _d)
# The session checks that the stored Arrangement.mid equals midi.smf(score); for the template score compare against its own SMF.
_smf=midi.smf
def smf(score,*a,**k):
    return (folder/'Arrangement.mid').read_bytes() if score is _cache.get('T') and not a and not k else _smf(score,*a,**k)
midi.smf=smf
import os
if os.environ.get('DRY')=='1':
    T=read_score(folder)
    assert BASE is not None or max(r[1] for l in T.lines for r in l.rows)==T.clock.end,'bounce range: last region end != clock end'
    print({l.role:len(l.rows) for l in T.lines},'bars',len(T.clock.tempi),'minutes',round(T.clock.starts[-1]/60,1));print(len(smf(T)),'smf bytes',len(midi.host_import(T)),'import bytes');sys.exit(0)
import time
from Scripts.score_rebuild import logic
import owner_away;owner_away.apply()
deadline=time.monotonic()+600
while logic.idle()<122:  # the session refuses host_busy below 120 s of no user input; wait for it, bounded
    if time.monotonic()>deadline:raise SystemExit('host_busy for 10 min')
    time.sleep(5)
attempt=str(__import__('time').time_ns())
from Scripts.score_rebuild.storage import private_dir
private_dir(private_dir(folder/'Host'/'arrangement')/attempt)
u.one_session(folder,'arrangement',attempt)
root=folder/'Host/arrangement'/attempt
T=_cache['T']
sha={l.role:hashlib.sha256((root/(l.name+'.wav')).read_bytes()).hexdigest() for l in T.lines if l.rows}
for m in manifest:m['render']=str(root/(m['track']+'.wav'));m['sha256']=sha[m['part']]
out=dict(build=folder.name,attempt=attempt,release='Sampler default 0 ms',tempo_bpm=120,notes=manifest,
         patches={l.role:hashlib.sha256(b''.join(p.read_bytes() for p in sorted(runner.program_files(folder,l)[0].rglob('*.exs'))+[runner.program_files(folder,l)[1]])).hexdigest() for l in T.lines if l.rows})
import precheck
out['banks']=precheck.bank_hashes(folder)
(root/'manifest.json').write_text(json.dumps(out,indent=1));print('manifest',root/'manifest.json',len(manifest),flush=True)
