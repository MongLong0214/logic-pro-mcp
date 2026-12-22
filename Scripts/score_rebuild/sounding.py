"""Does the stem sound the supplied note? What sounds decides, not an attack.

A note is dropped only when its absence is shown: in its time, its own partials (those no other kept note has) carry no more than keys
nobody supplied carry in the same moments, although even a quiet note of this part would have stood out there. A note an octave above
another has no partial of its own; it is judged by what it adds to the even partials of the lower note. What cannot be judged stays as
supplied. A drum hit is judged the same way by the rise it makes at its time, against moments without a supplied hit."""
import numpy as np

from .notes import UNPITCHED
from .polyphony import RATE, _partials

PARTIALS = np.array([0, 12, 19, 24, 28, 31, 34, 36])                                # semitones of partials 1..8: where a note is looked for
COVER = np.unique(np.rint(12 * np.log2(np.arange(1, 17))).astype(int))              # partials 1..16: what a kept note explains
KEYS = 128
RANK = .8         # a note stands out when it is above 8 of 10 keys (moments) nobody supplied
LOUD = 90         # percentile: a loud note of the part
WINDOW = 15       # frames of 10 ms


def leak(power, rest, free):
    """How much of the other stems is in this one: the ratio where nothing of the part is supplied and the others are loud."""
    at = free & (rest > 1e-9)
    if at.sum() < 500:
        return 0.
    at &= rest > np.percentile(rest[at], 90)
    return float(np.median(power[at] / rest[at]))


def quiet_note(level, out):
    """Level of a quiet note of the part: as far below the middle as a loud one is above. The quiet half itself may be hidden."""
    v = level[~np.isnan(level)]
    if np.nansum(out) < 5:
        return None
    middle, loud = np.percentile(v, [50, LOUD])
    return float(middle ** 2 / loud) if middle > 0 else None


def _judge(x, bleed, spans, keys):
    """Per note: rank per frame, level per frame, level needed to stand out per frame, frames that can be judged."""
    frames = len(x); claim = np.zeros((frames, KEYS), 'i2'); held = np.zeros((frames, KEYS), bool)
    for a, b, k in spans:
        p = k + COVER; claim[a:b, p[p < KEYS]] += 1; held[a:b, k] = True
    table = keys[:, None] + PARTIALS; inside = table < KEYS; table = np.minimum(table, KEYS - 1); out = []
    for a, b, k in spans:
        p = k + PARTIALS; ok = p < KEYS; p = np.minimum(p, KEYS - 1); own = (claim[a:b][:, p] == 1) & ok; n = own.sum(1); v = x[a:b]
        free = (claim[a:b] == 0)[:, table] & inside; m = free.sum(2); other = np.where(free, v[:, table], 0).sum(2) / np.maximum(m, 1)
        use = (m >= 3) & ~held[a:b][:, keys]; c = use.sum(1); good = (n > 0) & (c >= 5)
        level = np.where(own, v[:, p], 0).sum(1) / np.maximum(n, 1)
        rank = (((other < level[:, None]) & use).sum(1) + .5 * ((other == level[:, None]) & use).sum(1)) / np.maximum(c, 1)
        need = np.zeros(b - a)
        if good.any():
            need[good] = np.nanpercentile(np.where(use, other, np.nan)[good], 100 * RANK, axis=1)
        share = np.where(own, 1 / np.maximum(n, 1)[:, None], 0.); each = [v[good & own[:, h], p[h]].mean() if (good & own[:, h]).any() else np.nan for h in range(len(p))]
        out.append((rank, level, need + np.where(own, bleed[a:b][:, p], 0).sum(1) / np.maximum(n, 1), good, share, each))
    return out


def _octaves(x, spans, open_, quiet):
    """Notes an octave above another: absent when the lower note's even partials are no stronger than in the part's notes near that key
    that nobody doubled, although a quiet doubling would show."""
    even, odd = PARTIALS[1::2], PARTIALS[0::2]; claim = np.zeros((len(x), KEYS), 'i2')
    for a, b, k in spans:
        p = k + COVER; claim[a:b, p[p < KEYS]] += 1
    def balance(a, b, k, most):
        p, q = k + even, k + odd; v = x[a:b]; c = claim[a:b]; e = (c[:, p] <= most) if p.max() < KEYS else None
        if e is None:return None
        o = c[:, q] <= 1; good = (e.sum(1) >= 2) & (o.sum(1) >= 2)
        if good.sum() < max(3, .3 * (b - a)):return None
        return (np.where(e, v[:, p], 0).sum(1)[good] / e.sum(1)[good]).mean(), (np.where(o, v[:, q], 0).sum(1)[good] / o.sum(1)[good]).mean()
    single = {}
    for i, (a, b, k) in enumerate(spans):
        if any(q[2] in (k + 12, k - 12) and q[0] < b and q[1] > a for q in spans):continue
        r = balance(a, b, k, 1)
        if r and r[1] > 0:single.setdefault(k, []).append(r[0] / r[1])
    gone = set()
    for i in open_:
        a, b, k = spans[i]; low = [(max(a, q[0]), min(b, q[1])) for q in spans if q[2] == k - 12 and q[0] < b and q[1] > a]
        if not low or quiet is None:continue
        u, w = max(low, key=lambda s: s[1] - s[0])
        if w - u < .5 * (b - a):continue
        known = [r for d in (-2, -1, 0, 1, 2) for r in single.get(k - 12 + d, [])]; r = balance(u, w, k - 12, 2)
        if len(known) < 5 or not r or r[1] <= 0:continue
        usual = np.percentile(known, 100 * RANK)
        if r[0] / r[1] <= usual and np.median(known) + quiet / r[1] > usual:gone.add(i)
    return gone


