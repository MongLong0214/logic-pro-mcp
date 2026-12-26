"""Under the score-rebuild coordinator. LPM_1756_PRIMARY and LPM_1756_HELD each name
a private folder containing Mix.wav, stems/ and Build/ with one populated arrangement run.
Only de-identified measurements survive the temporary workspace.
"""
import os, subprocess, threading
from contextlib import ExitStack
from unittest.mock import patch
import numpy as np
import soundfile as sf
import shutil
import sys
from pathlib import Path

from recipe_runner import Live
from probe_1757 import main
from Scripts.score_rebuild import unattended
from Scripts.score_rebuild.storage import digest, private_dir, put_json, read_json, require
import improve
import project_edits


def copy_fixture(source, target):
    shutil.copytree(source,target,symlinks=True)
    require(not any(p.is_symlink() for p in target.rglob('*')),'external_link')
    build = target/'Build'
    title = read_json(build/'request.json')['project']
    project, = (build/'Host/arrangement').glob('*/'+title+'.logicx')
    return build,project


def observe(build,song,out,project,held):
    """A separate process census, independent of the job's resource accounting."""
    stop = threading.Event()
    samples,errors = [],[]
    isolated = set()
    references = [song/'Mix.wav',*(p for p in (song/'stems').iterdir() if p.suffix.lower()=='.wav')]
    require(all(os.access(p,os.R_OK) for p in references),'inaccessible_fixture')
    def collect():
        try:
            while True:
                rows = subprocess.check_output(['ps','-ax','-o','pid=,ppid=,rss=,comm='],text=True)
                tree = {}
                selected = {os.getpid()}
                for row in rows.splitlines():
                    pid,ppid,rss,command = row.split(None,3)
                    tree[int(pid)] = int(ppid),int(rss)
                    if command.endswith('Logic Pro'):selected.add(int(pid))
                while children:={p for p,(parent,_) in tree.items() if parent in selected}-selected:
                    selected.update(children)
                samples.append(1024*sum(tree[p][1] for p in selected))
                if all(not os.access(p,os.R_OK) for p in references):
                    for run in out.glob('Jobs/*/Versions/*/Host/arrangement/*'):
                        home = run.parents[2]
                        hidden = (home/'Instruments',home/'Draft',home.parents[1]/'Accompaniment.wav')
                        if (run/'reopened.mid').exists() and not (run/'host.json').exists() and all(
                                p.exists() and not os.access(p,os.R_OK) for p in hidden):
                            isolated.add(run)
                if stop.wait(.1):break
        except Exception as e:errors.append(e)
    thread = threading.Thread(target=collect,daemon=True)
    thread.start()
    try:
        with ExitStack() as stack:
            guards = [stack.enter_context(patch.object(improve,name,wraps=getattr(improve,name)))
                      for name in ('run','coordinates','corrected','adjust')] if held else []
            result = improve.cycle(build,song,out,project,evaluate_only=held)
            require(not any(guard.called for guard in guards),'held_out_attempt')
    finally:
        stop.set()
        thread.join()
    require(not errors and len(samples)>1,'missing_process_samples')
    require(all(os.access(p,os.R_OK) for p in references),'reference_not_restored')
    return result,max(samples),isolated


def rescore(out,inventory,score,runs):
    require(score.clock==improve.wav_clock(inventory),'reference_grid_changed')
    _,bounds,stems = improve.strict_parts(score,inventory)
    root = private_dir(out/'Independent')
    improve.inventory.freeze_accompaniment(inventory,root)
    matrices = [improve.matrix(r,score) for r in runs]
    files = [Path(path).stat() for m in matrices for path in m.values()]
    require(len(runs)==2 and len({(f.st_dev,f.st_ino) for f in files})==len(files),'duplicate_render')
    for run in runs:
        unattended.midi.verify(score,(run/'reopened.mid').read_bytes(),markers_required=True)
    job = dict(sourceDigest=inventory.digest,boundaries=bounds,stems=stems,runs=matrices,
               mix=dict(id='mix',path=str(root/'Accompaniment.wav'),tonal=False))
    for result,matrix in zip(improve.strict_scores(job),matrices,strict=True):
        improve.validate_matrix(result,matrix,len(bounds)-1)
        require(all(not c['failed'] and all(not b['failed'] for b in c['bars']) for c in result['comparisons']),'failed_cell')


