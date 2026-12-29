"""A drum kit's sounds, judged by its own hits in the stem. CANDIDATE rules until the freeze of #1749.

split: a kick, snare, cymbal or tom key whose hits are two clearly different sounds gives the second one to its unused General MIDI partner key, so both
stay editable. Where the stem does not show it clearly, notes and recordings stay as they are, the same objects."""
from dataclasses import replace

import numpy as np

from . import dynamics as Dy, render, voices as Vo

PARTNER = {a: b for x, y in ((35, 36), (38, 40), (49, 57), (51, 59), (41, 43), (45, 47), (48, 50)) for a, b in ((x, y), (y, x))}
RATE, STEP, FRAMES = 22050, 441, 12                       # 20 ms steps, 240 ms
EDGES = (0, 120, 300, 800, 2500, 6000, 11026)
FLOOR = 40.                                               # dB under the hit's own peak: the masking floor of the scorer
APART = 10.                                               # dB: another hit this much lower changes a level by less than 0.5 dB
WINDOW = np.hanning(2 * STEP); BINS = np.arange(1025) * RATE / 2048; BAND = [np.flatnonzero((BINS >= a) & (BINS < b)) for a, b in zip(EDGES, EDGES[1:])]
CLEAR = 2.                                                # a hit is clearly of one sound when it is twice as near to that typical hit as to the other
BETWEEN = .08                                             # share of hits that may be clear of neither; set on made stems


def cells(x, at):
    """power in FRAMES x 6 cells from sample `at` on"""
    y = np.zeros(STEP * (FRAMES + 1)); s = x[at:at + len(y)]; y[:len(s)] = s
    p = np.abs(np.fft.rfft(np.stack([y[i * STEP:i * STEP + 2 * STEP] * WINDOW for i in range(FRAMES)]), 2048)) ** 2
    return np.stack([p[:, b].sum(1) for b in BAND], 1)


def low(x):
    from scipy.signal import resample_poly
    return resample_poly(np.asarray(x, 'f8').mean(1), 1, 2)


def describe(clock, stem, rows, zones):
    """per hit (levels in dB, which cells are its own)"""
    m = Dy.layout(zones); size = len(stem); own = []; total = np.zeros(size + 2 * Vo.RATE)
    for (a, b, k, v), (on, off, frames, z) in zip(rows, render.spans(clock, rows, zones, m)):
        w = np.asarray(render.note(zones[z], k, v, frames), 'f8').mean(1); e = min(len(w), len(total) - on); total[on:on + e] += w[:e]; own.append((on, w[:e]))
    x = low(stem); T = low(np.stack([total, total], 1)); out = []
    for on, w in own:
        i = int(round(on / 2)); s = cells(x, i); mine = np.zeros(STEP * (FRAMES + 1) + 8); q = low(np.stack([np.pad(w, (0, 2))] * 2, 1))[:len(mine)]; mine[:len(q)] = q
        y = np.zeros(len(mine)); t = T[i:i + len(y)]; y[:len(t)] = t; other = cells(y - mine, 0); floor = s.max() * 10 ** (-FLOOR / 10)
        out.append((10 * np.log10(np.maximum(s, 1e-12)), other <= np.maximum(s, floor) * 10 ** (-APART / 10)))
    return out


def distances(hits):
    """mean difference of two hits in dB over the cells that belong to both, the level of the attack taken out; nan where too little is comparable"""
    L = np.stack([h[0] for h in hits]); G = np.stack([h[1] for h in hits]); n = len(L); D = np.full((n, n), np.nan)
    for i in range(n):
        g = G[i] & G; a = g[:, :3]; pw = lambda v: 10 * np.log10((np.where(a, 10 ** (v[:, :3] / 10), 0)).sum((1, 2)) + 1e-12)
        o = pw(np.broadcast_to(L[i], L.shape)) - pw(L); q = L + o[:, None, None]; f = np.maximum(L[i].max(), q.max((1, 2))) - FLOOR; p = np.maximum(L[i], f[:, None, None]); q = np.maximum(q, f[:, None, None])
        u = g & (np.maximum(p, q) > f[:, None, None]); c = u.sum((1, 2)); ok = (c >= FRAMES) & a.any((1, 2)); D[i, ok] = (np.where(u, abs(p - q), 0).sum((1, 2)) / np.maximum(c, 1))[ok]
    return D


def pair(D, idx):
    """the two typical hits of idx that leave the least distance"""
    d = np.where(np.isnan(D), np.nanmax(D), D)[np.ix_(idx, idx)]; best = (np.inf, None)
    for i in range(len(idx)):
        c = np.minimum(d[i], d).sum(1); j = int(np.argmin(c))
        if c[j] < best[0]: best = (c[j], (idx[i], idx[j]))
    return best[1]


