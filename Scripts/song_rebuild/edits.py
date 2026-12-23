"""Change named notes, or a part's instrument, in a new revision of a build; the build itself is not touched. argv: build request.json out
request: {"base": performance digest the caller looked at (optional),
          "edits": [{"region": "Bass Line", "bar": 17, "beat": 4, "pitch": 43, "set": {"pitch": 45, "length": 1.5}},
                    {"region": "Synth Part", "set": {"instrument": "Keys"}}]}
Bars count from 1 as in Logic (a pickup is bar 1), beats are quarters from 1. set takes the wanted values: pitch, velocity, length (quarters),
bar and beat, instrument (another part's name). Nothing is relative, so a request made twice changes nothing the second time."""
import json, shutil, sys
from dataclasses import asdict, replace
from pathlib import Path
import numpy as np, soundfile as sf
from Scripts.score_rebuild import arrange, instruments, midi, qualification, unattended
from Scripts.score_rebuild.beat import PPQ
from Scripts.score_rebuild.storage import key, private_dir, publish, put_json, read_json, require
from notefit import sampler
from notefit.core import program_files
import renders

NEAR = PPQ // 16                       # a note is meant when it starts within a 64th of the named place
FIELDS = {'pitch', 'velocity', 'length', 'bar', 'beat'}
COPIED = ('Instruments', 'Mappings', 'Draft', 'request.json', 'settings.json', 'preview.json', 'edit.json', 'Edit Study.mid')


def place(clock, bar, beat):
    require(type(bar) is int and 1 <= bar <= len(clock.tempi) and type(beat) in (int, float) and beat >= 1, 'no_such_bar')
    tick = clock.bars[bar - 1] + round((beat - 1) * PPQ / 2) * 2; require(tick < clock.bars[bar], 'no_such_beat'); return tick


def apply(score, edits):
    """(new score, changes, {part name: part whose instrument it takes}). Refuses what does not name exactly one note."""
    require(type(edits) is list and edits, 'no_edits'); lines = {l.region: l for l in score.lines}; wanted, banks = {}, {}
    for e in edits:
        require(type(e) is dict and type(e.get('set')) is dict and e['set'] and e.get('region') in lines, 'unknown_region'); line, new = lines[e['region']], e['set']
        if set(new) == {'instrument'} and set(e) == {'region', 'set'}:
            source = [l for l in score.lines if l.name == new['instrument']]; require(len(source) == 1, 'unknown_instrument')
            require(line.name not in banks, 'conflicting_edit'); require((source[0].channel == 9) == (line.channel == 9), 'kit_and_melody_do_not_swap')
            banks[line.name] = source[0].name; continue
        require(set(e) == {'region', 'bar', 'beat', 'pitch', 'set'} and set(new) <= FIELDS, 'unknown_field')
        at = place(score.clock, e['bar'], e['beat']); found = [i for i, r in enumerate(line.rows) if r[2] == e['pitch'] and abs(r[0] - at) <= NEAR]
        require(found, 'note_not_found'); require(len(found) == 1, 'ambiguous_note')
        have = wanted.setdefault((line.region, found[0]), {}); move = {'bar', 'beat'}
        require(not set(have) & set(new) and not (set(have) & move and set(new) & move), 'conflicting_edit')
        have.update(new, **({'bar': new.get('bar', e['bar']), 'beat': new.get('beat', e['beat'])} if set(new) & move else {}))
    changes, result = [], []
    for line in score.lines:
        rows = list(line.rows)
        for (region, i), new in sorted(wanted.items()):
            if region != line.region:continue
            a, b, k, v = old = rows[i]; length = b - a
            if 'length' in new:
                require(type(new['length']) in (int, float) and new['length'] > 0, 'invalid_length'); length = max(2, round(new['length'] * PPQ / 2) * 2)
            if 'bar' in new:a = place(score.clock, new['bar'], new['beat'])
            k, v = new.get('pitch', k), new.get('velocity', v); require(type(k) is int and arrange.legal(line.role, k), 'pitch_out_of_range')
            require(type(v) is int and 1 <= v <= 127, 'invalid_velocity'); require(a + length <= score.clock.end, 'outside_song')
            rows[i] = (a, a + length, k, v)
            if rows[i] != old:changes.append(dict(region=region, before=list(old), after=list(rows[i])))
        rows = tuple(sorted(rows)); last = {}
        for a, b, k, _ in rows:require(a >= last.get(k, 0), 'overlaps_same_key'); last[k] = b
        result.append(replace(line, rows=rows))
    changes += [dict(region=l.region, instrument=banks[l.name]) for l in score.lines if banks.get(l.name, l.name) != l.name]
    return replace(score, lines=tuple(result)), changes, {n: s for n, s in banks.items() if n != s}


def copy(build, root):
    """A new build folder with everything of this one but its runs in Logic and what they loaded."""
    private_dir(root)
    for name in COPIED:
        source = Path(build) / name
        if source.is_dir():shutil.copytree(source, root / name, ignore=shutil.ignore_patterns('Import'))
        elif source.exists():shutil.copy2(source, root / name)


