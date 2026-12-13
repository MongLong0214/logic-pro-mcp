"""Coherent stereo sinusoidal peaks and note intervals. The evaluator is a separate pipeline."""
from collections import defaultdict

import numpy as np
from scipy.fft import rfft
from scipy.ndimage import gaussian_filter1d
from scipy.signal import find_peaks

from .notes import Note
from .performance import candidate, velocities
from .storage import require

RATE = 24000
STEP = 240


def _partials(x, bass):
    """Estimate continuous peak frequency, grouping evidence by the nearest semitone."""
    fft = 16384 if bass else 8192
    n = 6144 if bass else 3840
    frames = np.lib.stride_tricks.sliding_window_view(
        np.pad(x, ((n // 2, n // 2 - 1), (0, 0))), n, axis=0)[::STEP]
    fmax = 2200 if bass else 6200
    maxi = int(fmax * fft / RATE)
    fmin = 25. if bass else 33.
    w = np.hanning(n).astype("float32")
    fund = np.zeros((len(frames), 128), "f")
    spec = np.zeros_like(fund)
    for a in range(0, len(frames), 96):
        # Independent channel energies retain notes in strongly anti-phase recordings.
        ft = rfft(frames[a:a + 96] * w, n=fft, axis=2)[:, :, :maxi]
        s = np.sqrt(.5 * np.sum(np.abs(ft) ** 2, axis=1)) * (2. / w.sum())
        base = np.maximum(.000025, .008 * s.max(axis=1, keepdims=True))
        row, column = np.nonzero((s[:, 1:-1] > s[:, :-2]) & (s[:, 1:-1] >= s[:, 2:])
                                 & (s[:, 1:-1] > base))
        column += 1
        left, center, right = [np.log(np.maximum(1.e-12, s[row, column + i])) for i in (-1, 0, 1)]
        shift = np.clip(.5 * (right - left) / np.maximum(1e-10, 2 * center - left - right), -.5, .5)
        hz = (column + shift) * RATE / fft
        midi = 69 + 12 * np.log2(hz / 440.)
        amp = np.exp(center + .25 * (right - left) * shift)
        for h in (1, 2, 3, 4, 5):
            proposed = midi - 12 * np.log2(h)
            k = np.rint(proposed).astype(int)
            valid = (k >= (21 if bass else 24)) & (k <= (69 if bass else 105)) & (hz / h >= fmin)
            ix = a + row[valid], k[valid]
            confidence = np.exp(-.5 * ((proposed - k) / (.38 if h == 1 else .28)) ** 2)
            value = (amp * confidence)[valid].astype("f")
            if h == 1:
                np.maximum.at(fund, ix, value)
            else:
                np.add.at(spec, ix, value / h)
    score = fund + np.minimum(1.10 * fund, .86 * spec)
    # Penalize peaks consistent with a lower pitched note. A strong independent
    # octave remains eligible, as do two strings sustaining the same chord.
    for step, discount in ((12, .55), (19, .44), (24, .32), (28, .25), (31, .20)):
        lower = fund[:, :-step]
        higher = fund[:, step:]
        suppress = np.minimum(higher, lower * discount)
        score[:, step:] -= np.where(higher < lower * .82, suppress, 0.)
    score = np.maximum(0., score)
    return fund, score


def _line(fund, score):
    """Viterbi monophonic segmentation with explicit rests and a small switching cost."""
    keys = np.arange(21, 70)
    vals = score[:, keys].astype("float64")
    per_frame = np.max(vals, axis=1)
    floor = max(.00015, float(np.percentile(per_frame, 95)) * .020)
    # Lower octaves are preferred only when a strong bass fundamental is actually present.
    strength = np.log1p(vals / floor)
    low = fund[:, keys - 12]
    strength -= np.where(low > fund[:, keys] * .47, .85, .0)
    strength += np.where(keys > 57, -.42, .0)
    likelihood = np.column_stack([np.full(len(vals), np.log(2.)), strength])
    size = len(keys) + 1
    cost = np.full((size, size), 4.9)
    cost[0] = 1.5
    cost[:, 0] = 1.5
    np.fill_diagonal(cost, 0.)
    prior = np.zeros(size)
    back = np.zeros(likelihood.shape, "i2")
    for i, row in enumerate(likelihood):
        joint = prior[:, None] - cost
        back[i] = np.argmax(joint, axis=0)
        prior = np.max(joint, axis=0) + row
        prior -= prior.max()
    cur = int(np.argmax(prior))
    active = np.zeros_like(score, dtype=bool)
    for i in range(len(back) - 1, -1, -1):
        if cur:
            active[i, keys[cur - 1]] = True
        cur = int(back[i, cur])
    return active


def _activity(fund, score, role):
    from . import piano
    if role == "bass":
        return _line(fund, piano.bass_mask(fund, score))
    return piano.sounding(fund, score, role)


def _spans(fund, score, role):
    active = _activity(fund, score, role)
    observations = []
    for k in np.flatnonzero(active.any(axis=0)):
        v = gaussian_filter1d(fund[:, k], 1.1)
        envelope = np.maximum(v, 1.e-8)
        edge = np.diff(np.r_[0, active[:, k], 0])
        rise = np.maximum(0., v - np.pad(v, (5, 0))[:-5])
        for first, end in zip(np.flatnonzero(edge > 0), np.flatnonzero(edge < 0)):
            if end - first < (6 if role == "bass" else 7):
                continue
            p = float(np.percentile(envelope[first:end], 74))
            rises = find_peaks(rise[first:end], height=.41 * p, prominence=.35 * p, distance=13)[0] + first
            starts = [first]
            for t in rises:
                if t < starts[-1] + 10 or t > end - 5:
                    continue
                low = float(np.min(v[t - 8:t - 2]))
                if low < .28 * float(np.max(v[t:t + 4])):
                    starts.append(t - 3)
            for a, b in zip(starts, starts[1:] + [end]):
                level = float(np.percentile(envelope[a:b], 77))
                if b - a < 5 or level < .00010:
                    continue
                # A centered Hann sees attacks early and releases late. Locate the
                # amplitude midpoint independently on each side of the note.
                lim = .39 if role == "bass" else .43
                sample = np.flatnonzero(v[a:b] >= lim * level)
                if len(sample) < 4:
                    continue
                left = a + min(int(sample[0]), 9)
                right = b - min(int(b - 1 - a - sample[-1]), 8)
                if right - left < 5:
                    continue
                observations.append((left * .01, right * .01, int(k), level))
    return velocities(observations)


def _assist(events, supplied, fund, score, duration):
    """Keep supplied phrasing only where the key is supported by the corresponding WAV."""
    if not supplied:
        return events, dict(rejected=0, corroborated=0, restored=0)
    before = sorted(events)
    keys = defaultdict(list)
    for i, n in enumerate(before):
        keys[n.key].append(i)
    paired, restored, rejected = set(), 0, 0
    new = []
    energy = score.max(axis=1)
    for n in supplied:
        start = round(n.start * 100)
        end = min(round(n.stop * 100), len(fund))
        if start >= len(fund) or n.start >= duration or end <= start or not 21 <= n.key <= 105:
            rejected += 1
            continue
        near = [i for i in keys[n.key] if i not in paired and abs(before[i].start - n.start) < .081]
        if near:
            i = min(near, key=lambda j: abs(before[j].start - n.start))
            paired.add(i)
            held = before[i]
            onset = n.start if abs(held.start - n.start) < .037 else held.start
            stop = held.stop
            if abs(stop - n.stop) < .066 and n.stop > onset + .055:
                stop = n.stop
            if stop > onset:
                before[i] = Note(onset, stop, held.key, round(.75 * held.velocity + .25 * n.velocity))
            continue
        # Test a missed member of a voicing against the local spectrum.
        lim = min(start + 42, end)
        active = (score[start:lim, n.key] > np.maximum(.00015, .062 * energy[start:lim]))
        if (lim - start >= 7 and active.sum() >= 6 and np.mean(active) > .52
                and not any(before[j].start < n.stop and before[j].stop > n.start for j in keys[n.key])):
            support = score[start:end, n.key] > np.maximum(.000085, .04 * energy[start:end])
            audible = np.flatnonzero(support)
            stop = min(duration, n.stop, (start + int(audible[-1]) + 2) / 100)
            if stop > n.start + .05:
                new.append(Note(n.start, stop, n.key, max(24, min(117, n.velocity))))
                restored += 1
                continue
        rejected += 1
    return sorted(before + new), dict(rejected=rejected, corroborated=len(paired), restored=restored)


def transcribe(x, role, alternatives):
    """24 kHz stereo to pitched notes. No reference labels or per-take configuration."""
    require(x.ndim == 2 and x.shape[1] == 2 and len(x) and np.isfinite(x).all(), "bad_stem")
    duration = len(x) / RATE
    if np.max(abs(x)) < .00010:
        return [], dict(reason="quiet")
    fund, score = _partials(x, role == "bass")
    from .piano import refine_gate
    observed = refine_gate(_spans(fund, score, role), role, duration)
    supplied, report = candidate(observed, alternatives)
    refined, counts = _assist(observed, supplied, fund, score, duration)
    final = refine_gate(refined, role, duration)
    report.update(counts, observed=len(observed), emitted=len(final))
    return final, report
