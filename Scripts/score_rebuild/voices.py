"""Extract individual notes. No take includes a following attack or a whole chord as a key."""
from collections import defaultdict
from dataclasses import dataclass, field
from functools import lru_cache
import math

import numpy as np
from scipy.fft import rfft, irfft
from scipy.signal import correlate, resample

from .notes import UNPITCHED
from .storage import require

RATE = 44100
LIMIT = int(RATE * 1.1)


def hz(key):
    return 440. * 2. ** ((key - 69) / 12.)


def amplitude(x):
    return float(np.max(np.abs(x)))


def rms(x):
    return math.sqrt(float(np.mean(np.square(x, dtype=np.float64)))) if len(x) else 0.


def drum_class(key):
    if key in (35, 36):
        return "kick"
    if key in (37, 38, 39, 40):
        return "snare"
    if key in (42, 44, 46, 49, 51, 52, 53, 54, 55, 57, 59, 69, 70, 73, 74, 80, 81):
        return "metal"
    if key in (56, 58, 67, 68, 71, 72, 75, 76, 77):
        return "wood"
    return "skin"


@lru_cache(maxsize=512)
def pattern(key, role, size):
    f = np.fft.rfftfreq(size, 1. / RATE)
    if role in UNPITCHED:
        edges = (0, 40, 92, 170, 280, 490, 900, 2100, 4000, 6300, 11500, 18000, 22500)
        values = {
            "kick": (1., 1., .95, .27, .105, .055, .023, .051, .037, .015, .011, .003, .002),
            "snare": (.025, .05, .15, .70, 1., .55, .43, .31, .46, .37, .15, .075, .015),
            "metal": (.001, .002, .008, .009, .01, .02, .07, .24, .68, 1., .90, .58, .19),
            "skin": (.06, .28, .63, 1., .87, .52, .24, .13, .09, .04, .024, .01, .005),
            "wood": (.001, .008, .016, .024, .10, .5, 1., .87, .58, .19, .09, .02, .003),
        }[drum_class(key)]
        return np.interp(f, edges, values).astype("f")
    root = hz(key)
    harmonic = np.maximum(1., np.rint(f / root))
    width = np.maximum(np.maximum(1.02 * RATE / size, .014 * root), f * .012)
    if role in ("synth", "strings", "effects"):
        width *= 1.18
    shape = np.exp(-.5 * ((f - root * harmonic) / width) ** 2)
    partials = (.003 + shape ** 1.2) * harmonic ** (-1.35)
    partials[f < .6 * root] *= .006
    return partials.astype("f")


@dataclass
class Strike:
    key: int
    intensity: int
    start: int
    stop: int
    original: int
    audio: np.ndarray = field(repr=False, compare=False)

    @property
    def duration(self):
        return (self.stop - self.start) / RATE


def _envelope(note, t, role):
    age = (t - note.start) / RATE
    end = (t - note.stop) / RATE
    if role in UNPITCHED:
        tail = .22 if note.key in (46, 49, 51, 52, 55, 57) else .093
        level = np.exp(-np.maximum(0., age) / tail)
    else:
        tail = np.clip(note.duration * .82, .12, .46)
        level = .36 + .64 * np.exp(-np.maximum(0., age) / tail)
    onset = np.exp(np.minimum(0., age + .007) / .009)
    release = np.exp(-np.maximum(.0, end) / .021)
    return (level * onset * release * (.23 + note.intensity / 112.) ** .67).astype("f")


def _events(clock, lines, length):
    budget = 0
    events = defaultdict(list)
    intervals = []
    for line in lines:
        kit = line.role in UNPITCHED
        following = {}
        if kit:
            # A struck kit piece rings until it is struck again (or 2 s); keep the whole hit, not the MIDI note-off.
            last = {}
            for j, (a, b, k, v) in sorted(enumerate(line.rows), key=lambda z: -z[1][0]):
                following[j] = last.get(k)
                last[k] = a
        for j, (a, b, k, v) in enumerate(line.rows):
            start = max(0, round(clock.seconds(a) * RATE))
            end = min(length, round(clock.seconds(b) * RATE))
            if kit:
                nxt = following.get(j)
                ring = round(clock.seconds(nxt) * RATE) if nxt is not None else length
                end = max(end, min(length, ring, start + 2 * RATE))
            require(start + 128 < end, "unusable_note")
            length_note = min(end - start, LIMIT)
            budget += length_note * 8
            require(budget <= 1536 * 1024 ** 2, "voice_memory_limit")
            note = Strike(k, v, start, end, j, np.zeros((length_note, 2), dtype="f"))
            events[line.name].append(note)
            intervals.append(note)
    return events, intervals


