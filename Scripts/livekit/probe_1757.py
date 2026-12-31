"""Run under the score-rebuild coordinator, Logic idle. Only generated instruments and MIDI."""
import argparse
from collections import deque
from dataclasses import asdict, replace
import contextlib
import shutil
import signal
import sys
import tempfile
import traceback
from pathlib import Path

from recipe_runner import Live

scripts = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(scripts.parent), str(scripts), str(scripts/'song_rebuild')]
from Scripts.test_song_rebuild_edits import build
from Scripts.score_rebuild import midi, runner, unattended
from Scripts.score_rebuild.storage import digest, key, private_dir, put_json, read_json, require
import edits
import live_project_edits as live
import live_revisions as host
import project_edits
import numpy as np
import soundfile as sf


def fixture(folder):
    # As the song tools build a supplied performance: no summing stacks (precheck.py refuses them).
    score = build(folder)
    score = replace(score,lines=tuple(replace(l,stack='') for l in score.lines))
    (folder/'Score/performance.json').unlink()
    put_json(folder/'Score/performance.json',dict(score=asdict(score),measurements=dict(performance=key(asdict(score)))))
    put_json(folder/'settings.json',runner.revision())
    put_json(folder/'preview.json',dict(forecast=dict(premaster=False)))
    return score


def bounce(folder):
    root = host.session(folder)
    require(read_json(root/'host.json')['reopenedWithBankDetached'] is True,'staging_connected')
    midi.verify(unattended.read_score(folder),(root/'reopened.mid').read_bytes())
    require(not np.any(sf.read(root/'Silence.wav')[0]),'hidden_playback')
    return root


def measure(binary, root, passed, only=()):
    base = root/'Original'
    score = fixture(base)
    original = digest(base/'Arrangement.mid')
    before = bounce(base)
    package, = before.glob('* - Instrumental Rebuild v01.logicx')
    identity = project_edits.sha(package)
    bass, drums, keys = (next(l for l in score.lines if l.role==r) for r in ('bass','drums','keyboard'))
    def note(line, row, **target):
        return dict(live.where(score,line,row),set=target)
    pitch = note(bass,bass.rows[-1],pitch=bass.rows[-1][2]+2)
    velocity = note(bass,bass.rows[0],velocity=44)
    synth = next(n for n in keys.rows if n[0]==score.clock.bars[7])
    kick = next(n for n in drums.rows if n[0]==960 and n[2]==36)
    curve = dict(source=drums.region,pitch=36,target=keys.region,envelope=[[0,64],[120,127]])
    move = note(drums,kick,beat=1.25)
    request = dict(edits=[move],ducking=[curve])
    direct = {}
    def expected(*updates):
        changes = {(l.region,row):target for l,row,target in updates}
        return replace(score,lines=tuple(replace(l,rows=tuple(sorted(changes.get((l.region,n),n) for n in l.rows))) for l in score.lines))
    last = bass.rows[-1]
    up = bass,last,(*last[:2],last[2]+2,last[3])
    soft = bass,bass.rows[0],(*bass.rows[0][:3],44)
    shifted = drums,kick,(1200,kick[1]+240,*kick[2:])
    long = keys,synth,(synth[0],synth[1]+960,*synth[2:])
    cases = [
        ('note',None,dict(edits=[pitch]),expected(up)),
        ('velocity',None,dict(edits=[velocity]),expected(soft)),
        ('instrument',None,dict(edits=[dict(track=keys.name,set=dict(instrument=bass.name))]),score),
        ('prior','velocity',dict(edits=[move]),expected(soft,shifted)),
        ('chorus','prior',dict(edits=[pitch,note(keys,synth,length=(synth[1]-synth[0])/960+1)]),expected(soft,shifted,up,long)),
        ('ducking',None,request,expected(shifted))]
    cases = [c for c in cases if not only or c[0] in only]
    it = Live(binary,root,False)
    try:
        it.start()
        def server(command, **params):
            return it.call('project.'+command,params)[0]
        stale = root/'Stale.logicx'
        try:
            project_edits.make(server,package,dict(edits=[pitch],base='0'*64),stale)
        except ValueError as exc:
            require(str(exc)=='project_changed' and not stale.exists(),'stale_target')
            passed.add('stale_target')
        for reason, invalid in [('missing_marker',[dict(pitch,marker='Not Present')]),
                                ('conflicting_edit',[velocity,dict(velocity,set=dict(velocity=55))])]:
            try:project_edits.make(server,package,dict(edits=invalid),stale)
            except ValueError as exc:
                require(str(exc)==reason and not stale.exists(),'unexpected_negative')
                passed.add(reason)
        for name,parent,spec,_ in cases:
            path = private_dir(base/'Direct'/name)/package.name
            project_edits.make(server,direct[parent] if parent else package,spec,path)
            direct[name] = path
        if not only:
            edited = direct['note']
            again = root/'Again.logicx'
            project_edits.make(server,edited,dict(edits=[pitch]),again)
            require(not again.exists() and project_edits.sha(edited)!=identity,'repeat_write')
            passed.add('repeat')
    finally:
        if it.server:
            it.server.stdin.close()
            it.server.wait(15)
        it.record.close()
    runs,folders = {None:before},{None:base}
    for name,parent,spec,wanted in cases:
        run = live.reopen(base,direct[name],wanted)
        folder = project_edits.sync(direct[name],run/'reopened.mid')
        runs[name],folders[name] = run,folder
        if name=='ducking':
            require(np.array_equal(*(sf.read(p/(drums.name+'.wav'))[0] for p in (run,runs['prior']))),'kick_changed')
            continue
        require(unattended.read_score(folder)==wanted,'wrong_requested_events')
        swapped = (keys.name,) if name=='instrument' else ()
        _,faults = host.heard(folders[parent],folder,runs[parent],run,swapped)
        require(not faults,','.join(faults))
        if name=='instrument':
            patches = project_edits.samplers(package)
            destination, = [channel for channel,title in patches.items() if title==keys.name]
            require(bass.name in patches.values(),'donor_missing')
            patches[destination] = bass.name
            require(project_edits.samplers(direct[name])==patches,'wrong_sampler')
        if name=='chorus':
            end = round(score.clock.seconds(score.clock.bars[5])*44100)
            for part in ('Mix',*(l.name for l in score.lines)):
                require(np.array_equal(*(sf.read(p/(part+'.wav'),frames=end)[0] for p in (runs[parent],run))),'first_chorus_changed')
        if name!='prior':passed.add(name)
    require(digest(base/'Arrangement.mid')==original and project_edits.sha(package)==identity,'source_changed')
    passed.add('original')
    if only:return
    moved = folders['ducking']
    require(edits.make(moved,request,root/'Versions')==(moved,[]),'repeat_duck')
    run = bounce(moved)
    observed,_ = midi.verify(unattended.read_score(moved),(run/'reopened.mid').read_bytes())
    cc = next(l.cc for l in observed.lines if l.region==keys.region)
    require(cc.count((1200,11,64))==1 and (960,11,64) not in cc,'kick_curve')
    require(not np.array_equal(*(sf.read(p/(keys.name+'.wav'))[0] for p in (before,run))),'inaudible_duck')
    passed.add('ducking')


