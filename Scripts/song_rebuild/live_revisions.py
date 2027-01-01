"""One run in Logic for a build and an edited revision of it: each becomes a project of its own from its MIDI and instruments, is saved, reopened
without its staging folders, exported and bounced whole, part by part, without each part and silent. Between the two Logic is quit and started,
the first project is opened again and bounced a second time. Then, offline: the samples of both openings, both sets against the exact Sampler,
and what the edit changed. argv: build edited_build out [further builds, each made
and bounced once]   (through logic-run.sh, LPM_LOGIC_LANE = its label)"""
import json, os, subprocess, sys, time
from pathlib import Path
import numpy as np, soundfile as sf
from Scripts.score_rebuild import exchange, locales, logic, proof, unattended as u
from Scripts.score_rebuild.storage import Refuse, private_dir, read_json, require
import edits, owner_away, renders


PORTS = ('testMIDIPortManagerProductionRuntimeSmoke', 'testMIDIEngineProductionRuntimeStartStopSmoke', 'testCGEventProductionRuntimeSmoke')


def unit_tests_may_run():
    """On this Mac unit tests run beside a live run when they leave out the tests on real MIDI ports and events. The claim of the live lane does not
    know that rule and refuses; here such a run, recognised by its --skip arguments, is no rival. Servers and every other test run stay one."""
    from Scripts.verify.live import exclusive
    look = exclusive.competing_now
    def competing_now(*a, **k):
        r = look(*a, **k)
        if r.get('readable'):r['value'] = [x for x in r['value'] if not ('--test-bundle-path' in x['args'] and all('--skip ' + t in x['args'] for t in PORTS))]
        return r
    exclusive.competing_now = competing_now


def session(build, work=None):
    """One attempt in the build's Host folder; work(session, ...) replaces the building of the project."""
    owner_away.apply()
    folder = private_dir(private_dir(private_dir(build / 'Host') / 'arrangement') / str(time.time_ns())); before = u._work
    try:
        if work:u._work = work
        end = time.monotonic() + 1500       # another lane's unit tests make the claim fail before anything is touched: wait for them
        while True:
            try:u.one_session(build, 'arrangement', folder.name); break
            except Refuse as e:
                if str(e) != 'live_lane_busy' or time.monotonic() > end:raise
                from Scripts.verify.live import exclusive
                print('live lane busy, once more:', [str(x.get('args'))[:160] for x in exclusive.competing_now().get('value') or []][:3], flush=True)
                time.sleep(4)
    finally:u._work = before
    return folder


def again(package):
    """Open a saved project once more and bounce the same set; the package must not change."""
    def work(s, folder, kind, score, path, hashes):
        s.root, s.package, s.created, s.score = path.parent, package, False, score; s.titles = {l.region: l.name for l in score.lines}
        s.meta = dict(lanes=s.titles, clock=dict(tempi=score.clock.tempi, bars=len(score.clock.tempi), endtick=score.clock.end, end=score.clock.starts[-1]))
        before, base = proof.package(package, score, hashes), u.project_mutes(score, kind)
        try:
            s.settings(); s.reopen(package); require(s.doc(s.project()) == package and s.mute_state() == base, 'unexpected_project'); locales.verify_headers(s)
            s.bounce('Mix'); passes = {l.name: {x.region for x in score.lines} - {l.region} for l in score.lines} | u.minus_one(s.root, score) | {'Silence': set(s.titles)}
            for name, muted in passes.items():s.set_mutes({r: r in muted for r in s.titles}); s.bounce(name)
            s.set_mutes(base); s.restore_output(); s.close(); after = proof.package(package, score, hashes)
            require(all(after[k] == before[k] for k in ('mediaDigest', 'projectData')), 'project_changed')
        finally:
            if s.own and s.path == package and s.in_project() and s.doc(s.own) == package:s.restore_output(); s.close()
            if not s.own and not s.windows():s.revert_policy()
    return work


def chooser_script():
    """Closes the project chooser, whatever Logic's language calls it, and counts the windows that are left."""
    row = json.loads((Path(__file__).resolve().parents[2] / 'docs/locale/ui-labels.json').read_text())['labels']['projectChooserWindowTitle']
    names = ', '.join(json.dumps(name, ensure_ascii=False) for name in (row['canonical'], *row['variants']))
    return f'''tell application "System Events" to tell process "Logic Pro"
  repeat with w in (every window)
    if name of w is in {{{names}}} then click (first button of w whose subrole is "AXCloseButton")
  end repeat
  return count windows
end tell'''


