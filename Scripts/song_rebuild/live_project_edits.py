"""One run in Logic for edits of an existing project: single notes, then a force of a note and a drum hit on top of them, and by itself another instrument for
one track. Each is one request to project_edits.py, asked twice; each new project is opened and bounced, mix and parts.
argv: build its_run edited_build its_run out   (LPM_SERVER; through logic-run.sh). edited_build: edits.py's revision with the same notes, already bounced from
a project of its own: the edited project has to sound the same, sample for sample."""
import json, os, sys
from dataclasses import replace
from pathlib import Path
import numpy as np, soundfile as sf
from Scripts.score_rebuild.beat import PPQ
from Scripts.score_rebuild.storage import private_dir, read_json
import edits, live_revisions as L, project_edits, renders


def where(score, line, row):
    """The name of a note, as a caller writes it."""
    bar = score.clock.bar_at(row[0]); return dict(region=line.region, bar=bar + 1, beat=(row[0] - score.clock.bars[bar]) / PPQ + 1, pitch=row[2])


def playback(project, expected):
    """Read the actual direct package, exporting before any solo pass."""
    from Scripts.score_rebuild import locales, midi, proof, unattended
    from Scripts.score_rebuild.storage import require
    def work(s, folder, kind, original, path, hashes):
        s.root, s.package, s.created, s.score = path.parent, project, False, expected
        s.titles = {l.region:l.name for l in expected.lines}
        clock = expected.clock
        s.meta = dict(lanes=s.titles,clock=dict(tempi=clock.tempi,bars=len(clock.tempi),endtick=clock.end,end=clock.starts[-1]))
        before = proof.package(project,original,hashes)
        base = unattended.project_mutes(expected,kind)
        with unattended.detached(folder):
            try:
                s.settings()
                s.reopen(project)
                require(s.doc(s.project())==project and s.mute_state()==base,'unexpected_project')
                locales.verify_headers(s)
                unattended.complete_export(s,'reopened',base)
                s.bounce('Mix')
                for lane,name in s.titles.items():
                    s.set_mutes({r:r!=lane for r in s.titles})
                    s.bounce(name)
                s.set_mutes(dict.fromkeys(s.titles,True))
                s.bounce('Silence')
                s.set_mutes(base)
                s.restore_output()
                s.close()
            finally:
                if s.own and s.path==project and s.in_project() and s.doc(s.own)==project:
                    s.restore_output()
                    s.close()
                if not s.own and not s.windows():s.revert_policy()
        after = proof.package(project,original,hashes)
        require(all(after[k]==before[k] for k in ('mediaDigest','projectData')),'project_changed')
    return work


def reopen(build,project,expected):
    from Scripts.score_rebuild import midi
    from Scripts.score_rebuild.storage import require
    run = L.session(build,playback(project,expected))
    midi.verify(expected,(run/'reopened.mid').read_bytes(),markers_required=True)
    require(not np.any(sf.read(run/'Silence.wav')[0]),'hidden_playback')
    return run


def twins(build):
    """Two parts that play the same keys on instruments that sound different: each can take the other's, and Logic has a recording for every note."""
    score = edits.unattended.read_score(build); lines = [l for l in score.lines if l.channel != 9]; keys = {l.name: {r[2] for r in l.rows} for l in lines}
    for a in lines:
        for b in lines:
            if a.name > b.name and keys[a.name] == keys[b.name] and not np.array_equal(renders.part(build, score, a)[0], renders.part(build, score, replace(b, rows=a.rows))[0]):return a.name, b.name
    raise ValueError('no two instruments to exchange')