def make(build, request, out):
    """The revision with this request in it, and what changed. The same request on the same build gives the same revision; on a revision that
    already has it, that revision itself, unchanged."""
    build = Path(build); score = unattended.read_score(build); record = read_json(build / 'Score/performance.json'); base = record['measurements']['performance']
    history = read_json(build / 'edits.json') if (build / 'edits.json').exists() else dict(original=base, requests=[]); this = key(request['edits'])
    if this in [r['id'] for r in history['requests']]:return build, []
    require(request.get('base', base) == base, 'score_changed')
    new, changes, banks = apply(score, request['edits'])
    if not changes:return build, []
    require(not qualification.vocabulary(new)[1], 'invalid_score')
    root = Path(out) / key([base, {l.name: renders.program(build, l) for l in score.lines}, history, request['edits']])[:16]; ledger = root / 'edits.json'
    if ledger.exists():
        require(read_json(root / 'Score/performance.json')['measurements']['performance'] == key(asdict(new)), 'revision_changed'); return root, changes
    if root.exists():shutil.rmtree(root)      # a copy that was interrupted: it has no ledger
    copy(build, root)
    lines = {l.name: l for l in score.lines}
    for name, source in banks.items():
        bank, mapping = program_files(root, lines[name]); shutil.rmtree(bank); mapping.unlink()
        instruments.save(name, instruments.load(*program_files(build, lines[source]))[0], bank, mapping)
    require(all(renders.program(root, l) == renders.program(build, l) for l in score.lines if l.name not in banks), 'instrument_changed')
    publish(root / 'Arrangement.mid', midi.smf(new))
    measured = dict(record['measurements'], performance=key(asdict(new)), edited=True)
    put_json(root / 'Score/performance.json', dict(record, score=asdict(new), measurements=measured))
    put_json(ledger, dict(original=history['original'], parent=base, requests=[*history['requests'], dict(id=this, edits=request['edits'], changes=changes)]))
    return root, changes


def for_project(changes):
    """The same changes for the project file made from this build: the edits list of the server's offline_edit. Each names one note by region, tick, pitch
    and velocity and gives absolute values, except the move, which the editor takes as a distance: a second time the selection finds no note."""
    out = []
    for c in changes:
        require('instrument' not in c, 'instrument_needs_a_new_project'); (a, b, k, v), (x, y, q, w) = c['before'], c['after']; start = 38400 + a      # bar 1 lies at tick 38400
        new = {**({'pitch': q} if q != k else {}), **({'velocity': w} if w != v else {}), **({'move_ticks': x - a} if x != a else {}), **({'length_ticks': y - x} if y - x != b - a else {})}
        out.append(dict(field='notes', region=c['region'], from_tick=start, to_tick=start + 1, pitch_from=k, pitch_to=k, velocity_from=v, velocity_to=v, change=new))
    return out


def sounds(build, line, score, release=0.):
    """(first sample, last sample, key, velocity, zone digest) of every note as the Sampler plays it."""
    from Scripts.score_rebuild.dynamics import layout
    clock = sampler.Clock(score.clock.tempi, [list(m) for m in score.clock.meters]); zones, _ = instruments.load(*program_files(build, line)); table = layout(zones)
    length = sampler.release_samples(release); out = []
    for (a, _, k, v), off in zip(sorted(line.rows), sampler.key_ups(clock, line.rows, zones, table)):
        z = zones[int(table[0, k, v])]; on = clock.sample(a); out.append((on, off + length if z.loop else min(off + length, on + 2 * len(z.wave)), k, v))
    return out


def compare(before, after, changes, out, release=None):
    """Render both revisions and show that only the named notes sound different: every other part keeps each sample, and the edited part
    keeps each sample outside the time in which an added, removed or cut note sounds."""
    a, b = unattended.read_score(before), unattended.read_score(after); x, y = renders.make(before, out, release), renders.make(after, out, release)
    if len({sf.info(str(r / 'Mix.wav')).subtype for r in (x, y)}) > 1:x, y = (renders.make(p, out, release, 'FLOAT') for p in (before, after))
    release = release or {}; touched = {c['region'] for c in changes}; result = dict(before=str(x), after=str(y), parts={}, failures=[])
    for p, q in zip(a.lines, b.lines):
        if p.muted:continue
        u, w = (sf.read(str(r / (p.name + '.wav')), always_2d=True)[0] for r in (x, y)); differs = np.any(u != w, axis=1); first = np.flatnonzero(differs)
        free = np.ones(len(u), bool)
        if any(c['region'] == p.region and 'instrument' in c for c in changes):free[:] = False
        elif p.region in touched:
            old, new = (set(sounds(r, l, s, float(release.get(l.role, 0.)))) for r, l, s in ((before, p, a), (after, q, b)))
            for on, end, _, _ in old ^ new:free[on:end] = False
        result['parts'][p.name] = dict(edited=p.region in touched, changedSamples=int(differs.sum()), first=int(first[0]) if len(first) else None,
                                       last=int(first[-1]) if len(first) else None, outside=int((differs & free).sum()))
        if (differs & free).any():result['failures'].append('changed_outside_the_edit:' + p.name)
        if p.region in touched and not differs.any():result['failures'].append('edit_not_heard:' + p.name)
    return result


if __name__ == '__main__':
    build, request, out = Path(sys.argv[1]).resolve(), read_json(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
    root, changes = make(build, request, out); print(json.dumps(dict(folder=str(root), changes=changes, **({} if any('instrument' in c for c in changes) else dict(project_edits=for_project(changes))))), flush=True)
    if root != build:
        r = compare(build, root, changes, out / 'Renders'); print(json.dumps(r)); raise SystemExit(bool(r['failures']))
