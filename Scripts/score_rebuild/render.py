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
    pos = np.arange(length, dtype="float64") * 2 ** ((key - zone.root) / 12.0)
    if zone.loop:
        a, b = zone.loop
        pos = np.where(pos >= b, a + (pos - a) % (b - a), pos)
    audible = pos < len(wave) - 1
    idx = pos[audible].astype(int)
    frac = (pos[audible] - idx).astype("f")
    out = np.zeros((length, 2), "f")
    out[audible] = wave[idx] * (1.0 - frac[:, None]) + wave[idx + 1] * frac[:, None]
    return _simple(out, frames, length, velocity)


def _simple(x, frames, length, velocity):
    y = x[:length].copy()
    if len(y) > frames:
        y[frames:] *= np.linspace(1.0, 0.0, length - frames, dtype="f")[: len(y) - frames, None]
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
        out[start : start + count] += y[:count]
        activity.append((chosen, amplitude(y[: end - start])))
    return out, activity


def block_power(pcm, hop):
    """Stereo energy in complete, nonoverlapping windows."""
    n = len(pcm) // hop * hop
    return np.mean(pcm[:n].reshape((-1, hop, 2)) ** 2, axis=(1, 2), dtype="float64")


def expression(clock, target, bundle, *, tiers=False):
    """Estimate note dynamics from summed power on the stem's absolute clock.

    Each sparse column is one key's contribution at its original strike
    velocity, including the instrument's sustain loop. Solve for power
    multipliers jointly over all voices of a stem. Clamp to the original
    velocity layer, so the fit can never select a different recording.
    """
    hop = RATE // 25
    from scipy.sparse import csc_matrix

    rows = []
    cols = []
    arrays = []
    records = []
    count = int(round(clock.starts[-1] * RATE)) // hop
    require(count > 0 and len(target) // hop <= count, "expression_clock")
    y = np.pad(block_power(target, hop), (0, count - len(target) // hop))
    for line, zones in bundle:
        m = layout(zones)
        require(len(m) == 1, "non_deterministic_bank")
        for a, b, k, v in line.rows:
            z = zones[int(m[0, k, v])]
            on, off = round(clock.seconds(a) * RATE), round(clock.seconds(b) * RATE)
            wave = note(z, k, v, off - on)
            j = on // hop
            p = block_power(np.pad(wave, ((on % hop, hop - 1), (0, 0))), hop)[: max(0, count - j)]
            rows.extend(range(j, j + len(p)))
            cols.extend([len(records)] * len(p))
            arrays.extend(p)
            strength = amplitude(wave[: off - on])
            # Keep the quietest playable input distinct from velocity-one triggers.
            low = max(z.soft, min(v, 2), v - 28)
            while low < v and VELOCITY[low] / VELOCITY[v] * strength < 0.0017:
                low += 1
            high = min(z.hard, 127, v + 28)
            records.append((low, high, v))
    matrix = csc_matrix((arrays, (rows, cols)), shape=(count, len(records)))
    lo, hi, init = np.array(records).T
    lower = (VELOCITY[lo] / VELOCITY[init]) ** 2
    upper = (VELOCITY[hi] / VELOCITY[init]) ** 2
    gains = np.ones(len(records))
    require(y.mean() > 0.0, "empty_expression_reference")
    weight = 1 / np.maximum(0.075 * y.mean(), 0.5 * (y + matrix @ gains))
    weight = weight * weight
    norm = matrix.T @ (weight * y)
    for _ in range(12):
        denom = matrix.T @ (weight * (matrix @ gains))
        proposed = gains * (norm + 0.06) / (denom + 0.06)
        gains = np.clip(proposed, lower, upper)
    require(np.isfinite(gains).all(), "expression_fit")
    values = VELOCITY[init] * np.sqrt(gains)
    above = np.clip(np.searchsorted(VELOCITY, values), 1, 127)
    chosen = np.clip(
        above - (abs(values - VELOCITY[above - 1]) < abs(values - VELOCITY[above])).astype(int), lo, hi
    )
    if tiers:
        # Respect the attack floor, original layer and maximum correction.
        chosen = np.clip(((chosen + 4) // 8) * 8, np.maximum(lo, np.minimum(8, hi)), hi)
    offset = 0
    out = []
    for line, zones in bundle:
        adjusted = tuple((a, b, k, int(chosen[offset + i])) for i, (a, b, k, v) in enumerate(line.rows))
        offset += len(line.rows)
        out.append((replace(line, rows=adjusted), zones))
    return out


def calibration(clock, line, zones, intended):
    pcm, activity = play(clock, line, zones)
    peak, current = amplitude(pcm), rms(pcm)
    require(peak > 0.0001 and current > 0, "silent_program")
    gain = min(intended / current, 0.96 / peak)
    minimum = np.zeros(len(zones))
    for index, peak in activity:
        require(peak > 0.0, "missing_attack")
        minimum[index] = max(minimum[index], 0.00165 / peak)
    programs = []
    for i, zone in enumerate(zones):
        old = zone.wave
        maximum = amplitude(old)
        # Do not boost all layers to the same absolute floor. Bound the actual
        # played attacks, including short notes that do not reach peak level.
        editable = 0.0015 / VELOCITY[max(22, zone.soft)]
        level = min(0.966 / maximum, max(editable / maximum, minimum[i], gain))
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
    return preview, dict(
        peak=level,
        rms=rms(preview),
        quietestNotePeak=deepest,
        silentVoices=sum(value <= 0.001 for i, value in response),
        zonesUsed=len(hit),
        recordedZonesUsed=sum(z.origin == "isolated" for z in used),
        unpitchedExtensionUsed=sum(z.origin == "kit extension" for z in used),
    )