def requests(build, edited):
    """The three requests: what edited_build has, one more on top of it, and an instrument on the first project."""
    score = edits.unattended.read_score(edited); drums, keys = (next(l for l in score.lines if l.role == r) for r in ('drums', 'keyboard')); half = score.clock.bars[len(score.clock.tempi) // 2]
    kick = next(r for r in drums.rows if r[0] >= half and r[2] == 36); chord = next(r for r in keys.rows if r[0] >= half); a, b = twins(build)
    force = [dict(where(score, drums, kick), set=dict(velocity=60)), dict(where(score, keys, chord), set=dict(velocity=45))]
    return dict(edits=read_json(edited / 'edits.json')['requests'][-1]['edits']), dict(edits=force), dict(edits=[dict(track=a, set=dict(instrument=b))])


def write(server, project, build, edited, out):
    """The three new projects, each inside the build it is compared with: {name: (that build, project)}, and what was answered."""
    notes, force, sound = requests(build, edited); second, _ = edits.make(edited, force, out / 'Revisions'); made, answers = {}, {}
    for name, request, home in (('notes', notes, edited), ('force', force, second), ('instrument', sound, build)):
        base = made['notes'][1] if name == 'force' else project; new = private_dir(private_dir(home / 'Edited') / name) / project.name; before = project_edits.sha(base)
        first = project_edits.make(server, base, request, new); now = project_edits.sha(new); again = new.with_name('Twice.logicx'); twice = project_edits.make(server, new, request, again)
        assert first['written'] and not twice['written'] and not again.exists() and project_edits.sha(new) == now and project_edits.sha(base) == before, name
        made[name] = home, new; answers[name] = first; print(name, json.dumps(first), flush=True)
    return made, answers


def judge(build, edited, second, runs, out):
    """runs: folders with the bounces of build, edited (built anew), notes, force, instrument."""
    r, failures = {}, []; score = edits.unattended.read_score(build); names = [l.name for l in score.lines if not l.muted]; to, source = twins(build); wave = lambda k, n:sf.read(str(runs[k] / (n + '.wav')), always_2d=True)[0]
    for name, a, b, x, y, swapped in (('notes', build, edited, 'build', 'notes', ()), ('force', edited, second, 'notes', 'force', ()), ('instrument', build, build, 'build', 'instrument', (to,))):
        edits.verify_constraints(b,edits.unattended.read_score(b))
        for part in ('Mix', *names):
            old, new = (sf.info(runs[k]/(part+'.wav')) for k in (x,y))
            if (old.frames,old.channels,old.samplerate)!=(new.frames,new.channels,new.samplerate):
                failures.append(name+':changed_tail:'+part)
        r[name], wrong = L.heard(a, b, runs[x], runs[y], swapped); failures += [name + ':' + w for w in wrong]
    r['notAsBuiltAnew'] = [n for n in ('Mix', *names) if not np.array_equal(wave('notes', n), wave('edited', n))]; failures += ['not_as_built_anew:' + n for n in r['notAsBuiltAnew']]
    swapped, _ = edits.make(build, dict(edits=[dict(region=next(l.region for l in score.lines if l.name == to), set=dict(instrument=source))]), out / 'Revisions'); r['againstSampler'] = {}
    for name, b in (('force', second), ('instrument', swapped)):
        s = edits.unattended.read_score(b)
        for l in s.lines:
            x, y = wave(name, l.name), renders.part(b, s, l)[0]; m = min(len(x), len(y)); r['againstSampler'][name + ' ' + l.name] = v = round(10 * float(np.log10(max(np.mean((x[:m] - y[:m]) ** 2), 1e-24))), 1)
            if v > -130:failures.append('not_as_the_sampler:%s %s' % (name, l.name))
    return dict(r, edited=True, publish=False, failures=failures + ['not_silent:' + k for k in runs if np.abs(wave(k, 'Silence')).max() > 0])


if __name__ == '__main__':
    build, first, edited, anew, out = (Path(x).resolve() for x in sys.argv[1:6]); private_dir(out)
    if os.environ.get('LPM_OWNER_AWAY') == '1':
        import owner_away; owner_away.apply()
    L.unit_tests_may_run(); project, = first.glob('* - Instrumental Rebuild v01.logicx'); server = project_edits.Server(os.environ['LPM_SERVER'])
    try:made, answers = write(server, project, build, edited, out)
    finally:server.close()
    runs = dict(build=first, edited=anew)
    for b, _ in made.values():(b / 'render-set').unlink(missing_ok=True)      # mix and parts are enough here
    for name, (b, p) in made.items():runs[name] = L.session(b, L.again(p)); print(name, 'bounced', runs[name], flush=True)
    (out / 'runs.json').write_text(json.dumps(dict(second=str(made['force'][0]), answers=answers, runs={k: str(v) for k, v in runs.items()})))
    r = judge(build, edited, made['force'][0], runs, out); (out / 'result.json').write_text(json.dumps(r, indent=1)); print(json.dumps(r), flush=True); raise SystemExit(bool(r['failures']))
