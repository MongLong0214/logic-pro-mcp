"""Correct the notes of a build where the scorer finds them wrong, bar by bar, until every bar is within the limits or nothing helps any more.
The exact Sampler plays each candidate, the scorer of #1749 (dv11) judges it; what comes out is MIDI for one Logic run (run.py), and only two strict
Logic comparisons can accept a version. Every visit to a bar is one file that is never changed: a second start replays them and goes on where it stopped.
argv: build song_dir out [--rows notefit-rows.json] [--visits N]
With --project path/to/saved.logicx run the strict loop under the score-rebuild coordinator.
--evaluate-only with --project is a separate held-out job, without tuning or publication."""
import time, argparse, json, os, shutil, subprocess, sys, tempfile
from dataclasses import asdict, replace
from pathlib import Path
from contextlib import contextmanager
from types import SimpleNamespace
import numpy as np, soundfile as sf
from scipy.signal import resample_poly
import common, dv11, edits, renders
from stock_distance import lufs
from stock_trials import cuts, note_spans
from notefit import sampler
import stage_notefit as N
from Scripts.score_rebuild import arrange, instruments, inventory, schedule, proof, probe, midi, refine, runner, unattended
from Scripts.score_rebuild.notes import KIT, UNPITCHED
from Scripts.score_rebuild.storage import private_dir, Refuse, digest, key, publish, put_json, read_json, require

WORST = 18.                 # dB, the scorer's limit for the worst 5 % of bars; here no bar may be above it
HALF = .5                   # share: distance of a bar over the distance silence would have there. The scorer's mean counts empty cells, so in a thin part
NEAR = .05                  # silence itself is only 3 dB away; above HALF a bar is nearer to silence than to the recording, below NEAR it is right
BATCH = 24                  # candidates for one bar before the next bar gets its turn
GAIN, ADDED = .015, .02     # share of a bar a change has to win back over the bars it is heard in; a new note has to bring more
SR, HR = N.SR_, sampler.HR


STRUCTURAL = {'invalid_measurement','missing_partial','silence','channel_silence','extra_channel_sound','tail','clipped'}


def rank(report, complexity):
    """Rank an entire strict matrix. Each cell contributes its worst normalized limit excess."""
    cells = [cell for track in report['comparisons'] for cell in (track,*track['bars'])]
    require(cells and all(np.isfinite(c['worstRatio']) and c['worstRatio']>=0 for c in cells),'invalid_measurement')
    ratios = [c['worstRatio'] for c in cells]
    excess = [max(0.,r-1.) for r in ratios]
    return (sum(len(STRUCTURAL.intersection(c['failed'])) for c in cells),max(excess),
            sum(bool(c['failed']) for c in cells),sum(e*e for e in excess),sum(ratios),complexity)


def memory(used):
    require(0 <= used <= 8*1024**3, 'resource_exhausted')
    return used


def attempt(folder,kind,target,monitor=None,work=None):
    """The worker checks the lock, empty host and target before entering the mutation phase."""
    state = folder/(kind+'-attempt.json')
    if state.exists():
        prior = read_json(state)
        name = prior['id']
        require(prior['target']==target and name.isascii() and name.isdecimal(),'stale_target')
        root = folder/'Host'/kind/name
        require(root.resolve()==root and not root.is_symlink(),'unsafe_attempt')
        if not (root/'host.json').exists():
            require(prior.get('phase')=='preflight' and root.is_dir() and not any(root.iterdir()),'uncertain_attempt')
    else:
        name = str(time.time_ns())
        root = private_dir(folder/'Host'/kind/name)
        put_json(state,dict(id=name,target=target,phase='preflight'))
    if not (root/'host.json').exists():
        original = unattended._work
        def mutate(*args):
            require(read_json(state)==dict(id=name,target=target,phase='preflight'),'stale_target')
            save(state,dict(id=name,target=target,phase='mutation'))
            return (work or original)(*args)
        unattended._work = mutate
        try:unattended.one_session(folder,kind,name,monitor=monitor)
        finally:unattended._work = original
    receipt = read_json(root/'host.json')
    if (saved:=read_json(state)).get('phase')=='complete':
        require(saved['actual']==digest(root/'host.json'),'render_changed')
    require(receipt['completed'] is True and receipt['reopenedWithBankDetached'] is True,'incomplete_host')
    save(state,dict(id=name,target=target,phase='complete',actual=digest(root/'host.json')))
    return root


def adjust(zones, change):
    """One bounded coordinate on a reusable bank. Never change the input sample arrays."""
    step, parameter = change['step'], change['parameter']
    require(0 < abs(step) <= 6 and change.get('zone') in (None,*range(len(zones))), 'invalid_coordinate')
    result = []
    for i,z in enumerate(zones):
        if change.get('zone') not in (None,i):
            result.append(z)
            continue
        x = z.wave
        if parameter=='shelf':y = np.column_stack([common.shelf(ch,step,1600.) for ch in x.T])
        elif parameter=='gain':y = x*10**(step/20)
        elif parameter=='balance':y = x*10**(np.array([-step,step])/40)
        elif parameter=='decay':y = x*10**(np.linspace(0,step,len(x))[:,None]/20)
        elif parameter=='dynamics':y = x*10**(step*(z.hard/127-.5)/20)
        else:raise Refuse('invalid_coordinate')
        require(np.isfinite(y).all() and np.max(np.abs(y))<1-2**-23, 'sample_clips')
        result.append(replace(z,wave=y.astype('f')))
    return result


def failed(q):return q['mean'] > WORST or q['share'] > HALF


