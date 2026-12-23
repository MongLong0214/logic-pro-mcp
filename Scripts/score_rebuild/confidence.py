"""Diagnostic support for a supplied strike. Never used for selection or alignment."""
import math

import numpy as np

from . import refine
from .notes import UNPITCHED

RATE = refine.RATE


def _spectrum(samples):
    if len(samples) < 8:
        return None
    window = np.hanning(len(samples))
    power = np.linalg.norm(np.fft.rfft(samples * window[:, None], 16384, axis=0), axis=1)
    return power / power.max() if power.max() > 1e-8 else None


def _pitch(spectrum, key):
    """Strength and tuning of the nearest spectral peak at the fundamental."""
    if spectrum is None:
        return 0.
    centre = 440 * 2 ** ((key - 69) / 12) * 16384 / RATE
    lo = max(1, int(.94 * centre))
    hi = min(len(spectrum) - 1, math.ceil(1.06 * centre))
    peaks = [j for j in range(lo, hi) if spectrum[j-1] < spectrum[j] >= spectrum[j+1]]
    return max((float(spectrum[j]) * math.exp(-((j / centre - 1) / .025) ** 2)
                for j in peaks), default=0.)


def _kit(spectrum, key):
    """Broad GM families. A shared onset alone says little about the piece."""
    if spectrum is None:
        return 0.
    if key in (35, 36):
        band = spectrum[25:90]
    elif key in (37, 38, 39, 40):
        band = spectrum[100:220]
    elif key in (42, 44, 46, 49, 51, 52, 53, 55, 57, 59):
        band = spectrum[3500:]
    else:
        return 1.
    return min(1., 4 * float(np.linalg.norm(band) / np.linalg.norm(spectrum)))


class Evidence:
    def __init__(self, stem, role):
        self.stem = stem
        self.kit = role in UNPITCHED
        self.times = refine._attacks(stem, RATE, self.kit) / RATE if stem is not None else np.array([])

    def measure(self, note, row, clock):
        i = self.times.searchsorted(note.start)
        distance = min((abs(note.start - t) for t in self.times[max(0, i-1):i+1]), default=math.inf)
        attack = math.exp(-(distance / .025) ** 2)
        spectrum = None
        if self.stem is not None:
            end = min(note.stop, note.start + (.035 if self.kit else .22))
            spectrum = _spectrum(self.stem[round(note.start * RATE):round(end * RATE)])
        pitch = None if self.kit else _pitch(spectrum, note.key)
        if self.kit:
            attack *= _kit(spectrum, note.key)
        moved = None if row is None else clock.seconds(row[0]) - note.start
        reasons = []
        if attack < .08:
            reasons.append("no_attack")
        if moved is not None and abs(moved) > .03:
            reasons.append("moved")
        if (pitch is not None and pitch < .15) or (row is not None and row[2] != note.key):
            reasons.append("other_key")
        support = attack * (1. if self.kit else pitch)
        return dict(attack=attack, pitch=pitch, moved=moved, confidence=support, disagrees=reasons)
