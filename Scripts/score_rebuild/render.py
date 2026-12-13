"""Offline sampler for voice selection, headroom and coverage, never for host qualification."""
from collections import defaultdict
from dataclasses import replace

import numpy as np

from .dynamics import VELOCITY, layout
from .storage import require
from .voices import RATE, amplitude, rms


def note(zone, key, velocity, frames, release=252):
    require(0 < frames < RATE * 1800 and 0 < velocity <= 127 and 0 <= key < 128, "bad_note")
    wave = zone.wave
    length = frames + release
    # Retain a tail only at note-off. A long key can hold a pitched loop.
    if key == zone.root and zone.loop is None:
        return _simple(wave, frames, length, velocity)
    pos = np.arange(length, dtype="float64") * 2 ** ((key - zone.root) / 12.)
    if zone.loop:
        a, b = zone.loop
        pos = np.where(pos >= b, a + (pos - a) % (b - a), pos)
    audible = pos < len(wave) - 1
    idx = pos[audible].astype(int)
    frac = (pos[audible] - idx).astype("f")
    out = np.zeros((length, 2), "f")
    out[audible] = wave[idx] * (1. - frac[:, None]) + wave[idx + 1] * frac[:, None]
    return _simple(out, frames, length, velocity)


def _simple(x, frames, length, velocity):
    y = x[:length].copy()
    if len(y) > frames:
        y[frames:] *= np.linspace(1., 0., length - frames, dtype="f")[:len(y) - frames, None]
    y *= VELOCITY[velocity]
    return y


def play(clock, line, zones):
    mapping = layout(zones)
    size = round(clock.starts[-1] * RATE)
    require(size <= 80_000_000, "recording_too_long")
    out = np.zeros((size, 2), "f")
    counters = defaultdict(int)
    activity = []
    for a, b, key, velocity in line.rows:
        start = round(clock.seconds(a) * RATE)
        end = round(clock.seconds(b) * RATE)
        cycle = counters[key] % len(mapping)
        counters[key] += 1
        chosen = int(mapping[cycle, key, velocity])
        y = note(zones[chosen], key, velocity, end - start)
        count = min(len(y), size - start)
        require(count > 0, "empty_note")
        out[start:start + count] += y[:count]
        activity.append((chosen, amplitude(y[:end - start])))
    return out, activity


def calibration(clock, line, zones, intended):
    pcm, activity = play(clock, line, zones)
    peak, current = amplitude(pcm), rms(pcm)
    require(peak > .0001 and current > 0, "silent_program")
    gain = min(intended / current, .96 / peak)
    minimum = np.zeros(len(zones))
    for index, peak in activity:
        require(peak > 0., "missing_attack")
        minimum[index] = max(minimum[index], .00165 / peak)
    programs = []
    for i, zone in enumerate(zones):
        old = zone.wave
        maximum = amplitude(old)
        # Do not boost all layers to the same absolute floor. Bound the actual
        # played attacks, including short notes that do not reach peak level.
        editable = .0015 / VELOCITY[max(22, zone.soft)]
        level = min(.966 / maximum, max(editable / maximum, minimum[i], gain))
        wave = np.rint(old.astype("float64") * level * (1 << 23)) / (1 << 23)
        programs.append(replace(zone, wave=wave.astype("f")))
    return programs


def safety(clock, line, zones):
    """Check every note in isolation, even under a simultaneous louder voice."""
    preview, response = play(clock, line, zones)
    hit = {i for i, peak in response}
    used = [z for i, z in enumerate(zones) if i in hit]
    deepest = min(value for i, value in response)
    level = amplitude(preview)
    return preview, dict(peak=level, rms=rms(preview), quietestNotePeak=deepest,
                         silentVoices=sum(value <= .001 for i, value in response),
                         zonesUsed=len(hit), recordedZonesUsed=sum(z.origin == "isolated" for z in used),
                         unpitchedExtensionUsed=sum(z.origin == "kit extension" for z in used))
