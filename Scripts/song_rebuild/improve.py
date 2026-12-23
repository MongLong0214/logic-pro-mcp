"""Correct the notes of a build where the scorer finds them wrong, bar by bar, until every bar is within the limits or nothing helps any more.
The exact Sampler plays each candidate, the scorer of #1749 (dv11) judges it; what comes out is MIDI for one Logic run (run.py), and only two strict
Logic comparisons can accept a version. Every visit to a bar is one file that is never changed: a second start replays them and goes on where it stopped.
argv: build song_dir out [--rows notefit-rows.json] [--visits N]"""
import argparse, json, os, shutil, subprocess, sys, tempfile
from dataclasses import asdict, replace
from pathlib import Path
import numpy as np, soundfile as sf
from scipy.signal import resample_poly
import common, dv11, edits, renders
from stock_distance import lufs
from stock_trials import cuts, note_spans
from notefit import sampler
import stage_notefit as N
from Scripts.score_rebuild import arrange, inventory, midi, refine, runner, unattended
from Scripts.score_rebuild.notes import KIT, UNPITCHED
from Scripts.score_rebuild.storage import Refuse, digest, key, publish, put_json, read_json, require

WORST = 18.                 # dB, the scorer's limit for the worst 5 % of bars; here no bar may be above it
HALF = .5                   # share: distance of a bar over the distance silence would have there. The scorer's mean counts empty cells, so in a thin part
NEAR = .05                  # silence itself is only 3 dB away; above HALF a bar is nearer to silence than to the recording, below NEAR it is right
BATCH = 24                  # candidates for one bar before the next bar gets its turn
GAIN, ADDED = .015, .02     # share of a bar a change has to win back over the bars it is heard in; a new note has to bring more
PATIENCE = 40               # visits in a row without an improvement that end the search
SR, HR = N.SR_, sampler.HR


def failed(q):return q['mean'] > WORST or q['share'] > HALF


class Voice:
    """One part: its stem, its notes now, and the distance of every bar with them."""

    def __init__(self, P, stem, mix, rows, release):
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
        first = np.searchsorted(c.start, on, side='right') - 1; last = np.searchsorted(c.start, end) - 1; return range(max(0, first), min(self.P.nb - 1, last) + 1)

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


def visit(v, j):
    """Up to BATCH candidates at a time for one bar; the best of a batch is taken. Goes on with the next batch only while nothing helped."""
    tried = 0; best = None; seen = set()
    for what, rows in v.candidates(j):
        rows = [tuple(map(int, n)) for n in rows]; mark = tuple(rows)
        if mark in seen or not fits(rows, v.P.clock.bars[-1]):continue
        seen.add(mark); r = v.attempt(rows); tried += 1
        if r and r[0] >= (ADDED if what == 'add' else GAIN) * v.empty[j] and (best is None or r[0] > best[0]):best = r[0], what, rows, r[1]
        if tried % BATCH == 0 and best:break
    return tried, best


def search(voices, journal, source, visits=None, say=lambda *_: None):
    """Worst bar first. A bar that nothing improved is left alone until one of its own notes changes."""
    done, idle, n = {}, 0, 0
    def state(v, j):
        a, b = v.P.clock.bars[j], v.P.clock.bars[j + 1]; return key([v.role, j, [n for n in v.rows if n[0] < b and n[1] > a]])
    def take(v, record):
        gone, new = ([tuple(x) for x in record[k]] for k in ('removed', 'added')); require(set(gone) <= set(v.rows) and not set(new) & set(v.rows), 'journal_does_not_fit')
        v.rows = sorted([x for x in v.rows if x not in gone] + new)
        for j, q in record['bars'].items():v.bars[int(j)] = q
    by = {v.role: v for v in voices}
    while (journal / f'{n:05d}.json').exists():
        r = json.loads((journal / f'{n:05d}.json').read_text()); require(r['source'] == source, 'journal_of_other_input'); v = by[r['role']]
        if r['gain']:take(v, r); idle = 0
        else:done[state(v, r['bar'] - 1)] = r['tried']; idle += 1
        n += 1
    fresh = 0
    while idle < PATIENCE and (visits is None or fresh < visits):
        open_ = [(q['share'], v.role, j) for v in voices for j, q in enumerate(v.bars) if not q['quiet'] and q['share'] > NEAR and state(v, j) not in done]
        if not open_:return 'every bar tried', n
        _, role, j = max(open_); v = by[role]; before = v.bars[j]['share']; tried, best = visit(v, j); old = v.rows
        r = dict(source=source, role=role, bar=j + 1, tried=tried, before=before, gain=0.)
        if best:r.update(gain=best[0], change=best[1], removed=sorted(set(old) - set(best[2])), added=sorted(set(best[2]) - set(old)), bars=best[3])
        save(journal / f'{n:05d}.json', r); n += 1; fresh += 1
        if best:take(v, json.loads((journal / f'{n - 1:05d}.json').read_text())); idle = 0
        else:done[state(v, j)] = tried; idle += 1
        say(json.dumps({k: r[k] for k in ('role', 'bar', 'tried', 'before', 'gain')} | dict(change=r.get('change'))))
    return ('no gain in %d visits' % PATIENCE if idle >= PATIENCE else 'stopped after the visits asked for'), n