def restart():
    """Quit Logic, which has no document open, and start it again."""
    from AppKit import NSRunningApplication
    from Foundation import NSDate, NSRunLoop

    def running():
        NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(.1))
        return list(NSRunningApplication.runningApplicationsWithBundleIdentifier_('com.apple.logic10'))

    def answered(end, why):
        # The launch services can have no answer about a running Logic for a moment (LB-230), so an empty list proves nothing.
        while not (found := running()):require(time.monotonic() < end, why); time.sleep(.5)
        return found[0]

    def alive(pid):
        try:os.kill(pid, 0)
        except ProcessLookupError:return False
        return True

    old = answered(time.monotonic() + 20, 'logic_not_running').processIdentifier()
    subprocess.run(['osascript', '-e', 'tell application "Logic Pro" to quit'], timeout=30, check=True); end = time.monotonic() + 60
    while alive(old):require(time.monotonic() < end, 'logic_did_not_quit'); time.sleep(1)
    time.sleep(3); subprocess.run(['open', '-a', 'Logic Pro'], timeout=30, check=True); end = time.monotonic() + 90
    while not answered(end, 'logic_did_not_start').isFinishedLaunching():require(time.monotonic() < end, 'logic_did_not_start'); time.sleep(1)
    pid = answered(end, 'logic_did_not_start').processIdentifier(); require(pid != old, 'same_logic'); end = time.monotonic() + 60; clear = 0
    while clear < 4:      # a fresh Logic opens its project chooser after a while: close that window, by its own button, and no other
        require(time.monotonic() < end, 'start_window_stays'); time.sleep(3)
        left = subprocess.run(['osascript', '-e', chooser_script()], capture_output=True, text=True, timeout=30, check=True).stdout.strip(); clear = clear + 1 if left == '0' else 0
    return answered(time.monotonic() + 20, 'logic_did_not_start')


def matrix(build, existing=None):
    """Capture the control on a separate, closed copy of the exact package that was heard."""
    from Scripts.score_project import populated
    from Scripts.score_bounces.revision import score_pair
    from project_edits import Server, saved_mix
    normal = again(existing) if existing else u._work

    def work(s, folder, kind, score, path, hashes):
        s.verify_bounce_mutes = True
        normal(s, folder, kind, score, path, hashes)
        package = existing or path
        root = path.parent
        primary = (package.parent/'reopened.mid').read_bytes()
        original = proof.package(package, score, hashes)
        require(original == read_json(package.parent/'host.json')['final'], 'changed_project')
        empty = root/'No Notes.logicx'
        require(not s.own and not s.windows() and not os.path.lexists(empty), 'unsafe_destination')
        changes = populated.delete_notes(primary)
        server = Server(os.environ['LPM_SERVER'])
        try:
            mix = saved_mix(server, package)
            result = server('offline_edit', source=str(package), destination=str(empty),
                            confirmed=True, edits=changes)
            require(result.get('success') is True, 'note_deletion_failed')
            populated.check_empty_state(mix, saved_mix(server, empty))
        finally:
            server.close()
        silent = proof.package(empty, score, hashes)
        require(silent['mediaDigest'] == original['mediaDigest'], 'samples_changed')
        base = u.project_mutes(score, kind)
        with u.detached(folder):
            try:
                s.activate()
                populated.reopen(s, empty)
                require(s.mute_state() == base, 'unexpected_mutes')
                populated.check_strips(s, read_json(package.parent/'host.json')['savedLevels'])
                s.set_mutes(dict.fromkeys(s.titles, False))
                cleared = populated.export(s, 'empty')
                score_pair(primary, cleared, {l.name: dict(tracks=[l.region]) for l in score.lines})
                spec = dict(tracks=[dict(id=k, mute=v) for k,v in base.items()],
                            range=[0, round(score.clock.starts[-1]*44100)])
                populated.bounce_set(s, root, {'No Notes': spec})
                require(cleared == populated.export(s, 'empty-after'), 'changed_score')
                s.set_mutes(base)
                s.close()
            finally:
                if not getattr(s, 'lost_front', False):
                    if s.own and s.in_project() and s.doc(s.own) == empty:
                        s.restore_output()
                        s.close()
                    if not s.own and not s.windows():
                        s.revert_policy()
        require(proof.package(package, score, hashes) == original and
                proof.package(empty, score, hashes) == silent, 'changed_project')
    return session(build, work)


