"""Does the stem sound the supplied note? What sounds decides, not an attack. CANDIDATE rule until the freeze of #1749.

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
INAUDIBLE = 40.   # dB under the note: the masking floor of the scorer
HALF = 6.         # dB: what a frame in the middle of a note's end still shows of it; silence must lie below that to be told from the note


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


ODD, EVEN = PARTIALS[0::2], PARTIALS[1::2]     # of the lower note: only its odd partials tell it from the note an octave up


def _octaves(x, spans, open_, quiet, usual, lower):
    """Is it the upper octave at all? spans[i] is absent when the lower note's even partials are no stronger than in the part's notes
    near that key that nobody doubled, although a quiet doubling would show (an ordinary one when the lower note is not supplied). lower=False: the lower note is supplied too; returns the
    notes to drop. lower=True: it is not supplied; its odd partials must stand out first; returns the notes that belong an octave down.
    Second result: notes whose lower octave does stand out; they are never dropped."""
    frames = len(x); claim = np.zeros((frames, KEYS), 'i2'); held = np.zeros((frames, KEYS), bool)
    for a, b, k in spans:
        p = k + COVER; claim[a:b, p[p < KEYS]] += 1; held[a:b, k] = True

    def balance(a, b, k, most):
        p, q = k + EVEN, k + ODD; v = x[a:b]; c = claim[a:b]
        if k < 0 or p.max() >= KEYS:return None
        e = c[:, p] <= most; o = c[:, q] <= most - 1 if lower and most == 1 and not held[a:b, k].any() else c[:, q] <= 1; good = (e.sum(1) >= 2) & (o.sum(1) >= 2)
        if good.sum() < max(3, .3 * (b - a)):return None
        return (np.where(e, v[:, p], 0).sum(1)[good] / e.sum(1)[good]).mean(), (np.where(o, v[:, q], 0).sum(1)[good] / o.sum(1)[good]).mean()

    def stands(a, b, k):
        """the odd partials of k, a key nobody supplied, against the same partials of the other keys nobody supplied"""
        keys = np.arange(21, 97); table = keys[:, None] + ODD; ok = table < KEYS; table = np.minimum(table, KEYS - 1); v = x[a:b]; f = (claim[a:b] == 0)[:, table] & ok; m = f.sum(2)
        d = np.where(f, v[:, table], 0).sum(2) / np.maximum(m, 1); use = (m >= 2) & ~held[a:b][:, keys]; at = k - 21; good = use[:, at] & (use.sum(1) >= 5) & f[:, at, 0]
        if good.mean() <= .3:return False
        use[:, at] = False; r = ((d < d[:, [at]]) & use).sum(1) / np.maximum(use.sum(1), 1)
        return r[good].mean() >= RANK and d[good, at].mean() >= quiet * usual[0::2].mean()
    single = {}
    for i, (a, b, k) in enumerate(spans):
        if any(q[2] in (k + 12, k - 12) and q[0] < b and q[1] > a for q in spans):continue
        r = balance(a, b, k, 1)
        if r and r[1] > 0:single.setdefault(k, []).append(r[0] / r[1])
    gone, rings = set(), set()
    for i in open_:
        a, b, k = spans[i]; low = [(max(a, q[0]), min(b, q[1])) for q in spans if q[2] == k - 12 and q[0] < b and q[1] > a]
        if quiet is None or k - 12 < 21 or bool(low) == lower:continue
        u, w = (a, b) if lower else max(low, key=lambda s: s[1] - s[0])
        if w - u < .5 * (b - a) or lower and not stands(a, b, k - 12):continue
        if lower:rings.add(i)
        known = [r for d in (-2, -1, 0, 1, 2) for r in single.get(k - 12 + d, [])]; r = balance(u, w, k - 12, 1 if lower else 2)
        if len(known) < 5 or not r or r[1] <= 0:continue
        top = np.percentile(known, 100 * RANK)
        if r[0] / r[1] <= top and np.median(known) + (1. if lower else quiet) * usual.mean() / r[1] > top:gone.add(i)
    return gone, rings


def _end(level, need, due, good, window):
    """Frame where the note ends for the Sampler, or None when that is not shown. A looped recording holds its full level until the note's
    end, so the end carries the whole decay. For every possible end the level such a note would show through the analysis window is
    laid against the stem; what the other notes, the leak and the keys nobody supplied leave there is silence. The nearest end is taken
    if it explains 8 of 10 frames after it better than the written end does."""
    good = good & (due > 0); size = len(level); d = np.where(good, due, 1.); half = window // 2; first = 3
    if size > window + half:good[size - half:] = False                        # there the window already sees what comes next
    if good.sum() < 10 or not good[first:first + half].any():return None
    l, n = (10 * np.log10(v / d + 1e-14) for v in (np.maximum(level, need), need))
    hann = np.hanning(window + 2); fall = 20 * np.log10(np.maximum(np.cumsum(hann)[::-1] / hann.sum(), 1e-7)); at = np.arange(size) + half + 1

    def miss(e):      # dB between the stem and a note that ends at e; a frame at the end shows half the note
        body = l[first:max(e - half // 2, first + 3)][good[first:max(e - half // 2, first + 3)]]
        if not len(body):return None
        held = np.median(body); quiet = np.maximum(n, held - INAUDIBLE); w = at - e
        shown = held + np.where(w < 0, 0., np.where(w < len(fall), fall[np.clip(w, 0, len(fall) - 1)], -200.))
        return np.where(good & (quiet < held - HALF), np.abs(np.maximum(l, quiet) - np.maximum(shown, quiet)), 0.)
    best = None; written = miss(size)
    for e in range(5, size + 1, max(1, size // 400)):
        o = miss(e)
        if o is not None and (best is None or o.sum() <= best[0]):best = o.sum(), e, o
    if best is None or written is None or size - best[1] < 5:return None
    e = best[1]; gain = (written - best[2])[e:]; gain = gain[gain != 0]; body = good[:e] & True; out = (level > need)[:e][body]
    if not len(out) or out.mean() < RANK:return None                          # a note that never stood out cannot be shown to stop
    return e if len(gain) >= 3 and (gain > 0).mean() >= RANK else None


def pitched(stem, others, role, notes, octave=False, ends=False):
    """notes: (start, stop, key) in seconds -> list of (keep, stop, undecided, key)."""
    bass = role == 'bass'; x = _partials(stem, bass)[0].astype('f') ** 2; y = _partials(others, bass)[0].astype('f') ** 2 if others is not None else np.zeros_like(x)
    if len(y) < len(x):y = np.pad(y, ((0, len(x) - len(y)), (0, 0)))
    y = y[:len(x)]; F = len(x); spans = []
    for a, b, k in notes:
        i = min(int(round(a * 100)), F - 5); spans.append((i, min(max(int(round(b * 100)), i + 5), F), k))
    free = np.ones(x.shape, bool); free[:, :28] = False; free[:, 100:] = False
    for a, b, k in spans:
        p = k + COVER; free[max(a - 10, 0):b + 60, p[p < KEYS]] = False
    bleed = 2 * leak(x, y, free) * y; x = np.maximum(x - bleed, 0)      # twice: note and bleed may add in phase
    keys = np.arange(21, 73) if bass else np.arange(28, 97); alive = list(range(len(notes))); moved = set()
    while True:
        J = _judge(x, bleed, [spans[i] for i in alive], keys); mean = lambda v, g: v[g].mean() if g.mean() > .3 else np.nan; stops = {}; rings = set()
        rank, level, need = (np.array([mean(j[c], j[3]) for j in J]) for c in range(3)); out = rank >= RANK
        # what a note of this part puts on each of its partials, and from that what a quiet note would show on the partials it has alone
        usual = np.array([np.nanmedian(e) if np.isfinite(e).sum() >= 3 else 0. for e in np.array([J[i][5] for i in np.flatnonzero(out)], float).reshape(-1, len(PARTIALS)).T])
        due = [j[4] @ usual for j in J]; expect = np.array([mean(d, j[3]) for d, j in zip(due, J)]); quiet = quiet_note(level / np.maximum(expect, 1e-12), out)
        if quiet is not None:      # a note written too long is asked only for the time it sounds; its end is read while it has the part's strongest partial alone
            stops = {i: e for i, j in enumerate(J) for e in [_end(j[1], j[2], due[i], j[3] & (j[4][:, usual.argmax()] > 0), 25 if bass else 16)] if e is not None}
            for i, e in stops.items():
                r, l, n, g = (v[:e] for v in J[i][:4]); rank[i], need[i], expect[i] = mean(r, g), mean(n, g), mean(due[i][:e], g)
        if octave:      # before anything is dropped: a note that belongs an octave down goes there, then everything is judged again
            down, rings = _octaves(x, [spans[i] for i in alive], [i for i in range(len(alive)) if alive[i] not in moved], quiet, usual, True)
            for i in down:a, b, k = spans[alive[i]]; spans[alive[i]] = (a, b, k - 12); moved.add(alive[i])
            if down:continue
        gone = {i for i in range(len(alive)) if quiet is not None and rank[i] < RANK and need[i] < quiet * expect[i]}
        gone -= rings
        dropped, _ = _octaves(x, [spans[i] for i in alive], [i for i in range(len(alive)) if np.isnan(rank[i])], quiet, usual, False); gone |= dropped
        if not gone:break
        alive = [k for i, k in enumerate(alive) if i not in gone]
    result = [(False, b, False, k) for _, b, k in notes]
    for i, k in enumerate(alive):
        a, b, _ = notes[k]; stop = b
        if ends and i in stops:stop = min(b, a + stops[i] * .01)
        result[k] = (True, stop, not (rank[i] >= RANK), spans[k][2])
    return result


def drums(stem, others, notes):
    """notes: (start, stop, key) -> list of (keep, stop, undecided, key). Which drum it is, is not judged: only that something is struck."""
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
    return [(not (quiet is not None and r < RANK and n < quiet), b, not r >= RANK, k) for (a, b, k), r, n in zip(notes, rank, need)]


def sounding(stem, others, role, notes, octave=False, ends=False):
    """stem, others: (samples, channels) at polyphony.RATE; notes (start, stop, key) in seconds. Per note (keep, stop, undecided, key).
    octave: a note whose stem sounds only the key an octave below goes there; ends: a pitched note ends where its pitch stops sounding."""
    if not notes:return []
    return drums(stem, others, notes) if role in UNPITCHED else pitched(stem, others, role, notes, octave, ends)
