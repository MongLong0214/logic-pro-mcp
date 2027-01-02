"""One known-song dry comparison. Arguments: previous trial JSON, song, supplied MIDI, output JSON."""
import json
from pathlib import Path
import sys

import common
import stage_notes


def compare(archive, song, midi):
    old = common.read_json(archive)
    if common.read_json(archive.parent/'start.json')['scorer'] != common.scorer_id():
        raise ValueError('different scorer')
    base, after, held, choices = {}, {}, {}, {}

    def evaluate(role, bars, ref, mix, first, fitted, decision, rest):
        prior = old['parts'][role]
        if rest != prior['held']:
            raise ValueError(f'{role} panel changed')
        trust = decision['search'] or list(range(len(bars)))
        base[role] = common.rows(ref, first, bars, trust, mix)[0]
        if [row['d0'] for row in base[role]] != prior['bars'][0]:
            raise ValueError(f'{role} first version changed')
        held[role], choices[role] = rest, decision
        after[role] = (common.rows(ref, fitted, bars, trust, mix)[0]
                       if decision['taken'] == 'fitted' else base[role])

    _, sj, _ = stage_notes.notes(Path(old['folder']), song, midi, native=Path(old['native']), evaluate=evaluate)
    if set(base) != set(old['parts']):
        raise ValueError('part inventory changed')
    quiet = {r:[q['quiet'] for q in rows] for r, rows in base.items()}
    result = common.aggregate(base, after, held, quiet, len(sj['clock']['tempi']))
    return dict(song=old['song'], scorer=common.scorer_id(), comparator=old['comparator'],
                before=old['previous'], after=result, choices=choices)


def table(results):
    print('| Song | Arm | Gain | 95% interval | Median dB | p95 dB | Active within 10 dB | Veto | Kept first |')
    print('|---|---|---:|---|---:|---:|---:|---|---|')
    for row in results:
        kept = ', '.join(r for r,v in row['choices'].items() if v['taken']=='first') or 'none'
        for key in ('before','after'):
            q = row[key]
            arm = row['comparator'] if key=='before' else 'selected'
            sound = (f"{q['median']:.3f} | {q['p95']:.3f} | {q['n']/q['active']:.2%}"
                     if 'median' in q else '— | — | —')
            lo, hi = q['interval']
            print(f"| {row['song']} | {arm} | {q['gain']:.2%} | [{lo:.2%}, {hi:.2%}] | "
                  f"{sound} | {', '.join(q['veto']) or 'none'} | {kept if key=='after' else '—'} |")


if __name__ == '__main__':
    if sys.argv[1] == '--table':
        table(json.loads(Path(path).read_text()) for path in sys.argv[2:])
    else:
        archive, song, midi, out = [Path(x).resolve() for x in sys.argv[1:]]
        out.write_text(json.dumps(compare(archive, song, midi), indent=1, allow_nan=False))
