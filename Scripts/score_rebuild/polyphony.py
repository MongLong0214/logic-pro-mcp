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


def harmonic_stream(fund, tuning):
    """Recover notes with a weak or missing fundamental from in-tune partials.

    Perfect fifths and octaves in chords also fit a short harmonic series.
    Require sustained agreement on odd and even harmonics, including one
    outside the equal-tempered major triad, before grouping any peaks.
    """
    from scipy.ndimage import median_filter
    factors = np.arange(1, 14)
    offsets = 12 * np.log2(factors)
    keys = np.arange(24, 82)
    index = keys[:, None] + np.rint(offsets).astype(int)
    err = (offsets - np.rint(offsets)).astype("f")
    families = np.zeros((len(fund), len(keys)), dtype="f")
    for at in range(0, len(fund), 128):
        frame = fund[at:at + 128]
        pitches = tuning[at:at + 128, index] - err
        magnitude = frame[:, index]
        audible = magnitude > np.maximum(.00009, .055 * frame.max(axis=1)[:, None, None])
        weights = magnitude * audible
        average = (pitches * weights).sum(axis=2) / np.maximum(weights.sum(axis=2), 1.e-8)
        valid = audible & (abs(pitches - average[:, :, None]) < .16)
        confidence = (valid.sum(axis=2) >= 5) & (valid[:, :, 2::2].sum(axis=2) >= 2)
        confidence &= (valid[:, :, 1::2].sum(axis=2) >= 2) & valid[:, :, [6, 10, 12]].any(axis=2)
        confidence &= (abs(average) < .3) & valid[:, :, :3].any(axis=2)
        # Only infer a missing root. A strong root plus separately voiced
        # octave and fifth can otherwise be mistaken for one complex tone.
        confidence &= magnitude[:, :, 0] < .18 * magnitude[:, :, 1:].max(axis=2)
        matched = ((valid * magnitude) ** 2).sum(axis=2)
        ratio = matched / np.maximum(1.e-12, (frame ** 2).sum(axis=1, keepdims=True))
        families[at:at + len(frame)] = np.where(confidence, ratio, 0.)
    best = median_filter(families, size=(15, 1))
    # Do not erase chord tones when a substantial independent pitch remains.
    times = np.flatnonzero(best.max(axis=1) > .82)
    if not len(times):
        return fund
    cols = best[times].argmax(axis=1)
    k = index[cols]
    deviation = tuning[times[:, None], k] - err
    original = fund[times[:, None], k]
    weights = original / np.maximum(original.sum(axis=1, keepdims=True), 1.e-8)
    center = np.sum(weights * deviation, axis=1)
    matched = abs(deviation - center[:, None]) < .18
    # A locally re-attacked partial is evidence of an independent note.
    past = fund[np.maximum(0, times - 9)[:, None], k]
    rise = (original > past * 2.8) & (past.max(axis=1)[:, None] > original.max(axis=1)[:, None] * .4)
    matched &= ~rise
    result = fund.copy()
    result[times[:, None], k] = np.where(matched, .045 * original, original)
    result[times, keys[cols]] = np.maximum(original[:, 0], np.sqrt(((original * matched) ** 2).sum(axis=1)))
    return result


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
    tuning = np.zeros_like(fund)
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
                if not bass:
                    strongest = value == fund[ix]
                    location = (ix[0][strongest], ix[1][strongest])
                    tuning[location] = (proposed - k)[valid][strongest]
            else:
                np.add.at(spec, ix, value / h)
    if not bass:
        fund = harmonic_stream(fund, tuning)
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


def _assist(events, supplied, fund, score, duration, role=None):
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
    floor = float(np.percentile(energy, 95)) * .018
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
        if not (lim - start >= 7 and active.sum() >= 6 and np.mean(active) > .52):
            rejected += 1
            continue
        # A supplied MIDI note is a hypothesis. Test its attack, then walk
        # forward to the first sustained loss of energy. Never connect two
        # islands of sound just because the supplied note spans both.
        voice = score[:, n.key]
        attack = float(voice[start:lim].max())
        previous = voice[max(0, start - 12):max(0, start - 3)]
        if previous.size and np.median(previous) > .82 * attack:
            rejected += 1
            continue
        rel = .29 if role == "bass" else .085
        support = voice[start:end] > np.maximum(max(.00011, .12 * attack, floor), rel * energy[start:end])
        if support[:8].sum() < 4:
            rejected += 1
            continue
        absent = np.convolve((~support).astype(int), np.ones(7, dtype=int), "valid")
        gaps = np.flatnonzero(absent == 7)
        audible = np.flatnonzero(support[:int(gaps[0]) if len(gaps) else len(support)])
        if audible.size and audible[0] < 6:
            stop = min(duration, n.stop, (start + int(audible[-1]) + 1) / 100)
            pool = before if role == "bass" else [before[j] for j in keys[n.key]]
            if stop > n.start + .05 and not any(e.start < stop and e.stop > n.start
                                               for e in pool + new if role == "bass" or e.key == n.key):
                new.append(Note(n.start, stop, n.key, max(24, min(117, n.velocity))))
                restored += 1
                continue
        rejected += 1
    return sorted(before + new), dict(rejected=rejected, corroborated=len(paired), restored=restored)


def release_bass(events, x):
    """A long pitch window can smear a short rest into a repeated bass attack."""
    from dataclasses import replace
    if not events or len(x) < STEP:
        return events
    count = len(x) // STEP
    rms = np.sqrt(np.mean(x[:count * STEP].reshape(count, STEP, 2) ** 2, axis=(1, 2)))
    adjusted = []
    for n in events:
        left = round(n.start * 100)
        right = min(count, round(n.stop * 100))
        if right - left >= 15:
            level = rms[left:right]
            # Only a sustained energy drop near the end is a release. Retain
            # legato notes and momentary cancellations within a sounding note.
            peak = np.percentile(level, 80)
            below = level < .065 * peak
            changes = np.diff(np.r_[0, below, 0])
            for a, b in zip(np.flatnonzero(changes > 0), np.flatnonzero(changes < 0)):
                if b - a < 5 or (left + a) * .01 < n.start + .07:
                    continue
                if b >= len(level) - 6:
                    # Do not discard a short loud ending after a brief drop.
                    if (level[a:] ** 2).sum() < .005 * (level ** 2).sum():
                        n = replace(n, stop=(left + int(a)) * .01)
                    break
                # A centered pitch window can hide a rest between two strikes
                # of the same pitch. Require silence and a fresh energy rise.
                if (np.max(level[a:b]) < .02 * peak and
                        np.median(level[b:b + 7]) > .30 * peak):
                    adjusted.append(replace(n, stop=(left + int(a)) * .01))
                    n = replace(n, start=(left + int(b)) * .01)
        adjusted.append(n)
    return adjusted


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
    refined, counts = _assist(observed, supplied, fund, score, duration, role)
    final = refine_gate(refined, role, duration)
    if role == "bass":
        final = release_bass(final, x)
    report.update(counts, observed=len(observed), emitted=len(final))
    return final, report
