"""Conventional key ranges and intensity layers. No chronological event-to-sample map."""
from collections import defaultdict
from dataclasses import dataclass, field
import math

import numpy as np
from scipy.fft import rfft

from .notes import KIT, UNPITCHED
from .storage import require
from .voices import (RATE, LIMIT, amplitude, drum_class, fade, hz,
                     pitch_shift, rms, sustain)


# Linear amplitudes measured from constant synthetic tones on a unity Sampler strip.
# Interpolation is used only for voicing and offline forecasts.
VELOCITY = np.interp(np.arange(128), [0, 1, *range(4, 127, 4), 127], [
    0., .0333762, .0390484, .0476187, .0574107, .0684959, .0809400, .0948028,
    .1101376, .1269912, .1454041, .1654104, .1870380, .2103087, .2352385,
    .2618380, .2901128, .3200631, .3516850, .3849702, .4199066, .4564784,
    .4946668, .5344499, .5758030, .6186995, .6631105, .7090051, .7563510,
    .8051147, .8552612, .9067548, .9595590, 1.,
])


HATS = (42, 44, 46)      # General MIDI closed, pedal and open hi-hat
STRIKES = 8              # the Sampler plays at most 8 strikes of one key at once; the next one ends the oldest


@dataclass(frozen=True)
class Zone:
    root: int
    low: int
    high: int
    soft: int
    hard: int
    cycle: int
    loop: tuple
    wave: np.ndarray = field(repr=False, compare=False)
    origin: str = "isolated"
    oneshot: bool = False     # the Sampler plays the recording to its end; note-off does nothing
    choke: int = 0            # a hit ends the hits of other keys with the same number (the Sampler's exclusive number)

    @property
    def label(self):
        return "Key %03d Vel %03d Take %02d" % (self.root, self.hard, self.cycle + 1)


def layout(zones):
    """Every reachable key and velocity, including unplayed edits, must have exactly one zone."""
    require(0 < len(zones) <= 4096, "invalid_zone_count")
    count = max(z.cycle for z in zones) + 1
    require(1 <= count <= 32, "invalid_cycle_count")
    index = np.full((count, 128, 128), -1, dtype="int32")
    signatures = [[] for _ in range(count)]
    for i, z in enumerate(zones):
        require(0 <= z.low <= z.root <= z.high < 128 and 0 <= z.soft < z.hard <= 127
                and z.hard - max(1, z.soft) >= 3 and 0 <= z.cycle < count, "invalid_zone")
        require(96 < len(z.wave) <= LIMIT and z.wave.shape == (len(z.wave), 2)
                and np.isfinite(z.wave).all() and .001 < amplitude(z.wave) < 1., "bad_zone_audio")
        if z.loop is not None:
            a, b = z.loop
            require(0 < a < b < len(z.wave) and b >= a + 128, "bad_sustain")
        slot = index[z.cycle, z.low:z.high + 1, z.soft:z.hard + 1]
        require(np.all(slot == -1), "zone_overlap")
        slot[:] = i
        signatures[z.cycle].append((z.root, z.low, z.high, z.soft, z.hard))
    require(np.all(index >= 0), "uncovered_key_or_velocity")
    require(all(sorted(sig) == sorted(signatures[0]) for sig in signatures), "cycle_map_changed")
    return index


