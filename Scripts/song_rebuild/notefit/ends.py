"""How long a part's notes really last, read from its stem: hold (seconds past the written end) and release (seconds per 20 dB).

The exact Sampler (notefit/sampler.py) gives the sound of every note held on. With one hold and one release for the part, each note
keeps its level until the written end + hold and then falls 20 dB per release time; the powers of all notes add. The pair that explains
the stem's search bars is read, with the level of each note as a side unknown. The song's score plays no part. What the bars do not
settle is None, and the part keeps its written length or its original release."""
import numpy as np
from stock_trials import RATE as SR
from notefit.sampler import STEPS

N, HOP, BANDS = 512, 256, 48      # 23 ms windows, 12 ms apart
NOTES, CAP, REACH, SHORT = 5, 12., 25., .025
HOLDS = np.array([0, .06, .12, .25, .5, 1., 2.])
RELEASES = np.array([.01, .025, .06, .15, .4, 1., 2.5])


def bands(x):
    f = np.lib.stride_tricks.sliding_window_view(np.pad(x, N // 2), N)[::HOP]; p = np.abs(np.fft.rfft(f * np.hanning(N))) ** 2
    e = np.unique(np.round(np.geomspace(1, p.shape[1], BANDS + 1)).astype(int)); return np.add.reduceat(p, e[:-1], axis=1)


def level(t, hold, release):
    """Power of a note at time t after its written end, seen through the 23 ms window."""
    s = np.linspace(-.5, .5, 7) * N / SR * .6; e = -20 * np.maximum(t[..., None] + s - np.asarray(hold)[..., None], 0) / release
    return np.mean(np.where(e > -STEPS, 10 ** (e / 10), 0.), -1)


class Reading:
    def __init__(self, play_held, stem, clock, rows, spans):
        """play_held(row, start, stop): the note alone, held on, at the scorer's rate."""
        self.S, self.P, self.T, self.C, self.block = [], [], [], [], []; n = 0; near = []; bar = clock.bar
        for a, b in spans:
            near.append([r for r in sorted(rows) if clock.seconds(r[0]) < b and clock.seconds(r[1]) > a - 2])
        self.count = sum(any(a <= clock.seconds(r[0]) < b for a, b in spans) for r in rows)
        total = sum(map(len, near))
        for (a, b), notes in zip(spans, near):
            i, j = int(a * SR), int(b * SR); S = bands(stem[i:j]); t = np.arange(len(S)) * HOP / SR + a
            P = np.zeros((total,) + S.shape); T = np.zeros((total, len(S))); C = np.full((total, len(S)), np.inf)
            for m, r in enumerate(notes):
                P[n + m] = bands(play_held(r, a, b)[:j - i])[:len(S)]; T[n + m] = t - clock.seconds(r[1])
                again = [q[0] for q in rows if q[2] == r[2] and q[0] > r[0]]
                if again:C[n + m] = clock.seconds(min(again)) - clock.seconds(r[1])
            n += len(notes); self.S.append(S); self.P.append(P); self.T.append(T); self.C.append(C); self.block.append(np.floor((t - a) / .8).astype(int) + 1000 * len(self.block))
        self.S = np.concatenate(self.S); self.P = np.concatenate(self.P, 1); self.T = np.concatenate(self.T, 1); self.C = np.concatenate(self.C, 1)
        self.block = np.unique(np.concatenate(self.block), return_inverse=True)[1]
        self.quiet = np.percentile(self.S, 5, axis=0) + 1e-12; self.done = {}
        H = self.P.sum(0) if total else np.zeros_like(self.S)   # where the part itself could sound, held on; elsewhere there is only bleed
        self.use = (H > H.max(1, keepdims=True) * 10 ** -(REACH / 10)) & (H > 0)

    def loss(self, hold, release, rounds=12):
        """Per block: (summed dB distance, cells)."""
        k = round(float(hold), 4), round(float(release), 5)
        if k in self.done:return self.done[k]
        X = self.P * level(self.T, np.minimum(hold, np.maximum(self.C, 0)), release)[..., None]; g = np.ones(len(X)); f = self.quiet.copy(); S = self.S
        tot = X.sum((1, 2)) + 1e-20; M = np.tensordot(g, X, 1); g *= S.sum() / max(M.sum(), 1e-20)
        for _ in range(rounds):
            R = S / (np.tensordot(g, X, 1) + f + 1e-14); g *= np.tensordot(X, R, 2) / tot; f *= np.minimum(R.mean(0), 1.5)
        M = np.tensordot(g, X, 1) + f; use = self.use
        d = np.minimum(np.abs(10 * np.log10((S + 1e-14) / (M + 1e-14))), CAP) * use; n = self.block.max() + 1
        self.done[k] = np.bincount(self.block, d.sum(1), n), np.bincount(self.block, use.sum(1).astype(float), n); return self.done[k]

    def best(self, w=None):
        w = 1 if w is None else w; return min(self.done, key=lambda k: float((w * self.done[k][0]).sum() / max((w * self.done[k][1]).sum(), 1)))


def read(play_held, stem, clock, rows, spans, draws=200):
    """dict(hold, release, why, ...). hold: seconds, 'held' (longer than can be read) or None; release: seconds or None."""
    E = Reading(play_held, stem, clock, rows, spans); r = dict(notes=E.count, hold=None, release=None)
    if E.count < NOTES:return dict(r, why='fewer than 5 notes in the search bars')
    for h in HOLDS:
        for q in RELEASES:E.loss(h, q)
    for width in (1.6, 1.3, 1.15, 1.07):      # finer and finer around the best pair, each step until it stays
        for _ in range(6):
            h, q = E.best(); step = max(h * (width - 1), .01)
            for a in (-1, 0, 1):
                for b in (-1, 0, 1):E.loss(max(h + a * step, 0), min(max(q * width ** b, .01), 4))
            if E.best() == (h, q):break
    h, q = E.best(); rng = np.random.default_rng(1749); n = E.block.max() + 1
    p = np.array([E.best(np.bincount(rng.integers(n, size=n), minlength=n)) for _ in range(draws)])
    (h0, h1), (q0, q1) = (np.percentile(p[:, i], [10, 90]) for i in (0, 1)); a, b = E.done[h, q]
    r.update(holdRange=[float(h0), float(h1)], releaseRange=[float(q0), float(q1)], distance=float(a.sum() / b.sum()), why='', best=[h, q])
    if h >= HOLDS[-1]:return dict(r, hold='held', why='the stem holds as long as can be read; release not readable')
    if h1 - h0 <= max(.06, .25 * h):r['hold'] = h
    if (q1 / q0 <= 1.5 or q1 <= SHORT) and q < 4:r['release'] = q
    if r['hold'] is None or r['release'] is None:r['why'] = 'the search bars do not settle it'
    return r
