"""Change named notes, or a part's instrument, in a new revision of a build; the build itself is not touched. argv: build request.json out
request: {"base": performance digest the caller looked at (optional),
          "edits": [{"region": "Bass Line", "bar": 17, "beat": 4, "pitch": 43, "set": {"pitch": 45, "length": 1.5}},
                    {"region": "Synth Part", "set": {"instrument": "Keys"}}]}
Bars count from 1 as in Logic (a pickup is bar 1), beats are quarters from 1. set takes the wanted values: pitch, velocity, length (quarters),
bar and beat, instrument (another part's name). Nothing is relative, so a request made twice changes nothing the second time."""
import json, os, shutil, sys, tempfile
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


def check_marker(markers, name, tick):
    matches = [t for t,n in markers if n==name]
    require(matches, 'missing_marker')
    require(len(matches)==1 and len(set(t for t,_ in markers))==len(markers), 'ambiguous_marker')
    require(matches[0] <= tick and not any(matches[0]<t<=tick for t,_ in markers), 'outside_marker')


def apply(score, edits):
    """(new score, changes, {part name: part whose instrument it takes}). Refuses what does not name exactly one note."""
    require(type(edits) is list and edits, 'no_edits'); lines = {l.region: l for l in score.lines}; wanted, banks = {}, {}
    require(len(lines)==len(score.lines), 'ambiguous_region')
    for e in edits:
        marker = e.get('marker') if isinstance(e,dict) else None
        if isinstance(e,dict) and 'marker' in e:
            check_marker(score.markers,e['marker'],place(score.clock,e['bar'],e['beat']))
            e = {k:v for k,v in e.items() if k!='marker'}
        require(type(e) is dict and type(e.get('set')) is dict and e['set'] and e.get('region') in lines, 'unknown_region'); line, new = lines[e['region']], e['set']
        if set(new) == {'instrument'} and set(e) == {'region', 'set'}:
            source = [l for l in score.lines if l.name == new['instrument']]; require(len(source) == 1, 'unknown_instrument')
            require(line.name not in banks, 'conflicting_edit'); require((source[0].channel == 9) == (line.channel == 9), 'kit_and_melody_do_not_swap')
            banks[line.name] = source[0].name; continue
        require(set(e) == {'region', 'bar', 'beat', 'pitch', 'set'} and set(new) <= FIELDS, 'unknown_field')
        at = place(score.clock, e['bar'], e['beat']); found = [i for i, r in enumerate(line.rows) if r[2] == e['pitch'] and abs(r[0] - at) <= NEAR]
        require(found, 'note_not_found'); require(len(found) == 1, 'ambiguous_note')
        if marker is not None:check_marker(score.markers,marker,line.rows[found[0]][0])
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


def refresh_study(root,score):
    from Scripts.score_rebuild import probe
    if not (root/'edit.json').exists():
        require(not (root/'Edit Study.mid').exists(),'missing_edit_manifest')
        return
    record = read_json(root/'edit.json')
    study,plan = probe.study(score,record)
    for name in ('edit.json','Edit Study.mid'):(root/name).unlink(missing_ok=True)
    put_json(root/'edit.json',dict(record,plan=plan,score=asdict(study)))
    publish(root/'Edit Study.mid',midi.smf(study))


def linked(score, new, changes, links):
    """Bind layers to exact rows. Preserve recorded intervals, delays and velocity offsets."""
    lines = {l.region: l for l in score.lines}
    moved = {(c['region'], tuple(c['before'])): tuple(c['after']) for c in changes if 'before' in c}
    def endpoint(pair):
        region, row = pair
        require(region in lines and lines[region].rows.count(tuple(row)) == 1, 'stale_link')
        return region, tuple(row)
    sources = {endpoint(link['source']) for link in links}
    targets, updated = set(), []
    for link in links:
        src, dst = endpoint(link['source']), endpoint(link['target'])
        anchor = link['anchor']
        require(anchor in ('layer','delay','release','gesture') and dst not in sources | targets, 'ambiguous_link')
        targets.add(dst)
        r, old = dst
        before, after = src[1], moved.get(src, src[1])
        offset = int(anchor == 'release')
        t = after[offset] - before[offset]
        end = after[1] - before[1] if anchor in ('layer','delay') else t
        row = (old[0]+t, old[1]+end, old[2]+after[2]-before[2], old[3]+after[3]-before[3])
        require(dst not in moved, 'conflicting_edit')
        require(0 <= row[0] < row[1] <= score.clock.end and arrange.legal(lines[r].role,row[2])
                and 1 <= row[3] <= 127, 'invalid_link')
        if row != old:
            moved[dst] = row
            changes.append(dict(region=r,before=list(old),after=list(row)))
        updated.append(dict(source=[src[0],list(after)],target=[r,list(row)],anchor=anchor))
    result = []
    for l in score.lines:
        rows = sorted(moved.get((l.region,n), n) for n in l.rows)
        last = {}
        for a,b,k,_ in rows:
            require(a >= last.get(k,0), 'overlaps_same_key')
            last[k] = b
        result.append(replace(l,rows=tuple(rows)))
    return replace(new,lines=tuple(result)), updated