def keys(observed, kit):
    if kit:
        roots = list(KIT)
    else:
        roots = sorted(set(observed))
        require(roots, "empty_instrument")
        # Keep all played keys at original pitch. Shorten interpolation distances
        # around the performance for composing and octave edits.
        low, high = max(0, roots[0] - 12), min(127, roots[-1] + 12)
        anchors = sorted({low, *roots, high})
        for a, b in zip(anchors, anchors[1:]):
            roots.extend(range(a + 4, b, 4))
        roots = sorted(set(roots) | {low, high})
    steps = [0] + [(a + b) // 2 + 1 for a, b in zip(roots, roots[1:])] + [128]
    return [(k, a, b - 1) for k, a, b in zip(roots, steps, steps[1:])]


def layers(strikes):
    """Reusable layers whose thresholds depend only on the distribution of strike strength."""
    strengths = [s.intensity for s in strikes]
    n = min(6, max(1, round(math.sqrt(len(strikes)) / 1.45)))
    boundaries = [0]
    if n > 1:
        for j in range(1, n):
            split = int(round(np.quantile(strengths, j / n)))
            if boundaries[-1] + 9 <= split <= 119:
                boundaries.append(split)
    return list(zip(boundaries, [b - 1 for b in boundaries[1:]] + [127]))


def _percussion_pad(key):
    """A playable kit for empty GM slots. These fallback keys do not add notes to the song."""
    rng = np.random.default_rng(key)
    kind = drum_class(key)
    length = .71 if key in (46, 49, 51, 52, 55, 57, 59, 81) else .38
    t = np.arange(round(RATE * length)) / RATE
    noise = rng.normal(size=t.shape)
    if kind == "kick":
        y = np.sin(2 * np.pi * (t * (52 + 5 * (key - 35)) - .85 * np.exp(-t * 45))) * np.exp(-t * 12)
        y += .08 * noise * np.exp(-t * 175)
    elif kind == "snare":
        y = .44 * noise * np.exp(-t * 18) + np.sin(2 * np.pi * t * (172 + 13 * (key - 37))) * np.exp(-t * 28)
        if key == 39:
            y = noise * sum(np.exp(-np.abs(t - delay) / .014) for delay in (0., .018, .037))
        if key == 37:
            y *= np.exp(-t * 55)
    elif kind == "metal":
        y = np.diff(noise, prepend=0.)
        ring = sum(np.sin(2 * np.pi * t * r * (260 + key)) for r in (11., 14.23, 17.2, 23.4, 31.6))
        y = (.5 * y + (.78 if key in (80, 81) else .15) * ring)
        y *= np.exp(-t * (59 if key in (42, 44, 69, 70, 80) else 8 if length > .5 else 17))
    else:
        tones = {41: 87, 43: 103, 45: 123, 47: 146, 48: 165, 50: 196,
                 60: 402, 61: 343, 62: 316, 63: 260, 64: 192, 65: 330, 66: 245}
        f = tones.get(key, 525 + (key % 7) * 117)
        phase = 2 * np.pi * t * f
        y = (np.sin(phase) + .38 * np.sin(phase * 1.69) + .16 * noise) * np.exp(-t * (45 if kind == "wood" else 17))
    return fade(np.column_stack([y, y]).astype("f"), True)


def _tone(x, root):
    """Direct fundamental audibility and pitch error of the selected single voice."""
    size = min(len(x), 17000)
    fft = 32768
    energy = np.sum(np.abs(rfft((x[:size] * np.hanning(size)[:, None]).T, fft, axis=1)) ** 2, axis=0)
    f = hz(root) * fft / RATE
    width = max(f * .035, fft * 1.15 / size)
    a = max(0, int(f - width))
    b = int(math.ceil(f + width)) + 1
    peak = a + int(np.argmax(energy[a:b]))
    cents = 1200 * math.log2(max(peak, 1) / f)
    return float(energy[a:b].sum() / max(1.e-12, energy.sum())), cents


def _representative_hits(takes, center):
    """Prefer the typical attack and decay over a loud, prematurely choked hit."""
    if len(takes) < 3:
        return sorted(takes, key=lambda s: _rank(s, center, True), reverse=True)
    profiles = []
    edges = [int(RATE * t) for t in (0., .02, .06, .12, .24, .48, .96)]
    for s in takes:
        energy = np.cumsum(np.sum(s.audio[:edges[-1]] ** 2, axis=1), dtype=float)
        bins = np.diff(np.r_[0., energy[np.minimum(edges[1:], len(energy)) - 1]])
        profiles.append(np.log10(.001 + bins / max(energy[-1], 1.e-12)))
    typical = np.median(profiles, axis=0)
    distances = np.mean(np.abs(profiles - typical), axis=1)
    scores = [_rank(s, center, True) - d for s, d in zip(takes, distances)]
    ranked = [takes[i] for i in sorted(range(len(scores)), key=scores.__getitem__, reverse=True)]
    # A short key press can choke a longer recording. The reverse would
    # require looping a transient or inventing another MIDI attack.
    lengths = np.array([len(s.audio) for s in ranked])
    target = np.quantile(lengths, .8)
    penalty = np.maximum(0., np.log(target / lengths))
    order = sorted(range(len(ranked)), key=lambda i: i / len(ranked) + penalty[i])
    return [ranked[i] for i in order]


def _rank(s, center, kit):
    if len(s.audio) < 132:
        return -math.inf
    peak = amplitude(s.audio)
    envelope = rms(s.audio[:min(len(s.audio), int(RATE * .18))])
    if peak <= .0001 or envelope < .000012:
        return -math.inf
    value = math.log10(envelope) * .30 - abs(center - s.intensity) * .022
    if kit:
        return value + .16 * math.log10(max(.001, peak))
    direct, cents = _tone(s.audio, s.key)
    return (value + .45 * math.log(max(.00001, direct)) - .006 * min(90., abs(cents))
            + min(.68, 1.3 * s.duration))


def _recording(note, root, kit):
    if note is None:
        return _percussion_pad(root), None, "kit extension"
    sample = fade(note.audio, kit)
    shift = root - note.key
    if not kit:
        fraction, cents = _tone(sample, note.key)
        if fraction > .24 and 4 < abs(cents) <= 41:
            shift -= cents / 100.
    y = fade(pitch_shift(sample, shift), kit)
    y, loop = (y, None) if kit else sustain(y, root)
    return y, loop, ("isolated" if note.key == root else "pitched extension")


def consistent(zones):
    """Reject an isolated partial or a short noisy attack when nearby roots agree.

    Compare layers at the same velocity. Every replacement is made from the
    original bank so adjacent bad regions cannot cascade through a register.
    """
    from dataclasses import replace
    from .render import note
    features = []
    for z in zones:
        pcm = note(z, z.root, 100, int(.40 * RATE), release=0)
        n = min(16384, len(pcm))
        w = np.hanning(n)
        energy = np.sum(abs(rfft(pcm[:n].T * w, n=32768)) ** 2, axis=0)
        center = hz(z.root) * 32768 / RATE
        bins = np.arange(len(energy))
        power = [energy[np.abs(bins - center * h) < max(2., 32768 / n, .028 * h * center)].sum()
                 for h in range(1, 10)]
        features.append(np.sqrt(np.asarray(power) / max(1.e-12, energy.sum())))
    profiles = np.asarray(features)
    confidence = np.linalg.norm(profiles, axis=1)
    profiles /= np.maximum(1.e-9, confidence[:, None])
    result = list(zones)
    for i, z in enumerate(zones):
        velocity = (z.soft + z.hard + 1) // 2
        neighbors = [j for j, q in enumerate(zones) if 0 < abs(z.root - q.root) <= 12
                     and q.soft <= velocity <= q.hard and q.cycle == z.cycle and confidence[j] > .60]
        if len(neighbors) < 3:
            continue
        center = np.median(profiles[neighbors], axis=0)
        center /= max(1.e-9, np.linalg.norm(center))
        similarity = np.sum(profiles * center, axis=1)
        require(np.all(np.isfinite(similarity)), "invalid_zone_spectrum")
        if np.median(similarity[neighbors]) < .83 or (similarity[i] >= .77 and confidence[i] >= .50):
            continue
        j = max(neighbors, key=lambda k: similarity[k] - .028 * abs(z.root - zones[k].root))
        donor = zones[j]
        if similarity[j] < .86 or abs(donor.root - z.root) > 6:
            continue
        wave = fade(pitch_shift(donor.wave, z.root - donor.root), False)
        wave, loop = sustain(wave, z.root)
        gain = rms(z.wave[:8192]) / max(1.e-8, rms(wave[:8192]))
        wave *= min(gain, .94 / max(1.e-8, amplitude(wave)))
        result[i] = replace(z, wave=wave, loop=loop, origin="neighbor interpolation")
    return result


def equalize(zones):
    """Smooth changes of fundamental strength across one instrument, without mixing notes."""
    from dataclasses import replace
    from scipy.fft import irfft, next_fast_len
    from .render import note
    direct = []
    for z in zones:
        voice = note(z, z.root, 100, round(.42 * RATE), release=0)
        direct.append(_tone(voice, z.root)[0])
    target = float(np.median(direct))
    result = []
    for z, fraction in zip(zones, direct):
        if fraction < .02 or fraction >= .72 * target or target < .4:
            result.append(z)
            continue
        # A broad bell avoids tuning a new oscillator to a missing fundamental.
        desired = min(.65, .8 * target)
        boost = np.clip(math.sqrt(desired * (1 - fraction) / ((1 - desired) * fraction)), 1., 3.5)
        size = next_fast_len(len(z.wave) + 8192)
        frequency = np.fft.rfftfreq(size, 1 / RATE)
        root = hz(z.root)
        bell = np.exp(-.5 * ((frequency - root) / max(11., .22 * root)) ** 2)
        spectrum = rfft(z.wave.T, n=size)
        raw = irfft(spectrum * (1 + (boost - 1) * bell), n=size)[:, :len(z.wave)].T
        wave, loop = sustain(fade(raw.astype("f"), False), z.root)
        level = rms(z.wave[:8192]) / max(1.e-8, rms(wave[:8192]))
        wave *= min(level, .94 / max(1.e-8, amplitude(wave)))
        result.append(replace(z, wave=wave, loop=loop, origin=z.origin + " equalized"))
    return result


def struck(key):
    """Zone settings of a kit piece: a hit rings on after the note, and the three hi-hat keys end each other, as in Apple's kits."""
    return dict(oneshot=True, choke=int(key in HATS))


def multisample(role, strikes, cycles=1):
    """Choose consistent timbres, not a sequence dictated by the order of the performance."""
    require(strikes and 1 <= cycles <= 8, "empty_instrument")
    kit = role in UNPITCHED
    usable = defaultdict(list)
    by_key = defaultdict(list)
    for strike in strikes:
        by_key[strike.key].append(strike)
        if amplitude(strike.audio) >= .00015 and rms(strike.audio[:6000]) >= .00003:
            usable[strike.key].append(strike)
    require(usable, "no_audible_samples")
    observed = sorted(usable)
    rendered = []
    for root, lo, hi in keys(by_key, kit):
        nearest = min(observed, key=lambda x: (abs(x - root), x))
        if kit and root not in usable:
            equivalents = [k for k in observed if drum_class(k) == drum_class(root) and abs(k - root) <= 4]
            nearest = min(equivalents, key=lambda k: abs(k - root)) if equivalents else None
        takes = usable.get(nearest, [])
        subset = by_key.get(root, takes)
        ranges = layers(subset)
        for soft, hard in ranges:
            preferred = [s for s in takes if soft <= s.intensity <= hard] or takes
            center = float(np.median([s.intensity for s in preferred])) if preferred else 89.
            candidates = (_representative_hits(preferred, center) if kit else
                          sorted(preferred, key=lambda q: _rank(q, center, False), reverse=True))
            if candidates:
                levels = [rms(s.audio[:8192]) / VELOCITY[s.intensity] for s in preferred]
                target = float(np.median(levels))
            else:
                target = .044
            for c in range(cycles):
                sample = candidates[c % len(candidates)] if candidates else None
                y, loop, kind = _recording(sample, root, kit)
                requested = target / max(1.e-8, rms(y[:8192]))
                peak = amplitude(y)
                require(peak > 1.e-7, "empty_zone")
                y *= float(np.clip(requested, .039 / peak, .94 / peak))
                rendered.append(Zone(root, lo, hi, soft, hard, c, loop, y, kind, **(struck(root) if kit else {})))
    if not kit:
        rendered = equalize(consistent(rendered))
    layout(rendered)
    return rendered


def editing_bank(line):
    """Provide reusable, unvoiced guide samples when no usable recording exists."""
    kit = line.role in UNPITCHED
    result = []
    for root, low, high in keys([row[2] for row in line.rows], kit):
        if kit:
            wave, loop = _percussion_pad(root), None
        else:
            period = RATE / hz(root)
            length = round(round(.4 * RATE / period) * period)
            phase = 2 * np.pi * np.arange(length + 1024) / period
            tone = np.sin(phase) * np.minimum(1., np.arange(len(phase)) / 256)
            wave = np.column_stack([tone, tone])
            loop = (512, 512 + length)
        wave = (.22 * wave / amplitude(wave)).astype("f")
        result.append(Zone(root, low, high, 0, 127, 0, loop, wave, "editing guide", **(struck(root) if kit else {})))
    return result