class Voice:
    """One part: its stem, its notes now, and the distance of every bar with them."""

    def __init__(self, P, stem, mix, rows, release):
        self.protected, self.triggers = set(), set()
        self.P, self.release, self.role = P, release, P.lj['role']; self.stem, self.ref, self.mix = stem, cuts(stem, P.bars), cuts(mix, P.bars)
        self.search, self.held = common.panel(self.ref); self.trust = self.search or list(range(P.nb)); self.zones, self.map = P.zones, P.map
        self.original = sorted(map(tuple, rows)); full = self.play(self.original)
        self.empty = [max(1., dv11.measure(x, 0 * x, note_spans(b), m)['mean']) for x, b, m in zip(self.ref, P.bars, self.mix)]
        raw = cuts(full, P.bars); self.gain = dv11.level_gain([self.ref[j] for j in self.trust], [raw[j] for j in self.trust])
        self.rows = self.original; self.bars = [self.measure(x, j) for j, x in enumerate(raw)]; self.first = list(self.bars)
        self.hits = refine._attacks(np.column_stack((stem, stem)).astype('f'), SR, self.role in UNPITCHED) / SR

    def measure(self, x, j):
        y = x * 10 ** (self.gain / 20); q = dv11.measure(self.ref[j], y, note_spans(self.P.bars[j]), self.mix[j]); q['quiet'] = bool(max(lufs(self.ref[j]), lufs(y)) < -70); q['share'] = q['mean'] / self.empty[j]; return q

    def judge(self, rows, sound=None):
        """The whole part as the scorer takes it: level matched anew on this render. sound: a bounce of these notes instead of the Sampler's."""
        return [dict(q, share=q['mean'] / e) for q, e in zip(N.bar_rows(self.P, self.play(rows) if sound is None else sound, self.ref, self.mix, self.search, self.trust), self.empty)]

    def play(self, rows, span=None):
        """The part at the scorer's rate; span (first, last sample at 44.1 kHz): only that stretch, the rest left out."""
        zones, table, _ = renders.own_keys(self.zones, self.map, rows); size = min(self.P.size, span[1] + 128) if span else self.P.size
        x = sampler.render(self.P.clock, rows, zones, table, size, self.release, window=[span] if span else None, mono=True)
        if not span:return resample_poly(x, 1, HR // SR).astype('f')
        a = max(0, span[0] - 128) // 2 * 2; return a // 2, resample_poly(x[a:], 1, HR // SR).astype('f')

    def bars_of(self, notes):
        """The bars in which any of these notes sounds."""
        c = self.P.clock; tail = sampler.release_samples(self.release); on = min(c.sample(n[0]) for n in notes)
        end = max(c.sample(n[1]) for n in notes) + tail
        if self.role in UNPITCHED:end = max(end, on + int(1.5 * HR))
        first = np.searchsorted(c.start, on, side='right') - 1; last = np.searchsorted(c.start, end) - 1; return range(max(0, first-1), min(self.P.nb - 1, last+1) + 1)

    def attempt(self, rows):
        """(gain in dB over the bars it is heard in, the new values of those bars), or None when the sound cannot be predicted."""
        changed = set(rows) ^ set(self.rows)
        if not changed:return None
        js = self.bars_of(changed); c = self.P.clock; starts = [round(b['start'] * SR) for b in self.P.bars]
        span = int(c.start[js[0]]), int(c.start[js[-1] + 1]) if js[-1] + 1 < self.P.nb else self.P.size
        try:at, x = self.play(rows, span)
        except ValueError:return None
        new = {}
        for j in js:
            a = starts[j] - at; y = x[max(a, 0):a + len(self.ref[j])]; new[j] = self.measure(np.pad(y, (0, len(self.ref[j]) - len(y))), j)
        if any(failed(new[j]) and not failed(self.bars[j]) for j in js):return None
        return sum(self.bars[j]['mean'] - new[j]['mean'] for j in js), new

    def candidates(self, j):
        """What may be wrong in this bar, in the order it is asked: notes too many, missing or of the wrong pitch, then time, length and force."""
        c, clock = self.P.clock, self.P.clock; first, end = clock.bars[j], clock.bars[j + 1]; rows = self.rows; here = [n for n in rows if first <= n[0] < end]; kit = self.role in UNPITCHED
        tick = lambda s: max(first, min(end - 2, int(round(clock.tick_at(s) / 2)) * 2)); swap = lambda old, new: sorted([n for n in rows if n not in old] + new)
        low, high = (f(n[3] for n in self.original) for f in (min, max))      # the part keeps the range of force it was written in
        used = sorted({n[2] for n in rows}); a0 = clock.seconds(first); a1 = clock.seconds(end) if j + 1 < self.P.nb else len(self.stem) / SR
        # Silence is often nearer than a note that is only somewhat off, so distance alone would empty the part: a note goes only where the stem has no attack.
        for n in here:
            if not np.any(np.abs(self.hits - clock.seconds(n[0])) < .04):yield 'remove', swap([n], [])
        for n in here:
            keys = [k for k in used if k != n[2]] if kit else [n[2] + s for s in (12, -12, 1, -1, 2, -2, 7, -7, 5, -5)]
            for k in keys:
                if arrange.legal(self.role, k):yield 'pitch', swap([n], [(n[0], n[1], k, n[3])])
        force = int(np.median([n[3] for n in here or rows])) if rows else 80
        for h in self.hits[(self.hits >= a0) & (self.hits < a1)]:
            for k in used if kit else self.heard(h, used):
                if any(n[2] == k and abs(clock.seconds(n[0]) - h) < .04 for n in here):continue
                later = [n[0] for n in rows if n[0] > tick(h)]; stop = min(later, default=end) if not kit else tick(h) + 120
                yield 'add', sorted([*rows, (tick(h), max(tick(h) + 2, min(stop, tick(h) + 960)), k, force)])
        for s in (.01, -.01, .02, -.02, .04, -.04):
            if len(here) > 1:yield 'time of the bar', swap(here, [(tick(clock.seconds(n[0]) + s), max(tick(clock.seconds(n[0]) + s) + 2, n[1]), *n[2:]) for n in here])
        for n in here:
            t = clock.seconds(n[0]); near = self.hits[np.abs(self.hits - t) < .12]
            for s in [*near, t + .01, t - .01, t + .02, t - .02, t + .04, t - .04]:
                at = tick(s); yield 'time', swap([n], [(at, max(at + 2, at + n[1] - n[0]), *n[2:])])
        for f in (12, -12, 24, -24):
            if len(here) > 1:yield 'force of the bar', swap(here, [(*n[:3], max(low, min(high, n[3] + f))) for n in here])
        for n in here:
            for f in (12, -12, 24, -24):yield 'force', swap([n], [(*n[:3], max(low, min(high, n[3] + f)))])
            for f in () if kit else (.5, .75, 1.5, 2.):yield 'length', swap([n], [(n[0], n[0] + max(2, round((n[1] - n[0]) * f / 2) * 2), *n[2:])])

    def heard(self, t, used, most=4):
        """Keys whose fundamental and octave stand out in the stem just after t."""
        x = self.stem[int((t + .02) * SR):int((t + .2) * SR)]
        if len(x) < 1024:return []
        s = np.abs(np.fft.rfft(x * np.hanning(len(x)), 16384)); f = lambda k: s[int(round(440 * 2 ** ((k - 69) / 12) * 16384 / SR))]
        keys = [k for k in range(max(0, used[0] - 12), min(127, used[-1] + 12) + 1) if arrange.legal(self.role, k) and 440 * 2 ** ((k - 69) / 12) < SR / 5]
        return sorted(keys, key=lambda k: -f(k) * (f(k) + f(k + 12) * .5))[:most]


def fits(rows, end):
    """What a score line can hold: notes inside the song, one key once at a time."""
    last = {}
    for a, b, k, _ in rows:
        if not 0 <= a < b <= end or a < last.get(k, 0):return False
        last[k] = b
    return True


def save(path, value):
    """All or nothing, so that a stop at any moment leaves a readable journal."""
    path.parent.mkdir(parents=True, exist_ok=True); fd, tmp = tempfile.mkstemp(dir=path.parent, prefix='.')
    with os.fdopen(fd, 'w') as f:json.dump(value, f); f.flush(); os.fsync(f.fileno())
    os.replace(tmp, path)


def forecast_rank(bars, complexity):
    excess = [max(0.,q['mean']/WORST-1,q['share']/HALF-1) for q in bars]
    return (max(excess),sum(e>0 for e in excess),sum(e*e for e in excess),sum(q['mean'] for q in bars),complexity)


def visit(v, j, checkpoint=lambda n: None):
    """Up to BATCH candidates at a time for one bar; the best of a batch is taken. Goes on with the next batch only while nothing helped."""
    tried = 0; best = None; seen = set()
    for what, rows in v.candidates(j):
        rows = [tuple(map(int, n)) for n in rows]; mark = tuple(rows)
        if not v.protected <= set(rows) or any(n[2] in v.triggers for n in set(rows)^set(v.rows)):continue
        if not rows or mark in seen or not fits(rows, v.P.clock.bars[-1]):continue
        seen.add(mark); r = v.attempt(rows); tried += 1
        if r and r[0] >= (ADDED if what == 'add' else GAIN) * v.empty[j]:
            order = forecast_rank([r[1].get(i,b) for i,b in enumerate(v.bars)],len(rows))
            if order < forecast_rank(v.bars,len(v.rows)) and (best is None or order < best[4]):
                best = r[0], what, rows, r[1], order
        if tried % BATCH == 0:
            checkpoint(tried)
            if best:break
    return tried, best


def search(voices, journal, source, visits=None, say=lambda *_: None):
    """Worst bar first. A bar that nothing improved is left alone until one of its own notes changes."""
    done, n = {}, 0
    def state(v, j):
        a, b = v.P.clock.bars[max(0,j-1)], v.P.clock.bars[min(v.P.nb,j+2)]
        return key([v.identifier,j,[n for n in v.rows if n[0]<b and n[1]>a]])
    def take(v, record):
        gone, new = ([tuple(x) for x in record[k]] for k in ('removed', 'added')); require(set(gone) <= set(v.rows) and not set(new) & set(v.rows), 'journal_does_not_fit')
        require(not v.protected.intersection(gone) and not any(n[2] in v.triggers for n in gone+new), 'protected_edit')
        v.rows = sorted([x for x in v.rows if x not in gone] + new)
        for j, q in record['bars'].items():v.bars[int(j)] = q
    by = {v.identifier: v for v in voices}
    while (journal / f'{n:05d}.json').exists():
        r = json.loads((journal / f'{n:05d}.json').read_text()); require(r['source'] == source, 'journal_of_other_input'); v = by[r['role']]
        if r['gain']:take(v, r)
        else:done[state(v, r['bar'] - 1)] = r['tried']
        n += 1
    fresh = 0
    while visits is None or fresh < visits:
        open_ = [(q['share'], v.identifier, j) for v in voices for j, q in enumerate(v.bars) if (failed(q) or not q['quiet'] and q['share'] > NEAR) and state(v, j) not in done]
        if not open_:return 'every bar tried', n
        _, role, j = max(open_); v = by[role]; before = v.bars[j]['share']; tried, best = visit(
            v,j,lambda count:save(journal/'Batches'/f'{n:05d}-{count}.json',
                                  dict(source=source,role=role,bar=j+1,tried=count,rows=key(v.rows))))
        old = v.rows
        r = dict(source=source, role=role, bar=j + 1, tried=tried, before=before, gain=0.)
        if best:r.update(gain=best[0], change=best[1], removed=sorted(set(old) - set(best[2])), added=sorted(set(best[2]) - set(old)), bars=best[3])
        save(journal / f'{n:05d}.json', r); n += 1; fresh += 1
        if best:take(v, json.loads((journal / f'{n - 1:05d}.json').read_text()))
        else:done[state(v, j)] = tried
        say(json.dumps({k: r[k] for k in ('role', 'bar', 'tried', 'before', 'gain')} | dict(change=r.get('change'))))
    return 'stopped after the visits asked for', n


def reasons(voices, tried):
    """Every bar that is not right yet, worst first, with what was done about it."""
    out = [dict(part=v.identifier, bar=j + 1, distance=round(q['mean'], 2), share=round(q['share'], 3), before=round(v.first[j]['share'], 3), blocks=failed(q),
                limits=dict(distance=WORST, share=HALF), candidates=tried.get((v.identifier, j + 1), 0), why='no change of a note brings it nearer' if (v.identifier, j + 1) in tried else 'not reached')
           for v in voices for j, q in enumerate(v.bars) if (failed(q) or not q['quiet'] and q['share'] > NEAR)]
    return sorted(out, key=lambda r: -r['share'])


def verdict(D, open_bars):
    """Relative improvement only. Even a clean search is never a match."""
    return 'improved' if D['passes'] and not any(r['blocks'] for r in open_bars) else 'fidelity_unmet'


def editable(path, role):
    """The faults the human-MIDI check finds in this file (norms/check_midi.py)."""
    r = subprocess.run([sys.executable, '-I', str(N.CHECK), str(path), '--family', N.FAMILY.get(role, 'synth'), '--json'], capture_output=True, text=True)
    require(r.returncode in (0, 1), 'midi_check_failed'); return {f.split('=')[0] for x in json.loads(r.stdout) for f in x.get('fails', [])}


def line_key(score,line):
    if sum(l.role==line.role for l in score.lines)==1:return line.role
    return f'{line.part}/{line.region}'


def group_names(score):
    split = unattended.stem_passes(score)
    return {i:next((name for name,regions in split.items() if members[0].region in regions),members[0].name)
            for i in {l.part for l in score.lines}
            for members in [[l for l in score.lines if l.part==i]]}


def load_parts(build,song,source=None):
    source = source or inventory.collect(song/'Mix.wav',song/'stems')
    score = unattended.read_score(build)
    strict_parts(score,source)
    sj = read_json(build/'Score/performance.json')['score']
    parts = {line_key(score,l):dict(name=l.name,line=value,stem=source.parts[l.part].clip.path)
             for l,value in zip(score.lines,sj['lines'],strict=True)}
    require(len(parts)==len(score.lines),'ambiguous_region')
    return score,sj,len(score.clock.tempi),parts


def read_audio(clip,rate,*,mono=False):
    """Read aligned blocks with enough overlap for the polyphase filter on either side."""
    import math
    from Scripts.score_rebuild.storage import reading
    divisor = math.gcd(rate,clip.rate)
    up,down = rate//divisor,clip.rate//divisor
    stride = max(1,65536//down)*down
    halo = ((12*max(up,down)+up*down-1)//(up*down)+1)*down
    frames = clip.frames if mono else clip.span or clip.frames
    count = (frames*up+down-1)//down if mono else round(frames*up/down)
    result = np.empty(count if mono else (count,2),dtype='float64' if mono else 'float32')
    with reading(clip.path) as handle,sf.SoundFile(handle) as f:
        require((f.frames,f.samplerate,f.channels)==(clip.frames,clip.rate,clip.channels),'input_changed')
        for pos in range(0,frames,stride):
            start,end = max(0,pos-halo),min(frames,pos+stride+halo)
            f.seek(min(start,clip.frames))
            block = f.read(end-start,always_2d=True,dtype=result.dtype.name,fill_value=0.)
            require(np.isfinite(block).all(),'invalid_pcm')
            if mono:block = block.mean(axis=1)
            x = resample_poly(block,up,down,axis=0,window=('kaiser',5. if mono else 9.))
            dest = result[pos*up//down:(pos+stride)*up//down]
            offset = (pos-start)*up//down
            dest[:] = x[offset:offset+len(dest)]
    require(digest(clip.path)==clip.sha,'input_changed')
    return result


def wav_clock(source):
    from Scripts.score_rebuild import beat,meter
    audio = read_audio(source.mix,meter.RATE)
    fallback = read_audio(source.mix,beat.INPUT_RATE)
    if source.metre:
        return meter.track_given(audio,fallback,meter.given(source.metre.path.read_bytes()))[0]
    return meter.track(audio,fallback)


def run(build, song, out, start=None, visits=None, say=print, inventory_source=None):
    build, song, out = Path(build).resolve(), Path(song).resolve(), Path(out).resolve()
    require(not common.made_as_is(build),'original_notes_unknown')
    inventory_source = inventory_source or inventory.collect(song/'Mix.wav',song/'stems')
    score,sj,nb,parts = load_parts(build,song,inventory_source)
    mix = read_audio(inventory_source.mix,SR,mono=True)
    lines = {line_key(score,l):l for l in score.lines}
    start = start or {}
    require(len(parts)==len(lines)==len(score.lines) and set(parts)==set(lines), 'incomplete_part')
    require(set(start)<=set(parts),'unknown_part')
    memory(schedule.peak_bytes()+sum(sf.info(p['stem']).frames*12 for p in parts.values()))
    edits.verify_constraints(build,score)
    locked = edits.protected(build,score)
    ledger = read_json(build/'edits.json') if (build/'edits.json').exists() else {}
    source = key(dict(ledger=ledger, build=digest(build / 'Score/performance.json'), banks={r: renders.program(build, lines[r]) for r in parts}, mix=digest(song / 'Mix.wav'),
                      stems={r: digest(p['stem']) for r, p in parts.items()}, start=start, scorer=common.scorer_id(), code=[digest(Path(m.__file__)) for m in (sampler, renders, sys.modules[__name__])]))
    audio = {i:read_audio(part.clip,SR,mono=True) for i,part in enumerate(inventory_source.parts)}
    voices = [Voice(N.Part(build, lines[r], p['line'], sj, nb), audio[lines[r].part], mix, start.get(r, {}).get('rows', p['line']['rows']), float(start.get(r, {}).get('release', 0.))) for r, p in parts.items()]
    memory(schedule.peak_bytes())
    for v in voices:
        v.identifier = line_key(score,v.P.line)
        region = lines[v.identifier].region
        v.protected = locked.get(region,set())
        v.triggers = {d['pitch'] for d in ledger.get('ducking',[]) if d['source']==region}
        require(v.protected <= set(v.original) and not any(n[2] in v.triggers for n in set(v.original)^set(lines[v.identifier].rows)), 'protected_edit')
    journal = out / 'Visits' / source[:16]; why, n = search(voices, journal, source, visits, say); tried = {}
    for f in sorted(journal.glob('[0-9]*.json')):
        r = json.loads(f.read_text()); tried[r['role'], r['bar']] = tried.get((r['role'], r['bar']), 0) + r['tried']
    home = out / 'Revisions' / key([source,n,why,[v.rows for v in voices]])[:16]
    kept = {}
    for v in voices:      # the whole part once more, level matched anew, as the scorer does it; a part that did not get nearer keeps its notes
        name = parts[v.identifier]['name']
        require(Path(name).name==name,'invalid_part')
        new, old = v.judge(v.rows), v.judge(v.original)
        with tempfile.TemporaryDirectory() as work:
            f = Path(work)/(name+'.mid')
            N.write_mid(f,v.original,v.P.lj,sj)
            faults = editable(f,v.role)
            N.write_mid(f,v.rows,v.P.lj,sj)
            fresh = editable(f,v.role)-faults
            better = forecast_rank(new,len(v.rows)) < forecast_rank(old,len(v.original)) and not fresh
            if not better:N.write_mid(f,v.original,v.P.lj,sj)
            publish(home/'MIDI'/f.name,f.read_bytes())
        kept[v.identifier] = dict(changed=better and v.rows != v.original, notEditable=sorted(fresh)); v.first, v.bars, v.rows = old, new if better else old, v.rows if better else v.original
    D = common.aggregate({v.identifier: v.first for v in voices}, {v.identifier: v.bars for v in voices}, {v.identifier: v.held for v in voices}, {v.identifier: [q['quiet'] for q in v.first] for v in voices}, nb)
    left = reasons(voices,tried)
    publish(home/'MIDI/banks-from',str(build).encode())
    put_json(home/'MIDI/release.json',{v.identifier:v.release for v in voices if v.release})
    put_json(home/'MIDI/unfitted.json',[v.identifier for v in voices if v.rows==sorted(map(tuple,v.P.lj['rows']))])
    report = dict(status=verdict(D, left), edited=bool(ledger), publish=False, label='offline relative score; no publication', stopped=why, visits=n, D=D, parts=kept, bars=left, midi=str(home / 'MIDI'),
                  corrections={v.identifier: dict(removed=sorted(set(v.original) - set(v.rows)), added=sorted(set(v.rows) - set(v.original))) for v in voices}, scorer=common.scorer_id())
    put_json(home / 'report.json', report); save(out / 'latest.json', dict(revision=home.name, status=report['status'])); return report


def corrected(build, revision, out):
    """A build with the notes of a finished search (its Revisions folder) on the programs of the build they were corrected on: for one Logic run."""
    build = Path(build); report = read_json(Path(revision) / 'report.json'); score = unattended.read_score(build); lines = []
    for l in score.lines:
        c = report['corrections'].get(line_key(score,l), dict(removed=[], added=[])); gone, new = ({tuple(n) for n in c[k]} for k in ('removed', 'added')); have = set(l.rows)
        require(len(gone)==len(c['removed']) and len(new)==len(c['added']) and gone <= have and not new & have and len(have) == len(l.rows), 'revision_of_other_notes'); lines.append(replace(l, rows=tuple(sorted(have - gone | new))))
    new = replace(score, lines=tuple(lines))
    edits.verify_constraints(build,new)
    require(all(l.rows and fits(l.rows,score.clock.end) and all(arrange.legal(l.role,n[2]) and 1<=n[3]<=127 for n in l.rows)
                for l in lines),'invalid_correction')
    ledger = read_json(build/'edits.json') if (build/'edits.json').exists() else {}
    record = read_json(build / 'Score/performance.json')
    root = Path(out) / key([record['measurements']['performance'], ledger, [renders.program(build,l) for l in lines], report['corrections'], runner.revision()])[:16]
    if (root / 'corrected.json').exists():
        require(unattended.read_score(root)==new and (root/'Arrangement.mid').read_bytes()==midi.smf(new)
                and all(renders.program(build,l)==renders.program(root,l) for l in lines)
                and (read_json(root/'edits.json') if (root/'edits.json').exists() else {})==ledger,'revision_changed')
        return root
    require(not root.exists(), 'incomplete_revision')
    private_dir(root.parent)
    with tempfile.TemporaryDirectory(dir=root.parent) as work:
        candidate = Path(work)/'build'
        edits.copy(build, candidate)
        (candidate/'settings.json').unlink(missing_ok=True)
        put_json(candidate/'settings.json',runner.revision())
        publish(candidate/'Arrangement.mid',midi.smf(new))
        put_json(candidate/'Score/performance.json',dict(record,score=asdict(new),measurements=dict(record['measurements'],performance=key(asdict(new)),edited=True)))
        edits.refresh_study(candidate,new)
        if ledger:put_json(candidate/'edits.json',ledger)
        put_json(candidate/'corrected.json',dict(build=str(build),revision=str(revision)))
        candidate.rename(root)
    return root


def follow(build, song, new, before, after):
    """Does Logic say what the exact Sampler said? before, after: folders with Logic's bounces of the uncorrected build and of the corrected one. The same
    scorer on both; every bar was corrected against its own stem, so neither number is evidence from bars the search did not see."""
    score, sj, nb, parts = load_parts(Path(build),Path(song)); mix = common.audio(Path(song) / 'Mix.wav'); fixed = unattended.read_score(new); lines, now = ({line_key(s,l):l for l in s.lines} for s in (score, fixed))
    sets, held, out = {k: {} for k in ('offline0', 'offline1', 'logic0', 'logic1')}, {}, {}
    for r, p in parts.items():
        v = Voice(N.Part(Path(build), lines[r], p['line'], sj, nb), common.audio(p['stem']), mix, p['line']['rows'], 0.); held[r] = v.held; exact = []
        for i, (rows, folder, b, s) in enumerate(((lines[r].rows, before, build, score), (now[r].rows, after, new, fixed))):
            f = Path(folder) / (p['name'] + '.wav'); sets['offline%d' % i][r] = v.judge(sorted(rows)); sets['logic%d' % i][r] = v.judge(rows, common.audio(f)); x = sf.read(str(f), always_2d=True)[0]
            y, moved = renders.part(b, s, next(l for l in s.lines if line_key(s,l)==r)); m = min(len(x), len(y)); d = np.abs(x[:m] - y[:m]).max(axis=1); loud = np.flatnonzero(d > 1e-5)
            exact.append(dict(rms=round(10 * float(np.log10(max(np.mean((x[:m] - y[:m]) ** 2), 1e-24))), 1), peak=round(20 * float(np.log10(max(d.max(), 1e-12))), 1), first=int(loud[0]) if len(loud) else None, samples=len(loud), keysMoved=moved))
        total = {k: round(sum(q['mean'] for q in q_[r]), 2) for k, q_ in sets.items()}
        out[r] = dict(total=total, logicAgainstSampler=exact, largestBarDifference=[round(max(abs(a['mean'] - b['mean']) for a, b in zip(sets['offline%d' % i][r], sets['logic%d' % i][r])), 3) for i in (0, 1)])
    quiet = {r: [q['quiet'] for q in v] for r, v in sets['offline0'].items()}; D = {k: common.aggregate(sets[k + '0'], sets[k + '1'], held, quiet, nb) for k in ('offline', 'logic')}
    return dict(label='corrected against the same stems it is scored on: no held-out evidence', offline=D['offline'], logic=D['logic'], parts=out, failedBars={k: sum(failed(q) and not q['quiet'] for v in sets[k].values() for q in v) for k in sets}, scorer=common.scorer_id())


def identity(folder):
    score = unattended.read_score(folder)
    require((folder/'Arrangement.mid').read_bytes()==midi.smf(score), 'input_midi_changed')
    edits.verify_constraints(folder,score)
    return key([asdict(score),[renders.program(folder,l) for l in score.lines],
                {n:digest(folder/n) for n in ('edits.json','edit.json','request.json','settings.json','preview.json') if (folder/n).exists()}])


def version(build, root, change):
    """Prepare one immutable build before submitting it to the serial Logic worker."""
    source = identity(build)
    target = key([source,change])
    if root.exists():
        saved = read_json(root/'version.json')
        require(saved==dict(target=target,actual=identity(root)), 'stale_target')
        return root
    private_dir(root.parent)
    with tempfile.TemporaryDirectory(dir=root.parent) as work:
        tmp = Path(work)/'copy'
        edits.copy(build,tmp)
        for name in ('Score/performance.json','Arrangement.mid','edits.json'):
            if (build/name).exists():publish(tmp/name,(build/name).read_bytes())
        if change and change['parameter'] in ('note','clock'):
            score = unattended.read_score(tmp)
            if change['parameter']=='clock':
                from Scripts.score_rebuild.beat import Clock
                score = replace(score,clock=Clock.make(change['tempi'],score.clock.meter))
            else:
                old,new = tuple(change['before']),tuple(change['after'])
                line, = [l for l in score.lines if l.name==change['part']]
                require(old in line.rows,'stale_target')
                modified = replace(line,rows=tuple(sorted([n for n in line.rows if n!=old]+[new])))
                score = replace(score,lines=tuple(modified if l==line else l for l in score.lines))
            record = read_json(tmp/'Score/performance.json')
            for name in ('Arrangement.mid','Score/performance.json'):(tmp/name).unlink()
            put_json(tmp/'Score/performance.json',dict(record,score=asdict(score),measurements=dict(record['measurements'],performance=key(asdict(score)))))
            publish(tmp/'Arrangement.mid',midi.smf(score))
            edits.refresh_study(tmp,score)
        elif change:
            score = unattended.read_score(tmp)
            locked = read_json(tmp/'edits.json').get('programs',{}) if (tmp/'edits.json').exists() else {}
            named = [l for l in score.lines if change['part'] in (l.name,'mix')]
            require(named and not any(l.region in locked for l in named), 'protected_instrument')
            for line in named:
                bank, mapping = runner.program_files(tmp,line)
                zones,_ = instruments.load(bank,mapping)
                updated = adjust(zones,change)
                shutil.rmtree(bank)
                mapping.unlink()
                instruments.save(line.name,updated,bank,mapping)
        publish(tmp/'render-set',b'')
        require(identity(build)==source,'input_changed')
        put_json(tmp/'version.json',dict(target=target,actual=identity(tmp)))
        tmp.rename(root)
    return root


def check_run(folder, root, score):
    """Bind the receipt to the saved package, two exports and actual PCM, including silence."""
    host = read_json(root/'host.json')
    require(host['completed'] is True and host['reopenedWithBankDetached'] is True, 'incomplete_host')
    require(host['evidence']==unattended.outputs(root,score,'arrangement'), 'render_changed')
    package = root/(read_json(folder/'request.json')['project']+'.logicx')
    state = proof.package(package,score,proof.expected(folder,score))
    require(all(state[k]==host['final'][k]==host['initial'][k] for k in ('projectData','mediaDigest')), 'project_changed')
    require(host['mutes']==unattended.project_mutes(score,'arrangement') and not host['targets'],'stale_target')
    unattended.verify_levels(score,{},host['savedLevels'],host['reopenedLevels'])
    schedule.routing(score,host)
    saved, reopened = [midi.verify(score,(root/(n+'.mid')).read_bytes(),markers_required=True) for n in ('saved','reopened')]
    require(saved==reopened, 'reopened_midi_changed')
    require(inventory.audio(root/'Silence.wav').peak==0, 'unexpected_audio_path')
    audit = dict(failures=[])
    schedule.audit_mix(root,score.lines,audit)
    require('mix_headroom' not in audit['failures'],'mix_headroom')
    require(not audit['failures'],'invalid_mix')
    for line in score.lines:
        path = root/('Without '+line.name+'.wav')
        if not (folder/'render-set').exists():continue
        with sf.SoundFile(root/'Mix.wav') as mix, sf.SoundFile(root/(line.name+'.wav')) as part, sf.SoundFile(path) as without:
            require((without.frames,without.samplerate,without.channels)==(mix.frames,mix.samplerate,2),'incomplete_output')
            for x in mix.blocks(blocksize=65536):
                require(np.max(np.abs(x-part.read(len(x))-without.read(len(x)))) <= 3*max(renders.STEP,2e-7 if mix.subtype=='FLOAT' else 0), 'isolation_failed')
    return state


def matrix(root, score):
    return {name:str(root/(name+'.wav')) for name in group_names(score).values()} | {'mix':str(root/'Mix.wav')}


def diagnose(score, measured):
    lines = {group_names(score)[l.part]:l for l in score.lines}
    out = []
    for track in measured['comparisons']:
        name = track['id']
        for cell in (track,*track['bars']):
            if not cell['failed']:continue
            n = cell.get('number')
            section = next((label for t,label in reversed(score.markers) if n and t<=score.clock.bars[n-1]),None)
            out.append(dict(part=name,role=lines[name].role if name in lines else 'mix',bar=n,section=section,
                            metrics=cell['failed'],ratio=cell['worstRatio']))
    return sorted(out,key=lambda x:-x['ratio'])


def note_choices(score,line,bar,restart,locked):
    """Retest attacks against the measured winner, without creating or deleting a note."""
    for n in line.rows:
        a,b,k,v = n
        if score.clock.bar_at(a)!=bar-1 or n in locked:continue
        if restart==0:
            choices = [(a,b,k+d,v) for d in (12,-12,1,-1,2,-2)]
        elif restart==1:
            choices = [(a+d,b+d,k,v) for d in (12,-12,30,-30,60,-60)]
        else:
            choices = [(a,b+d,k,v) for d in (30,-30,120,-120)]
        for other in choices:
            if other not in line.rows and arrange.legal(line.role,other[2]) and fits(sorted([x for x in line.rows if x!=n]+[other]),score.clock.end):
                yield dict(part=line.name,parameter='note',bar=bar,before=list(n),after=list(other))


def same_samples(a,b,spans=()):
    with sf.SoundFile(a) as x,sf.SoundFile(b) as y:
        if (x.frames,x.channels,x.samplerate)!=(y.frames,y.channels,y.samplerate):return False
        offset = 0
        for block in x.blocks(blocksize=65536):
            changed = np.any(block!=y.read(len(block)),axis=1)
            for start,end in spans:
                if end>offset and start<offset+len(block):
                    changed[max(0,start-offset):end-offset] = False
            if changed.any():return False
            offset += len(block)
    return True


def preserved(build,before,after,score):
    ledger = build/'edits.json'
    if not ledger.exists():return True
    locked = edits.protected(build,score)
    all_spans = []
    for l in score.lines:
        sounds = edits.sounds(build,l,score)
        spans = [(a,b) for row,(a,b,*_) in zip(sorted(l.rows),sounds,strict=True) if row in locked[l.region]]
        all_spans.extend(spans)
        if not same_samples(before/(l.name+'.wav'),after/(l.name+'.wav'),spans):return False
    return same_samples(before/'Mix.wav',after/'Mix.wav',all_spans)


def coordinates(folder, measured, restart):
    """Independent alternatives from spectrum, localization/level and zone articulation."""
    score = unattended.read_score(folder)
    ledger = read_json(folder/'edits.json') if (folder/'edits.json').exists() else {}
    locked = ledger.get('programs',{})
    lines = {l.name:l for l in score.lines}
    seen = set()
    protected = edits.protected(folder,score)
    for spec in ledger.get('ducking',[]):
        source, = [l for l in score.lines if l.region==spec['source']]
        protected[source.region].update(n for n in source.rows if n[2]==spec['pitch'])
    names = group_names(score)
    for error in diagnose(score,measured):
        for name,line in lines.items():
            if error['part'] not in ('mix',names[line.part]):continue
            bar = error['bar']
            if bar and set(error['metrics']) & {'onset_f1','timing_ms','pitch_cents','missing_partial'}:
                for change in note_choices(score,line,bar,restart,protected.get(line.region,set())):
                    if any(spec['source']==line.region and spec['pitch']==change['after'][2]
                           for spec in ledger.get('ducking',[])):continue
                    mark = key(change)
                    if mark not in seen:
                        seen.add(mark)
                        yield change
            if bar and set(error['metrics']) & {'short_db','long_db','level_lu'}:
                for row in line.rows:
                    if score.clock.bar_at(row[0])!=bar-1 or row in protected.get(line.region,()):continue
                    for delta in (-1,1):
                        velocity = row[3]+delta*(4,12,24)[restart]
                        if not 1<=velocity<=127:continue
                        change = dict(part=name,parameter='note',bar=bar,before=list(row),after=[*row[:3],velocity])
                        mark = key(change)
                        if mark not in seen:
                            seen.add(mark)
                            yield change
            if error['part']=='mix':name = 'mix'
            if any(l.region in locked for l in score.lines if name in ('mix',l.name)):continue
            zone = None
            if restart==2 and bar and name in lines:
                line = lines[name]
                here = [n for n in line.rows if score.clock.bar_at(n[0])==bar-1]
                if not here:continue
                from Scripts.score_rebuild.dynamics import layout
                table = layout(instruments.load(*runner.program_files(folder,line))[0])
                zone = int(table[0,here[0][2],here[0][3]])
            if restart==0:params = [('shelf',3),('decay',2)]
            elif restart==1:params = [('gain',1),('balance',1)]
            else:params = [('dynamics',3),('shelf',1.5),('gain',.5)]
            for param,step in params:
                for direction in (1,-1):
                    change = dict(part=name,parameter=param,zone=zone,step=step*direction,bar=bar)
                    mark = key(change)
                    if mark not in seen:
                        seen.add(mark)
                        yield change


def edit_response(folder, monitor):
    score = unattended.read_score(folder)
    study, plan = probe.study(score,read_json(folder/'edit.json'))
    require((folder/'Edit Study.mid').read_bytes()==midi.smf(study),'input_midi_changed')
    root = attempt(folder,'edits',identity(folder),monitor)
    receipt = read_json(root/'host.json')
    require(receipt['evidence']==unattended.outputs(root,study,'edits'),'render_changed')
    midi.verify(study,(root/'reopened.mid').read_bytes())
    package = proof.package(root/'Instrument Editing Study.logicx',study,proof.expected(folder,score))
    require(package['projectData']==receipt['final']['projectData'],'project_changed')
    audio = inventory.audio(root/'Mix.wav')
    results = probe.measure(read_audio(audio,audio.rate),audio.rate,plan)
    require(not common.edit_gate(results,[l.name for l in score.lines]),'edit_failed')
    return results


def by_section(score, report):
    lines = {group_names(score)[l.part]:l.role for l in score.lines}
    groups = {}
    for track in report['comparisons']:
        name = track['id']
        for bar in track['bars']:
            tick = score.clock.bars[bar['number']-1]
            section = next((label for t,label in reversed(score.markers) if t<=tick),None)
            group = groups.setdefault((name,section),dict(role=lines.get(name,'mix'),section=section,
                                      renderHash=track['renderHash'],failures=track['failed'],bars=[]))
            group['bars'].append(bar)
    return list(groups.values())


def resident():
    """Sample the whole child tree plus resident Logic, including between UI sessions."""
    rows = subprocess.check_output(['ps','-axo','pid=,ppid=,rss=,comm='],text=True)
    processes = {}
    ids = {os.getpid()}
    for row in rows.splitlines():
        pid,parent,rss,command = row.split(None,3)
        processes[int(pid)] = int(parent),int(rss)*1024
        if Path(command).name=='Logic Pro':ids.add(int(pid))
    require(os.getpid() in processes,'memory_unknown')
    while True:
        more = {p for p,(parent,_) in processes.items() if parent in ids}-ids
        if not more:break
        ids.update(more)
    return sum(processes[p][1] for p in ids)


@contextmanager
def budget():
    import threading
    stop = threading.Event()
    peak = resident()
    errors = []
    def sample():
        nonlocal peak
        while not stop.wait(.25):
            try:peak = max(peak,resident())
            except Exception as exc:
                errors.append(exc)
                return
    def check():
        nonlocal peak
        peak = max(peak,resident())
        require(not errors,'memory_unknown')
        return memory(peak)
    check()
    thread = threading.Thread(target=sample,daemon=True)
    thread.start()
    try:yield check
    finally:
        stop.set()
        thread.join()
        check()


@contextmanager
def disconnected(files):
    """Hold reversible access changes by file descriptor, never by a reopened path."""
    from contextlib import ExitStack
    import stat
    with ExitStack() as stack:
        for path in set(files):
            fd = os.open(path,os.O_RDONLY|os.O_NOFOLLOW)
            stack.callback(os.close,fd)
            st = os.fstat(fd)
            require(st.st_uid==os.getuid() and st.st_nlink==1 and stat.S_ISREG(st.st_mode)
                    and os.path.samestat(st,path.lstat()),'unsafe_reference')
            stack.callback(os.fchmod,fd,stat.S_IMODE(st.st_mode))
            os.fchmod(fd,0)
        require(all(not os.access(p,os.R_OK) for p in files),'source_accessible')
        yield
        require(all(not os.access(p,os.R_OK) for p in files),'source_accessible')


def tempo_plan(events,clock):
    from project_edits import FIRST
    require(events and events[0]['tick']<=FIRST and all(a['tick']<b['tick'] for a,b in zip(events,events[1:])),
            'unresolved_tempo')
    wanted = [dict(tick=events[0]['tick'],bpm=60e6/clock.tempi[0])]
    for i,tempo in enumerate(clock.tempi[1:],1):
        if tempo!=clock.tempi[i-1]:
            wanted.append(dict(tick=FIRST+clock.bars[i],bpm=60e6/tempo))
    changes = [dict(field='tempo_delete',point=i) for i in range(len(events),1,-1)]
    changes.append(dict(field='tempo_point',point=1,value=wanted[0]['bpm']))
    changes.extend(dict(field='tempo_add',tick=e['tick'],value=e['bpm']) for e in wanted[1:])
    return changes,wanted


def apply_copy(server,source,path,old,new):
    """Only unambiguous, one-to-one replacements are writable by the base offline editor."""
    import project_edits as editor
    edits_out = []
    read = server('offline_read',path=str(source))
    require(read.get('success'),'project_not_readable')
    state = read['project']
    editor.complete(state)
    if old.clock!=new.clock:
        require(old.clock.meters==new.clock.meters,'unresolved_meter_change')
        edits_out,wanted = tempo_plan(state['tempo_map'],new.clock)
    for a,b in zip(old.lines,new.lines,strict=True):
        require(replace(a,rows=b.rows)==b,'unmodelled_change')
        rows,index = editor.notes(state,a.region)
        require(sorted(r[:4] for r in rows)==sorted((editor.FIRST+t,end-t,k,v) for t,end,k,v in a.rows),'stale_target')
        removed,added = sorted(set(a.rows)-set(b.rows)),sorted(set(b.rows)-set(a.rows))
        require(len(removed)==len(added),'unpaired_notes')
        for before,after in zip(removed,added):
            op, = edits.for_project([dict(region=a.region,before=before,after=after)])
            op['region'] = '#%d'%index
            channel, = [r[4] for r in rows if r[:4]==(editor.FIRST+before[0],before[1]-before[0],*before[2:])]
            op['midi_channel'] = channel
            edits_out.append(op)
    if not edits_out:
        shutil.copytree(source,path)
        return
    answer = server('offline_edit',source=str(source),destination=str(path),edits=edits_out,confirmed=True)
    require(answer.get('success'),'copy_edit_failed')
    actual = server('offline_read',path=str(path))
    require(actual.get('success'),'project_not_readable')
    observed = actual['project']
    editor.complete(observed)
    regions = {l.region for l in new.lines}
    for line in new.lines:
        rows,_ = editor.notes(observed,line.region)
        require(sorted(r[:4] for r in rows)==sorted((editor.FIRST+t,end-t,k,v) for t,end,k,v in line.rows),'edit_not_in_the_project')
    x,y = editor.others(state,regions),editor.others(observed,regions)
    if old.clock!=new.clock:
        require(len(wanted)==len(y['tempo_map']) and all(a['tick']==b['tick'] and abs(a['bpm']-b['bpm'])<.001
                for a,b in zip(wanted,y['tempo_map'])),'clock_changed')
        x.pop('tempo_map')
        y.pop('tempo_map')
    require(x==y and editor.effects(source)==editor.effects(path),'changed_outside_the_edit')


def copied_work(project,original,files):
    from Scripts.score_project import package
    from Scripts.score_rebuild import exchange,locales
    import project_edits
    def work(s,folder,kind,score,path,hashes):
        root = path.parent
        with package.revision(project,root,package.fingerprint(project)) as clone:
            require(os.environ.get('LPM_SERVER'),'server_required')
            server = project_edits.Server(os.environ['LPM_SERVER'])
            try:apply_copy(server,clone,path,original,score)
            finally:server.close()
        shutil.rmtree(clone.parent)
        for line in score.lines:
            bank,_ = runner.program_files(folder,line)
            for sample in bank.glob('*.wav'):
                target = path/'Media/Samples'/line.name/sample.name
                if digest(target)!=digest(sample):
                    target.unlink()
                    shutil.copyfile(sample,target)
        initial = proof.package(path,score,hashes)
        private_dir(folder/'Draft')
        s.root,s.package,s.created,s.score = root,path,False,score
        s.titles = {l.region:l.name for l in score.lines}
        s.meta = dict(lanes=s.titles,clock=dict(tempi=score.clock.tempi,bars=len(score.clock.tempi),endtick=score.clock.end,end=score.clock.starts[-1]))
        base = unattended.project_mutes(score,kind)
        levels = []
        try:
            with disconnected(files), unattended.detached(folder):
                for label in ('saved','reopened'):
                    s.settings()
                    s.reopen(path)
                    require(s.doc(s.project())==path and s.mute_state()==base,'unexpected_project')
                    layout = locales.verify_headers(s)
                    membership = locales.verify_members(s)
                    levels.append({})
                    for lane,title in s.titles.items():
                        exchange.browser(s,False)
                        s.focus(lane)
                        exchange.verify_strip(s,lane,title,levels[-1])
                    export = unattended.complete_export(s,label,base)
                    if label=='reopened':
                        s.bounce('Mix')
                        passes = {l.name:set(s.titles)-{l.region} for l in score.lines}
                        passes.update({n:set(s.titles)-set(v) for n,v in unattended.stem_passes(score).items()})
                        passes.update(unattended.minus_one(root,score),Silence=set(s.titles))
                        for name,muted in passes.items():
                            s.set_mutes({r:r in muted for r in s.titles})
                            s.bounce(name)
                        s.set_mutes(base)
                        s.restore_output()
                    s.close()
                    if s.policy is not None:s.revert_policy()
            final = proof.package(path,score,hashes)
            put_json(root/'host.json',dict(completed=True,targets={},mutes=base,initial=initial,final=final,
                savedLevels=levels[0],reopenedLevels=levels[1],headers=layout,groups=membership,export=export,
                evidence=unattended.outputs(root,score,kind),reopenedWithBankDetached=True,referenceDetached=True))
        finally:
            if not getattr(s,'lost_front',False) and s.own and s.path==path and s.in_project() and s.doc(s.own)==path:
                s.restore_output()
                s.close()
            if not s.own and not s.windows() and s.policy is not None:s.revert_policy()
    return work


def qualification_checks(folder,root,score,source,checks):
    from Scripts.score_rebuild import qualification
    _, failures = qualification.vocabulary(score)
    if (folder/'audit.json').exists():failures.extend(read_json(folder/'audit.json')['failures'])
    hashes = set()
    audit = dict(edits=checks,failures=[],frontEndFailures=failures,levelFailures=[],levels={})
    schedule.audit_mix(root,score.lines,audit)
    for line in score.lines:
        path = root/(line.name+'.wav')
        fingerprint = digest(path)
        require(fingerprint not in hashes,'duplicate_track_render')
        hashes.add(fingerprint)
        with sf.SoundFile(path) as audio:
            require(audio.channels==2,'invalid_track_render')
            for on,off,*_ in line.rows:
                start,end = [int(np.ceil(score.clock.seconds(t)*audio.samplerate-1e-7)) for t in (on,off)]
                require(start<end<=audio.frames,'short_track_render')
                audio.seek(start)
                if not any(np.max(np.abs(x))>qualification.FLOOR for x in audio.blocks(blocksize=65536,frames=end-start)):
                    failures.append('silent_note')
    for i,name in group_names(score).items():
        rms = inventory.audio(root/(name+'.wav')).rms
        level = float(20*np.log10(max(1e-12,rms)/max(1e-12,source.parts[i].clip.rms)))
        audit['levels'][name]=level
        if not np.isfinite(level) or abs(level)>.5:audit['levelFailures'].append(name)
    audit['editFailures'] = common.edit_gate(checks,[l.name for l in score.lines])
    audit['passes'] = not any(audit[k] for k in ('failures','frontEndFailures','levelFailures','editFailures'))
    return audit


def direct_build(build,song,out,project,check_memory):
    """Verify direct playback first. Materialize deferred controller events at sync only."""
    from Scripts.score_project import package
    import project_edits, live_project_edits
    edited = project_edits.sync(project)
    ledger = read_json(edited/'edits.json')
    original = unattended.read_score(build)
    require(key(asdict(original))==ledger['original'],'wrong_revision')
    score = unattended.read_score(edited)
    controls = {l.region:l.cc for l in original.lines}
    direct = replace(score,lines=tuple(replace(l,cc=controls[l.region]) for l in score.lines))
    source = inventory.collect(song/'Mix.wav',song/'stems')
    files = [source.mix.path,*(part.clip.path for part in source.parts),
             *(f.path for f in source.excluded if f.path.suffix.lower()=='.wav')]
    stamp = package.fingerprint(project)
    target = key([stamp,identity(build),identity(edited),source.digest])
    root = private_dir(out/'Direct'/target)
    with schedule.lease(root):
        inspection = version(build,root/'Inspection',None)
        private_dir(inspection/'Draft')
        def inspect(s,folder,kind,expected,path,hashes):
            with package.revision(project,path.parent,stamp) as copy:
                live_project_edits.playback(copy,direct)(s,folder,kind,expected,path,hashes)
            put_json(path.parent/'host.json',dict(completed=True,reopenedWithBankDetached=True,
                       midi=digest(path.parent/'reopened.mid'),project=stamp))
        with disconnected(files):
            observed = attempt(inspection,'arrangement',target,work=inspect)
        metadata = read_json(observed/'host.json')
        export = observed/'reopened.mid'
        require(metadata['project']==stamp and metadata['midi']==digest(export) and
                inventory.audio(observed/'Silence.wav').peak==0,'direct_readback_changed')
        require(project_edits.sync(project,export)==edited,'project_changed')
        check_memory()
        folder = version(edited,root/'Synced',None)
        private_dir(folder/'Draft')
        if direct==score and not ledger.get('programs'):
            run = attempt(folder,'arrangement',target,work=copied_work(project,score,files))
        else:
            # offline_edit cannot write CC11 or collect a renamed donor bank.
            with disconnected(files):
                run = attempt(folder,'arrangement',target)
        check_run(folder,run,score)
        for line in score.lines:
            if line.cc==controls[line.region]:
                require(same_samples(observed/(line.name+'.wav'),run/(line.name+'.wav')),'sync_changed_audio')
        if direct==score:require(same_samples(observed/'Mix.wav',run/'Mix.wav'),'sync_changed_audio')
        require(package.fingerprint(project)==stamp and identity(edited)==identity(folder),'project_changed')
        inventory.verify(source)
        return folder,run/(read_json(folder/'request.json')['project']+'.logicx')


def cycle(build,song,out,project,*,evaluate_only=False):
    with budget() as check:
        build,song,out,project = (Path(p).resolve() for p in (build,song,out,project))
        if project.with_suffix('.edits.json').exists():
            require(not evaluate_only and out!=build and build not in out.parents and out!=song
                    and song/'stems' not in out.parents,'invalid_sync_target')
            build,project = direct_build(build,song,out,project,check)
        return _cycle(build,song,out,project,evaluate_only,check)


def _cycle(build,song,out,project,evaluate_only,check_memory):
    """Run under the score-rebuild coordinator. The input is a verified populated host build."""
    build,song,out,project = (Path(p).resolve() for p in (build,song,out,project))
    require(not os.environ.get('NOTEFIT_BANKS') and not os.environ.get('NOTEFIT_PLAN'),'external_override')
    score = unattended.read_score(build)
    require(project==project.parent/(read_json(build/'request.json')['project']+'.logicx'),'stale_target')

    source = inventory.collect(song/'Mix.wav',song/'stems')
    clock = wav_clock(source)
    require(clock.meters==score.clock.meters,'unresolved_meter_change')
    aligned = replace(score,clock=clock)
    _, boundaries, stems = strict_parts(aligned,source)
    require(out!=build and build not in out.parents and out!=song and song/'stems' not in out.parents,'output_overlaps_source')
    original = check_run(build,project.parent,score)
    frozen = dict(heldOut=evaluate_only,source=source.digest,build=identity(build),project=original['digest'],clock=key(asdict(clock)),
                  scorer=digest(scorer_path()),version=runner.revision(),search=digest(Path(__file__).resolve()),
                  excluded=[f.sha for f in source.excluded])
    private_dir(out)
    with schedule.lease(out):
        job = private_dir(out/'Jobs'/key(frozen))
        put_json(job/'inputs.json',frozen)
        inventory.freeze_accompaniment(source,job)
        reference = dict(sourceDigest=source.digest,boundaries=boundaries,stems=stems,
                         mix=dict(id='mix',path=str(job/'Accompaniment.wav'),tonal=False))
        files = [source.mix.path,job/'Accompaniment.wav',*(part.clip.path for part in source.parts),
                 *(f.path for f in source.excluded if f.path.suffix.lower()=='.wav')]
        for directory in ('Instruments','Draft'):
            files.extend(p for p in (build/directory).rglob('*') if p.suffix.lower() in ('.wav','.exs'))
        history = []
        peak = memory(schedule.peak_bytes())

        @contextmanager
        def monitor(pid,kind):
            def check():
                nonlocal peak
                rss = subprocess.check_output(['ps','-o','rss=','-p',str(pid)],text=True)
                require(rss.strip().isdigit(),'memory_unknown')
                peak = memory(max(peak,schedule.peak_bytes()+int(rss)*1024))
            check_memory()
            check()
            yield SimpleNamespace(check=lambda:(check_memory(),check()))
            check()

        def unchanged():
            inventory.verify(source)
            require(identity(build)==frozen['build'] and digest(scorer_path())==frozen['scorer']
                    and check_run(build,project.parent,score)==original, 'input_changed')

        def measure(parent, change, cost, restart):
            nonlocal peak
            folder = version(parent,job/'Versions'/key([identity(parent),change,restart]),change)
            target = identity(folder)
            current = unattended.read_score(folder)
            require(current.clock==(score.clock if evaluate_only or restart=='reconstruction' else clock) and current.markers==score.markers,'clock_changed')
            unchanged()
            root = attempt(folder,'arrangement',target,monitor,copied_work(project,score,files))
            require(read_json(root/'host.json').get('referenceDetached') is True,'source_accessible')
            require(preserved(build,project.parent,root,score),'preservation_failed')
            state = check_run(folder,root,current)
            require(target==identity(folder),'stale_target')
            matrices = [matrix(project.parent,score),matrix(root,current)]
            first, result = strict_scores(dict(reference,runs=matrices))
            for measured, paths in zip((first,result),matrices):
                validate_matrix(measured,paths,len(boundaries)-1)
            put_json(job/'baseline.json',first)
            peak = memory(max(peak,check_memory(),schedule.peak_bytes()))
            unchanged()
            item = dict(folder=str(folder),run=root.name,project=state['digest'],target=target,change=change,
                        restart=restart,rank=list(rank(result,cost)),failures=diagnose(current,result))
            put_json(folder/'measured.json',dict(item,score=result))
            history.append(item)
            return folder,root,result,item

        best = measure(build,None,0,'reconstruction')
        require(all(same_samples(path,matrix(project.parent,score)[name])
                    for name,path in matrix(best[1],score).items()),'reconstruction_changed')
        if clock!=score.clock and not evaluate_only:
            best = measure(build,dict(parameter='clock',tempi=list(clock.tempi)),0,'alignment')
        def retain():
            save(job/'best.json',dict(best=best[3],history=history,peakBytes=peak,publish=False))
        retain()
        def consider(parent,change,cost,phase):
            nonlocal best
            trial = None
            try:trial = measure(parent,change,cost,phase)
            except Refuse as exc:
                if str(exc) not in ('sample_clips','bad_zone_audio','mix_headroom','preservation_failed'):raise
                history.append(dict(change=change,rejected=str(exc),rank=None,restart=phase))
            else:
                if trial[3]['rank']<best[3]['rank']:best = trial
            retain()
            return trial
        info = read_json(best[0]/'Score/performance.json')['measurements']
        if (not evaluate_only and not best[2]['pass'] and info.get('instruments')
                and not common.made_as_is(best[0])):
            preview = run(best[0],song,job/'Preview',say=lambda *_:None,inventory_source=source)
            fixed = corrected(best[0],Path(preview['midi']).parent,job/'Notes')
            corrections = preview['corrections'].values()
            if fixed!=best[0] and identity(fixed)!=identity(best[0]) and all(len(c['added'])==len(c['removed']) for c in corrections):
                consider(fixed,None,sum(len(c['added'])+len(c['removed']) for c in corrections),'notes')
        restart = 0
        while not evaluate_only and not best[2]['pass'] and restart<3:
            parent = best
            alternatives = {}
            for change in coordinates(parent[0],parent[2],restart):
                alternatives.setdefault((change['part'],change.get('bar')),[]).append(change)
            pending = []
            for region,options in alternatives.items():
                checkpoint = job/'Regions'/(key([parent[3]['target'],region,restart])+'.json')
                rows,rendered,winner = [],0,parent
                if checkpoint.exists():
                    saved = read_json(checkpoint)
                    cursor = saved['cursor']
                    require(0<=cursor<=len(options) and saved['options']==key(options)
                            and saved['remaining']==options[cursor:] and len(saved['history'])==cursor,'stale_checkpoint')
                    for option,item in zip(options[:cursor],saved['history'],strict=True):
                        require(item['change']==option and item['restart']==restart,'stale_checkpoint')
                        if item.get('rank') is not None:
                            prior = Path(item['folder'])
                            require(prior.parent==job/'Versions' and identity(prior)==item['target'],'stale_checkpoint')
                            receipt = read_json(prior/'measured.json')
                            require(all(receipt[k]==v for k,v in item.items()),'stale_checkpoint')
                            bounce = prior/'Host/arrangement'/item['run']
                            current = unattended.read_score(prior)
                            require(check_run(prior,bounce,current)['digest']==item['project'],'stale_checkpoint')
                            validate_matrix(receipt['score'],matrix(bounce,current),len(boundaries)-1)
                            require(list(rank(receipt['score'],parent[3]['rank'][-1]+1))==item['rank'],'stale_checkpoint')
                            if item['rank']<winner[3]['rank']:winner = prior,bounce,receipt['score'],item
                        rendered += item.get('rejected') not in ('sample_clips','bad_zone_audio')
                        history.append(item)
                        rows.append(item)
                    require(winner[3]==saved['best'] and saved['failures']==winner[3]['failures']
                            and rendered==saved['rendered'],'stale_checkpoint')
                    if winner[3]['rank']<best[3]['rank']:best = winner
                if len(rows)<len(options):pending.append((checkpoint,options,rows,rendered,winner))
            while pending and not best[2]['pass']:
                checkpoint,options,rows,rendered,winner = pending.pop(0)
                limit = rendered+BATCH
                while len(rows)<len(options) and rendered<limit:
                    trial = consider(parent[0],options[len(rows)],parent[3]['rank'][-1]+1,restart)
                    rows.append(history[-1])
                    rendered += rows[-1].get('rejected') not in ('sample_clips','bad_zone_audio')
                    if trial and trial[3]['rank']<winner[3]['rank']:winner = trial
                    if best[2]['pass']:break
                save(checkpoint,dict(cursor=len(rows),rendered=rendered,options=key(options),remaining=options[len(rows):],
                                     best=winner[3],history=rows,failures=winner[3]['failures']))
                if len(rows)<len(options):pending.append((checkpoint,options,rows,rendered,winner))
            retain()
            restart = restart+1 if best is parent else 0
        folder,root,result,item = best
        edited = (folder/'edits.json').exists()
        summary = dict(heldOut=evaluate_only,sections=by_section(score,result),status='fidelity_unmet',publish=False,edited=edited,best=item,peakBytes=peak,
                       initial=history[0]['rank'],history=history,referenceHash=result['referenceHash'],
                       referenceClass=result['referenceClass'],restarts=restart)
        save(job/'result.json',summary)
        if result['pass'] and not edited:
            with disconnected(files):checks = edit_response(folder,monitor)
            second = measure(folder,None,item['rank'][-1],'confirmation')
            require(second[2]['pass'],'fidelity_unmet')
            if evaluate_only:
                require(all(same_samples(path,matrix(second[1],score)[n]) for n,path in matrix(root,score).items()),'runs_differ')
                summary.update(status='evaluated',peakBytes=peak)
                save(job/'result.json',summary)
                return summary
            reports = []
            for home,bounce,_,row in (best,second):
                require(check_run(home,bounce,unattended.read_score(home))['digest']==row['project'],'project_changed')
                ac = qualification_checks(build,bounce,unattended.read_score(home),source,checks)
                require(ac['passes'],'fidelity_unmet')
                audit = dict(run=bounce.name,AC=ac,evidence=common.evidence(home,source,bounce,{}))
                put_json(bounce/'score.json',audit)
                put_json(home/'report.json',dict(folder=str(home),song=str(song),plan={},result=audit))
                reports.append(home/'report.json')
            unchanged()
            accept(folder,song,out,reports,check_memory=check_memory)
            summary.update(status='accepted',publish=True,peakBytes=peak)
        elif result['pass']:summary['status']='edited'
        save(job/'result.json',summary)
        return summary


def scorer_path():
    """Use SCORE_SONG for an external build, or install a prebuilt scorer at .build/ScoreSong."""
    build = Path(__file__).resolve().parents[2] / '.build'
    if 'SCORE_SONG' in os.environ:
        binary = Path(os.environ['SCORE_SONG'])
        require(binary.is_absolute(), 'SCORE_SONG must be an absolute path')
    else:
        candidates = (build/'release/ScoreSong', build/'debug/ScoreSong', build/'ScoreSong')
        binary = next((p for p in candidates if os.path.lexists(p)), None)
    require(binary is not None and binary.is_file() and os.access(binary, os.X_OK),
            'ScoreSong unavailable. Set SCORE_SONG to the absolute path of the built scorer')
    return binary.resolve(strict=True)


def validate_matrix(report,paths,count):
    tracks = report['comparisons']
    require(report['scorerVersion']=='instrumental-v1+issue1750' and len(tracks)==len(paths)
            and {c['id']:c['renderHash'] for c in tracks}=={name:digest(Path(p)) for name,p in paths.items()}
            and all([b['number'] for b in c['bars']]==list(range(1,count+1)) for c in tracks),'incomplete_output')
    require(report['pass'] is (not any(c['failed'] or any(b['failed'] for b in c['bars']) for c in tracks)),'invalid_measurement')


def strict_scores(job):
    """ScoreSong reads both matrices in one process against one frozen #1750 reference."""
    root = Path(__file__).resolve().parents[2]
    binary = scorer_path()
    result = subprocess.run([binary], cwd=root, input=json.dumps(job),
                            text=True, stdout=subprocess.PIPE, check=True)
    reports = json.loads(result.stdout)
    if isinstance(reports, dict): raise Refuse(reports['error'])
    require(len(reports) == 2 and reports[0]['referenceHash'] == reports[1]['referenceHash'], 'incomplete_output')
    return reports


def strict_parts(score, source):
    """The inventory determines membership, even for a quiet or untranscribed part."""
    names = group_names(score)
    require(set(names)==set(range(len(source.parts))) and len({l.region for l in score.lines})==len(score.lines),'incomplete_part')
    frames = (source.mix.frames * 48000 + source.mix.rate - 1) // source.mix.rate
    boundaries = [round(t * 48000) for t in score.clock.starts[:-1]] + [frames]
    require(boundaries[-2] < frames, 'incomplete_part')
    stems = []
    for i, part in enumerate(source.parts):
        members = [l for l in score.lines if l.part==i]
        clip = part.clip
        require(clip.channels == 2 and (clip.frames * 48000 + clip.rate - 1) // clip.rate == frames, 'incomplete_part')
        require(all(l.role==part.role and l.rows and not l.muted for l in members),'incomplete_part')
        require(all(Path(l.name).name==l.name and l.name not in ('Mix','Mix Master','Silence') for l in members),'invalid_part')
        stems.append(dict(id=names[i], path=str(part.clip.path), tonal=part.role not in UNPITCHED | {'effects'}))
    require(len({s['id'].casefold() for s in stems} | {'mix'}) == len(stems) + 1, 'invalid_part')
    return frames, boundaries, stems


def accept(build, song, out, runs, *, check_memory=None):
    """Only two distinct, repeatable, complete Logic matrices may replace current.json."""
    build, song, out = (Path(p).resolve() for p in (build, song, out))
    reports = [read_json(Path(r).resolve()) for r in runs]
    require(len(reports) == 2, 'two_runs_needed')
    require(all(r.get('result', {}).get('AC', {}).get('passes') is True and 'plan' in r for r in reports),
            'fidelity_unmet')
    score = unattended.read_score(build)
    require(not (build/'edits.json').exists(), 'intentional_edit')
    source = inventory.collect(song / 'Mix.wav', song / 'stems')
    frames, boundaries, stems = strict_parts(score, source)
    plan = reports[0]['plan']
    names = {s['id']: s['id'] + '.wav' for s in stems}
    names['mix'] = 'Mix Master.wav' if plan.get('_master') else 'Mix.wav'
    folders, matrices, sounds = [], [], []
    seen = set()
    for report in reports:
        result = report['result']
        folder, run = Path(report['folder']).resolve(), result['run']
        require(not (folder/'edits.json').exists(), 'intentional_edit')
        require(Path(report['song']).resolve() == song and report['plan'] == plan and
                Path(run).name == run and run not in ('', '..'), 'wrong_revision')
        bounce = folder / 'Host/arrangement' / run
        require(bounce == bounce.resolve() and bounce not in folders, 'two_runs_needed')
        folders.append(bounce)
        matrix = {k: str(bounce / name) for k, name in names.items()}
        require(all(Path(p).is_file() for p in matrix.values()) and (bounce / 'Mix.wav').is_file(), 'incomplete_output')
        for path in matrix.values():
            info = sf.info(path)
            require(info.channels == 2 and (info.frames * 48000 + info.samplerate - 1) // info.samplerate == frames,
                    'incomplete_output')
            stat = Path(path).stat()
            identity = (stat.st_dev, stat.st_ino)
            require(identity not in seen, 'duplicate_render')
            seen.add(identity)
        require(result == read_json(bounce / 'score.json') and
                result.get('evidence') == common.evidence(folder, source, bounce, plan), 'input_changed')
        evidence = result['evidence']
        require(evidence['performance'] == key(asdict(score)), 'wrong_revision')
        matrices.append(matrix)
        sounds.append(set(evidence['files']))
    require(sounds[0]==sounds[1] and all(same_samples(folders[0]/n,folders[1]/n) for n in sounds[0]),'runs_differ')
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        inventory.freeze_accompaniment(source, root)
        mix = dict(id='mix', path=str(root / 'Accompaniment.wav'), tonal=False)
        scores = strict_scores(dict(sourceDigest=source.digest, boundaries=boundaries, mix=mix, stems=stems, runs=matrices))
    save(out / 'scores.json', scores)
    for report, measured, paths in zip(reports, scores, matrices, strict=True):
        validate_matrix(measured,paths,len(boundaries)-1)
        files = report['result']['evidence']['files']
        require({c['id']:c['renderHash'] for c in measured['comparisons']}=={k:files[v] for k,v in names.items()},'incomplete_output')
        require(measured['pass'] is True, 'fidelity_unmet')
    inventory.verify(source)
    for report, bounce in zip(reports, folders):
        require(report['result']['evidence'] == common.evidence(Path(report['folder']).resolve(), source, bounce, plan), 'input_changed')
    if check_memory:check_memory()
    save(out / 'current.json', dict(accepted=str(folders[1]), folder=reports[1]['folder'], runs=list(map(str, folders)), scores=scores))
    return str(folders[1])


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__); p.add_argument('build'); p.add_argument('song'); p.add_argument('out'); p.add_argument('--project',type=Path); p.add_argument('--evaluate-only',action='store_true'); p.add_argument('--rows'); p.add_argument('--visits', type=int); a = p.parse_args()
    require(not a.evaluate_only or a.project,'project_required')
    if a.project:
        require(a.rows is None and a.visits is None,'unsupported_override')
        result = cycle(a.build,a.song,a.out,a.project,evaluate_only=a.evaluate_only)
        print(json.dumps({k:result[k] for k in ('status','publish','peakBytes','referenceHash')}))
        raise SystemExit(0 if result['publish'] or result['status']=='evaluated' else 1)
    r = run(a.build, a.song, a.out, json.loads(Path(a.rows).read_text()) if a.rows else None, a.visits, lambda s: print(s, flush=True))
    print(json.dumps({k: r[k] for k in ('status', 'stopped', 'visits', 'midi')} | dict(openBars=len(r['bars']), blocking=sum(b['blocks'] for b in r['bars']), gain=r['D']['gain'])))
