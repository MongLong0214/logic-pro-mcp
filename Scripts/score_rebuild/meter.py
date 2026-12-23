"""Estimate beat phase, meter and expressive tempo from audio only."""
from functools import lru_cache
import hashlib
import json
from itertools import groupby
import os
from pathlib import Path

import numpy as np
from scipy.signal import find_peaks

from . import beat
from .storage import data, require

# Beat This! (CPJKU, MIT), small0 and its log-mel front end.
# Conversion revision 0d66b58ee1b3b42ec5e82334949626295f3ed82b.
NETWORKS = {
    "beat_this_small0.onnx": "53fda6e96afae7f44d898fa5f020272eda967a92839306bf7a3d0898fb8a0d9a",
    "logmel.onnx": "f5afa499f5a42b05ea89a214561170cd4b76f92d67d3227f7c9833e8d79bbb43",
}
RATE = 22050
HOP = 441


@lru_cache(maxsize=2)
def _cpu(name):
    import onnxruntime as ort
    require(name in NETWORKS and os.environ.get("LPM_MODEL_DIR"), "models_unavailable")
    blob = data(Path(os.environ["LPM_MODEL_DIR"]) / name, 16 << 20)
    require(hashlib.sha256(blob).hexdigest() == NETWORKS[name], "model_digest")
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    options.inter_op_num_threads = 1
    options.enable_mem_pattern = False
    return ort.InferenceSession(blob, sess_options=options, providers=["CPUExecutionProvider"])


def likelihood(x):
    """Use context on both sides and strip precisely the overlap of each window."""
    require(x.ndim == 2 and x.shape[1] == 2 and len(x) and np.isfinite(x).all(), "bad_mix")
    mono = x.mean(axis=1, dtype=np.float32)
    if np.mean(mono * mono) < .19 * np.mean(x * x):
        mono = x[:, int(np.argmax(np.mean(x * x, axis=0)))].astype("float32")
    size, radius = 1100, 160
    mel = _cpu("logmel.onnx")
    model = _cpu("beat_this_small0.onnx")
    whole = (len(mono) + HOP - 1) // HOP
    result = []
    for i in range(0, whole, size):
        start, stop = max(0, i - radius), min(whole, i + size + radius)
        window = mono[start * HOP:stop * HOP]
        if len(window) < 5 * RATE:
            window = np.pad(window, (0, 5 * RATE - len(window)))
        bands, = mel.run(["mel"], {"audio": window[None]})
        values = model.run(["beat_logits", "downbeat_logits"], {"mel": bands[None]})
        matrix = np.vstack(values)
        result.append(matrix[:, i - start:i - start + min(whole - i, size)])
    field = np.concatenate(result, axis=1)
    require(field.shape == (2, whole) and np.isfinite(field).all(), "meter_shape")
    return field


def peaks(values):
    ids = find_peaks(np.pad(values, 1, constant_values=-100.), height=-.8, distance=10)[0] - 1
    return ids.astype(int)


def pulse_path(field):
    """Dynamic program over all frames, not just detected peaks. Fill weak or absent pulses."""
    a, b = field.astype("float64")
    observations = peaks(a)
    intervals = np.diff(observations)
    intervals = intervals[(intervals >= 13) & (intervals <= 78)]
    if len(intervals) < 7:
        return None
    # Count rhythmically consistent intervals. A brief fill at double time
    # must not shift the phase of every measure after the fill.
    center = float(np.median(intervals))
    main = intervals[np.abs(intervals - center) < .16 * center]
    if len(main) < .35 * len(intervals):
        return None
    pulse = float(np.mean(main))
    lo, hi = int(np.floor(pulse * .75)), int(np.ceil(pulse * 1.29))
    permitted = np.arange(lo, hi + 1)
    cost = 64. * np.log(permitted / pulse) ** 2
    likelihood = 4. / (1. + np.exp(-np.clip(a, -35., 35.))) - .80
    likelihood += 1. / (1. + np.exp(-np.clip(b, -35., 35.)))
    history = np.zeros(len(a), dtype=int)
    value = np.full(len(a) + hi, -1.e6)
    for t in range(len(a)):
        candidates = value[t:t + len(permitted)] - cost[::-1]
        which = int(np.argmax(candidates))
        if t < pulse and candidates[which] < 0.:
            value[t + hi] = likelihood[t]
            history[t] = -1
        else:
            value[t + hi] = candidates[which] + likelihood[t]
            history[t] = t - hi + which
    start = len(a) - int(round(pulse))
    k = start + int(np.argmax(value[hi + start:]))
    selected = []
    while k >= 0:
        local = a[max(0, k - 1):k + 2]
        delta = 0.
        if len(local) == 3 and local[1] > max(local[0], local[2]):
            delta = .5 * (local[2] - local[0]) / (2 * local[1] - local[0] - local[2])
        selected.append((k + float(delta), b[k]))
        k = history[k]
    selected.reverse()
    if len(selected) < 8:
        return None
    times, strength = np.array(selected).T
    # Prefer regularly spaced downbeat activations over a cluster of spurious
    # local maxima near the same beat. Account for fewer bars in common time.
    weights = np.clip(.45 + .12 * strength, 0., 1.)
    choices = []
    for size in (4, 3):
        for shift in range(size):
            here = np.arange(len(times)) % size == shift
            gain = np.mean(weights[here]) - np.mean(weights[~here])
            choices.append((gain + (.065 if size == 4 else 0.), size, shift))
    quality, meter, phase = max(choices)
    if quality < .1:
        meter, phase = 4, 0
    return times / 50., pulse / 50., meter, phase


