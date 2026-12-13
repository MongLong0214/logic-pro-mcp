"""Sustain tracking with separate attack and release thresholds for pitched instruments."""
import numpy as np
from scipy.ndimage import (binary_closing, binary_opening, binary_propagation,
                           gaussian_filter1d, maximum_filter1d)

from .arrange import RANGES


def supported(role):
    lo, hi = RANGES.get(role, (21, 108))
    valid = np.zeros(128, bool)
    valid[lo:hi + 1] = True
    return valid


def _harmonics(fundamental, score):
    # A shared, time-varying profile is strong evidence that a high partial
    # belongs to a lower note. Do not discard an octave simply for being an octave.
    score = score.copy()
    for step, threshold in ((12, .79), (19, .57), (24, .48), (28, .37), (31, .35),
                            (34, .28), (36, .26), (38, .20), (40, .18)):
        low = fundamental[:, :-step]
        high = fundamental[:, step:]
        cap = np.minimum(high, low * threshold)
        residual = np.maximum(0., high - .55 * cap)
        # Preserve a separately struck or rearticulated upper voice.
        old_lo = np.pad(low, ((8, 0), (0, 0)))[:-8]
        old_hi = np.pad(high, ((8, 0), (0, 0)))[:-8]
        distinct = (high > 2.5 * old_hi) & (low < old_lo * 1.3)
        amount = np.where(distinct, 0., np.minimum(cap, residual) * .72)
        score[:, step:] -= amount
    np.maximum(score, 0., out=score)
    return score


def sounding(fund, score, role):
    """Hysteresis in true time (10 ms frames), with a separate evidence test per key."""
    smooth = gaussian_filter1d(fund, 2.35, axis=0)
    activity = _harmonics(smooth, gaussian_filter1d(score, 2.65, axis=0))
    activity[:, ~supported(role)] = 0
    # Discount diffuse, non-tonal high frequencies. Do not fit a target
    # polyphony or manufacture a chord when only one note has support.
    register = {"guitar": 76, "synth": 84, "effects": 81, "strings": 90,
                "brass": 80}.get(role, 89)
    weights = 2 ** (-np.maximum(0., (np.arange(128) - register) / 14))
    activity *= weights.astype("float32")
    maximum = maximum_filter1d(activity.max(axis=1), 11)
    peak = float(np.percentile(maximum, 97))
    # In long decays, a quieter local peak alone is insufficient evidence
    # for a new attack. Sustain can continue through it.
    gate = np.maximum(peak * .029, maximum * .205)
    if role in ("effects", "brass", "strings"):
        gate = np.maximum(peak * .038, maximum * .28)
    gate = np.maximum(.00018, gate)
    seed = activity > gate[:, None]
    keep = activity > np.maximum(.00009, .48 * gate[:, None])
    adjacent = np.maximum(np.roll(activity, -1, axis=1), np.roll(activity, 1, axis=1))
    # A bent string tends to oscillate between adjacent bins. Only permit a
    # real semitone cluster if both tracks are independently sustained.
    ambiguous = (adjacent > activity * 1.25) & (activity < maximum[:, None] * .55)
    seed &= ~ambiguous
    span = 13 if role in ("synth", "effects", "strings") else 9
    seed = binary_opening(binary_closing(seed, structure=np.ones((4, 1))), np.ones((span, 1)))
    keep = binary_closing(keep, np.ones((12 if role in ("synth", "strings") else 8, 1)))
    # The 3x1 propagator cannot jump to a neighbouring pitch.
    vertical = np.ones((3, 1))
    active = binary_propagation(seed, structure=vertical, mask=keep | seed)
    if role not in ("keyboard", "guitar", "synth"):
        return active
    # Attenuate decaying resonances relative to each note's own recent
    # peak as well as the current chord. Preserve brief amplitude dips.
    voice = gaussian_filter1d(score, 2.3, axis=0)
    top = maximum_filter1d(voice.max(axis=1), 13)
    threshold = np.maximum(.045 * np.percentile(top, 97), .29 * top)
    attacks = active & (voice > threshold[:, None])
    attacks = binary_opening(binary_closing(attacks, np.ones((4, 1))), np.ones((8, 1)))
    past = maximum_filter1d(voice, 62, origin=30, axis=0)
    floor = np.maximum(past * .21, .58 * threshold[:, None])
    tails = active & binary_closing(voice > floor, np.ones((7, 1)))
    return binary_propagation(attacks, structure=vertical, mask=tails | attacks)


def bass_mask(fund, score):
    """Use the observed fundamental family, even if the second partial is the loudest."""
    pitch = score.copy()
    pitch[:, ~supported("bass")] = 0
    pitch[:, 49:] *= np.geomspace(.85, .025, pitch.shape[1] - 49).astype("float32")
    for i in (12, 19, 24):
        low = fund[:, :-i]
        residual = np.where(low > fund[:, i:] * .28, .44, 1.)
        pitch[:, i:] *= residual
    return gaussian_filter1d(pitch, 1.3, axis=0)


def refine_gate(events, role, duration):
    """Reject short unstable fragments without merging distinct repeated strikes."""
    from dataclasses import replace
    from .performance import tidy
    if not events:
        return []
    valid = supported(role)
    seq, latest = [], {}
    span = {"bass": .065, "effects": .13, "synth": .10, "strings": .125}.get(role, .075)
    for note in sorted(events):
        if not valid[note.key] or note.stop - note.start < span:
            continue
        i = latest.get(note.key)
        if role != "bass" and i is not None:
            old = seq[i]
            if note.start - old.stop < .08 and (note.start - old.start < .156 or
                                               note.velocity < old.velocity - 9):
                seq[i] = replace(old, stop=max(note.stop, old.stop))
                continue
        latest[note.key] = len(seq)
        seq.append(note)
    return tidy(seq, role, duration)
