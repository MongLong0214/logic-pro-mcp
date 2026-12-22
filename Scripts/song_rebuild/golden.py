"""Golden check: re-score the archived fixture (fixtures/golden) with dv11 + common.aggregate and require exact equality
with the stored values in fixtures/golden/expected.json. Exit 1 on any difference. --write stores new values (only when
the scorer is changed on purpose). Same flow as the D-v1.1 check run.py performs before every score.
Exact float equality depends on the numeric stack, so values are stored per numpy/scipy version; a stack without
stored values fails until --write records it (pin the scorer interpreter before a freeze)."""
import json, sys
from pathlib import Path
from stock_trials import audio, cuts, portion, note_spans, fit, read
from stock_distance import shift, lufs
from dv11 import measure
from common import aggregate, scorer_id, gain_at

G = Path(__file__).resolve().parent / 'fixtures/golden'
def stack():
    import numpy, scipy
    return f'numpy {numpy.__version__} scipy {scipy.__version__}'


FIELDS = ('median', 'p95', 'n', 'active', 'gain', 'interval', 'veto', 'family')


def rescore():
    s = read(G / 'score.json'); train = read(G / 'panel.json'); nb = len(s['clock']['tempi'])
    mix = audio(G / 'mix.flac'); rows = {}; quiet = {}; held = {}
    lags = {}
    for k in ('native', 'cand'):  # native first: its lag is reused for the candidate (gain refitted at that lag)
        rows[k] = {}
        for line in s['lines']:
            r = line['role']; bars = [portion(line, s, j) for j in range(nb)]
            x0 = cuts(audio(G / f'stem-{r}.flac'), bars); raw = cuts(audio(G / f'{k}-{r}.flac'), bars); mx = cuts(mix, bars)
            xs, rs = [x0[j] for j in train[r]], [raw[j] for j in train[r]]
            if k == 'native': lags[r] = fit(xs, rs)[1]
            lag = lags[r]; gain = gain_at(xs, rs, lag)
            ys = [shift(y, lag) * 10 ** (gain / 20) for y in raw]
            rows[k][r] = [measure(x, y, note_spans(b), m) for x, y, b, m in zip(x0, ys, bars, mx)]
            if k == 'native':
                quiet[r] = [bool(max(lufs(x), lufs(y)) < -70) for x, y in zip(x0, ys)]
                held[r] = [j for j in range(nb) if j not in train[r]]
    return {k: aggregate(rows['native'], rows[k], held, quiet, nb) for k in rows}


def main(argv):
    got = rescore()
    if '--write' in argv:
        old = read(G / 'expected.json') if (G / 'expected.json').exists() else {}
        stacks = old.get('stacks', {}) if old.get('scorer') == scorer_id() else {}
        stacks[stack()] = got
        (G / 'expected.json').write_text(json.dumps(dict(scorer=scorer_id(), stacks=stacks), indent=1, sort_keys=True)); return 0
    stored = read(G / 'expected.json')
    ref = stored['stacks'].get(stack())
    if ref is None or stored['scorer'] != scorer_id():
        print(json.dumps(dict(scorer=scorer_id(), ok=False, mismatch=[f'no stored values for {stack()} and this scorer'])), flush=True)
        return 1
    bad = [(k, f, got[k][f], ref[k][f]) for k in ref for f in FIELDS if json.dumps(got[k][f]) != json.dumps(ref[k][f])]
    print(json.dumps(dict(scorer=scorer_id(), ok=not bad, mismatch=[list(map(str, b)) for b in bad])), flush=True)
    return 0 if not bad else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
