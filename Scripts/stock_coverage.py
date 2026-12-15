"""Isolated note checks after selection. These never affect the candidate ranking."""
import numpy as np

from rank_stock import sha, write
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


def audit(args):
    items = read(args.out/'catalog.json')['patches']
    index = index_samples(args.library)
    lines = read(args.score)['score']['lines']
    for line in lines:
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
