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
HOP_S, RATIO = HOP / SR, 1.15     # the pairs tried: hold in steps of one window hop, release in steps of 15 %
HOLDS = np.arange(173) * HOP_S; RELEASES = .01 * RATIO ** np.arange(44)      # 0 .. 2 s, 10 ms .. 4 s
FIRST = [(i, j) for i in (0, 5, 10, 21, 43, 86, 172) for j in range(1, 44, 6)]
SEE = np.arange(1, 16) / 16 - .5; SEEN = np.hanning(17)[1:-1] ** 2 / (np.hanning(17) ** 2).sum()    # the window, as it weighs power


def bands(x):
    f = np.lib.stride_tricks.sliding_window_view(np.pad(x, N // 2), N)[::HOP]; p = np.abs(np.fft.rfft(f * np.hanning(N))) ** 2
    e = np.unique(np.round(np.geomspace(1, p.shape[1], BANDS + 1)).astype(int)); return np.add.reduceat(p, e[:-1], axis=1)


def level(t, hold, release):
    """Power of a note at time t after its written end, seen through the 23 ms window."""
    e = -20 * np.maximum(t[..., None] + SEE * N / SR - np.asarray(hold)[..., None], 0) / release
    return np.where(e > -STEPS, 10 ** (e / 10), 0.) @ SEEN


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
        H = self.P.sum(0) if total else np.zeros_like(self.S)   # where the part itself could sound, held on; elsewhere there is only bleed
        use = (H > H.max(1, keepdims=True) * 10 ** -(REACH / 10)) & (H > 0)
        self.t, self.f = np.nonzero(use); self.Q = self.P[:, use].astype('f'); self.s = np.log(self.S[use] + 1e-14).astype('f')
        self.quiet = np.log(np.percentile(self.S, 5, axis=0) + 1e-12); self.cells = np.bincount(self.block[self.t], minlength=self.block.max() + 1).astype(float)
        self.done = {}; self.side = {}

    def loss(self, i, j, rounds=200):
        """Summed dB distance per block at the pair (HOLDS[i], RELEASES[j]). The note levels and the floor of each band are the ones
        that make this same distance smallest, so that no pair looks worse only because its side unknowns are not there yet."""
        if (i, j) in self.done:return self.done[i, j]
        X = self.Q * level(self.T, np.minimum(HOLDS[i], np.maximum(self.C, 0)), RELEASES[j]).astype('f')[:, self.t]
        if self.side:lg, lf = self.side[min(self.side, key=lambda k: (abs(k[0] - i) / 3 + abs(k[1] - j), k))]
        else:lg, lf = np.full(len(X), np.log(self.S.sum() / max(self.P.sum(), 1e-20))), self.quiet
        F = len(self.quiet); cap = CAP * np.log(10) / 10; last = np.inf; best = None
        for n in range(rounds):
            G = np.exp(lg).astype('f'); fl = np.exp(lf).astype('f')[self.f]; M = G @ X + fl + 1e-14; d = self.s - np.log(M); a = np.abs(d); now = float(np.minimum(a, cap).sum())
            if best is None or now < best[0]:best = now, a, lg, lf
            if n % 10 == 9:
                if last - best[0] < 1e-4 * best[0]:break
                last = best[0]
            w = (a < cap) / np.maximum(a, .1) / M; wd = w * d      # each unknown moves by the weighted mean of the dB it is off
            lg = lg + (X @ wd) * G / ((X @ w) * G + 1e-6); lf = lf + np.bincount(self.f, wd * fl, F) / (np.bincount(self.f, w * fl, F) + 1e-6)
        self.side[i, j] = best[2:]; self.done[i, j] = np.bincount(self.block[self.t], np.minimum(best[1], cap) * 10 / np.log(10), len(self.cells)); return self.done[i, j]

    def best(self):return min(self.done, key=lambda k: (self.done[k].sum(), k))

    def open(self, draws):
        """The pairs the data do not exclude: drawing the quarter bars again, a pair is out when the best one beats it in 9 of 10 draws."""
        K = list(self.done); L = np.array([self.done[k] for k in K]); d = (L - self.done[self.best()]) @ draws.T
        return [k for k, x in zip(K, (d > 0).mean(1)) if x < .9]


def read(play_held, stem, clock, rows, spans, draws=200):
    """dict(hold, release, why, ...). hold: seconds, 'held' (longer than can be read) or None; release: seconds or None."""
    E = Reading(play_held, stem, clock, rows, spans); r = dict(notes=E.count, hold=None, release=None)
    if E.count < NOTES:return dict(r, why='fewer than 5 notes in the search bars')
    n = len(E.cells); rng = np.random.default_rng(1749); D = np.array([np.bincount(rng.integers(n, size=n), minlength=n) for _ in range(draws)], float)

    def around(pairs, step):
        new = {(i + a * step, j + b * max(step // 2, 1)) for i, j in pairs for a in (-1, 0, 1) for b in (-1, 0, 1)} - set(E.done)
        new = sorted(k for k in new if 0 <= k[0] < len(HOLDS) and 0 <= k[1] < len(RELEASES))
        for k in new:E.loss(*k)
        return bool(new)

    def spread():
        o = E.open(D); h = [HOLDS[i] for i, _ in o]; q = [RELEASES[j] for _, j in o]; b = HOLDS[E.best()[0]]
        return o, min(h), max(h), min(q), max(q), max(h) - min(h) <= max(.06, .25 * b), max(q) / min(q) <= 1.5 or max(q) <= SHORT
    for k in FIRST:E.loss(*k)
    around(E.open(D), 8)                       # every place still open, then down to the best pair
    for step in (8, 4, 2, 1):
        while around([E.best()], step):pass
    for step in (4, 2, 1):                     # then outwards until all that stays open is known, or neither value can be settled
        while True:
            o, h0, h1, q0, q1, hold, release = spread()
            if not (hold or release) or not around(o, step):break
    o, h0, h1, q0, q1, hold, release = spread(); i, j = E.best(); h, q = float(HOLDS[i]), float(RELEASES[j])
    r.update(holdRange=[float(h0), float(h1)], releaseRange=[float(q0), float(q1)], distance=float(E.done[i, j].sum() / E.cells.sum()), why='', best=[h, q], tried=len(E.done))
    if h1 >= HOLDS[-1] and hold:return dict(r, hold='held', why='the stem holds as long as can be read; release not readable')
    if hold:r['hold'] = h
    if release and q1 < RELEASES[-1]:r['release'] = q
    if r['hold'] is None or r['release'] is None:r['why'] = 'the search bars do not settle it'
    return r
