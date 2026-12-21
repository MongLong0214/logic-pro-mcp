"""Write the small synthetic golden fixture for golden.py (two parts, 8 bars of 0.25 s, 22.05 kHz FLAC).
Run once; the files are committed and golden.py --write stores the dv11 values they score to."""
import json
from pathlib import Path
import numpy as np, soundfile as sf

SR, BAR, NB = 22050, 0.25, 8
OUT = Path(__file__).resolve().parent / 'golden'
rng = np.random.default_rng(1749)
score = dict(clock=dict(meter=4, tempi=[62500] * NB, starts=[j * BAR for j in range(NB)]), lines=[])
parts = dict(bass=(36, [0, 1, 2, 3, 4, 5, 6, 7]), keys=(60, [0, 1, 2, 4, 5, 6, 7]))  # keys rests in bar 4
t = np.arange(int(SR * BAR * NB)) / SR
stems, renders = {}, {'native': {}, 'cand': {}}
for role, (root, bars) in parts.items():
    rows, x = [], np.zeros_like(t)
    for j in bars:
        key = root + (0, 3, 7, 5)[j % 4]
        a, b = j * 3840, j * 3840 + 2880  # three of the bar's four beats (960 ticks each)
        rows.append([a, b, key, 96])
        s, e = int(j * BAR * SR), int((j * BAR + BAR * .75) * SR)
        f = 440 * 2 ** ((key - 69) / 12)
        env = np.exp(-np.arange(e - s) / (SR * .12))
        x[s:e] += .3 * env * (np.sin(2 * np.pi * f * t[s:e]) + .3 * np.sin(4 * np.pi * f * t[s:e]))
    score['lines'].append(dict(role=role, name=role.capitalize(), muted=False, rows=rows))
    stems[role] = x
    renders['native'][role] = .5 * np.roll(x, 40) + .01 * rng.standard_normal(len(t)) * (np.abs(x) > 1e-3)
    renders['cand'][role] = .9 * np.roll(x, 40) + .002 * rng.standard_normal(len(t)) * (np.abs(x) > 1e-3)
mix = sum(stems.values()) + .001 * rng.standard_normal(len(t))
OUT.mkdir(parents=True, exist_ok=True)
(OUT / 'score.json').write_text(json.dumps(score, indent=1))
(OUT / 'panel.json').write_text(json.dumps(dict(bass=[1, 5], keys=[2, 6])))
sf.write(OUT / 'mix.flac', mix, SR, subtype='PCM_16')
for role, x in stems.items():
    sf.write(OUT / f'stem-{role}.flac', x, SR, subtype='PCM_16')
    for k in renders:
        sf.write(OUT / f'{k}-{role}.flac', renders[k][role], SR, subtype='PCM_16')
