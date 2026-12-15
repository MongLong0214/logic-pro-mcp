"""Estimate beat phase, meter and expressive tempo from audio only."""
from functools import lru_cache
import hashlib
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


def track(mix, fallback):
    clock = fit(likelihood(mix), len(mix) / RATE)
    return clock if clock else beat.infer(fallback)
