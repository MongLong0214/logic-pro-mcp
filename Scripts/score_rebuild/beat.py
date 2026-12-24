"""Estimate the conducting pulse from the mix. Note timing always stays in source seconds."""
from __future__ import annotations

from bisect import bisect_right
from dataclasses import dataclass
from functools import cached_property
from itertools import accumulate

import numpy as np
from scipy.fft import irfft, rfft
from scipy.ndimage import gaussian_filter1d, median_filter
from scipy.signal import find_peaks

from .storage import require

PPQ = 960
HOPS = 200
INPUT_RATE = 12000


def quarters(meter):
    """Quarter notes in one bar of [numerator, denominator]."""
    over, under = meter
    return over * 4 // under if over * 4 % under == 0 else over * 4 / under


@dataclass(frozen=True)
class Clock:
    """One tempo (microseconds per quarter) per bar. meter: quarters in every bar, or (numerator, denominator) of each
    bar; a pickup is a short first bar."""
    tempi: tuple
    starts: tuple
    meter: int | tuple = 4

    @classmethod
    def make(cls, tempi, meter=4):
        require(tempi and all(type(t) is int and 200000 <= t <= 2000000 for t in tempi), "invalid_tempo")
        if type(meter) is not int:
            meter = tuple(tuple(m) for m in meter)
            require(len(meter) == len(tempi) and all(
                len(m) == 2 and all(type(v) is int for v in m) and 1 <= m[0] <= 16 and m[1] in (2, 4, 8) for m in meter),
                "invalid_meter")
            if set(meter) in ({(3, 4)}, {(4, 4)}):
                meter = meter[0][0]
        require(type(meter) is tuple or meter in (3, 4), "invalid_meter")
        widths = [meter] * len(tempi) if type(meter) is int else map(quarters, meter)
        times = [0.]
        for us, width in zip(tempi, widths):
            times.append(times[-1] + us * width * .000001)
        return cls(tuple(tempi), tuple(times), meter)

    @cached_property
    def meters(self):
        """(numerator, denominator) of each bar."""
        return ((self.meter, 4),) * len(self.tempi) if type(self.meter) is int else self.meter

    @cached_property
    def bars(self):
        """First tick of each bar, and the end."""
        return tuple(accumulate((int(quarters(m) * PPQ) for m in self.meters), initial=0))

    @property
    def bpm(self):
        """Mean tempo in quarter notes per minute."""
        return 60. * self.end / PPQ / self.starts[-1]

    @property
    def end(self):
        return self.bars[-1]

    def bar_at(self, tick):
        return min(bisect_right(self.bars, tick), len(self.tempi)) - 1

    def tick(self, seconds):
        require(0 <= seconds <= self.starts[-1] + 1e-6, "outside_recording")
        i = min(len(self.tempi) - 1, bisect_right(self.starts, seconds) - 1)
        frac = (seconds - self.starts[i]) * PPQ * 1e6 / self.tempi[i]
        return self.bars[i] + 2 * round(frac / 2)

    def seconds(self, tick):
        require(0 <= tick <= self.end, "outside_recording")
        i = self.bar_at(tick)
        return self.starts[i] + ((tick - self.bars[i]) / PPQ) * self.tempi[i] * .000001


def novelty(x):
    n = 512
    hop = INPUT_RATE // HOPS
    bands = [1, 5, 13, 31, 87, 173]
    frames = np.lib.stride_tricks.sliding_window_view(
        np.pad(x, ((n // 2, n // 2 - 1), (0, 0))), n, axis=0)[::hop]
    w = np.hanning(n).astype("float32")
    values = []
    for a in range(0, len(frames), 384):
        spec = np.abs(rfft(frames[a:a + 384] * w, axis=-1)).sum(axis=1)
        values.append(np.add.reduceat(spec, bands, axis=1))
    levels = np.concatenate(values)
    scales = np.maximum(1.e-5, np.percentile(levels, 97, axis=0))
    log = np.log1p(12 * levels / scales)
    rise = np.maximum(0., log - np.pad(log, ((3, 0), (0, 0)))[:-3])
    envelope = np.maximum(0., rise.mean(axis=1) - median_filter(rise.mean(axis=1), 33))
    return gaussian_filter1d(envelope, 1.15)


def _pulse(curve):
    n = len(curve)
    lags = np.arange(56, 211)
    if n < 5 * HOPS or not np.any(curve):
        return HOPS * .5, 4
    ac = irfft(abs(rfft(curve, 2 * n)) ** 2, 2 * n)[:n]
    ac /= np.maximum(n * .55, n - np.arange(n))
    ac /= max(1e-12, ac[0])
    smooth = gaussian_filter1d(ac, 1.2)
    def lag(t):
        return np.interp(t, np.arange(n), smooth, right=0.)
    primary = lag(lags)
    scores = []
    for meter in (4, 3):
        periodic = (primary + .52 * lag(2 * lags) + .37 * lag(3 * lags)
                    + .45 * lag(meter * lags) + .15 * lag(2 * meter * lags))
        # Check whether the shorter pulse really has subdivisions. Penalize the
        # octave error where the entire recording would have empty off-beats.
        periodic -= .81 * lag(lags * .5) + .31 * lag(lags / 3.)
        periodic *= np.exp(-.20 * np.log2(lags / 109.) ** 2)
        if meter == 3:
            periodic *= .94
        scores.append(periodic)
    which, index = np.unravel_index(np.argmax(scores), (2, len(lags)))
    period = int(lags[index])
    # Refine with nearby multi-beat maxima without rounding the quarter-note duration.
    trials = np.linspace(period - 1.4, period + 1.4, 141)
    strength = sum(lag(trials * k) / (1 + .025 * k) for k in range(1, min(25, int(n / period))))
    return float(trials[int(np.argmax(strength))]), (4, 3)[which]


def infer(x):
    """Construct one tempo per measured bar; preserve the elapsed time even on sparse intros."""
    require(x.ndim == 2 and x.shape[1] == 2 and len(x) > 0 and np.isfinite(x).all(), "bad_mix")
    curve = novelty(x)
    pulse, meter = _pulse(curve)
    duration = len(x) / INPUT_RATE
    hits = find_peaks(curve, distance=max(2, round(.27 * pulse)),
                      prominence=max(1e-6, np.percentile(curve, 95) * .40))[0]
    # Estimate drift from robust local differences, never from candidate bounces.
    first, last, hops = [], [], []
    for i, v in enumerate(hits):
        for k in (2, 4, 8):
            target = v + k * pulse
            pos = int(np.searchsorted(hits, target))
            for j in (pos - 1, pos):
                if j > i and j < len(hits) and abs(hits[j] - target) < .115 * pulse:
                    first.append(v)
                    last.append(hits[j])
                    hops.append((hits[j] - v) / k)
    middle = .5 * (np.array(first) + np.array(last))
    hops = np.asarray(hops)
    position = 0.
    tempi = []
    while position < duration * HOPS:
        center = position + meter * pulse / 2
        local = hops[np.abs(middle - center) < 8 * pulse]
        nominal = pulse if len(local) < 7 else .25 * pulse + .75 * float(np.median(local))
        step = int(round(nominal * 1e6 / HOPS))
        # Avoid adding a full silent measure for a fraction of a tick.
        if (0 < duration * HOPS - (position + meter * step * HOPS / 1e6) < .035 * pulse):
            step = int(np.ceil((duration * HOPS - position) * 1e6 / (HOPS * meter)))
        tempi.append(step)
        position += meter * step * HOPS / 1e6
        if abs(position / HOPS - duration) < 1e-9:
            break
    return Clock.make(tempi, meter)