def reasons(voices, tried):
    """Every bar that is not right yet, worst first, with what was done about it."""
    out = [dict(part=v.role, bar=j + 1, distance=round(q['mean'], 2), share=round(q['share'], 3), before=round(v.first[j]['share'], 3), blocks=failed(q),
                limits=dict(distance=WORST, share=HALF), candidates=tried.get((v.role, j + 1), 0), why='no change of a note brings it nearer' if (v.role, j + 1) in tried else 'not reached')
           for v in voices for j, q in enumerate(v.bars) if not q['quiet'] and q['share'] > NEAR]
    return sorted(out, key=lambda r: -r['share'])


def verdict(D, open_bars):
    """Relative improvement only. Even a clean search is never a match."""
    return 'improved' if D['passes'] and not any(r['blocks'] for r in open_bars) else 'fidelity_unmet'


def editable(path, role):
    """The faults the human-MIDI check finds in this file (norms/check_midi.py)."""
    r = subprocess.run([sys.executable, '-I', str(N.CHECK), str(path), '--family', N.FAMILY.get(role, 'synth'), '--json'], capture_output=True, text=True)
    require(r.returncode in (0, 1), 'midi_check_failed'); return {f.split('=')[0] for x in json.loads(r.stdout) for f in x.get('fails', [])}


def run(build, song, out, start=None, visits=None, say=print):
    build, song, out = Path(build).resolve(), Path(song).resolve(), Path(out).resolve(); require(not common.made_as_is(build), 'original_notes_unknown')
    score, sj, nb, parts = N.load_parts(build, song); mix = common.audio(song / 'Mix.wav'); lines = {l.role: l for l in score.lines}; start = start or {}
    source = key(dict(build=digest(build / 'Score/performance.json'), banks={r: renders.program(build, lines[r]) for r in parts}, mix=digest(song / 'Mix.wav'),
                      stems={r: digest(p['stem']) for r, p in parts.items()}, start=start, scorer=common.scorer_id(), code=[digest(Path(m.__file__)) for m in (sampler, renders, sys.modules[__name__])]))
    voices = [Voice(N.Part(build, lines[r], p['line'], sj, nb), common.audio(p['stem']), mix, start.get(r, {}).get('rows', p['line']['rows']), float(start.get(r, {}).get('release', 0.))) for r, p in parts.items()]
    journal = out / 'Visits' / source[:16]; why, n = search(voices, journal, source, visits, say); tried = {}
    for f in sorted(journal.glob('[0-9]*.json')):
        r = json.loads(f.read_text()); tried[r['role'], r['bar']] = tried.get((r['role'], r['bar']), 0) + r['tried']
    home = out / 'Revisions' / key([source, [v.rows for v in voices]])[:16]; (home / 'MIDI').mkdir(parents=True, exist_ok=True); kept = {}
    for v in voices:      # the whole part once more, level matched anew, as the scorer does it; a part that did not get nearer keeps its notes
        name = parts[v.role]['name']; new = v.judge(v.rows); f = home / 'MIDI' / (name + '.mid')
        N.write_mid(f, v.original, v.P.lj, sj); faults = editable(f, v.role); N.write_mid(f, v.rows, v.P.lj, sj); fresh = editable(f, v.role) - faults
        old = v.judge(v.original); better = sum(q['mean'] for q in new) < sum(q['mean'] for q in old) and not fresh
        if not better:N.write_mid(f, v.original, v.P.lj, sj)
        kept[v.role] = dict(changed=better and v.rows != v.original, notEditable=sorted(fresh)); v.first, v.bars, v.rows = old, new if better else old, v.rows if better else v.original
    D = common.aggregate({v.role: v.first for v in voices}, {v.role: v.bars for v in voices}, {v.role: v.held for v in voices}, {v.role: [q['quiet'] for q in v.first] for v in voices}, nb)
    left = reasons(voices, tried); (home / 'MIDI/banks-from').write_text(str(build)); (home / 'MIDI/release.json').write_text(json.dumps({v.role: v.release for v in voices if v.release}))
    (home / 'MIDI/unfitted.json').write_text(json.dumps([v.role for v in voices if v.rows == sorted(map(tuple, v.P.lj['rows']))]))
    report = dict(status=verdict(D, left), publish=False, label='offline relative score; no publication', stopped=why, visits=n, D=D, parts=kept, bars=left, midi=str(home / 'MIDI'),
                  corrections={v.role: dict(removed=sorted(set(v.original) - set(v.rows)), added=sorted(set(v.rows) - set(v.original))) for v in voices}, scorer=common.scorer_id())
    save(home / 'report.json', report); save(out / 'latest.json', dict(revision=home.name, status=report['status'])); return report