def against(root, record):
    """How far Logic's files are from the exact Sampler's, in dBFS: rms and largest sample of the difference."""
    out = {}
    for n in renders.every(record['names']):
        if not (root/(n+'.wav')).is_file():
            out[n] = 'missing'
            continue
        x, y = (sf.read(str(p / (n + '.wav')), always_2d=True)[0] for p in (root, record['root'])); m = min(len(x), len(y)); d = x[:m] - y[:m]
        out[n] = [round(20 * float(np.log10(max(v, 1e-12))), 1) for v in (np.sqrt(np.mean(d ** 2)), np.abs(d).max())]
    return out


def heard(build, edited, before, after, instruments=()):
    """({part: [samples that differ, those outside the notes that were changed]}, failures) between two folders of bounces. instruments: parts with a new one."""
    a, b = (u.read_score(x) for x in (build, edited)); changed, failures = {}, []
    for p, q in zip(a.lines, b.lines):
        if p.muted:continue
        x, y = (sf.read(str(r / (p.name + '.wav')), always_2d=True)[0] for r in (before, after)); d = np.any(x != y, axis=1) if x.shape == y.shape else np.ones(1, bool)
        spans = set(edits.sounds(build, p, a)) ^ set(edits.sounds(edited, q, b)); free = np.ones(len(d), bool); swapped = p.name in instruments
        for on, end, *_ in spans:free[max(0, on - 2):end + 2] = False
        changed[p.name] = [int(d.sum()), 0 if swapped else int((d & free).sum())]
        if changed[p.name][1]:failures.append('changed_outside_the_edit:' + p.name)
        if bool(spans or swapped) != bool(d.any()):failures.append('edit_not_heard:' + p.name)
    return changed, failures


def judge(build, edited, out, runs):
    """Everything that needs no Logic any more."""
    sets = {}; result = dict(failures=[])
    for name, b in (('build', build), ('edited', edited)):
        root = renders.make(b, out / 'Sets'); r = renders.bounced(read_json(root / 'record.json')); r['root'] = root; sets[name] = r
        slack = max(7, 2 * len(r['metre'])); result['failures'] += [name + ':' + f for f in renders.judge(runs[name], r, slack=slack)]; result[name] = against(runs[name], r)
    result['failures'] += ['again:' + f for f in renders.judge(runs['again'], sets['build'])]
    result['reopened'] = renders.same(runs['build'], runs['again'], sets['build']); result['failures'] += ['reopened:' + n for n in result['reopened']]
    result['edit'], wrong = heard(build, edited, runs['build'], runs['edited']); result['failures'] += wrong; return result


if __name__ == '__main__':
    build, edited, out = (Path(x).resolve() for x in sys.argv[1:4]); private_dir(out)
    if os.environ.get('LPM_OWNER_AWAY') == '1':
        import owner_away; owner_away.apply()
    unit_tests_may_run()
    for b in (build, edited):(b / 'render-set').touch()
    state = out / 'runs.json'; runs = {k: Path(v) for k, v in read_json(state).items()} if state.exists() else {}
    def keep(k, folder):runs[k] = folder; state.write_text(json.dumps({k: str(v) for k, v in runs.items()})); print(k, 'done', folder, flush=True)
    package = lambda b, r: r / (read_json(b / 'request.json')['project'] + '.logicx')
    if 'build' not in runs:keep('build', matrix(build))
    if 'again' not in runs:restart(); keep('again', matrix(build, package(build, runs['build'])))
    if 'edited' not in runs:keep('edited', matrix(edited))
    r = judge(build, edited, out, runs); (out / 'result.json').write_text(json.dumps(r, indent=1)); print(json.dumps(r), flush=True)
    for b in (Path(x).resolve() for x in sys.argv[4:]):
        (b / 'render-set').touch(); root = renders.make(b, out / 'Sets'); q = renders.bounced(read_json(root / 'record.json')); q['root'] = root
        if b.name not in runs:keep(b.name, matrix(b))
        r[b.name] = against(runs[b.name], q); r['failures'] += [b.name + ':' + f for f in renders.judge(runs[b.name], q, slack=max(7, 2 * len(q['metre'])))]
        (out / 'result.json').write_text(json.dumps(r, indent=1)); print(b.name, json.dumps(r[b.name]), flush=True)
    raise SystemExit(bool(r['failures']))