def steady_grid(times, duration, meter):
    """Return a constant click only if most high-resolution beats land on it."""
    if len(times) < 24:
        return None
    ticks = np.arange(len(times), dtype=np.float64)
    good = np.ones(len(times), dtype=bool)
    for _ in range(6):
        if np.sum(good) < .44 * len(times):
            return None
        period, offset = np.polyfit(ticks[good], times[good], 1)
        residuals = np.abs(times - ticks * period - offset)
        good = residuals <= max(.010, 2. * float(np.median(residuals)))
    if abs(offset) > .045 or np.median(residuals) > .009 or np.quantile(residuals, .70) > .025:
        return None
    rounded = round(60. / period)
    if 30 <= rounded <= 300:
        proposed = 60. / rounded
        deviation = np.abs(times - ticks * proposed)
        if np.median(deviation) < .012 and np.quantile(deviation, .70) < .026:
            period = proposed
    count = int(np.ceil(duration / (period * meter) - 1.e-5))
    us = round(period * 1.e6)
    if count * meter * us < duration * 1.e6:
        us = int(np.ceil(duration * 1.e6 / (count * meter)))
    return beat.Clock.make([us] * count, meter)


def fit(field, duration):
    """Preserve the pickup, keep the time origin fixed, and extend the grid over the release."""
    require(field.ndim == 2 and field.shape[0] == 2 and np.isfinite(field).all()
            and duration > 0, "bad_probabilities")
    path = pulse_path(field)
    if path is None:
        return None
    times, pulse, meter, phase = path
    fixed = steady_grid(times, duration, meter)
    if fixed is not None and phase == 0:
        return fixed
    duration_bar = pulse * meter
    downbeats = times[phase::meter]
    downbeats = downbeats[downbeats > .58 * duration_bar]
    if not len(downbeats):
        return None
    if downbeats[0] > 1.36 * duration_bar:
        width = int(round(downbeats[0] / duration_bar))
        downbeats = np.r_[np.arange(1, width) * downbeats[0] / width, downbeats]
    # Distribute a late pickup over the first few measures instead of creating
    # a tempo jump. The actual notes are never snapped to the click.
    offsets = downbeats.copy()
    excess = offsets[0] - duration_bar
    if abs(excess) >= .15 * duration_bar:
        n = min(4, len(offsets))
        offsets[:n] -= np.linspace(.75, 0., n) * excess
    steps = np.diff(np.r_[0., offsets])
    nominal = float(np.median(steps[-min(4, len(steps)):]))
    if np.min(steps) < .20 * meter or np.max(steps) > 2. * meter:
        return None
    target = [0.] + [float(t) for t in offsets if t < duration]
    while target[-1] < duration - 1.e-8:
        if len(target) > 1 and duration - target[-1] <= nominal * .016:
            target[-1] = duration
        else:
            target.append(target[-1] + nominal)
    us = []
    for a, b in zip(target, target[1:]):
        us.append(int(round((b - a) * 1e6 / meter)))
    if sum(us) * meter < duration * 1e6:
        us[-1] += int(np.ceil(duration * 1e6 / meter - sum(us)))
    return beat.Clock.make(us, meter)


# The bar model: a song is a pickup and then bars of three kinds, each with its own length in frames of 20 ms. The kind "three" is a bar of 3/4 or
# 6/8: the network marks its beats in thirds, in halves, in eighths, or now one now the other; which it is, the accents of the recording say.
KINDS = (4, 3, 2)
QUARTER = 14, 60                          # frames of a quarter: 214 to 50 per minute
MARK, DOWN = (-3., 5.), (-4., 5.)         # the network's logits count only within these bounds
DRIFT, TURN, HALF_BAR = 400., 6., 3.      # cost of a slow change of tempo (times log ratio squared), of a sudden one or a new metre (both at once: twice), of each bar of 2/4