def pitched(stem, others, role, notes):
    """notes: (start, stop, key) in seconds -> list of (keep, stop, undecided)."""
    bass = role == 'bass'; x = _partials(stem, bass)[0].astype('f') ** 2; y = _partials(others, bass)[0].astype('f') ** 2 if others is not None else np.zeros_like(x)
    if len(y) < len(x):y = np.pad(y, ((0, len(x) - len(y)), (0, 0)))
    y = y[:len(x)]; F = len(x); spans = []
    for a, b, k in notes:
        i = min(int(round(a * 100)), F - 5); spans.append((i, min(max(int(round(b * 100)), i + 5), F), k))
    free = np.ones(x.shape, bool); free[:, :28] = False; free[:, 100:] = False
    for a, b, k in spans:
        p = k + COVER; free[max(a - 10, 0):b + 60, p[p < KEYS]] = False
    bleed = 2 * leak(x, y, free) * y; x = np.maximum(x - bleed, 0)      # twice: note and bleed may add in phase
    keys = np.arange(21, 73) if bass else np.arange(28, 97); alive = list(range(len(notes)))
    while True:
        J = _judge(x, bleed, [spans[i] for i in alive], keys); mean = lambda v, g: v[g].mean() if g.mean() > .3 else np.nan
        rank, level, need = (np.array([mean(j[c], j[3]) for j in J]) for c in range(3)); out = rank >= RANK
        # what a note of this part puts on each of its partials, and from that what a quiet note would show on the partials it has alone
        usual = np.array([np.nanmedian(e) if np.isfinite(e).sum() >= 3 else 0. for e in np.array([J[i][5] for i in np.flatnonzero(out)], float).reshape(-1, len(PARTIALS)).T])
        due = [j[4] @ usual for j in J]; expect = np.array([mean(d, j[3]) for d, j in zip(due, J)]); quiet = quiet_note(level / np.maximum(expect, 1e-12), out)
        gone = {i for i in range(len(alive)) if quiet is not None and rank[i] < RANK and need[i] < quiet * expect[i]}
        gone |= _octaves(x, [spans[i] for i in alive], [i for i in range(len(alive)) if np.isnan(rank[i])], None if quiet is None else quiet * usual.mean())
        if not gone:break
        alive = [k for i, k in enumerate(alive) if i not in gone]
    result = [(False, b, False) for _, b, _ in notes]
    for i, k in enumerate(alive):
        a, b, _ = notes[k]; r, l, n, g = J[i][:4]; stop = b
        if quiet is not None and len(r) > 2 * WINDOW:         # the end goes back to where absence is shown for everything after it
            z = len(r)
            while z - WINDOW >= WINDOW and g[z - WINDOW:z].all() and r[z - WINDOW:z].mean() < RANK and n[z - WINDOW:z].mean() < quiet * due[i][z - WINDOW:z].mean():z -= WINDOW
            if z < len(r):stop = min(b, a + z * .01)
        result[k] = (True, stop, not (rank[i] >= RANK))
    return result


def drums(stem, others, notes):
    """notes: (start, stop, key) -> list of (keep, stop, undecided). Which drum it is, is not judged: only that something is struck."""
    hop, size = 120, 720
    def spectrum(v):
        f = np.lib.stride_tricks.sliding_window_view(np.pad(v, ((size // 2, size // 2), (0, 0))), size, axis=0)[::hop]; w = np.hanning(size).astype('f'); o = []
        for i in range(0, len(f), 512):
            p = (np.abs(np.fft.rfft(f[i:i + 512] * w, axis=-1)) ** 2).sum(1); o.append(np.add.reduceat(p, EDGES, axis=1))
        return np.concatenate(o).astype('f')
    EDGES = np.unique(np.round(np.geomspace(1, size // 2, 25)).astype(int)); x = spectrum(stem); y = spectrum(others)[:len(x)] if others is not None else np.zeros_like(x)
    if len(y) < len(x):y = np.pad(y, ((0, len(x) - len(y)), (0, 0)))
    F = len(x); at = np.array([min(int(round(a * 200)), F - 1) for a, _, _ in notes]); far = np.full(F, True); quietly = np.full(F, True)
    for i in at:far[max(i - 16, 0):i + 17] = False; quietly[max(i - 16, 0):i + 80] = False
    lam = leak(x, y, np.repeat(quietly[:, None], x.shape[1], 1)); root = np.sqrt(np.maximum(x - 2 * lam * y, 0)); flux = np.zeros(F)
    flux[3:] = np.maximum(root[3:] - root[:-3], 0).sum(1); peak = np.array([flux[max(i - 5, 0):i + 6].max() for i in range(F)])
    T = np.flatnonzero(far); rank, need = [], []
    for i in at:
        near = T[(T > i - 800) & (T < i + 800)]
        if len(near) < 50:rank.append(np.nan); need.append(np.nan); continue
        d = peak[near]; rank.append((d < peak[i]).mean() + .5 * (d == peak[i]).mean()); need.append(np.percentile(d, 100 * RANK))
    rank, need = np.array(rank), np.array(need); out = rank >= RANK; quiet = quiet_note(peak[at].astype(float), out)
    return [(not (quiet is not None and r < RANK and n < quiet), b, not r >= RANK) for (a, b, k), r, n in zip(notes, rank, need)]


def sounding(stem, others, role, notes):
    """stem, others: (samples, channels) at polyphony.RATE. Which notes stay, where they end, and which could not be judged."""
    if not notes:return []
    return drums(stem, others, notes) if role in UNPITCHED else pitched(stem, others, role, notes)
