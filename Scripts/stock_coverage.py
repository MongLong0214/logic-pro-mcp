"""Isolated note checks after selection. These never affect the candidate ranking."""
import numpy as np

from rank_stock import sha, write
from score_rebuild.beat import Clock
from stock_distance import RATE
from stock_trials import index_samples, read, render


def probe(args, item, key, index):
    trial = dict(frames=22050, events=[[0, key, 96], [16538, key, 0]], isolatedKeyProbe=True)
    try:
        x = render(args,item,[trial],index)[0]
    except ValueError as exc:
        return dict(error=str(exc),sounds=False)
    peak = 20*np.log10(max(1.e-10,float(np.max(abs(x[:16538])))))
    return dict(peak=peak,sha=sha(x.tobytes()),sounds=bool(peak > -60))


def summarize(line, i, measurements):
    rows = line['rows']
    used = sorted({note[2] for note in rows})
    missing = sorted(k for k,m in measurements.items() if not m['sounds'])
    dead = sorted(set(used).intersection(missing))
    return dict(role=line['role'],id=i,used=used,dead=dead,range=[min(measurements),max(measurements)],
                missing=missing,uniquePCM=len({measurements[k]['sha'] for k in used if measurements[k]['sounds']}),
                notesAtMissingKeys=sum(k in dead for a,b,k,v in rows),total=len(rows))


def played_windows(clock, rows):
    timeline = Clock(**clock)
    windows = {}
    for j, (start, end, key, velocity) in enumerate(rows):
        frames = round((timeline.seconds(end) - timeline.seconds(start)) * RATE)
        windows.setdefault((key, velocity), []).append((j, frames))
    return windows


def played_probe(args, item, index, key, velocity, frames):
    trial = dict(frames=frames, events=[[0, key, velocity], [frames, key, 0]], isolatedKeyProbe=True)
    try:
        pcm = render(args, item, [trial], index)[0]
    except ValueError as exc:
        return dict(error=str(exc))
    hits = np.flatnonzero(np.abs(pcm[:frames]) > .001)
    return dict(first=int(hits[0]) if hits.size else None, sha=sha(pcm.tobytes()))


def audit_played(args, line, clock, i, item, index):
    # One fresh attack per pitch and velocity. Shorter holds use only their pre-release prefix.
    role = line['role']
    silent, unmeasured = [], []
    groups = played_windows(clock, line['rows'])
    for (key, velocity), windows in groups.items():
        # The offline renderer accepts at most twenty seconds per trial.
        frames = max((n for _, n in windows if 0 < n <= 20 * RATE), default=0)
        if not frames:
            unmeasured.extend(j for j, _ in windows)
            continue
        path = args.out/f'played-{role}-{i}-{key}-{velocity}.json'
        if not path.exists():
            result = played_probe(args, item, index, key, velocity, frames)
            write(path, dict(frames=frames, **result))
        result = read(path)
        if result['frames'] != frames:
            raise ValueError('changed played duration')
        for j, n in windows:
            if not 0 < n <= frames or 'error' in result:
                unmeasured.append(j)
            elif result['first'] is None or result['first'] >= n:
                silent.append(j)
    write(args.out/f'{role}-{i}-played.json', dict(
        role=role, id=i, total=len(line['rows']), pairs=len(groups),
        silent=sorted(silent), unmeasured=sorted(unmeasured)))


def audit(args):
    items = read(args.out/'catalog.json')['patches']
    index = index_samples(args.library)
    score = read(args.score)['score']
    for line in score['lines']:
        if line['muted']:
            continue
        role = line['role']
        rank = read(args.out/f'{role}-rank.json')
        used = {r[2] for r in line['rows']}
        if not used:
            continue
        pitches = range(max(0,min(used)-12),min(127,max(used)+12)+1)
        for i in rank['family'][:2]:
            measurements = {}
            for key in pitches:
                path = args.out/f'key-{role}-{i}-{key}.json'
                if not path.exists():
                    write(path,probe(args,items[i],key,index))
                measurements[key] = read(path)
            write(args.out/f'{role}-{i}-coverage.json',summarize(line,i,measurements))
            if args.played_notes:
                audit_played(args, line, score['clock'], i, items[i], index)