def faults(out,build,song,project,inventory,runs,passed):
    """Exercise a fresh host attempt while a measured revision is current."""
    pointer = out/'current.json'
    def snapshot():
        return digest(pointer),{p:digest(p) for run in runs for p in run.parents[2].rglob('*') if p.is_file()}
    accepted = snapshot()
    def unchanged():
        require(snapshot()==accepted,'accepted_changed')
    scratch = private_dir(out/'Faults')
    home = improve.version(build,scratch/'Retry',None)
    target = improve.identity(home)
    score = unattended.read_score(build)
    dispatch = unattended.one_session
    ids = []
    def interrupted(*args,**kwargs):
        ids.append(args[2])
        if len(ids)==1:raise InterruptedError('preflight')
        dispatch(*args,**kwargs)
        raise InterruptedError('lost_response')
    files = [inventory.mix.path,*(p.clip.path for p in inventory.parts),*out.rglob('Accompaniment.wav')]
    work = improve.copied_work(project,score,files)
    with patch.object(unattended,'one_session',interrupted):
        for phase in ('preflight','lost_response'):
            try:improve.attempt(home,'arrangement',target,work=work)
            except InterruptedError as e:require(str(e)==phase,'wrong_interruption')
            else:raise ValueError('missing_interruption')
            unchanged()
            require(len(list((home/'Host/arrangement').iterdir()))==1 and ids==[ids[0]]*len(ids),'duplicate_attempt')
        root = improve.attempt(home,'arrangement',target,work=work)
        improve.check_run(home,root,score)
        require(len(ids)==2,'response_replayed')
        unchanged()
        passed.update(('crash_retry','lost_response'))
        try:improve.attempt(home,'arrangement','changed',work=work)
        except ValueError as exc:require(str(exc)=='stale_target','wrong_refusal')
        else:raise ValueError('stale_dispatch')
        require(len(ids)==2,'unexpected_attempt')
        unchanged()
        passed.add('stale_target')
        with patch.object(improve,'resident',return_value=8*1024**3+1):
            try:improve.cycle(build,song,out,project)
            except ValueError as exc:require(str(exc)=='resource_exhausted','wrong_budget_error')
            else:raise ValueError('missed_exhaustion')
        unchanged()
        require(len(ids)==2,'unexpected_attempt')
        passed.add('memory_exhaustion')
    # Exhaust the alternatives on the known wrong input. Keep the real scorer,
    # copy/reopen, checkpoint, and publication paths active on both invocations.
    stalled = private_dir(scratch/'Stalled')
    shutil.copyfile(pointer,stalled/'current.json')
    blocked = digest(stalled/'current.json')
    def empty_preview(folder,*args,**kwargs):
        return dict(midi=str(folder/'Arrangement.mid'),corrections={})
    with patch.object(improve,'run',empty_preview),patch.object(improve,'corrected',lambda folder,*args:folder), \
            patch.object(improve,'coordinates',return_value=()),patch.object(unattended,'one_session',wraps=dispatch) as calls:
        for repeat in range(2):
            result = improve.cycle(build,song,stalled,project)
            unchanged()
            require(digest(stalled/'current.json')==blocked,'stalled_publication')
            if not repeat:count = calls.call_count
            require(count>0 and calls.call_count==count==len(list(stalled.rglob('arrangement-attempt.json'))),'stalled_retry')
            retained = Path(result['best']['folder'])
            receipt = read_json(retained/'measured.json')
            require(result['status']=='fidelity_unmet' and result['restarts']==3
                    and any(c['failed'] or any(b['failed'] for b in c['bars']) for c in receipt['score']['comparisons']),
                    'missing_stall')
            improve.check_run(retained,retained/'Host/arrangement'/receipt['run'],unattended.read_score(retained))
    passed.add('nonconvergent')
    reports = []
    clock = unattended.read_score(runs[0].parents[2]).clock
    for i,run in enumerate(runs):
        copy = scratch/str(i)
        folder = run.parents[2]
        shutil.copytree(folder/'Score',copy/'Score')
        dest = copy/'Host/arrangement'/run.name
        shutil.copytree(run,dest)
        with sf.SoundFile(dest/'Mix.wav','r+') as audio:
            frames = min(audio.frames,int(clock.starts[1]*audio.samplerate))
            audio.seek(frames//4)
            audio.write(np.full((frames//2,2),.4))
        row = read_json(run/'score.json')
        row['evidence'] = improve.common.evidence(copy,inventory,dest,{})
        (dest/'score.json').unlink()
        put_json(dest/'score.json',row)
        report = copy/'report.json'
        put_json(report,dict(folder=str(copy),song=str(song),plan={},result=row))
        reports.append(report)
    try:improve.accept(reports[0].parent,song,out,reports)
    except ValueError as exc:require(str(exc)=='fidelity_unmet','wrong_bar_refusal')
    else:raise ValueError('bad_bar_published')
    for comparison in read_json(out/'scores.json'):
        mix, = [c for c in comparison['comparisons'] if c['id']=='mix']
        require([b['number'] for b in mix['bars'] if b['failed']]==[1],'bad_bar_not_isolated')
    unchanged()
    require(len(ids)==2 and len(list((home/'Host/arrangement').iterdir()))==1,'duplicate_attempt')
    passed.add('bad_bar')


def measure(binary,root,passed):
    os.environ['LPM_SERVER'] = str(Path(binary).resolve(strict=True))
    sources = [Path(os.environ['LPM_1756_'+name]).resolve(strict=True) for name in ('PRIMARY','HELD')]
    require(sources[0]!=sources[1] and all(s not in root.parents for s in sources),'fixture_overlap')
    for i,source in enumerate(sources):
        song = root/str(i)
        build, project = copy_fixture(source,song)
        inventory = improve.inventory.collect(song/'Mix.wav',song/'stems')
        if i:
            require(not fingerprints.intersection({inventory.mix.sha,*(p.clip.sha for p in inventory.parts)}),'held_out_overlap')
        else:
            fingerprints = {inventory.mix.sha,*(p.clip.sha for p in inventory.parts)}
        original = project_edits.sha(project),digest(build/'Arrangement.mid')
        it = Live(binary,song,False)
        try:
            it.start()
            data, refused = it.call('project.offline_read',dict(path=str(project)))
            require(not refused,'project_not_readable')
            project_edits.complete(data['project'])
        finally:
            if it.server:
                it.server.stdin.close()
                it.server.wait(15)
            it.record.close()
        out = song/'Output'
        initial = improve.identity(build)
        result,peak,isolated = observe(build,song,out,project,bool(i))
        require(improve.identity(build)==initial and peak<=8*1024**3,'changed_input_or_over_budget')
        require(original==(project_edits.sha(project),digest(build/'Arrangement.mid')),'source_changed')
        improve.inventory.verify(inventory)
        if not i:passed.add('preservation')
        best = result['best']
        home = Path(best['folder'])
        score = unattended.read_score(home)
        improve.check_run(home,home/'Host/arrangement'/best['run'],score)
        public = {k:result[k] for k in ('referenceHash','referenceClass','peakBytes','initial','sections','status')}
        public['observedPeakBytes'] = peak
        public['iterations'] = [r['rank'] for r in result['history']]
        put_json(root.parent/('held.json' if i else 'primary.json'),public)
        if i:
            require(result['heldOut'] and not (out/'current.json').exists(),'held_out_tuned')
            original_score = unattended.read_score(build)
            require(home.is_relative_to(out) and score==original_score,'held_out_notes')
            for folder in out.glob('Jobs/*/Versions/*'):
                require(improve.identity(folder)==initial and read_json(folder/'version.json')['target']==improve.key([initial,None]),'held_out_search')
                for export in folder.glob('Host/arrangement/*/reopened.mid'):
                    unattended.midi.verify(original_score,export.read_bytes(),markers_required=True)
            require(not any(p.name in {'Preview','Visits','Notes','Regions'} for p in out.rglob('*'))
                    and len(list(out.rglob('arrangement-attempt.json'))) in (1,2)
                    and all(improve.renders.program(home,l)==improve.renders.program(build,l) for l in score.lines),'held_out_tuning')
            passed.add('held_out')
            continue
        passed.add('memory')
        if result['status']=='fidelity_unmet':
            require(best['failures'] and not (out/'current.json').exists(),'false_publication')
            passed.add('publication_guard')
        else:
            current = read_json(out/'current.json')
            runs = [Path(p).resolve(strict=True) for p in current['runs']]
            require(all(out in p.parents for p in runs),'unowned_run')
            require(set(runs)<=isolated,'playback_accessible')
            passed.add('disconnected')
            rescore(out,inventory,score,runs)
            passed.update(('publication_guard','two_matrices'))
            faults(out,build,song,project,inventory,runs,passed)
        before = unattended.read_score(build)
        if [l.rows for l in score.lines]!=[l.rows for l in before.lines] and best['rank']<result['initial']:
            passed.add('note_correction')
        if any(improve.renders.program(home,l)!=improve.renders.program(build,l) for l in score.lines) and best['rank']<result['initial']:
            passed.add('sound_correction')


if __name__=='__main__':
    sys.exit(main(measure,['preservation','note_correction','sound_correction','publication_guard','two_matrices','disconnected','memory','held_out','nonconvergent','bad_bar','crash_retry','lost_response','stale_target','memory_exhaustion']))