def lone(line, gap, *, pitch=None, after=0):
    """A note of this line whose own time, and gap ticks on either side, no other note of the same key touches."""
    rows = sorted(line.rows)
    for n in rows:
        if n[0] >= after and pitch in (None, n[2]) and not any(
                m != n and abs(m[2]-n[2]) <= 2 and m[0] < n[1]+gap and m[1] > n[0]-gap for m in rows):
            return n
    require(False,'no_lone_note')


def measure_song(source, only=()):
    """A pitch, a velocity and a kick with its ducking in a song that was rebuilt from a recording. source: its build, which stays as it is."""
    def measure(binary, root, passed):
        base = root/'Original'
        kept = digest(source/'Arrangement.mid')
        edits.copy(source,base)
        for name in ('Score/performance.json','Arrangement.mid'):
            private_dir((base/name).parent)
            (base/name).write_bytes((source/name).read_bytes())
        (base/'settings.json').unlink()
        put_json(base/'settings.json',runner.revision())
        score = unattended.read_score(base)
        before = bounce(base)
        package, = before.glob('* - Instrumental Rebuild v01.logicx')
        identity = project_edits.sha(package)
        by = {l.role:l for l in score.lines}
        bass, drums, target = by['bass'], by['drums'], by['synth']
        half = score.clock.bars[len(score.clock.tempi)//2]
        low, soft = lone(bass,0,after=half), lone(target,0,after=half)
        kick = lone(drums,480,pitch=36,after=half)
        at = live.where(score,drums,kick)
        curve = dict(source=drums.region,pitch=36,target=target.region,envelope=[[0,64],[120,127]])
        cases = [
            ('song_pitch',bass,low,(*low[:2],low[2]+2,low[3]),dict(pitch=low[2]+2),{}),
            ('song_velocity',target,soft,(*soft[:3],44 if soft[3]>64 else 110),dict(velocity=44 if soft[3]>64 else 110),{}),
            ('song_kick',drums,kick,(kick[0]+240,kick[1]+240,*kick[2:]),dict(beat=at['beat']+.25),dict(ducking=[curve]))]
        cases = [c for c in cases if not only or c[0] in only]
        server = project_edits.Server(binary)
        direct = {}
        try:
            for name,line,row,_,change,more in cases:
                direct[name] = private_dir(base/'Direct'/name)/package.name
                project_edits.make(server,package,dict(edits=[dict(live.where(score,line,row),set=change)],**more),direct[name])
        finally:
            server.close()
        for name,line,row,wanted,_,more in cases:
            print(name,line.name,row,wanted,flush=True)
            expected = replace(score,lines=tuple(replace(l,rows=tuple(sorted(wanted if l is line and n==row else n for n in l.rows)))
                                                 for l in score.lines))
            if more:
                # The gain curve needs a project of its own: Logic hears the kick and the curve in the new revision.
                folder = project_edits.sync(direct[name])
                run = bounce(folder)
                cc = {t for t,c,_ in next(l.cc for l in unattended.read_score(folder).lines if l.region==target.region) if c==11}
                require(wanted[0] in cc and row[0] not in cc,'kick_curve')
                made = unattended.read_score(folder)
                require([l.rows for l in made.lines]==[l.rows for l in expected.lines],'wrong_requested_events')
            else:
                run = live.reopen(base,direct[name],expected)
                folder = project_edits.sync(direct[name],run/'reopened.mid')
                require(unattended.read_score(folder)==expected,'wrong_requested_events')
            changed,faults = host.heard(base,folder,before,run,(target.name,) if more else ())
            print(name,changed,faults,flush=True)
            require(not faults,','.join(faults))
            passed.add(name)
        require(digest(source/'Arrangement.mid')==kept==digest(base/'Arrangement.mid') and project_edits.sha(package)==identity,'source_changed')
        passed.add('song_original')
    measure.__module__ = __name__
    return measure


def workspace():
    # The folder chooser verifies the full Users breadcrumb. Keep its depth
    # independent of the coordinator's evidence path.
    return tempfile.TemporaryDirectory(prefix="q", dir=Path.home())


def main(measure, points, *, short_path=False, limit=570):
    parser = argparse.ArgumentParser(description=sys.modules[measure.__module__].__doc__)
    parser.add_argument('--binary',required=True)
    parser.add_argument('--out',required=True,type=Path)
    args = parser.parse_args()
    passed = set()
    reason = 'unverified'
    def timeout(*_):
        raise TimeoutError('time_limit')
    signal.signal(signal.SIGALRM,timeout)
    signal.alarm(limit)
    try:
        out = private_dir(args.out.resolve())
        scratch = workspace() if short_path else tempfile.TemporaryDirectory(dir=out)
        with scratch as tmp, contextlib.redirect_stdout(sys.stderr):
            # A refused copy is removed at once. The files whose plug-in states were compared last are kept for the reader.
            seen, read = deque(maxlen=6), project_edits.effects
            def effects(project, *a, **k):
                seen.append(project_edits.data(project).read_bytes())
                return read(project,*a,**k)
            project_edits.effects = effects
            try:
                measure(args.binary,Path(tmp),passed)
            except BaseException:
                # The work folder goes away. What each session logged and exported says why it stopped.
                for i, payload in enumerate(seen):
                    (out/f'effects-{i:02}').write_bytes(payload)
                for i, file in enumerate(sorted(p for n in ('session.jsonl','saved.mid','reopened.mid','Arrangement.mid') for p in Path(tmp).rglob(n))):
                    shutil.copyfile(file, out/f'{i:02}-{file.parent.name[-12:]}-{file.name}')
                raise
    except Exception as exc:
        traceback.print_exc()
        reason = type(exc).__name__+' '+str(exc).splitlines()[0][:180] if str(exc) else type(exc).__name__
    finally:
        signal.alarm(0)
    for point in points:
        print('PASS '+point if point in passed else 'FAIL '+point+' '+reason)
    print(f'RESULT {len(passed)}/{len(points)}')
    return int(passed!=set(points))


if __name__=='__main__':
    song = argparse.ArgumentParser(add_help=False)
    song.add_argument('--song',type=Path)
    song.add_argument('--only',nargs='+',default=())
    known, sys.argv[1:] = song.parse_known_args()
    if known.song:
        sys.exit(main(measure_song(known.song.resolve(),known.only),[*(known.only or ('song_pitch','song_velocity','song_kick')),'song_original'],short_path=True,limit=5400))
    if known.only:
        def some(binary, root, passed):
            measure(binary,root,passed,known.only)
        sys.exit(main(some,['stale_target','missing_marker','conflicting_edit',*known.only,'original'],short_path=True,limit=3300))
    sys.exit(main(measure,['stale_target','missing_marker','conflicting_edit','repeat','note','velocity','instrument','chorus','original','ducking'],
                  short_path=True, limit=3300))   # eight sessions in Logic, each with one bounce per part
