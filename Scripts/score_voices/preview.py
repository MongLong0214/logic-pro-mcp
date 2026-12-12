"""Offline diagnostic playback. The binding test must also measure actual Logic output."""
from io import BytesIO
from math import ceil

import numpy as np
from scipy.signal import fftconvolve, firwin, resample_poly
import soundfile as sf

from .exs import sample_name, verified_media
from .model import FRAMES, RATE, loop_for, number, require, select


def _transpose(data, positions, ratio):
    # Before advancing more than one source frame per output frame, limit
    # the source to the new Nyquist frequency. Keep a transition band.
    if ratio > 1:
        kernel = firwin(2 * ceil(64 * ratio) + 1, .95 / ratio, window=("kaiser", 9))
        data = fftconvolve(data, kernel[:, None], axes=0, mode="same")
    # Interpolate between band-limited phases for nonintegral pitches.
    if not float(ratio).is_integer():
        data = resample_poly(data, 8, 1, axis=0, window=("kaiser", 9))
        positions = positions * 8
    timeline = np.arange(len(data))
    return np.column_stack([np.interp(positions, timeline, channel, right=0) for channel in data.T])


def play(dest, model, events, seconds, *, named=False):
    require(number(seconds, 1 / RATE, 120), "invalid_duration")
    model, stem, media = verified_media(dest, model, named=named)
    result = np.zeros((round(seconds * RATE), model["channels"]))
    samples = {}
    for start, key, velocity, length in events:
        require(number(start, 0, seconds) and number(length, 1 / RATE, seconds), "invalid_time")
        a, end = round(start * RATE), round((start + length) * RATE)
        require(0 <= a < end <= len(result), "invalid_time")
        index = select(model, key, velocity)
        if velocity == 0:
            continue
        if index not in samples:
            raw = media[sample_name(stem, index)]
            samples[index], rate = sf.read(BytesIO(raw), always_2d=True)
            require(rate == RATE and samples[index].shape == (FRAMES, model["channels"]), "invalid_media")
        z = model["zones"][index]
        release = round(z["envelope"][3] * RATE)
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
