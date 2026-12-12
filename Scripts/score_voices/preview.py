"""Offline diagnostic playback. The binding test must also measure actual Logic output."""
from pathlib import Path

import numpy as np
import soundfile as sf

from .exs import _stem, sample_name, verify
from .model import FRAMES, LOOP, RATE, number, require, select


def play(dest, model, events, seconds, *, named=False):
    verify(dest, model, named=named)
    stem = _stem(model, named)
    require(number(seconds, 1 / RATE, 120), "invalid_duration")
    result = np.zeros((round(seconds * RATE), model["channels"]))
    samples = {}
    for start, key, velocity, length in events:
        require(number(start, 0, seconds) and number(length, 1 / RATE, seconds - start), "invalid_time")
        index = select(model, key, velocity)
        if velocity == 0:
            continue
        if index not in samples:
            samples[index], rate = sf.read(Path(dest) / sample_name(stem, index), always_2d=True)
            require(rate == RATE and samples[index].shape == (FRAMES, model["channels"]), "invalid_media")
        z = model["zones"][index]
        release = z["envelope"][3]
        a, b = round(start * RATE), min(len(result), round((start + length + release) * RATE))
        t = np.arange(b - a)
        x = t * 2**((key - z["root"]) / 12)
        if z["articulation"] == "sustain":
            left, right = LOOP
            x = np.where(x >= right, left + (x - left) % (right - left), x)
        data = samples[index]
        timeline = np.arange(FRAMES)
        note = np.column_stack([np.interp(x, timeline, channel, right=0) for channel in data.T])
        amp = np.clip((length + release - t / RATE) / release, 0., 1.)
        result[a:b] += note * (amp * velocity / 127)[:, None]
    return result
