"""Offline sampler for voice selection, headroom and coverage, never for host qualification."""

from collections import defaultdict
from dataclasses import replace

import numpy as np

from .dynamics import STRIKES, VELOCITY, layout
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


def spans(clock, rows, zones, mapping):
    """(start, end of the key, frames that sound, zone) of every note. A one-shot recording plays to its end, whatever the note's length,
    unless a hit of another key with its exclusive number, or the ninth strike of its own key, ends it. rows are sorted."""
    counters = defaultdict(int)
    result = []
    choked, struck_keys = {}, defaultdict(list)
    for a, b, key, velocity in rows:
        start, end = round(clock.seconds(a) * RATE), round(clock.seconds(b) * RATE)
        chosen = int(mapping[counters[key] % len(mapping), key, velocity])
        zone = zones[chosen]
        counters[key] += 1
        item = [start, end, len(zone.wave) if zone.oneshot else end - start, chosen]
        ended = []
        if zone.choke:
            ended += [q for k, q in choked.get(zone.choke, ()) if k != key]
            choked[zone.choke] = [(k, q) for k, q in choked.get(zone.choke, ()) if k == key] + [(key, item)]
        if zone.oneshot:
            live = struck_keys[key] = [q for q in struck_keys[key] if q[0] + q[2] > start]
            ended += live[:max(0, len(live) + 1 - STRIKES)]
            live.append(item)
        for q in ended:
            q[2] = max(1, min(q[2], start - q[0]))
        result.append(item)
    return result


def play(clock, line, zones):
    mapping = layout(zones)
    size = round(clock.starts[-1] * RATE)
    require(size <= 80_000_000, "recording_too_long")
    out = np.zeros((size, 2), "f")
    activity = []
    for (_, _, key, velocity), (start, end, frames, chosen) in zip(line.rows, spans(clock, line.rows, zones, mapping)):
        y = note(zones[chosen], key, velocity, frames)
        count = min(len(y), size - start)
        require(count > 0, "empty_note")
        out[start : start + count] += y[:count]
        activity.append((chosen, amplitude(y[: end - start])))
    return out, activity


def block_power(pcm, hop):
    """Stereo energy in complete, nonoverlapping windows."""
    n = len(pcm) // hop * hop
    return np.mean(pcm[:n].reshape((-1, hop, 2)) ** 2, axis=(1, 2), dtype="float64")


def band_power(pcm, hop):
    """block_power, split at 120, 300, 800, 2500 and 6000 Hz."""
    n = len(pcm) // hop * hop
    spectrum = np.abs(np.fft.rfft(pcm[:n].reshape((-1, hop, 2)), axis=1)) ** 2
    edges = [0] + [round(f * hop / RATE) for f in (120, 300, 800, 2500, 6000)]
    return np.add.reduceat(spectrum.mean(axis=2), edges, axis=1) * 2 / hop ** 2


def expression(clock, target, bundle, *, tiers=False):
    """Estimate note dynamics from summed power on the stem's absolute clock.

    Each sparse column is one key's contribution at its original strike
    velocity, including the instrument's sustain loop. Solve for power
    multipliers jointly over all voices of a stem. Clamp to the original
    velocity layer, so the fit can never select a different recording.

    The hits of a drum kit are told apart by band, may use the whole range of their layer and are not rounded: a transcribed drum
    velocity says little about the level, and the Sampler's own law (-30 dB x (127 - v) / (127 + v)) turns the level into a velocity.
    """
    kit = all(line.role == "drums" for line, _ in bundle)
    hop = RATE // 50 if kit else RATE // 25
    from scipy.sparse import csc_matrix

    rows = []
    cols = []
    arrays = []
    records = []
    count = int(round(clock.starts[-1] * RATE)) // hop
    require(count > 0 and len(target) // hop <= count, "expression_clock")
    power = band_power if kit else (lambda x, n: block_power(x, n)[:, None])      # a kick and a hat of one moment differ only by band
    y = power(target, hop)
    width = y.shape[1]
    y = np.pad(y, ((0, count - len(y)), (0, 0)))
    scale = np.maximum(y.mean(axis=0), 1e-12 * max(y.mean(), 1e-30))
    y = (y / scale).ravel() if kit else y.ravel()
    for line, zones in bundle:
        m = layout(zones)
        require(len(m) == 1, "non_deterministic_bank")
        for (a, b, k, v), (on, off, frames, chosen) in zip(line.rows, spans(clock, line.rows, zones, m)):
            z = zones[chosen]
            wave = note(z, k, v, frames)
            j = on // hop
            p = power(np.pad(wave, ((on % hop, hop - 1), (0, 0))), hop)[: max(0, count - j)]
            p = (p / scale).ravel() if kit else p.ravel()
            rows.extend(range(j * width, j * width + len(p)))
            cols.extend([len(records)] * len(p))
            arrays.extend(p)
            strength = amplitude(wave[: off - on])
            # Keep the quietest playable input distinct from velocity-one triggers.
            reach = 127 if kit else 28
            low = max(z.soft, min(v, 2), v - reach)
            while low < v and VELOCITY[low] / VELOCITY[v] * strength < 0.0017:
                low += 1
            high = min(z.hard, 127, v + reach)
            records.append((low, high, v))
    lo, hi, init = np.array(records).T
    lower = (VELOCITY[lo] / VELOCITY[init]) ** 2
    upper = (VELOCITY[hi] / VELOCITY[init]) ** 2
    gains = np.ones(len(records))
    matrix = csc_matrix((arrays, (rows, cols)), shape=(len(y), len(gains)))
    require(y.mean() > 0.0, "empty_expression_reference")
    weight = 1 / np.maximum(0.075 * y.mean(), 0.5 * (y + matrix @ gains))
    weight = weight * weight
    norm = matrix.T @ (weight * y)
    for _ in range(400 if kit else 12):      # a kit's hits may lie 25 dB from where they start
        denom = matrix.T @ (weight * (matrix @ gains))
        proposed = gains * (norm + 0.06) / (denom + 0.06)
        gains = np.clip(proposed, lower, upper)
    require(np.isfinite(gains).all(), "expression_fit")
    values = VELOCITY[init] * np.sqrt(gains)
    above = np.clip(np.searchsorted(VELOCITY, values), 1, 127)
    chosen = np.clip(
        above - (abs(values - VELOCITY[above - 1]) < abs(values - VELOCITY[above])).astype(int), lo, hi
    )
    if tiers and not kit:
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