def harmony(x):
    """How much the notes of the second after a frame differ from those of the second before, above what is usual: chords change on bar
    lines. x: the mix at RATE."""
    n, reach = 4096, 60
    mono = np.pad(x.mean(axis=1), (n // 2, n // 2 + HOP))
    frames = np.lib.stride_tricks.sliding_window_view(mono, n)[::HOP]
    f = np.fft.rfftfreq(n, 1 / RATE)
    use = (f > 55) & (f < 2000)
    tone = np.zeros((use.sum(), 12), "f")
    tone[np.arange(use.sum()), np.rint(12 * np.log2(f[use] / 440)).astype(int) % 12] = 1
    with np.errstate(all="ignore"):         # numpy on Apple's BLAS reports faults of a float32 product that are not there
        chroma = np.concatenate([np.sqrt(np.abs(np.fft.rfft(frames[i:i + 512] * np.hanning(n).astype("f"), axis=1)[:, use]) @ tone)
                                 for i in range(0, len(frames), 512)])
    require(np.isfinite(chroma).all(), "bad_mix")
    total = np.cumsum(np.pad(chroma, ((reach + 1, reach), (0, 0))), axis=0)
    before, after = total[reach:-reach - 1] - total[:-2 * reach - 1], total[2 * reach + 1:] - total[reach:-reach - 1]
    before, after = before[:len(chroma)], after[:len(chroma)]
    same = np.sum(before * after, axis=1) / np.maximum(1e-9, np.linalg.norm(before, axis=1) * np.linalg.norm(after, axis=1))
    value = np.where(np.minimum(np.linalg.norm(before, axis=1), np.linalg.norm(after, axis=1)) > 1e-6, 1 - same, 0.)
    return 3. * np.clip(value / max(1e-9, np.percentile(value, 95)), 0, 1) - 1.


class _Bars:
    """Log odds of every bar line, beat and bar length, and the best sequence of bars under them."""

    def __init__(self, field, curve, change):
        self.size = field.shape[1]
        wide = np.max([np.pad(field, ((0, 0), (1, 1)), constant_values=-9.)[:, i:i + self.size] for i in range(3)], axis=0)
        room = 4 * QUARTER[1] + 2
        self.beat, self.down = (np.pad(np.clip(v, *lim), (0, 2 * room)) for v, lim in zip(wide, (MARK, DOWN)))
        self.down[:self.size] += change[:self.size]
        # onsets of the recording, 200 a second, as a share of its strong ones
        at = np.clip(np.arange(self.size + 2 * room) * 4, 0, None)
        curve = np.max([np.pad(curve, (i, 2 - i)) for i in range(3)], axis=0)
        self.onset = np.where(at < len(curve), np.minimum(1., curve[np.minimum(at, len(curve) - 1)] / max(1e-9, np.percentile(curve, 95))), 0.)
        self.kind = np.concatenate([np.full(k * (QUARTER[1] - QUARTER[0]) + 1, i) for i, k in enumerate(KINDS)])
        self.length = np.concatenate([np.arange(k * QUARTER[0], k * QUARTER[1] + 1) for k in KINDS])

    def score(self, t):
        """Every bar that may start at t."""
        n = self.length
        def at(x, over, under):return x[t + np.rint(n * over / under).astype(int)]
        four = at(self.beat, 1, 4) + at(self.beat, 2, 4) + at(self.beat, 3, 4)
        thirds = at(self.beat, 1, 3) + at(self.beat, 2, 3)
        # two beats are a bar of 6/8 only as far as the recording splits them in three
        split = np.mean([at(self.onset, i, 6) for i in (1, 2, 4, 5)], axis=0) - np.maximum(at(self.onset, 1, 4), at(self.onset, 3, 4))
        half = at(self.beat, 1, 2)
        three = np.maximum(thirds, half + np.clip(8. * split, -9., 3.) - 2.)
        three = np.maximum(three, thirds + half + at(self.beat, 1, 6) + at(self.beat, 5, 6))
        return self.beat[t] + self.down[t] + np.choose(self.kind, [four, three, half - HALF_BAR])

    def best(self):
        """[(first frame, kind, frames)] of the bars from the first bar line on."""
        reach, n = len(self.length), self.length
        end = self.size + int(n.max()) + 1
        value = np.full((end, reach), -np.inf)              # best song whose next bar line is here, by the bar before it
        back = np.full((end, reach), -1, dtype=np.int32)
        near = []                                           # bars of the same kind up to 6 % shorter or longer
        for step in range(-14, 15):
            j = np.arange(reach) + step
            ok = (j >= 0) & (j < reach)
            j = np.clip(j, 0, reach - 1)
            ratio = np.log(n[j] / n)
            near.append((j, np.where(ok & (self.kind[j] == self.kind) & (abs(ratio) < .06), DRIFT * ratio ** 2, np.inf)))
        index, cost = np.array([j for j, _ in near]), np.array([c for _, c in near])
        quarter = n / np.array(KINDS)[self.kind]
        groups = [np.flatnonzero(self.kind == k) for k in range(len(KINDS))]
        even = np.array([[group[np.argmin(abs(quarter[group] - q))] for q in quarter] for group in groups])     # the other metre at the same tempo
        for t in range(self.size):
            here = value[t]
            top = np.argmax(here)
            # The song can start here: beats that lead up to this bar line are its pickup.
            start = np.zeros(reach)
            total = np.zeros(reach)
            for k in range(1, 4):
                p = np.rint(t - k * quarter).astype(int)
                total = np.where((p >= 0) & (k < np.array(KINDS)[self.kind]), total + self.beat[np.maximum(p, 0)], -np.inf)
                start = np.maximum(start, total)
            best, source = start, np.full(reach, -2)
            if here[top] > -np.inf:
                smooth = here[index] - cost
                which = np.argmax(smooth, axis=0)
                smooth = smooth[which, np.arange(reach)]
                sudden = np.array([group[np.argmax(here[group])] for group in groups])[self.kind]
                same = even[np.argmax(here[even], axis=0), np.arange(reach)]
                for v, s in ((smooth, index[which, np.arange(reach)]), (here[sudden] - TURN, sudden), (here[same] - TURN, same),
                             (here[top] - 2 * TURN, top)):
                    source = np.where(v > best, s, source)
                    best = np.maximum(best, v)
            total = best + self.score(t)
            to = t + n
            better = total > value[to, np.arange(reach)]
            value[to[better], np.arange(reach)[better]] = total[better]
            back[to[better], np.arange(reach)[better]] = source[better]
        t, state = np.unravel_index(np.argmax(np.where(np.arange(end)[:, None] >= self.size, value, -np.inf)), value.shape)
        bars = []
        while state >= 0:
            t, state, was = t - n[state], back[t, state], state
            bars.append((int(t), KINDS[self.kind[was]], int(n[was])))
        return bars[::-1]


def _peak(values, t):
    """The top of the beat nearest to frame t, between frames, or None."""
    i = max(1, int(round(t)) - 2)
    here = values[i:i + 5]
    if len(here) < 5 or here.max() < 0:
        return None
    i += int(np.argmax(here))
    a, b, c = values[i - 1:i + 2] if i + 1 < len(values) else (0, 0, 0)
    return i + (.5 * (c - a) / (2 * b - a - c) if b > max(a, c) else 0.) if abs(i - t) <= 2 else None


def _accents(bars, grid):
    """(numerator, denominator) of each bar. A run of bars in three is 6/8 when the network counts its
    eighths, or the recording stresses the middle of the bars more than their thirds."""
    result = []
    for kind, run in groupby(bars, key=lambda b: b[1]):
        run = list(run)
        def mean(x, share):return np.mean([x[int(round(t + n * share))] for t, _, n in run])
        eighths = mean(grid.beat, 1 / 6) > 0 and mean(grid.beat, 5 / 6) > 0
        metre = (2, 4) if kind == 2 else (4, 4) if kind == 4 else \
            (6, 8) if eighths or mean(grid.onset, 1 / 2) > .5 * (mean(grid.onset, 1 / 3) + mean(grid.onset, 2 / 3)) else (3, 4)
        result += [metre] * len(run)
    return result


def _lines(bars, metres, beats):
    """Bar lines in seconds. Where the beats keep one tempo for four bars or more the lines are its straight line, else each bar keeps its own."""
    count = len(bars)
    lines = np.array([t for t, _, _ in bars] + [bars[-1][0] + bars[-1][2]], float)
    out, i = lines.copy(), 0
    while i < count:
        j = i + 1
        while j < count and metres[j] == metres[i]:
            x = np.arange(j - i + 2)
            if np.abs(np.polyval(np.polyfit(x, lines[i:j + 2], 1), x) - lines[i:j + 2]).max() > 2.5:
                break
            j += 1
        if j - i >= 4:
            step = np.polyfit(np.arange(j - i + 1), lines[i:j + 1], 1)
            n = bars[i][1]
            points = [(b + k / n, p) for b in range(j - i) for k in range(n) if (p := _peak(beats, np.polyval(step, b + k / n))) is not None]
            if len(points) >= 8:
                x, y = np.array(points).T
                step = np.polyfit(x, y, 1)
                step[1] += np.median(y - np.polyval(step, x))
            out[i:j] = np.polyval(step, np.arange(j - i))
            if j == count:
                out[j] = np.polyval(step, j - i)
        i = j
    return out / 50.


def _clock(lines, metres, duration):
    """The bar lines as a clock from 0 to the end of the recording: what comes before the first line is a short bar, a pickup."""
    widths = [beat.quarters(m) for m in metres]
    lines, metres = list(lines), list(metres)
    first = (lines[1] - lines[0]) / widths[0]
    while lines[0] > (widths[0] + .25) * first:
        lines.insert(0, max(0., lines[0] - widths[0] * first))
        metres.insert(0, metres[0])
        widths.insert(0, widths[0])
    eighths = int(round(lines[0] / first * 2))
    if eighths >= 2 * widths[0]:
        lines[0:0], metres[0:0], widths[0:0] = [0.], [metres[0]], [widths[0]]
    elif lines[0] >= max(.1, .15 * first):
        eighths = max(1, eighths)
        metre = (eighths, 8) if eighths % 2 else (eighths // 2, 4)
        lines[0:0], metres[0:0], widths[0:0] = [0.], [metre], [beat.quarters(metre)]
    lines[0] = 0.
    while len(metres) > 1 and lines[-2] >= duration - .03 * (lines[-1] - lines[-2]):
        for rows in (lines, metres, widths):
            rows.pop()
    lines[-1] = max(lines[-1], duration)
    us, now, i = [], 0., 0
    while i < len(metres):
        j = i + 1       # equal bars in a row share one tempo; what rounding leaves goes on to the next change, not into every bar
        tempo = (lines[i + 1] - lines[i]) / widths[i]
        while j < len(metres) and metres[j] == metres[i] and abs((lines[j + 1] - lines[j]) / widths[j] - tempo) < 1e-6:
            j += 1
        quarters = sum(widths[i:j])
        tempo = (lines[j] - now) / quarters
        whole = 60. / round(60. / tempo)
        if j - i >= 4 and abs(whole - tempo) * quarters < .02:
            tempo = whole
        value = int(np.ceil(tempo * 1e6)) if j == len(metres) and now + round(tempo * 1e6) * quarters / 1e6 < duration else int(round(tempo * 1e6))
        require(200000 <= value <= 2000000, "unreadable_tempo")
        us += [value] * (j - i)
        now += value * quarters / 1e6
        i = j
    if now < duration - 1e-9:
        us[-1] += int(np.ceil((duration - now) * 1e6 / widths[-1]))
    return beat.Clock.make(us, metres)


def margins(bars, metres, grid):
    """What the reading rests on, in log odds per bar: the bar line against the best other beat, and the beats against twice and half as many."""
    down, mid, thin = [], [], []
    for metre in set(metres):
        rows = [(t, n) for (t, _, n), m in zip(bars, metres) if m == metre]
        kind = 2 if metre == (6, 8) else metre[0]
        def mean(x, share):return float(np.mean([x[int(round(t + n * share))] for t, n in rows]))
        down.append((len(rows), mean(grid.down, 0) - max(mean(grid.down, i / kind) for i in range(1, kind))))
        # in 6/8 the pulse asked about is the eighth where the network counts eighths
        mid.append((len(rows), mean(grid.beat, 1 / 12 if metre == (6, 8) and mean(grid.beat, 1 / 6) > 0 else .5 / kind)))
        thin.append((len(rows), min(mean(grid.beat, i / kind) for i in range(kind))))
    total = sum(n for n, _ in down)
    return tuple(sum(n * v for n, v in x) / total for x in (down, mid, thin))


# Below these the recording does not say which beat is the first of the bar, or whether the pulse is half or twice as fast (log odds per bar).
# The development songs have 7.6 to 9.6, the test band 6.4; generated music that repeats every half bar has .2 to 3.9 over six seeds and is
# as easily read half a bar off as right.
CLEAR_DOWNBEAT, CLEAR_PULSE = 5., .3


def weakest_downbeat(bars, metres, grid):
    """(margin, first bar, end) of the bar lines, the smallest of the song and of every run of eight bars or more in one metre:
    within a run the clear bars settle the others, but a new metre can move the lines that follow it by half a bar."""
    runs, i = [(margins(bars, metres, grid)[0], 0, len(bars))], 0
    for _, run in groupby(metres):
        n = len(list(run))
        if n >= SECTION:
            runs.append((margins(bars[i:i + n], metres[i:i + n], grid)[0], i, i + n))
        i += n
    return min(runs)


# A new metre or bar length has to last a section. The curves prefer a false bar of 2/4 in music that repeats every half bar as clearly as
# they prefer a real one, and a bar of odd length before a stretch read across its bars: which it is, they do not say.
SECTION, JUMP = 8, .15                    # bars; log ratio of the quarters of neighbouring bars


def undecided_metre(bars, metres):
    """A stretch whose metre the recording leaves open, in words, or None: a section of fewer than eight bars, or 3/4 beside 6/8."""
    sections = []
    for i, ((_, _, n), metre) in enumerate(zip(bars, metres)):
        pulse = n / beat.quarters(metre)
        if not i or metre != metres[i - 1] or abs(np.log(pulse / last)) >= JUMP:
            sections.append([i, i])
        sections[-1][1], last = i + 1, pulse
    if len(sections) == 1:
        return None
    named = lambda a, b: "%s are read as %d/%d" % (_named(bars, a, b), *metres[a])
    a, b = min(sections, key=lambda x: x[1] - x[0])
    if b - a < SECTION:
        return named(a, b) + ", a metre or tempo that does not last %d bars" % SECTION
    for a, b in sections[1:]:
        if bars[a][1] == bars[a - 1][1] == 3:
            return named(a, b) + ", but 3/4 and 6/8 side by side are not told apart"
    return None


def _named(bars, a, b):
    """Bars a to b, counted from the first full bar, with their times: the refused grid itself is not shown to anybody."""
    return "bars %d to %d (%.1f to %.1f s)" % (a + 1, b, bars[a][0] / 50, (bars[b - 1][0] + bars[b - 1][2]) / 50)


# A map given by hand: the user says which bars have which metre and when some of them start, the recording says how long each bar is.
# Only at a bar the map names may the length of the bars jump; elsewhere they drift, or the search would walk off to the downbeat it prefers.
BEATS = {(2, 4): 2, (3, 4): 3, (4, 4): 4, (6, 8): 2, (9, 8): 3, (12, 8): 4}
# True maps of the generated songs lose up to 2.9 against the free reading, clearly wrong ones 4.3 and more (log odds per bar line).
AGAINST = 4.
NEAR, HOLD = 3, 2000.                     # frames a named downbeat may be off; cost of drift, five times DRIFT: a map is not to be slid off
WAY_OUT = "; name the metres in metre.json beside the mix"


def given(raw):
    """({bar: second it starts}, [(bar, metre)], sure) of a metre.json: {"downbeats": {"1": 0.48, "2": 2.48}, "bars": {"1": "4/4", "17": "6/8"}},
    with "sure": true when the user overrules the recording."""
    try:
        value = json.loads(raw)
        times = dict(sorted((int(k), v) for k, v in value["downbeats"].items()))
        rows = sorted((int(k), tuple(map(int, v.split("/")))) for k, v in value["bars"].items())
        good = set(value) | {"sure"} == {"downbeats", "bars", "sure"} and type(value.get("sure", False)) is bool and list(times)[:2] == [1, 2] and all(type(v) in (int, float) for v in times.values()) \
            and 0 <= times[1] and all(a < b for a, b in zip(list(times.values()), list(times.values())[1:])) and rows[0][0] == 1 and all(m in BEATS for _, m in rows)
    except (ValueError, KeyError, TypeError, AttributeError, IndexError):
        good = False
    require(good, "invalid_metre_map: the start of bars 1 and 2 (others as needed) in seconds, bars from 1, metres " + ", ".join("%d/%d" % m for m in BEATS))
    return times, rows, value.get("sure", False)


# How many bars may follow each other without a time given by the user: with "sure", where nothing else places them, and in 12/8, whose beats
# the network can hear in the wrong place.
UNTIMED = 4


def _ask(a, b, why):
    require(False, "metre_map_needs_times: bars %d to %d %s; give the start of at least every fourth bar there in downbeats" % (a, b, why))


def sure_lines(times, rows, duration):
    """The bar lines of a map the user is sure of, in seconds, and the metres: evenly between the timed bars, and nothing taken from the recording."""
    names, timed, lines, metres = dict(rows), list(times), [], []
    require(times[timed[-1]] < duration, "metre_map_beyond_end: bar %d would start at %.2f s, the recording ends at %.2f s" % (timed[-1], times[timed[-1]], duration))
    for bar in names:
        if bar not in times:
            _ask(bar, bar, "begin a metre or tempo and have no time")
    metre = None
    for a, b in zip(timed, timed[1:]):
        if b - a > UNTIMED:
            _ask(a, b, "are only timed at both ends")
        metre = names.get(a, metre)
        step = (times[b] - times[a]) / (b - a)
        pulse = step / beat.quarters(metre)
        require(.2 <= pulse <= QUARTER[1] / 50, "invalid_metre_map: bars %d to %d would run at %.0f quarters a minute" % (a, b, 60 / pulse))
        lines += [times[a] + i * step for i in range(b - a)]
        metres += [metre] * (b - a)
    metre, at = names.get(timed[-1], metre), times[timed[-1]]
    if metre != metres[-1]:
        _ask(timed[-1], timed[-1] + 1, "begin a metre and the next bar has no time")
    while duration - at > .1 * step:         # a shorter rest belongs to the last bar
        lines.append(at)
        metres.append(metre)
        at += step
    if len(lines) - timed[-1] >= UNTIMED:
        _ask(timed[-1], len(lines), "have no time after the first")
    return [*lines, at], metres


def untimed(grid, bars, metres, times):
    """Asks for more timed bars where the lines of a given map are not safe: in 12/8, and where they have left the beats of the recording for
    four bars in a row, which is how a search slides from the given bars to others it prefers."""
    timed = [*times, len(bars) + 1]
    for a, b in zip(timed, timed[1:]):
        if b - a > UNTIMED and (12, 8) in metres[a - 1:b - 1]:
            _ask(a, b - 1, "are in 12/8, where the recording alone does not place them")
    def marked(t, beats, n):return float(np.mean([grid.beat[int(round(t + n * i / beats))] for i in range(beats)]))
    free = [(t, t + n, marked(t, beats, n)) for t, beats, n in grid.best()]
    lost = []
    for t, beats, n in bars:
        there = [(min(b, t + n) - max(a, t), v) for a, b, v in free if min(b, t + n) > max(a, t)]
        lost.append(sum(w * v for w, v in there) / sum(w for w, _ in there) - marked(t, beats, n) if there else 0.)
    for i in range(len(bars) - UNTIMED + 1):
        if np.mean(lost[i:i + UNTIMED]) > AGAINST and not set(times) & set(range(i + 2, i + UNTIMED + 1)):
            _ask(i + 1, i + UNTIMED, "leave the beats of the recording")


def _odds(grid, t, n, metre):
    """Log odds of bars of a known metre, as _Bars.score has them."""
    def at(x, share):return x[t + np.rint(n * share).astype(int)]
    beats = BEATS[metre]
    own = sum(at(grid.beat, i / beats) for i in range(1, beats))
    if metre == (6, 8):
        split = np.mean([at(grid.onset, i / 6) for i in (1, 2, 4, 5)], axis=0) - np.maximum(at(grid.onset, 1 / 4), at(grid.onset, 3 / 4))
        own = np.maximum(own + np.clip(8. * split, -9., 3.) - 2., sum(at(grid.beat, i / 6) for i in range(1, 6)))
    return grid.beat[t] + grid.down[t] + own


def follow(grid, times, rows, keep=1500):
    """The bars of a given map, [(first frame, beats, frames)] and their metres: the best lengths under the metres it names."""
    fixed = {bar: round(v * 50) for bar, v in times.items()}
    first = fixed[1]
    start = np.arange(max(0, first - NEAR), min(grid.size - 1, first + NEAR) + 1)
    require(len(start), "metre_map_beyond_end")
    names, steps = dict(rows), []
    pulse, total, done, best = np.zeros(len(start)), np.zeros(len(start)), None, -np.inf
    while len(start):
        metre = names.get(len(steps) + 1, steps[-1][3] if steps else None)
        n = np.arange(BEATS[metre] * QUARTER[0], BEATS[metre] * QUARTER[1] + 1)
        quarter = n / beat.quarters(metre)
        n, quarter = n[quarter >= 10], quarter[quarter >= 10]               # a score holds 300 quarters a minute at most
        ratio = np.abs(np.log(quarter / pulse[:, None])) if steps else 0.
        cost = np.where(ratio < .06, HOLD * ratio ** 2, TURN if len(steps) + 1 in names else np.inf) if steps else 0.
        value = total[:, None] - cost + _odds(grid, start[:, None], n, metre)
        bar = len(steps) + 1
        if bar + 1 in fixed:
            value = np.where(abs(start[:, None] + n - fixed[bar + 1]) <= NEAR, value, -np.inf)
            require(np.isfinite(value).any(), "metre_map_contradicted: no bars of %d/%d lead to the start of bar %d at %.2f s" % (*metre, bar + 1, fixed[bar + 1] / 50))
        order = np.argsort(value, axis=None)[::-1]
        order = order[np.isfinite(value.ravel()[order])]
        a, b = np.unravel_index(order, value.shape)
        _, one = np.unique(start[a] * 1000 + b, return_index=True)          # one way to every bar, the best
        one = np.sort(one)[:keep]
        a, b = a[one], b[one]
        steps.append((start[a], n[b], a, metre))
        start, pulse, total = start[a] + n[b], quarter[b], value[a, b]
        over = start >= grid.size
        if over.any() and total[over].max() > best:
            best, done = total[over].max(), (len(steps) - 1, int(np.flatnonzero(over)[np.argmax(total[over])]))
        live = np.flatnonzero(~over)
        start, pulse, total = start[live], pulse[live], total[live]
        steps[-1] = (*steps[-1], live)
    require(done is not None, "metre_map_contradicted: no bars of these metres reach the end of the recording")
    i, j = done
    last = max(rows[-1][0], *times)
    require(last <= i + 1, "metre_map_beyond_end: bar %d is named, the recording has %d" % (last, i + 1))
    bars, metres = [], []
    while i >= 0:
        at, n, back, metre, _ = steps[i]
        bars.append((int(at[j]), BEATS[metre], int(n[j])))
        metres.append(metre)
        j = int(back[j]) if i == 0 else int(steps[i - 1][4][back[j]])
        i -= 1
    return bars[::-1], metres[::-1]


def contradicted(grid, bars, metres, named):
    """The section of a given map, in words, that the recording clearly speaks against, else None: there the lines of the free reading are marked
    as first beats more clearly than the given ones. Asked of the song and of every named section of eight bars or more."""
    free = np.array([t for t, _, _ in grid.best()])
    cuts = [bar - 1 for bar in named] + [len(bars)]
    worst = (-np.inf, 0, 0)
    for a, b in [(0, len(bars)), *((a, b) for a, b in zip(cuts, cuts[1:]) if b - a >= SECTION)]:
        there = free[(free >= bars[a][0] - NEAR) & (free < bars[b - 1][0] + bars[b - 1][2] - NEAR)]
        if len(there):
            worst = max(worst, (grid.down[there].mean() - grid.down[[t for t, _, _ in bars[a:b]]].mean(), a, b))
    loss, a, b = worst
    return None if loss <= AGAINST else "%s are given as %s, the recording has its first beats elsewhere" % (
        _named(bars, a, b), " and ".join(sorted({"%d/%d" % m for m in metres[a:b]})))


def read_given(field, curve, change, duration, map_):
    """(clock, what to say about it) of a map given by hand."""
    times, rows, sure = map_
    grid = _Bars(field, curve, change)
    if sure:
        lines, metres = sure_lines(times, rows, duration)
        at = [int(round(t * 50)) for t in lines]
        bars = [(a, BEATS[m], b - a) for a, b, m in zip(at, at[1:], metres)]
    else:
        bars, metres = follow(grid, times, rows)
    doubt = contradicted(grid, bars, metres, dict(rows))
    if not sure:
        require(doubt is None, 'metre_map_contradicted: %s; if you hear it as given, time every fourth bar and add "sure": true' % doubt)
        untimed(grid, bars, metres, times)
        lines = _lines(bars, metres, field[0].astype(float))
    said = dict(by="user", confirmed=False, sure=sure, recording=doubt or "does not speak against it",
                note="The metre was given by the user and is NOT confirmed by the recording." if sure else
                     "The metre was given by the user; the recording does not contradict it.")
    return _clock(lines, metres, duration), said


def read(field, curve, change, duration):
    """Bars of any metre with a pickup and changes, from the network's two curves, the onsets and the changes of harmony. None without a pulse."""
    simple = fit(field, duration)
    if simple is None:
        return None
    grid = _Bars(field, curve, change)
    bars = grid.best()
    metres = _accents(bars, grid)
    _, twice, half = margins(bars, metres, grid)
    first, a, b = weakest_downbeat(bars, metres, grid)
    require(first >= CLEAR_DOWNBEAT, "ambiguous_downbeat: no beat stands out as the first in " + _named(bars, a, b) + WAY_OUT)
    require(twice <= -CLEAR_PULSE and half >= CLEAR_PULSE, "ambiguous_half_time: the pulse could be half or twice as fast in " + _named(bars, 0, len(bars)) + WAY_OUT)
    doubt = undecided_metre(bars, metres)
    require(doubt is None, "ambiguous_metre: %s" % doubt + WAY_OUT)
    clock = _clock(_lines(bars, metres, field[0].astype(float)), metres, duration)
    # One metre from the first beat to the last: the constant or drifting grid of fit, when it says the same.
    if clock.meter == simple.meter and abs(len(clock.starts) - len(simple.starts)) <= 1 and all(
            abs(a - b) < .07 for a, b in zip(clock.starts[:-1], simple.starts[:-1])):
        return simple
    return clock


def track(mix, fallback):
    clock = read(likelihood(mix), beat.novelty(fallback), harmony(mix), len(mix) / RATE)
    return clock if clock else beat.infer(fallback)


def track_given(mix, fallback, map_):
    return read_given(likelihood(mix), beat.novelty(fallback), harmony(mix), len(mix) / RATE, map_)
