"""Synthesize one sample per zone. The only input is a validated voice."""
import numpy as np
from scipy.signal import butter, lfilter, sosfilt

from .model import FRAMES, RATE, loop_for, require, validate


def _attack(t, length):
    if not length:
        return 1.
    return np.sin(.5 * np.pi * np.minimum(1., t / length))**2


def _dry(z, rng):
    t = np.arange(FRAMES) / RATE
    attack, decay, sustain, _ = z["envelope"]
    ratio, glide = z["sweep"]
    # Integral of 1 + (ratio - 1) exp(-t/glide), in seconds.
    phase_time = t - (ratio - 1) * glide * np.expm1(-t / glide)
    f0 = 440 * 2**((z["root"] - 69) / 12)
    tone = np.zeros_like(t)
    for k, amount in enumerate(z["partials"], 1):
        hz = k * f0 * np.sqrt(1 + z["stiffness"] * k * k)
        if amount and hz * max(1, ratio) < RATE / 2:
            tone += amount * np.sin(2 * np.pi * hz * phase_time + rng.uniform(-np.pi, np.pi))
    require(sustain == 0 or np.any(tone), "no_audible_partial")
    tone *= sustain + (1 - sustain) * np.exp(-np.maximum(0, t - attack) / decay)
    for hz, amount, tau in z["modes"]:
        if hz * max(1, ratio) < RATE / 2:
            phase = 2 * np.pi * hz * phase_time + rng.uniform(-np.pi, np.pi)
            tone += amount * np.sin(phase) * np.exp(-t / tau)
    tone *= _attack(t, attack)
    for low, high, amount, rise, tau in z["noise"]:
        sections = butter(2, [low, high], btype="bandpass", fs=RATE, output="sos")
        band = sosfilt(sections, rng.standard_normal(FRAMES))
        band /= max(1e-9, np.std(band))
        tone += amount * band * _attack(t, rise) * np.exp(-np.maximum(0, t - rise) / tau)
    return tone


def _reflections(signal, room, side):
    seconds, amount = room
    if not amount:
        return signal
    wet = np.zeros_like(signal)
    for index, n in enumerate((557, 811, 1117, 1543)):
        delay = n + side * (16 + 6 * index)
        feedback = 10 ** (-3 * delay / (seconds * RATE))
        # Delayed input followed by a stable train of decaying reflections.
        # A comb filter has just one delayed tap. Computing a full period
        # at a time keeps the recurrence without multiplying by zero taps.
        echo = signal[:-delay].copy()
        for start in range(delay, len(echo), delay):
            block = echo[start:start+delay]
            block += feedback * echo[start-delay:start-delay+len(block)]
        wet[delay:] += echo
    return signal + amount * .25 * lfilter([.4], [1., -.6], wet)


def sample(model, index):
    validate(model)
    require(type(index) is int and 0 <= index < len(model["zones"]), "invalid_zone")
    z = model["zones"][index]
    rng = np.random.Generator(np.random.PCG64([model["seed"], index]))
    common = _dry(z, rng)
    if model["channels"] == 1:
        signal = _reflections(common, z["room"], 0)[:, None]
    else:
        width = z["width"]
        diffuse = width * _dry(z, rng) if width else 0.
        left = _reflections(common + diffuse, z["room"], 0)
        right = _reflections(common - diffuse, z["room"], 1)
        signal = np.column_stack((left * np.sqrt(1 - z["pan"]), right * np.sqrt(1 + z["pan"])))
    if z["articulation"] == "sustain":
        # End on the exact pre-loop phase, even for an inharmonic voice.
        start, stop = loop_for(z)
        n = min(start, RATE // 20)
        fade = np.sin(np.linspace(0, np.pi/2, n))[:, None]**2
        signal[stop-n:stop] *= 1 - fade
        signal[stop-n:stop] += fade * signal[start-n:start]
        signal[stop:] = signal[start:start+FRAMES-stop]
    else:
        signal[-RATE//20:] *= np.linspace(1., 0., RATE//20)[:, None]
    maximum = np.abs(signal).max()
    require(np.isfinite(maximum) and maximum > 1e-8, "empty_voice")
    signal *= min(z["level"], .9 / maximum)
    return signal