def margin(D):
    """(margin, agreement, medoids): on the half not used for choosing, how many times nearer a hit is to its own typical hit than to the other one: the
    median of the weaker group of the weaker half; 0 when a half does not hold two groups"""
    n = len(D); A, B = np.arange(0, n, 2), np.arange(1, n, 2); sides, worst = [], np.inf
    for learn, test in ((A, B), (B, A)):
        m = pair(D, learn)
        if m is None or m[0] == m[1]: return 0., 0., None, 1.
        t = test[np.isfinite(D[m[0], test]) & np.isfinite(D[m[1], test])]; near = D[m[1], t] < D[m[0], t]
        for c in (0, 1):
            q = t[near == c]
            if len(q) < 2: return 0., 0., None, 1.
            worst = min(worst, float(np.median(np.maximum(D[m[1 - c], q], 1e-3) / np.maximum(D[m[c], q], 1e-3))))
        sides.append(np.where(np.isfinite(D[m[0]]) & np.isfinite(D[m[1]]), D[m[1]] < D[m[0]], -1).astype(int))
    m = pair(D, np.arange(n)); ok = np.isfinite(D[m[0]]) & np.isfinite(D[m[1]]); u, v = D[m[0]][ok], D[m[1]][ok]; between = float((np.maximum(u, v) < CLEAR * np.minimum(u, v)).mean())
    k = (sides[0] >= 0) & (sides[1] >= 0); same = float((sides[0][k] == sides[1][k]).mean()) if k.any() else 0.
    return worst, max(same, 1 - same), m, between


def two(D):
    """(group per hit 0, 1 or -1 unknown, the two typical hits), or None: one sound"""
    if len(D) < 8 or np.isfinite(D).mean() < .25: return None
    clear, same, m, between = margin(D)
    if m is None or clear < CLEAR or between > BETWEEN or same < 1 - BETWEEN: return None      # two populations, and both halves name the same two
    g = np.where(np.isfinite(D[m[0]]) & np.isfinite(D[m[1]]), D[m[1]] < D[m[0]], -1).astype(int); known = g.copy()
    for i in np.flatnonzero(g < 0):                            # not comparable with a typical hit: the group whose hits it can be compared with and is nearer to
        d = [np.nanmean(D[i, known == c]) if np.isfinite(D[i, known == c]).any() else np.nan for c in (0, 1)]
        if np.isfinite(d).all(): g[i] = int(d[1] < d[0])
    for i in np.flatnonzero(g < 0):                            # wholly covered by other hits: the group of the known hits before and after it, if they agree
        before, after = g[:i][g[:i] >= 0], g[i + 1:][g[i + 1:] >= 0]
        if len(before) and len(after) and before[-1] == after[0]: g[i] = before[-1]
    return g, m


def split(clock, stem, line, zones):
    """(rows, zones, report); rows and zones are the given objects when no key is split"""
    rows = list(line.rows); used = {q[2] for q in rows}; hits = describe(clock, stem, rows, zones); report = {}; Z = list(zones); strikes = None
    for key in sorted(used):
        mate = PARTNER.get(key)
        if mate is None or mate in used: continue
        J = [i for i, q in enumerate(rows) if q[2] == key]
        if len(J) < 8: continue
        D = distances([hits[i] for i in J]); r = two(D)
        if r is None: continue
        g, m = r; small = int((g == 1).sum() < (g == 0).sum()); second = [J[i] for i in np.flatnonzero(g == small)]; typical = J[m[small]], J[m[1 - small]]
        if strikes is None: strikes = Vo.isolate(clock, [line], np.asarray(stem, 'f'))[line.name]
        def recording(i, like, name):
            s = strikes[i]; y, _, _ = Dy._recording(replace(s, key=name), name, True); peak = Vo.amplitude(y); level = Vo.rms(s.audio[:8192]) / Dy.VELOCITY[max(s.intensity, 1)]
            return y * float(np.clip(level / max(Vo.rms(y[:8192]), 1e-8), .039 / peak, .94 / peak))
        # the first key keeps its recordings unless one of them is the second sound itself
        near = lambda wave: describe_wave(wave)
        for zi, z in enumerate(Z):
            if z.root != key: continue
            w = [near(z.wave), hits[typical[0]], hits[typical[1]]]; d = distances(w)[0]
            if np.isfinite(d[1]) and np.isfinite(d[2]) and d[1] < d[2]: Z[zi] = replace(z, wave=recording(typical[1], z, key).astype('f'))
        old = [z for z in Z if z.root == mate]; Z = [z for z in Z if z.root != mate] + [replace(old[0], soft=0, hard=127, wave=recording(typical[0], old[0], mate).astype('f'), origin='second sound of key %d' % key)]
        for i in second: rows[i] = (*rows[i][:2], mate, rows[i][3])
        report[key] = dict(to=mate, hits=len(J), second=len(second), typical=[int(typical[0]), int(typical[1])], apart=round(float(D[m[0], m[1]]), 1))
    if not report: return line.rows, zones, report
    Z = sorted(Z, key=lambda z: (z.cycle, z.root, z.soft)); Dy.layout(Z); return tuple(sorted(rows)), Z, report


def describe_wave(wave):
    s = cells(low(wave), 0); return 10 * np.log10(np.maximum(s, 1e-12)), np.ones(s.shape, bool)
