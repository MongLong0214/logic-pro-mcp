"""Synthesize one sample per zone. The only input is a validated voice."""
import numpy as np
from scipy.signal import butter, firwin, lfilter, resample_poly, sosfilt

from .model import FRAMES, RATE, loop_for, require, validate


def _attack(t, length):
    if not length:
        return 1.
    return np.sin(.5 * np.pi * np.minimum(1., t / length))**2


# Smooth the edge of the output band and remove modulation sidebands
# before decimation. All synthesis, including noise, runs at double rate.
_DECIMATE = firwin(321, .47, window=("kaiser", 10))


def _dry(z, rng):
    rate = 2*RATE
    t = np.arange(2*FRAMES) / rate
    start, stop = loop_for(z)
    attack, decay, sustain, _ = z["envelope"]
    ratio, glide = z["sweep"]
    transient = 1.
    if sustain:
        steady = (start - RATE//60) / RATE
        taper = min(.12, steady/3)
        transient = 1 - _attack(np.maximum(0., t - (steady-taper)), taper)

    # Integrate the pitch envelope only once. The accumulated phase stays
    # continuous when its derivative reaches the steady-state frequency.
    rate_offset = (ratio-1) * np.exp(-t/glide) * transient
    phase_time = t.copy()
    phase_time[1:] += np.cumsum((rate_offset[1:] + rate_offset[:-1]) / (2*rate))

    def oscillator(hz):
        # Omit only the inaudible portion of a sweep that crosses Nyquist.
        band = np.clip((RATE/2 - hz*(1 + rate_offset))/(.04*RATE), 0., 1.)
        return band * np.sin(2*np.pi*hz*phase_time + rng.uniform(-np.pi, np.pi))

    f0 = 440 * 2**((z["root"] - 69) / 12)
    tone = np.zeros_like(t)
    for k, amount in enumerate(z["partials"], 1):
        hz = k * f0 * np.sqrt(1 + z["stiffness"] * k * k)
        if not amount or hz >= RATE/2:
            continue
        if sustain:
            # Each stretched partial must also meet its own phase at the
            # loop boundary. A crossfade of opposing phases loses amplitude.
            cycles = round(hz * (stop-start)/RATE)
            hz = cycles * RATE / (stop-start)
        tone += amount * oscillator(hz)
    require(not sustain or np.any(tone[2*start:2*stop]), "no_audible_partial")
    tone *= sustain + (1-sustain)*np.exp(-np.maximum(0, t-attack)/decay)*transient
    for hz, amount, tau in z["modes"]:
        tone += amount * oscillator(hz) * np.exp(-t/tau) * transient
    tone *= _attack(t, attack)
    for low, high, amount, rise, tau in z["noise"]:
        sections = butter(2, [low, high], btype="bandpass", fs=rate, output="sos")
        band = sosfilt(sections, rng.standard_normal(len(t)))
        band /= max(1e-9, np.std(band))
        tone += amount * band * _attack(t, rise) * np.exp(-np.maximum(0, t-rise)/tau) * transient
    return resample_poly(tone, 1, 2, window=_DECIMATE)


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


def _space(signal, z, side):
    room = z["room"]
    result = _reflections(signal, room, side)
    start, stop = loop_for(z)
    seconds, amount = room
    if not start or not amount:
        return result
    # Evaluate the same delay filters with periodic input history. None of
    # the attack or pitch sweep can re-enter the loop through the room.
    period = signal[start:stop]
    omega = -2j*np.pi*np.fft.rfftfreq(len(period))
    response = np.zeros_like(omega)
    for i, n in enumerate((557, 811, 1117, 1543)):
        delay = n + side * (16 + 6*i)
        feedback = 10 ** (-3 * delay / (seconds*RATE))
        shift = np.exp(omega * delay)
        response += shift / (1 - feedback*shift)
    response *= amount * .25 * .4 / (1 - .6*np.exp(omega))
    steady = np.fft.irfft(np.fft.rfft(period)*(1+response), n=len(period))
    n = RATE//100
    fade = np.sin(np.linspace(0, np.pi/2, n))**2
    result[start-n:start] += fade * (steady[-n:] - result[start-n:start])
    result[start:stop] = steady
    return result


def sample(model, index):
    validate(model)
    require(type(index) is int and 0 <= index < len(model["zones"]), "invalid_zone")
    z = model["zones"][index]
    rng = np.random.Generator(np.random.PCG64([model["seed"], index]))
    common = _dry(z, rng)
    if model["channels"] == 1:
        signal = _space(common, z, 0)[:, None]
    else:
        width = z["width"]
        diffuse = width * _dry(z, rng) if width else 0.
        left = _space(common + diffuse, z, 0)
        right = _space(common - diffuse, z, 1)
        signal = np.column_stack((left * np.sqrt(1 - z["pan"]), right * np.sqrt(1 + z["pan"])))
    if z["articulation"] == "sustain":
        start, stop = loop_for(z)
        signal[stop:] = signal[start:start+FRAMES-stop]
    else:
        signal[-RATE//20:] *= np.linspace(1., 0., RATE//20)[:, None]
    maximum = np.abs(signal).max()
    require(np.isfinite(maximum) and maximum > 1e-8, "empty_voice")
    signal *= min(z["level"], .9 / maximum)
    return signal
