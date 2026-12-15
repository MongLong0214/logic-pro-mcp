"""Separate simultaneous percussion attacks in the audio, then name the sounding GM keys."""
from collections import defaultdict

import numpy as np
from scipy.fft import rfft
from scipy.ndimage import gaussian_filter1d, median_filter
from scipy.signal import find_peaks

from .notes import KIT, Note, UNPITCHED
from .performance import candidate, tidy, velocities
from .storage import require

RATE = 44100
HOP = 110
CLOSED = (42, 44)
HATS = (*CLOSED, 46)
TOMS = (41, 43, 45, 47, 48, 50)
METALS = (49, 51, 52, 53, 55, 57, 59)
FAMILIES = ((35, 36), (37, 38, 39, 40), TOMS, HATS, METALS, (54, 69, 70), (60, 61, 62, 63, 64),
            (56, 67, 68, 75, 76, 77), (65, 66), (73, 74), (80, 81))


def _class(pitch):
    return next((row for row in FAMILIES if pitch in row), (pitch,))


def _field(x):
    n, fft = 1324, 2048
    frames = np.lib.stride_tricks.sliding_window_view(
        np.pad(x, ((n // 2, n // 2 - 1), (0, 0))), n, axis=0)[::HOP]
    w = np.hanning(n).astype("float32")
    breaks = np.rint(np.array([28, 120, 255, 520, 1050, 2400, 4600, 7500, 11100, 17000]) * fft / RATE).astype(int)
    bands = []
    for a in range(0, len(frames), 256):
        power = np.mean(abs(rfft(frames[a:a + 256] * w, fft, axis=2)) ** 2, axis=1)
        energy = np.add.reduceat(power, breaks, axis=1)[:, :-1]
        bands.append(np.sqrt(energy * (2. / (fft * (w * w).sum()))))
    env = gaussian_filter1d(np.concatenate(bands), 1., axis=0)
    before = np.pad(env, ((7, 0), (0, 0)))[:-7]
    steps = np.maximum(0., env - before)
    return env, steps


def _attacks(env, steps):
    scale = np.maximum(.00018, np.quantile(steps, .993, axis=0))
    changes = np.log1p(steps / scale)
    streams = ((0, 1, 26), (1, 4, 24), (3, 6, 19), (6, 9, 15))
    candidates = []
    for group, (lo, hi, wait) in enumerate(streams):
        series = np.sqrt(np.mean(changes[:, lo:hi] ** 2, axis=1))
        noise = median_filter(series, 117)
        gate = np.maximum(.123, noise + 4. * median_filter(np.abs(series - noise), 117))
        for j in find_peaks(series, height=gate, distance=wait, prominence=.068)[0]:
            if steps[j, lo:hi].max() < .00008:
                continue
            candidates.append((int(j), group, float(series[j])))
    groups = []
    for frame, band, salience in sorted(candidates):
        if not groups or frame - groups[-1][0][0] > 9:
            groups.append([])
        groups[-1].append((frame, band, salience))
    return groups


def _pads(role, active, bands, ring, accent, sustain):
    bottom, body = bands[0], bands[1:3].max()
    mid, bright = bands[3:6].max(), bands[6:].max()
    top = max(bottom, body, mid, bright)
    if role == "percussion":
        if 0 in active and bottom > .84 * top and bottom > 1.55 * body:
            yield 64, bottom
        if ((1 in active or 2 in active) and max(body, mid) > .51 * top
                and bottom < 1.55 * body and (body > .72 * mid or mid > 1.22 * bright)):
            # Low and high hand drums, rim and wooden attacks use separate registers.
            pad = (63, 61, 60, 76, 75)[int(np.argmax(bands[1:6]))]
            yield pad, max(body, mid)
        if 3 in active and bright > .31 * top:
            if ring > .28 and sustain > .18:
                pad = 81 if bands[8] > 1.9 * max(bands[6:8]) else 54
            else:
                pad = 70 if bands[8] > bands[6] else 69
            yield pad, bright
        return
    kick = 0 in active and bottom > .56 * top
    center = 1 in active and body > .26 * top
    snare = (center and (body > 1.35 * bottom or mid > .22 * bottom)
             and (mid > .11 * body or body > .65 * top))
    if kick and bottom > .58 * body:
        yield 36, bottom
    if snare:
        if mid < .08 * body and bright < .13 * body:
            yield (45 if bands[1] > bands[2] else 48), body
        else:
            yield 38, max(body, mid)
    elif 2 in active and 1 not in active and mid > 1.5 * max(bottom, bright, body):
        yield 37, mid
    # A broad snare transient is not necessarily a hat. Require independent
    # upper-band energy while allowing a simultaneous foot and stick attack.
    if 3 in active and bright > .025 * top and (not snare or bright > .55 * mid):
        crash = ring > .37 and sustain > .33 and accent > .78
        opened = ring > .235 and sustain > .16 and accent > .26
        yield (49 if crash else 46 if opened else 42), bright


def _preliminary(x, role):
    env, steps = _field(x)
    results = []
    top = np.maximum(.00012, np.quantile(steps, .997, axis=0))
    for group in _attacks(env, steps):
        start, stop = group[0][0], group[-1][0]
        fields = {v[1] for v in group}
        best = max(group, key=lambda v: v[2])[0]
        bands = steps[max(0, start - 2):stop + 4].max(axis=0)
        # Measure decay relative to the level immediately before the hit.
        # Do not treat an unrelated subsequent hit as a ringing cymbal.
        high = env[:, 6:]
        before = high[max(0, start - 11):max(1, start - 3)]
        floor = np.min(before, axis=0)
        peak = np.maximum(1.e-7, np.max(high[start:stop + 13], axis=0) - floor)
        scale = max(1.e-7, float(np.max(peak)))
        def decay(a, b):
            tail = high[stop + a:stop + b] - floor
            if len(tail) < 3:
                return 0.
            return float(np.min(np.maximum(0., tail).max(axis=1)) / scale)
        ring, sustain = decay(17, 32), decay(29, 61)
        accent = float(np.max(bands[6:] / top[6:]))
        t = max(0., (best - 2) * HOP / RATE)
        for pad, energy in _pads(role, fields, bands, ring, accent, sustain):
            require(pad in KIT, "invalid_drum_map")
            if pad in (35, 36):
                lo, hi, maximum = 0, 1, .46
            elif pad in HATS + METALS + (54, 69, 70, 81):
                lo, hi, maximum = 6, 9, (.24 if pad in CLOSED or pad in (69, 70) else .94)
            else:
                lo, hi, maximum = 1, 6, .46
            tail = env[best:best + round(maximum * RATE / HOP), lo:hi].max(axis=1)
            below = np.flatnonzero(tail < .095 * np.max(tail[:12]))
            releases = below[below > 12]
            span = (int(releases[0]) if len(releases) else len(tail)) * HOP / RATE
            end = min(len(x) / RATE, t + max(.052, span))
            if end > t + .019:
                results.append((t, end, pad, float(energy)))
    return tidy(velocities(results), role, len(x) / RATE)


def transcribe(x, role, alternatives):
    """Keep measured hits even if supplied MIDI is monophonic or uses a different map."""
    require(role in UNPITCHED and x.ndim == 2 and x.shape[1] == 2
            and len(x) and np.isfinite(x).all(), "bad_kit")
    if np.max(abs(x)) < .00010:
        return [], dict(reason="quiet")
    heard = _preliminary(x, role)
    legal = [[n for n in seq if n.key in KIT] for seq in alternatives]
    selected, report = candidate(heard, legal)
    hints = defaultdict(list)
    for n in selected:
        hints[_class(n.key)].append(n)
    notes = []
    agreed = 0
    for hit in heard:
        group = _class(hit.key)
        close = [n for n in hints[group] if abs(hit.start - n.start) <= .035]
        if not close:
            notes.append(hit)
            continue
        n = min(close, key=lambda item: abs(item.start - hit.start))
        hints[group].remove(n)
        agreed += 1
        pad = n.key if group in (TOMS, METALS) else hit.key
        notes.append(Note(hit.start, hit.stop, pad, round(.74 * hit.velocity + .26 * n.velocity)))
    notes = tidy(notes, role, len(x) / RATE)
    report.update(corroborated=agreed, observed=len(heard), emitted=len(notes))
    return notes, report
