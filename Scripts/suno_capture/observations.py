"""Local evidence for a rendered lane, independent of provider MIDI."""
import numpy as np
import soundfile as sf
from scipy.sparse import csr_matrix

from .media import ACTIVE_PEAK, ACTIVE_POWER, require
from .reference import checked_path, onsets, spectral_blocks


def dictionary(rate, size, model):
    """Build per-key spectra using measured harmonic magnitudes or a neutral bank."""
    weights = np.asarray(model if model is not None else [1, .55, .35, .25, .2, .15], dtype=float)
    require(weights.ndim == 1 and 0 < len(weights) <= 64 and np.isfinite(weights).all()
            and weights[0] > 0 and weights.min() >= 0, "invalid_instrument_model")
    pitches = np.arange(21, 109)
    centers = 440 * 2.0**((pitches-69)/12) * size / rate
    bank = np.zeros((len(centers), size // 2 + 1))
    for i, center in enumerate(centers):
        for partial, weight in enumerate(weights, 1):
            x = center * partial
            start = max(1, int(x) - 1)
            if start >= bank.shape[1]:
                break
            stop = min(bank.shape[1], start + 4)
            bank[i, start:stop] += weight * np.sinc((np.arange(start, stop) - x) / 2)**2
    bank /= np.maximum(1e-12, np.linalg.norm(bank, axis=1))[:, None]
    return csr_matrix(bank), np.rint(centers).astype(int).clip(0, bank.shape[1]-1)


def fit(bank, bins, spectrum):
    """Greedy initialization followed by nonnegative coordinate refinement."""
    y = spectrum.copy()
    candidates = []
    strongest = float(np.max(y))
    for _ in range(8):
        scores = (bank @ y) * (y[bins] > .08 * strongest)
        index = int(np.argmax(scores))
        if index in candidates or scores[index] <= .1 * strongest:
            break
        candidates.append(index)
        row = slice(bank.indptr[index], bank.indptr[index + 1])
        where = bank.indices[row]
        y[where] = np.maximum(0, y[where] - scores[index] * bank.data[row])
    if not candidates:
        return []
    columns = bank[candidates].toarray()
    coef = np.zeros(len(candidates))
    residual = spectrum.copy()
    for _ in range(20):
        prior = coef.copy()
        for i, column in enumerate(columns):
            residual += coef[i] * column
            coef[i] = max(0, np.sum(column * residual) - .02 * strongest)
            residual -= coef[i] * column
        if np.max(np.abs(coef - prior)) <= 1e-5 * strongest:
            break
    return [(index + 21, float(amount)) for index, amount in zip(candidates, coef)
            if amount >= .1 * strongest]


def observe(root, part, *, model=None):
    """Keep observed times in native frames. No fitted audio is carried into the score."""
    media = part["media"]
    require(part["role"] != "voice" and not media["silent"], "ineligible_observation")
    path = checked_path(root, media)
    rate, length = media["rate"], media["frames"]
    hop = max(1, round(rate * .005))
    short = 2**round(np.log2(rate * 1024 / 48000))
    flux, levels = [], []
    previous = np.zeros((1, short//2 + 1))
    # A short impulse can cross the acquisition peak limit with almost
    # no windowed power. Keep raw hop support, including the final partial hop.
    support = []
    with sf.SoundFile(path) as src:
        for block in src.blocks(blocksize=hop * 256):
            starts = np.arange(0, len(block), hop)
            widths = np.diff(np.r_[starts, len(block)])
            peaks = np.maximum.reduceat(np.max(np.abs(block), axis=1), starts)
            power = np.add.reduceat(block * block, starts, axis=0) / widths[:, None]
            support.extend((peaks >= ACTIVE_PEAK) | np.any(power >= ACTIVE_POWER, axis=1))
        for _, (power,) in spectral_blocks([src], rate, length, short, hop):
            mag = np.sqrt(power.sum(axis=1))
            flux.extend(np.maximum(0, np.diff(mag, axis=0, prepend=previous)).sum(axis=1))
            previous = mag[-1:].copy()
            levels.extend((mag**2).sum(axis=1))
    attacks = onsets(np.asarray(flux), hop, rate).tolist()
    for index, neighbor in ((0, 1), (len(support) - 1, len(support) - 2)):
        if support[index] and (len(support) == 1 or not support[neighbor]):
            if all(abs(at - index * hop) >= hop * 2 for at in attacks):
                attacks.append(index * hop)
    attacks.sort()
    notes = []
    if part["role"] in ("drums", "noise"):
        for start, following in zip(attacks, attacks[1:] + [length]):
            end = min(start + round(rate * .2), following)
            notes.append([start, end, None, float(levels[start // hop])])
    else:
        size = 8 * short
        bank, bins = dictionary(rate, size, model)
        live = {}
        stride = hop * 4
        with sf.SoundFile(path) as src:
            for centers, (power,) in spectral_blocks([src], rate, length, size, stride):
                for at, spec in zip(centers.tolist(), np.sqrt(power.sum(axis=1))):
                    peaks = dict(fit(bank, bins, spec)) if np.sum(spec * spec) >= 10**-7.5 else {}
                    for key in set(live) - peaks.keys():
                        start, amplitude = live.pop(key)
                        if at - start >= stride * 2:
                            notes.append([start, at, key, amplitude])
                    for key, weight in peaks.items():
                        start, peak = live.get(key, (at, 0.0))
                        live[key] = (start, max(peak, weight))
        for key, (start, amplitude) in live.items():
            if length - start >= stride * 2:
                notes.append([start, length, key, amplitude])
    # Preserve transients and active unpitched spans even when no key fits.
    audible = np.asarray(support) | (np.asarray(levels) >= ACTIVE_POWER)
    edges = np.flatnonzero(np.diff(np.r_[False, audible, False]))
    spans = [[int(a*hop), min(length, int(b*hop))] for a, b in edges.reshape((-1, 2))]
    require(notes or attacks or spans, "transcription_unavailable")
    return dict(source=media["pcm_sha256"], rate=rate, attacks=attacks, spans=spans, notes=sorted(notes))