def expression(score, spec):
    """Merge measured CC11 factors (127 = unity) with the original expression, never a previous duck."""
    lines = {l.region:l for l in score.lines}
    source, target = lines[spec['source']], lines[spec['target']]
    points = spec['envelope']
    require(source.channel == 9 and type(spec['pitch']) is int and 0 <= spec['pitch'] <= 127
            and len(points) >= 2 and points[0][0] == 0 and points[-1][1] == 127
            and all(type(t) is int and t % 2 == 0 and type(v) is int and 0 <= v <= 127 for t,v in points)
            and all(a[0] < b[0] for a,b in zip(points,points[1:])), 'invalid_ducking')
    base = {t:v for t,c,v in spec['base'] if c == 11}
    require(0 in base and len(base) == sum(c == 11 for _,c,_ in spec['base']), 'ambiguous_expression')
    hits = [n[0] for n in source.rows if n[2] == spec['pitch']]
    steps = {}
    for hit,stop in zip(hits,hits[1:]+[score.clock.end]):
        for dt,value in points:
            if hit+dt < stop:steps[hit+dt] = value
    level = 127
    result, curve = [tuple(e) for e in target.cc if e[1] != 11], []
    for t in sorted(base.keys() | steps.keys()):
        if t in base:volume = base[t]
        level = steps.get(t,level)
        value = round(volume*level/127)
        # LB-164: Logic draws a ramp between two different CC11 values of an imported file. The old value just before the new one keeps a step.
        if curve and curve[-1][2] != value and curve[-1][0] < t-2:curve.append((t-2,11,curve[-1][2]))
        curve.append((t,11,value))
    result += curve
    return tuple(sorted(result))


def protected(build, score):
    """The current absolute targets, including superseding edits and dependencies."""
    path = Path(build)/'edits.json'
    if not path.exists():return {}
    history = read_json(path)
    result = {l.region:set() for l in score.lines}
    for request in history['requests']:
        for c in request['changes']:
            if 'before' in c:result[c['region']].discard(tuple(c['before']))
        for c in request['changes']:
            if 'after' in c:result[c['region']].add(tuple(c['after']))
    for link in history.get('links',[]):
        for region,row in (link['source'],link['target']):result[region].add(tuple(row))
    for l in score.lines:
        require(result[l.region] <= set(l.rows), 'protected_edit')
        if l.region in history.get('programs',{}):
            require(renders.program(build,l) == history['programs'][l.region], 'protected_instrument')
    return result


def verify_constraints(build, score):
    protected(build,score)
    path = Path(build)/'edits.json'
    if path.exists():
        for spec in read_json(path).get('ducking',[]):
            line = next(l for l in score.lines if l.region == spec['target'])
            require(line.cc == expression(score,spec), 'protected_expression')