def isolate(clock, lines, x):
    """Partition coincident notes, including across pad and lead, before cropping attacks."""
    require(lines and len({(v.part, v.role) for v in lines}) == 1, "invalid_voice_group")
    require(x.ndim == 2 and x.shape[1] == 2 and np.isfinite(x).all(), "bad_audio")
    role = lines[0].role
    kit = role in UNPITCHED
    n = 1024 if kit else 8192 if role == "bass" else 6144
    hop = n // 4
    window = np.sqrt(.5 * np.hanning(n + 1)[:-1]).astype("f")
    events, notes = _events(clock, lines, len(x))
    data = np.pad(x, ((n, n * 2), (0, 0)))
    matrix = np.lib.stride_tricks.sliding_window_view(data, n, axis=0)[::hop]
    # A block sees only the notes touching it. Completed crops never need an
    # intermediate copy of the entire source recording.
    batch, chunks = 96, defaultdict(list)
    for note in notes:
        begin = max(0, note.start // hop)
        stop = (note.stop + n + hop - 1) // hop
        for b in range(begin // batch, (stop - 1) // batch + 1):
            chunks[b].append((begin, stop, note))
    for b, spans in sorted(chunks.items()):
        index = b * batch
        pcm = matrix[index:index + batch]
        spectrum = rfft(pcm * window, axis=-1)
        power = np.sum(np.abs(spectrum) ** 2, axis=1)
        power /= np.maximum(1.e-12, power.sum(axis=1, keepdims=True))
        weights = []
        total = np.zeros_like(power)
        energy = np.zeros((len(pcm), 1), dtype="f")
        for first, last, note in spans:
            lo, hi = max(0, first - index), min(len(pcm), last - index)
            profile = pattern(note.key, role, n)
            times = (np.arange(lo, hi) + index) * hop - n // 2
            att = _envelope(note, times, role)
            if not kit:
                # Strong, narrow partials compete for a bin. A quiet voice
                # cannot acquire the full attack of a louder chord member.
                rel = np.sum(power[lo:hi] * profile, axis=1)
                att *= np.clip(rel, .006, 1.) ** .41
            value = att[:, None] * profile
            total[lo:hi] += value
            energy[lo:hi, 0] += att
            weights.append((lo, hi, note, value))
        if not kit:
            # Suppress unrelated spectral components even in a nominal solo.
            # Otherwise one isolated high note could replay an entire chord.
            total += .004 * energy
        total[total == 0] = 1.
        for lo, hi, note, value in weights:
            until = note.start + len(note.audio)
            hi = min(hi, (until + n + hop - 1) // hop - index)
            if hi <= lo:
                continue
            ratio = value[:hi - lo] / total[lo:hi]
            chunk = irfft(spectrum[lo:hi] * ratio[:, None, :], axis=-1) * window
            for j, frame in enumerate(chunk):
                start = (index + lo + j) * hop - n
                a, z = max(start, note.start), min(until, start + n)
                if z > a:
                    note.audio[a - note.start:z - note.start] += frame[:, a - start:z - start].T
    return events


def pitch_shift(x, steps):
    require(len(x) > 128 and abs(steps) <= 48, "invalid_sample_shift")
    if abs(steps) < .0001:
        return x[:LIMIT].copy()
    frames = int(round(len(x) * 2. ** (-steps / 12.)))
    require(96 < frames < 32 * RATE, "sample_pitch_shift")
    return resample(x, frames, axis=0)[:LIMIT].astype("f")


def fade(x, kit):
    y = x.copy()
    start = min(len(y) // 8, round(RATE * (.00043 if kit else .0016)))
    end = min(len(y) // 4, round(RATE * (.007 if kit else .017)))
    y[:start] *= np.linspace(0., 1., start, dtype="f")[:, None] ** 2
    y[-end:] *= np.cos(np.linspace(0., np.pi / 2, end))[:, None] ** 2
    return y


def sustain(x, key):
    """Match the stereo phase near loop-in and crossfade into it before the loop point."""
    period = RATE / hz(key)
    blend = int(max(.023 * RATE, period * 1.15))
    low = max(int(.056 * RATE), blend + 192)
    end = len(x) - int(.012 * RATE)
    gap = int(max(.044 * RATE, 2.5 * period))
    if end <= low + blend + gap:
        return x, None
    energy = np.r_[0., np.cumsum((x.astype("float64") ** 2).sum(axis=1))]
    energy = energy[blend:] - energy[:-blend]
    best = None
    for a in np.linspace(low, min(.43 * end, int(.41 * RATE)), 4).astype(int):
        if a < low or a + gap >= end or energy[a - blend] < .008 * np.max(energy):
            continue
        reference = x[a - blend:a].astype("float64")
        first = a + gap
        test = x[first - blend:end].astype("float64")
        cross = sum(correlate(s, t, mode="valid", method="fft") for s, t in zip(test.T, reference.T))
        left = energy[a - blend]
        right = energy[first - blend:end - blend + 1]
        similar = 2. * cross / np.maximum(1.e-18, left + right)
        distance = np.arange(first, end + 1) - a
        rank = (similar + np.minimum(.17, .54 * distance / RATE)
                - .10 * np.abs(np.log((right + .005 * left) / left)))
        j = int(rank.argmax())
        if best is None or rank[j] > best[0]:
            best = (float(rank[j]), int(a), int(first + j), float(similar[j]))
    if best is None:
        return x, None
    _, a, b, correlation = best
    y = x.copy()
    v = (.5 - .5 * np.cos(np.linspace(0., math.pi, blend)))[:, None]
    unit = np.sqrt(1. - 2. * (1. - np.clip(correlation, 0., 1.)) * v * (1. - v))
    y[b - blend:b] = (x[b - blend:b] * (1. - v) + x[a - blend:a] * v) / unit
    return y, (a, b)