def corrected(build, revision, out):
    """A build with the notes of a finished search (its Revisions folder) on the programs of the build they were corrected on: for one Logic run."""
    build = Path(build); report = read_json(Path(revision) / 'report.json'); score = unattended.read_score(build); lines = []
    for l in score.lines:
        c = report['corrections'].get(l.role, dict(removed=[], added=[])); gone, new = ({tuple(n) for n in c[k]} for k in ('removed', 'added')); have = set(l.rows)
        require(gone <= have and not new & have and len(have) == len(l.rows), 'revision_of_other_notes'); lines.append(replace(l, rows=tuple(sorted(have - gone | new))))
    new = replace(score, lines=tuple(lines)); record = read_json(build / 'Score/performance.json'); root = Path(out) / key([record['measurements']['performance'], report['corrections'], runner.revision()])[:16]
    if (root / 'corrected.json').exists():require(unattended.read_score(root) == new, 'revision_changed'); return root
    if root.exists():shutil.rmtree(root)      # an interrupted copy
    edits.copy(build, root)
    for f in ('settings.json', 'Arrangement.mid'):(root / f).unlink(missing_ok=True)
    put_json(root / 'settings.json', runner.revision()); publish(root / 'Arrangement.mid', midi.smf(new))
    put_json(root / 'Score/performance.json', dict(record, score=asdict(new), measurements=dict(record['measurements'], performance=key(asdict(new)), edited=True)))
    put_json(root / 'corrected.json', dict(build=str(build), revision=str(revision))); return root


def follow(build, song, new, before, after):
    """Does Logic say what the exact Sampler said? before, after: folders with Logic's bounces of the uncorrected build and of the corrected one. The same
    scorer on both; every bar was corrected against its own stem, so neither number is evidence from bars the search did not see."""
    score, sj, nb, parts = N.load_parts(Path(build), Path(song)); mix = common.audio(Path(song) / 'Mix.wav'); fixed = unattended.read_score(new); lines, now = ({l.role: l for l in s.lines} for s in (score, fixed))
    sets, held, out = {k: {} for k in ('offline0', 'offline1', 'logic0', 'logic1')}, {}, {}
    for r, p in parts.items():
        v = Voice(N.Part(Path(build), lines[r], p['line'], sj, nb), common.audio(p['stem']), mix, p['line']['rows'], 0.); held[r] = v.held; exact = []
        for i, (rows, folder, b, s) in enumerate(((lines[r].rows, before, build, score), (now[r].rows, after, new, fixed))):
            f = Path(folder) / (p['name'] + '.wav'); sets['offline%d' % i][r] = v.judge(sorted(rows)); sets['logic%d' % i][r] = v.judge(rows, common.audio(f)); x = sf.read(str(f), always_2d=True)[0]
            y, moved = renders.part(b, s, next(l for l in s.lines if l.role == r)); m = min(len(x), len(y)); d = np.abs(x[:m] - y[:m]).max(axis=1); loud = np.flatnonzero(d > 1e-5)
            exact.append(dict(rms=round(10 * float(np.log10(max(np.mean((x[:m] - y[:m]) ** 2), 1e-24))), 1), peak=round(20 * float(np.log10(max(d.max(), 1e-12))), 1), first=int(loud[0]) if len(loud) else None, samples=len(loud), keysMoved=moved))
        total = {k: round(sum(q['mean'] for q in q_[r]), 2) for k, q_ in sets.items()}
        out[r] = dict(total=total, logicAgainstSampler=exact, largestBarDifference=[round(max(abs(a['mean'] - b['mean']) for a, b in zip(sets['offline%d' % i][r], sets['logic%d' % i][r])), 3) for i in (0, 1)])
    quiet = {r: [q['quiet'] for q in v] for r, v in sets['offline0'].items()}; D = {k: common.aggregate(sets[k + '0'], sets[k + '1'], held, quiet, nb) for k in ('offline', 'logic')}
    return dict(label='corrected against the same stems it is scored on: no held-out evidence', offline=D['offline'], logic=D['logic'], parts=out, failedBars={k: sum(failed(q) and not q['quiet'] for v in sets[k].values() for q in v) for k in sets}, scorer=common.scorer_id())