def make(build, request, out):
    """The revision with this request in it, and what changed. The same request on the same build gives the same revision; on a revision that
    already has it, that revision itself, unchanged."""
    require(not os.environ.get('NOTEFIT_BANKS'), 'external_override')
    require(set(request)<={'base','edits','links','ducking'},'unknown_field')
    build = Path(build); score = unattended.read_score(build); record = read_json(build / 'Score/performance.json'); base = record['measurements']['performance']
    history = read_json(build / 'edits.json') if (build / 'edits.json').exists() else dict(original=base, requests=[]); this = key({k:v for k,v in request.items() if k != 'base'}) if 'links' in request or 'ducking' in request else key(request['edits'])
    require(key(asdict(score)) == base and (build/'Arrangement.mid').read_bytes() == midi.smf(score), 'score_changed')
    verify_constraints(build,score)
    if this in [r['id'] for r in history['requests']]:return build, []
    require(request.get('base', base) == base, 'score_changed')
    new, changes, banks = apply(score, request['edits'])
    links = history.get('links',[]) + request.get('links',[])
    new, links = linked(score,new,changes,links)
    curves = list(history.get('ducking',[]))
    by = {l.region:l for l in score.lines}
    for d in request.get('ducking',[]):
        require(d['target'] in by and d['source'] in by and not any(c['target']==d['target'] for c in curves), 'ambiguous_expression')
        curves.append(dict(d,base=by[d['target']].cc))
    base_cc = {d['target']:tuple(map(tuple,d['base'])) for d in curves}
    raw = replace(new,lines=tuple(replace(l,cc=base_cc.get(l.region,l.cc)) for l in new.lines))
    for line in raw.lines:
        require(all(type(t) is int and 0<=t<score.clock.end and t%2==0 and c==11
                    and type(v) is int and 0<=v<=127 for t,c,v in line.cc)
                and all(x[0]<y[0] for x,y in zip(line.cc,line.cc[1:])), 'invalid_expression')
    notes_only = replace(raw,lines=tuple(replace(l,cc=()) for l in raw.lines))
    require(not qualification.vocabulary(notes_only)[1], 'invalid_score')
    controls = {d['target']:expression(raw,d) for d in curves}
    new = replace(raw,lines=tuple(replace(l,cc=controls.get(l.region,l.cc)) for l in raw.lines))
    for l in new.lines:
        if l.cc != by[l.region].cc:changes.append(dict(region=l.region,expression=l.cc))
    if not changes:return build, []
    root = Path(out) / key([base, {l.name: renders.program(build, l) for l in score.lines}, history, this])[:16]; ledger = root / 'edits.json'
    if ledger.exists():
        require(unattended.read_score(root)==new and (root/'Arrangement.mid').read_bytes()==midi.smf(new)
                and read_json(ledger)['requests'][-1]['id']==this,'revision_changed')
        verify_constraints(root,new)
        require(all(renders.program(root,l)==renders.program(build,l) for l in score.lines if l.name not in banks),'instrument_changed')
        return root,changes
    require(not root.exists(), 'incomplete_revision')
    destination = root
    private_dir(destination.parent)
    with tempfile.TemporaryDirectory(dir=destination.parent) as work:
        root = Path(work)/'build'
        copy(build, root)
        lines = {l.name: l for l in score.lines}
        for name, source in banks.items():
            bank, mapping = program_files(root, lines[name]); shutil.rmtree(bank); mapping.unlink()
            instruments.save(name, instruments.load(*program_files(build, lines[source]))[0], bank, mapping)
        require(all(renders.program(root, l) == renders.program(build, l) for l in score.lines if l.name not in banks), 'instrument_changed')
        publish(root / 'Arrangement.mid', midi.smf(new))
        measured = dict(record['measurements'], performance=key(asdict(new)), edited=True)
        put_json(root / 'Score/performance.json', dict(record, score=asdict(new), measurements=measured))
        refresh_study(root,new)
        programs = dict(history.get('programs',{}))
        programs.update({l.region:renders.program(root,l) for l in score.lines if l.name in banks})
        put_json(root/'edits.json', dict(links=links,ducking=curves,programs=programs,original=history['original'], parent=base, requests=[*history['requests'], dict(id=this, edits=request['edits'], changes=changes)]))
        root.rename(destination)
    return destination,changes


def for_project(changes):
    """The same changes for the project file made from this build: the edits list of the server's offline_edit. Each names one note by region, tick, pitch
    and velocity and gives absolute values, except the move, which the editor takes as a distance: a second time the selection finds no note."""
    out = []
    for c in changes:
        require('expression' not in c, 'expression_needs_a_new_project')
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
    a, b = unattended.read_score(before), unattended.read_score(after)
    verify_constraints(after,b)
    require(a.clock == b.clock and a.markers == b.markers and len(a.lines)==len(b.lines), 'score_changed')
    for p,q in zip(a.lines,b.lines):
        expected = list(p.rows)
        for c in changes:
            if c['region']==p.region and 'before' in c:
                expected.remove(tuple(c['before']))
                expected.append(tuple(c['after']))
        require(replace(p,rows=tuple(sorted(expected))) == q, 'unexpected_events_or_unmodelled_expression')
        if not any(c['region']==p.region and 'instrument' in c for c in changes):
            require(renders.program(before,p)==renders.program(after,q), 'instrument_changed')
    x, y = renders.make(before, out, release), renders.make(after, out, release)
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
    root, changes = make(build, request, out); print(json.dumps(dict(folder=str(root), changes=changes, **({} if any('instrument' in c or 'expression' in c for c in changes) else dict(project_edits=for_project(changes))))), flush=True)
    if root != build and any('expression' in c for c in changes):
        print(json.dumps(dict(edited=True,publish=False,requires='Logic CC11 render')))
    elif root != build:
        r = compare(build, root, changes, out / 'Renders'); print(json.dumps(r)); raise SystemExit(bool(r['failures']))
