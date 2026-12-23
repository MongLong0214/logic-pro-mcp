"""A separate MIDI performance exercising the same software instruments, one at a time."""
from collections import Counter
from dataclasses import replace
import math

import numpy as np
from scipy.fft import rfft

from . import beat
from .notes import UNPITCHED
from .storage import require
from .voices import amplitude, hz, rms

CASES = ("reference", "octave", "insert", "harmony", "chord", "soft", "loud", "moved")


PITCH = .015  # measure(): least direct-fundamental fraction of a pitched study note


def _pitched(root, keys, ok):
    """(shift, new, third) of the study around root; new is the closest unplayed key the bank voices (ok)."""
    shift = 12 if root <= 84 else -12
    within = [k for k in range(max(21, min(keys) - 12), min(108, max(keys) + 12) + 1)
              if k not in keys and k != root + shift and ok(k)]
    new = min(within, key=lambda k: abs(root - k)) if within else root + 2
    third = root + 4 if root <= 92 else root - 4
    return shift, new, third


def voiced(zones):
    """key -> True when the bank's own voice for key (velocity 88, first cycle) passes measure()'s pitch rule."""
    from .dynamics import layout
    from .render import note
    from .voices import RATE
    mapping = layout(zones)

    def ok(key):
        if not 0 <= key < 128 or mapping[0, key, 88] < 0:
            return False
        y = note(zones[int(mapping[0, key, 88])], key, 88, RATE // 2)
        return float(_signature(y, key, RATE)[0] ** 2) >= PITCH
    return ok


def choose(line, ok):
    """[root, new] for a pitched line when the default study (most common key) asks the bank for a note it cannot
    voice: the most common key whose study notes all pass ok. None when the default passes or nothing does."""
    keys = Counter(k for a, b, k, v in line.rows)
    for rank, (root, _) in enumerate(keys.most_common()):
        shift, new, third = _pitched(root, keys, ok)
        if all(ok(k) for k in (root, root + shift, new, third)):
            return None if rank == 0 and new == _pitched(root, keys, lambda k: True)[1] else [root, new]
    return None


def study(score, record):
    """The edit study prepare published (edit.json): the same lifts and the same voiced keys every time."""
    return design(score, record.get("lifted"), record.get("picks"))


def design(original, lifted=None, picks=None):
    """An independent reference and third make the chord test falsifiable by subtraction.
    lifted {line name: {"rows": [[index, velocity], ...]}}: A3 lifts of study notes (runner.programs, edit.json).
    picks {line name: [root, new]}: study keys chosen by choose() on the line's bank (runner.programs, editPicks)."""
    clock = beat.Clock.make([500000] * (2 + 4 * len(original.lines)))
    lines, plan = [], []
    for index, line in enumerate(original.lines):
        start = clock.bar + index * 4 * clock.bar
        keys = Counter(k for a, b, k, v in line.rows)
        root = keys.most_common(1)[0][0]
        kit = line.role in UNPITCHED
        if kit:
            shift = 12 if root <= 69 else -12
            new = next((k for k in (38, 42, 49, 54, 64, 70) if k not in keys), 51)
            third = 42 if root != 42 else 36
        else:
            pick = (picks or {}).get(line.name)
            root = pick[0] if pick else root
            shift, new, third = _pitched(root, keys, lambda k: True)
            new = pick[1] if pick else new
        made = []
        for slot, pitch in enumerate((root, root + shift, new, third, root, root, root, root)):
            on = start + slot * 2 * beat.PPQ + (beat.PPQ // 2 if slot == 7 else 0)
            velocity = 42 if slot == 5 else 112 if slot == 6 else 88
            for key in ((root, third) if slot == 4 else (pitch,)):
                made.append((on, on + beat.PPQ, key, velocity))
        cc = ((0, 11, 127), (clock.end - 2, 11, 127))
        made = sorted(made)
        for i, w in (lifted or {}).get(line.name, {}).get("rows", []):
            a, b, k, _ = made[i]
            made[i] = (a, b, k, w)
        lines.append(replace(line, rows=tuple(made), cc=cc))
        plan.append(dict(name=line.name, start=clock.seconds(start), pitches=[root, root + shift, new, third],
                         steps=shift, kit=kit, newKey=new not in keys))
    return replace(original, clock=clock, lines=tuple(lines), markers=()), plan


def _signature(pcm, key, rate):
    length = min(len(pcm), int(.44 * rate))
    freq = np.fft.rfftfreq(rate, 1. / rate)
    w = np.hanning(length)
    spectrum = (abs(rfft(pcm[:length].T * w, n=rate)) ** 2).sum(axis=0)
    total = max(1.e-16, float(spectrum.sum()))
    fractions = []
    for factor in range(1, 13):
        center = hz(key) * factor
        band = np.abs(freq - center) <= max(4., center * .035)
        fractions.append(float(spectrum[band].sum() / total))
    return np.sqrt(fractions)


def _arrival(pcm, rate):
    peak = amplitude(pcm)
    above = np.flatnonzero(np.max(np.abs(pcm), axis=1) > max(.001, .1 * peak))
    return float(above[0] / rate) if len(above) else None


def measure(pcm, rate, plan):
    """Use the probe bounce at the prescribed timeline. No alignment or gain fit."""
    require(pcm.ndim == 2 and pcm.shape[1] == 2 and np.isfinite(pcm).all()
            and rate in (44100, 48000), "invalid_edit_bounce")
    records = []
    for trial in plan:
        start = round(trial["start"] * rate)
        require(start + 8 * rate <= len(pcm), "short_edit_bounce")
        frames = pcm[start:start + 8 * rate].reshape(8, rate, 2).astype("float64")
        clips = frames[:, :rate // 2].copy()
        clips[-1] = frames[-1, rate // 4:rate // 4 + rate // 2]
        peaks = [amplitude(x) for x in clips]
        levels = [rms(x) for x in clips]
        errors = [name + "_silent" for name, peak in zip(CASES, peaks) if peak <= .001]
        movement = [_arrival(frames[i], rate) for i in (0, 7)]
        lag = None if None in movement else movement[1] - movement[0]
        if lag is None or abs(lag - .25) > .003:
            errors.append("timing")
        delta = 20 * math.log10(max(1.e-10, levels[6]) / max(1.e-10, levels[5]))
        if delta < 1.:
            errors.append("velocity")
        # Verify that the two isolated reference voices are both present
        # at once. A monophonic patch fails even if the chord slot is loud.
        residual = rms(clips[4] - clips[0] - clips[3])
        relative = residual / max(1.e-10, min(levels[0], levels[3]))
        if relative > .24:
            errors.append("chord")
        color = []
        direct = []
        if not trial["kit"]:
            bands = [_signature(clip, k, rate) for clip, k in zip(clips[:4], trial["pitches"])]
            direct = [float(b[0] ** 2) for b in bands]
            for s in bands[1:]:
                color.append(float(sum(s * bands[0]) / max(1.e-9, np.linalg.norm(s) * np.linalg.norm(bands[0]))))
            if min(direct) < PITCH:
                errors.append("pitch")
            if min(color) < .65:
                errors.append("timbre")
        records.append(dict(**trial, peaks=peaks, rms=levels, failures=errors, shift=lag,
                            velocityDb=delta, chordResidual=relative, similarity=color, fundamental=direct))
    return records