def strict_scores(job):
    """ScoreSong reads both matrices in one process against one frozen #1750 reference."""
    root = Path(__file__).resolve().parents[2]
    result = subprocess.run([root / '.build/release/ScoreSong'], cwd=root, input=json.dumps(job),
                            text=True, stdout=subprocess.PIPE, check=True)
    reports = json.loads(result.stdout)
    if isinstance(reports, dict): raise Refuse(reports['error'])
    require(len(reports) == 2 and reports[0]['referenceHash'] == reports[1]['referenceHash'], 'incomplete_output')
    return reports


def strict_parts(score, source):
    """The inventory determines membership, even for a quiet or untranscribed part."""
    lines = {l.part: l for l in score.lines}
    require(len(lines) == len(score.lines) and set(lines) == set(range(len(source.parts))), 'incomplete_part')
    frames = (source.mix.frames * 48000 + source.mix.rate - 1) // source.mix.rate
    boundaries = [round(t * 48000) for t in score.clock.starts[:-1]] + [frames]
    require(boundaries[-2] < frames, 'incomplete_part')
    stems = []
    for i, part in enumerate(source.parts):
        line = lines[i]
        clip = part.clip
        require(clip.channels == 2 and (clip.frames * 48000 + clip.rate - 1) // clip.rate == frames, 'incomplete_part')
        require(line.role == part.role and line.rows and not line.muted, 'incomplete_part')
        require(Path(line.name).name == line.name and line.name not in ('Mix', 'Mix Master', 'Silence'), 'invalid_part')
        stems.append(dict(id=line.name, path=str(part.clip.path), tonal=part.role not in UNPITCHED | {'effects'}))
    require(len({s['id'].casefold() for s in stems} | {'mix'}) == len(stems) + 1, 'invalid_part')
    return frames, boundaries, stems


def accept(build, song, out, runs):
    """Only two distinct, repeatable, complete Logic matrices may replace current.json."""
    build, song, out = (Path(p).resolve() for p in (build, song, out))
    reports = [read_json(Path(r).resolve()) for r in runs]
    require(len(reports) == 2, 'two_runs_needed')
    require(all(r.get('result', {}).get('AC', {}).get('passes') is True and 'plan' in r for r in reports),
            'fidelity_unmet')
    score = unattended.read_score(build)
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
        sounds.append({n: renders.facts(bounce / n)['samples'] for n in evidence['files']})
    require(sounds[0] == sounds[1], 'runs_differ')
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        inventory.freeze_accompaniment(source, root)
        mix = dict(id='mix', path=str(root / 'Accompaniment.wav'), tonal=False)
        scores = strict_scores(dict(sourceDigest=source.digest, boundaries=boundaries, mix=mix, stems=stems, runs=matrices))
    save(out / 'scores.json', scores)
    for report, measured in zip(reports, scores, strict=True):
        files = report['result']['evidence']['files']
        require(measured['scorerVersion'] == 'instrumental-v1+issue1750' and
                {c['id']: c['renderHash'] for c in measured['comparisons']} == {k: files[v] for k, v in names.items()}
                and all(len(c['bars']) == len(boundaries) - 1 for c in measured['comparisons']), 'incomplete_output')
        require(measured['pass'] is True, 'fidelity_unmet')
    inventory.verify(source)
    for report, bounce in zip(reports, folders):
        require(report['result']['evidence'] == common.evidence(Path(report['folder']).resolve(), source, bounce, plan), 'input_changed')
    save(out / 'current.json', dict(accepted=str(folders[1]), folder=reports[1]['folder'], runs=list(map(str, folders)), scores=scores))
    return str(folders[1])


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__); p.add_argument('build'); p.add_argument('song'); p.add_argument('out'); p.add_argument('--rows'); p.add_argument('--visits', type=int); a = p.parse_args()
    r = run(a.build, a.song, a.out, json.loads(Path(a.rows).read_text()) if a.rows else None, a.visits, lambda s: print(s, flush=True))
    print(json.dumps({k: r[k] for k in ('status', 'stopped', 'visits', 'midi')} | dict(openBars=len(r['bars']), blocking=sum(b['blocks'] for b in r['bars']), gain=r['D']['gain'])))
