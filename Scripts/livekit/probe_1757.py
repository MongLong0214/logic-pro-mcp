"""Run under the score-rebuild coordinator, Logic idle. Only generated instruments and MIDI."""
import argparse
from dataclasses import replace
import contextlib
import signal
import sys
import tempfile
from pathlib import Path

from recipe_runner import Live

scripts = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(scripts.parent), str(scripts), str(scripts/'song_rebuild')]
from Scripts.test_song_rebuild_edits import build
from Scripts.score_rebuild import midi, runner, unattended
from Scripts.score_rebuild.storage import digest, private_dir, put_json, read_json, require
import edits
import live_project_edits as live
import live_revisions as host
import project_edits
import numpy as np
import soundfile as sf


def fixture(folder):
    score = build(folder)
    put_json(folder/'settings.json',runner.revision())
    put_json(folder/'preview.json',dict(forecast=dict(premaster=False)))
    return score


def bounce(folder):
    root = host.session(folder)
    require(read_json(root/'host.json')['reopenedWithBankDetached'] is True,'staging_connected')
    midi.verify(unattended.read_score(folder),(root/'reopened.mid').read_bytes())
    require(not np.any(sf.read(root/'Silence.wav')[0]),'hidden_playback')
    return root


def measure(binary, root, passed):
    base = root/'Original'
    score = fixture(base)
    original = digest(base/'Arrangement.mid')
    before = bounce(base)
    package, = before.glob('*.logicx')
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
    moved = folders['ducking']
    require(edits.make(moved,request,root/'Versions')==(moved,[]),'repeat_duck')
    run = bounce(moved)
    observed,_ = midi.verify(unattended.read_score(moved),(run/'reopened.mid').read_bytes())
    cc = next(l.cc for l in observed.lines if l.region==keys.region)
    require(cc.count((1200,11,64))==1 and (960,11,64) not in cc,'kick_curve')
    require(not np.array_equal(*(sf.read(p/(keys.name+'.wav'))[0] for p in (before,run))),'inaudible_duck')
    passed.add('ducking')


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
            measure(args.binary,Path(tmp),passed)
    except Exception as exc:
        reason = type(exc).__name__+' '+str(exc).splitlines()[0][:180] if str(exc) else type(exc).__name__
    finally:
        signal.alarm(0)
    for point in points:
        print('PASS '+point if point in passed else 'FAIL '+point+' '+reason)
    print(f'RESULT {len(passed)}/{len(points)}')
    return int(passed!=set(points))


if __name__=='__main__':
    sys.exit(main(measure,['stale_target','missing_marker','conflicting_edit','repeat','note','velocity','instrument','chorus','original','ducking'],
                  short_path=True, limit=3300))   # eight sessions in Logic, each with one bounce per part
