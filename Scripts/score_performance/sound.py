"""Independent acoustic witnesses. Every analysis keeps the two channels separate."""
from bisect import bisect_left
from hashlib import sha256

import numpy as np
from scipy.ndimage import median_filter
from scipy.signal import find_peaks

from .performance import Control, Evidence, Note
from .timeline import insist


def regions(samples, rate, *, percussive=False):
    """Native support and positive band flux. Keep hop state across block edges."""
    hop = max(1, round(rate*.002))
    size = 2**round(np.log2(rate*1024/48000))
    strength, flux, active = [], [], []
    window = np.hanning(size)[:, None]
    boundaries = np.searchsorted(np.fft.rfftfreq(size, 1/rate), [0, 180, 1400, 5500])
    boundaries = boundaries[boundaries < size//2 + 1]
    prev = np.zeros((1, len(boundaries), 2))
    for start in range(0, len(samples), 128*hop):
        segment = samples[start:start+128*hop]
        idx = np.arange(0, len(segment), hop)
        levels = np.sqrt(np.add.reduceat(segment**2, idx, axis=0) / np.diff(np.r_[idx, len(segment)])[:,None])
        peak = np.maximum.reduceat(np.max(np.abs(segment), axis=1), idx)
        strength.extend(np.max(levels, axis=1))
        active.extend((peak >= 1e-3) | (np.max(levels, axis=1) >= 10**-3.75))
        left = start - size//2
        right = start + idx[-1] + size//2
        data = np.pad(samples[max(0,left):right], ((max(0, -left), max(0, right-len(samples))), (0,0)))
        frames = np.lib.stride_tricks.sliding_window_view(data, size, axis=0)[::hop].transpose(0,2,1)
        power = np.abs(np.fft.rfft(frames * window, axis=1))**2
        bands = np.sqrt(np.add.reduceat(power, boundaries, axis=1))
        flux.extend(np.maximum(0, np.diff(bands, axis=0, prepend=prev)).sum((1,2)))
        prev = bands[-1:].copy()
    edges = np.flatnonzero(np.diff(np.r_[False, active, False])).reshape(-1, 2)
    spans = []
    for a, b in edges:
        start, end = int(a*hop), min(len(samples), int(b*hop))
        if spans and start - spans[-1][1] < .008 * rate:
            spans[-1] = (spans[-1][0], end)
        else:
            spans.append((start,end))
    flux = np.array(flux)
    levels = np.array(strength)
    center = median_filter(flux, 31)
    mad = median_filter(np.abs(flux - center), 31)
    peaks = find_peaks(flux, height=np.maximum(center+3*mad, .035*flux.max(initial=0)), distance=4)[0]
    attacks = []
    for i in peaks:
        after = levels[i:i+4].max(initial=0)
        before = levels[max(0,i-5):i].mean() if percussive else levels[max(0,i-16):i].max(initial=0)
        if after > 1.55*before and after >= 10**-3.75:
            attacks.append(int(i*hop))
    result = []
    for a, b in spans:
        result.append(a)
        for at in attacks[bisect_left(attacks, a):bisect_left(attacks, b)]:
            if at-result[-1] >= (.008 if percussive else .03)*rate:
                result.append(at)
    return spans, result


def spectrum(block, size):
    count = min(len(block), size)
    begin = (len(block)-count)//2
    data = block[begin:begin+count] * np.hanning(count)[:,None]
    return np.sqrt(np.sum(np.abs(np.fft.rfft(data, n=size, axis=0))**2, axis=1))


def harmonic_keys(block, rate, bass):
    """Compare normalized lag evidence with simultaneous, nonnegative harmonic fits."""
    width = 2**round(np.log2(rate*8192/48000))
    size = width*2
    if len(block) < max(8, round(.022*rate)):
        return []
    data = block[:width]
    x = spectrum(data, size)
    peaks = find_peaks(x, height=.035*x.max(initial=0))[0]
    if len(peaks) == 0:
        return []
    peaks = peaks[np.argsort(-x[peaks])[:48]]
    left, mid, right = x[peaks-1], x[peaks], x[peaks+1]
    hz = (peaks + .5*(left-right)/np.minimum(left+right-2*mid, -1e-12)) * rate/size
    strong = hz[mid >= mid.max()*.12]
    candidates = set()
    for multiple in ([1,2,3] if bass else [1]):
        candidates.update(int(k) for k in np.rint(69 + 12*np.log2(strong / (multiple*440)))
                          if 21 <= k <= (72 if bass else 108))
    if not candidates:
        return []
    keys = sorted(candidates)
    f0 = 440 * 2**((np.array(keys)-69)/12)
    harmonics = f0[:,None]*np.arange(1,7)
    distance = (hz[:,None,None]-harmonics) / np.maximum(rate/len(data)*.6, harmonics*.012)
    basis = np.einsum("pkh,h->pk", np.exp(-.5*distance**2), [1,.60,.23,.13,.08,.05])
    if bass:
        fft = np.fft.rfft(data, n=size, axis=0)
        auto = np.fft.irfft((np.abs(fft)**2).sum(axis=1), n=size)
        lags = np.rint(rate/f0).astype(int)
        power = np.r_[0, np.cumsum((data**2).sum(axis=1))]
        lags = np.clip(lags, 1, len(data)-1)
        overlap = np.sqrt(power[len(data)-lags] * (power[-1]-power[lags]))
        periodicity = auto[lags] / np.maximum(overlap, 1e-15)
        model = mid @ basis / np.maximum(np.linalg.norm(basis, axis=0)*np.linalg.norm(mid), 1e-12)
        # With only a single peak, cosine similarity ties a fundamental
        # with its subharmonics. Integer sample lags then favor a lower
        # octave at some rates. Include measured fundamental support.
        fundamental = np.max(mid[:,None] * np.exp(-.5*distance[:,:,0]**2), axis=0)/mid.max()
        score = np.maximum(0, periodicity)*.42 + .50*model + .08*fundamental
        best = int(np.argmax(score))
        return [(keys[best], float(min(1, score[best])))] if score[best] > .5 else []
    # Missing harmonics count against a candidate. Regularization discourages
    # treating every overtone of one note as another independent voice.
    target = mid / np.max(mid)
    weights = np.zeros(len(keys))
    residual = target.copy()
    divisor = np.sum(basis**2, axis=0) + .12**2
    for _ in range(20):
        old = weights.copy()
        for index, column in enumerate(basis.T):
            residual += column * weights[index]
            weights[index] = max(0, (np.sum(column * residual)-.02)/divisor[index])
            residual -= column * weights[index]
        if np.max(np.abs(old-weights)) < 1e-5:
            break
    return [(key, float(min(1, weight))) for key, weight in zip(keys, weights)
            if weight > max(.13, .2*weights.max(initial=0))]


def drum_keys(block, rate):
    """Match low, mid and high attack energy and the 30–200 ms decay."""
    edge = round(rate*.03)
    def energies(samples):
        if len(samples) < 8:
            return np.zeros(3)
        scale = 2**int(np.ceil(np.log2(max(64, len(samples)))))
        power = spectrum(samples, scale)**2 / (scale * len(samples))
        edges = np.searchsorted(np.fft.rfftfreq(scale, 1/rate), [0,250,5500])
        # The top band is empty at low rates. Preserve its slot for the hat.
        return np.diff(np.r_[0., power.cumsum()][np.r_[edges, len(power)]])
    hit = energies(block[:edge])
    release = energies(block[edge:round(.2*rate)])
    level = hit.sum()
    if level <= 1e-16:
        return []
    proportions = hit / level
    voices = [(36, proportions[0]), (38, proportions[1]),
              (46 if release[2] > .15*hit[2] else 42, proportions[2])]
    return [(key,float(p)) for key,p in voices if p >= .26]


def noise_curve(block, start, rate):
    control = []
    hop = round(.03*rate)
    for i in range(0, len(block), hop):
        data = block[i:i+hop]
        magnitude = spectrum(data, 2**int(np.ceil(np.log2(hop))))
        centroid = np.dot(np.linspace(0, 1, len(magnitude)), magnitude) / max(1e-12, magnitude.sum())
        value = int(np.clip(round(127*np.sqrt(np.max(np.abs(data)))), 1, 127))
        control.extend((Control(start+i, 11, value), Control(start+i, 74, round(127*centroid))))
    return tuple(control)


def recording_digest(samples):
    # Signed zero and the input array layout do not distinguish recordings.
    identity = sha256()
    for start in range(0, len(samples), 32768):
        block = np.array(samples[start:start+32768], dtype="<f8", order="C", copy=True)
        block[block == 0] = 0
        identity.update(block)
    return identity.hexdigest()


def infer(samples, rate, part, role, epoch):
    """Independent pass over one isolated part. A missing fit stays unresolved."""
    samples = np.asarray(samples, dtype=np.float64)
    insist(role in ("drums", "bass", "tonal", "midi", "noise"), "unsupported_role")
    insist(samples.ndim == 2 and samples.shape[1] == 2 and samples.shape[0] and 8000 <= rate <= 192000
            and np.isfinite(samples).all(), "invalid_audio")
    spans, attacks = regions(samples, rate, percussive=role == "drums")
    insist(spans, "silent_substitution", part=part)
    notes = []
    if role == "noise":
        attacks = [a for a, _ in spans]

    def append(a, b, key, confidence, controls=()):
        magnitude = np.max(np.abs(samples[a:min(b, a + round(.055 * rate))]))
        strength = round(127*np.sqrt(magnitude))
        notes.append(Note(f"{part}-{len(notes):06d}", a, b, key, min(127, max(1, strength)),
                          "audio", confidence, controls))

    for lo, hi in spans:
        cuts = attacks[bisect_left(attacks, lo):bisect_left(attacks, hi)]
        for a, b in zip(cuts, cuts[1:] + [hi]):
            audio = samples[a:b]
            if role == "noise":
                append(a, b, 48, .8, noise_curve(audio, a, rate))
            elif role == "drums":
                for key, confidence in drum_keys(audio, rate):
                    append(a, b, key, confidence)
            else:
                # Aggregate consecutive fits without moving a detected attack.
                width = round(.17 * rate)
                step = round(.04 * rate)
                live = {}
                for offset in range(0, max(1, len(audio)-width+step), step):
                    peaks = dict(harmonic_keys(audio[offset:offset+width], rate, role == "bass"))
                    for key in set(live) - peaks.keys():
                        start, confidence = live.pop(key)
                        append(start, min(b, a+offset), key, confidence)
                    for key, confidence in peaks.items():
                        when, weight = live.get(key, (a+offset, confidence))
                        live[key] = when, max(confidence, weight)
                for key, (when, confidence) in live.items():
                    append(when, b, key, confidence)
    digest = recording_digest(samples)
    return Evidence(part, role, epoch, digest, tuple(notes), tuple(attacks), tuple(spans))
