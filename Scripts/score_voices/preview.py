"""Offline diagnostic playback. The binding test must also measure actual Logic output."""
from fractions import Fraction
from io import BytesIO
from math import ceil

import numpy as np
from scipy.signal import fftconvolve, firwin
import soundfile as sf

from .exs import sample_name, verified_media
from .model import RATE, frames_for, loop_for, number, require, select


def _transpose(data, positions, ratio):
    # Low-pass before decimation at the note's actual rate. Fractional
    # delays then reconstruct the waveform with a Blackman-windowed sinc.
    if ratio > 1:
        kernel = firwin(2 * ceil(80 * ratio) + 1, .94 / ratio, window=("kaiser", 10))
        data = fftconvolve(data, kernel[:, None], axes=0, mode="same")
    result = np.zeros((len(positions), data.shape[1]))
    valid = np.flatnonzero(positions < len(data))
    if float(ratio).is_integer():
        result[valid] = data[positions[valid].astype(int)]
        return result
    radius = 72
    padded = np.pad(data, ((radius, radius), (0, 0)))
    taps = np.arange(1-radius, radius+1)
    for first in range(0, len(valid), 1024):
        ix = valid[first:first+1024]
        x = positions[ix, None]
        indices = x.astype(int) + taps
        delay = x - indices
        angle = np.pi * delay / radius
        weights = np.sinc(delay) * (.42 + .5*np.cos(angle) + .08*np.cos(2*angle))
        weights /= weights.sum(axis=1, keepdims=True)
        result[ix] = np.einsum("ij,ijk->ik", weights, padded[indices+radius])
    return result


def _frame(*durations):
    # Sum decimal values as exact rational frames. Round only a complete
    # time or interval, using the same tie-to-even rule as the output.
    return round(sum(Fraction(str(seconds)) for seconds in durations) * RATE)


def play(dest, model, events, seconds, *, named=False):
    require(number(seconds, 1 / RATE, 120), "invalid_duration")
    model, stem, media = verified_media(dest, model, named=named)
    result = np.zeros((_frame(seconds), model["channels"]))
    samples = {}
    for start, key, velocity, length in events:
        require(number(start, 0, seconds) and number(length, 1 / RATE, seconds), "invalid_time")
        a, end = _frame(start), _frame(start, length)
        # At odd half frames two rounded endpoints can coincide even
        # when a full frame is missing. Check the remaining interval too.
        require(0 <= a < end <= len(result) and _frame(seconds, -start, -length) >= 0, "invalid_time")
        index = select(model, key, velocity)
        if velocity == 0:
            continue
        z = model["zones"][index]
        if index not in samples:
            raw = media[sample_name(stem, index)]
            samples[index], rate = sf.read(BytesIO(raw), always_2d=True)
            require(rate == RATE and samples[index].shape == (frames_for(z), model["channels"]),
                    "invalid_media")
        release = _frame(z["envelope"][3])
        b = min(len(result), end + release)
        t = np.arange(b - a)
        ratio = 2**((key - z["root"]) / 12)
        x = t * ratio
        if z["articulation"] == "sustain":
            left, right = loop_for(z)
            x = np.where(x >= right, left + (x - left) % (right - left), x)
        note = _transpose(samples[index], x, ratio)
        amp = np.clip((end - a + release - t) / release, 0., 1.)
        result[a:b] += note * (amp * velocity / 127)[:, None]
    return result
