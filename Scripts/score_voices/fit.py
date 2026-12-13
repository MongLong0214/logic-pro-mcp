"""Estimate compact voice parameters from aligned MIDI notes and instrument WAVs."""
from collections import defaultdict

import numpy as np
from scipy.ndimage import maximum_filter1d
from scipy.optimize import least_squares, nnls
from scipy.signal import find_peaks

from .model import require, validate, zone


def _limit(x, lo, hi):
    return float(np.clip(x, lo, hi))


def _hz(key):
    return 440 * 2**((key - 69) / 12)


def _bucket(key, velocity):
    require(type(key) is type(velocity) is int and 0 <= key <= 127 and 1 <= velocity <= 127,
            "invalid_note")
    return key // 12, velocity >= 96


def _sweep(signal, rate, f0):
    # Track the strongest short-window mode through the attack.
    length, hop = round(.022 * rate), round(.006 * rate)
    times, ratios = [], []
    window = np.hanning(length)
    size = 8 * 2**int(np.ceil(np.log2(length)))
    for offset in range(0, min(len(signal)-length, round(.24*rate)), hop):
        power = np.abs(np.fft.rfft(signal[offset:offset+length] * window, size))
        i = np.argmax(power)
        if i and power[i] > 1e-8:
            times.append((offset + length/2) / rate)
            ratios.append(i * rate / (size * f0))
    if len(times) < 5 or not .75 < np.median(ratios[-4:]) < 1.25:
        return 1., .05
    t = np.array(times)
    def residual(x):
        return 1 + (x[0]-1) * np.exp(-t/x[1]) - ratios
    result = least_squares(residual, [np.clip(ratios[0],.125,8), .05],
                           bounds=([.125,.001],[8,.5]), loss="soft_l1", f_scale=.05)
    if np.median(np.abs(result.fun)) > .06 or abs(result.x[0]-1) < .04:
        return 1., .05
    return tuple(map(float, result.x))


def _spectrum(signal, rate):
    size = 2**int(np.ceil(np.log2(2*len(signal))))
    window = np.hanning(len(signal))
    amp = np.abs(np.fft.rfft(signal * window, size)) * 2 / window.sum()
    return np.fft.rfftfreq(size, 1/rate), amp


def _above_leakage(amplitude, bin_width, spacing, peaks):
    # The first Hann side lobe is 0.0267 of the main lobe. Allow for
    # sampling that maximum off-centre. Beyond eight unpadded bins even
    # the envelope of the side lobes is below the 0.001 noise floor.
    radius = int(np.ceil(8 * bin_width / spacing))
    local = maximum_filter1d(amplitude, 2*radius+1)
    return amplitude[peaks] > .032 * local[peaks]


def _envelope(samples, rate, sustained):
    hop = max(1, rate//200)
    block = samples[:len(samples)//hop*hop].reshape(-1, hop, 2)
    rms = np.sqrt(np.mean(block**2,axis=(1,2)))
    high = rms.max()
    require(high > 1e-7, "silent_observation")
    start = int(np.argmax(rms >= .9*high))
    level = _limit(np.median(rms[-max(1,len(rms)//5):]) / high, .02, 1) if sustained else 0.
    tail = rms[start:] / high - level
    idx = np.flatnonzero((tail > .025) & (tail < .85))
    decay = .15
    # Short RMS windows ripple with oscillator phase. Require a measurable
    # fall before deriving the note release from a fitted decay.
    if len(idx) >= 3 and tail[idx[0]] - tail[idx[-1]] > .10:
        slope = np.polyfit(idx * hop / rate, np.log(tail[idx]), 1)[0]
        if slope < 0:
            decay = _limit(-1/slope, .002, 2)
    return min(.5, start * hop / rate), decay, level, min(.8, .35*decay)


def _observed(row):
    x = np.asarray(row["samples"], dtype=np.float64)
    rate = row["rate"]
    require(type(rate) is int and 8000 <= rate <= 192000 and x.ndim == 2 and x.shape[1] == 2
            and .04*rate <= len(x) <= 3*rate and np.isfinite(x).all(), "invalid_observation")
    return x, rate


def _estimate(row):
    x, rate = _observed(row)
    sustained = row["articulation"] == "sustain"
    attack, decay, level, release = _envelope(x, rate, sustained)
    power = (x**2).mean(axis=0)
    pan = float((power[1]-power[0]) / power.sum())
    coherence = np.mean(x[:,0]*x[:,1]) / max(1e-14,np.sqrt(power.prod()))
    width = _limit(np.sqrt(max(0,1-coherence)/max(1e-8,1+coherence)),0,1) if min(power) else 0.
    signal = x[:,np.argmax(power)]
    f0 = _hz(row["key"])
    sweep = _sweep(signal, rate, f0)
    t = np.arange(len(signal)) / rate
    phase = t - (sweep[0]-1)*sweep[1]*np.expm1(-t/sweep[1])
    signal = np.interp(t[t <= phase[-1]], phase, signal)
    freq, amp = _spectrum(signal, rate)
    peaks = find_peaks(amp, height=amp.max()*.025)[0]
    peaks = peaks[_above_leakage(amp, rate/len(signal), freq[1], peaks)]
    weights, bend = np.zeros(24), []
    residual = amp.copy()
    for i in range(1, len(weights)+1):
        if f0*i >= rate/2:
            break
        candidates = peaks[np.abs(freq[peaks]-f0*i) <= min(.38*f0, max(4.,.04*f0*i))]
        if not len(candidates):
            continue
        j = candidates[np.argmax(amp[candidates])]
        weights[i-1] = amp[j]
        if i > 1:
            bend.append(((freq[j]/(i*f0))**2-1)/i**2)
        residual[np.abs(freq-freq[j]) < 4*rate/len(signal)] = 0
    maximum = max(amp.max(), 1e-10)
    modes = []
    candidates = find_peaks(residual, height=maximum*.1)[0]
    for i in sorted(candidates, key=lambda j: -residual[j])[:6]:
        if 20 <= freq[i] <= 21000 and residual[i] > maximum*.1:
            modes.append([float(freq[i]), float(residual[i]/maximum), decay])
            residual[np.abs(freq-freq[i]) < 4*rate/len(signal)] = 0
    noise = []
    edges = [40,250,1000,4000,9000,18000]
    for low,high in zip(edges,edges[1:]):
        band = residual[(freq>=low) & (freq<high)]
        if band.size:
            amount = np.median(band)*np.sqrt(band.size) / maximum
            if amount > .025:
                noise.append([low, high, min(1.,float(amount)), attack, decay])
    require(not sustained or weights[0] > maximum * .025, "unresolved_pitch")
    return dict(partials=weights/maximum, pan=pan, width=width,
                level=_limit(maximum * 127/row["velocity"], .001, .85),
                stiffness=_limit(np.median(bend),0,.01) if bend else 0.,
                envelope=[attack,decay,level,max(.001,release)], sweep=sweep, modes=modes, noise=noise)


def _attribute(row, templates):
    keys = [(row["key"],row["velocity"]), *row["others"]]
    buckets = [_bucket(*item) for item in keys]
    require(all(b in templates for b in buckets), "unresolved_overlap")
    x, rate = _observed(row)
    # A row is a resolved peak in the recording, never a theoretical
    # frequency. Zero padding refines interpolation but not the resolution
    # of the Hann window (two unpadded bins to its first null).
    freq, left = _spectrum(x[:,0], rate)
    _, right = _spectrum(x[:,1], rate)
    energy = np.hypot(left, right)
    resolution = 2 * rate / len(x)
    peaks, _ = find_peaks(energy, distance=resolution / freq[1],
                          height=max(1e-8, energy.max() * .001))
    # A quiet note in one channel can still be independent of a louder
    # neighbour in the other. Test leakage in each channel separately.
    peaks = peaks[_above_leakage(left, rate/len(x), freq[1], peaks)
                  | _above_leakage(right, rate/len(x), freq[1], peaks)]
    require(len(peaks) >= len(keys), "unresolved_overlap")
    centers = freq[peaks]
    observed = np.column_stack((left[peaks], right[peaks]))
    matrix = np.zeros((len(peaks), len(keys)))
    assignments = []
    for j, ((key, _), bucket) in enumerate(zip(keys, buckets)):
        template = templates[bucket]
        targets = _hz(key) * np.arange(1, len(template) + 1)
        # Two partials in the same measured lobe share exactly one row.
        # Unobserved harmonics contribute neither gain nor independence.
        upper = np.searchsorted(centers, targets).clip(0, len(peaks)-1)
        lower = np.maximum(upper-1, 0)
        nearest = np.where(abs(centers[lower]-targets) < abs(centers[upper]-targets), lower, upper)
        supported = (targets < rate/2) & (abs(centers[nearest]-targets) <= resolution/2)
        measured = nearest[supported]
        np.add.at(matrix[:,j], measured, template[supported])
        assignments.append((supported, measured))

    # Both channels supply evidence, including a contributor audible on
    # only one side. A near-singular decomposition is not identification.
    singular = np.linalg.svd(matrix, compute_uv=False)
    require(singular[-1] > max(1e-8, .001*singular[0]), "unresolved_overlap")
    gains = np.column_stack([nnls(matrix, side)[0] for side in observed.T])
    strength = np.linalg.norm(gains, axis=1)
    require(np.all(strength > max(1e-8, strength.max() * .001)), "unresolved_overlap")
    residual = np.maximum(0., observed - matrix[:, 1:] @ gains[1:])
    attributed = np.zeros_like(templates[buckets[0]], dtype=float)
    supported, measured = assignments[0]
    # Do not count the same peak twice if adjacent harmonics of a low key
    # cannot be separated in this particular observation.
    unique = np.bincount(measured, minlength=len(peaks))[measured] == 1
    positions = np.flatnonzero(supported)[unique]
    attributed[positions] = np.linalg.norm(residual[measured[unique]], axis=1) / strength[0]
    attributed[np.flatnonzero(supported)[~unique]] = templates[buckets[0]][supported][~unique]
    return np.clip(attributed, 0, 1)


def fit(observations, *, seed):
    """Return a separate, reusable instrument for each articulation."""
    groups = defaultdict(lambda: defaultdict(list))
    for row in observations:
        require(row["articulation"] in ("decay","sustain"), "invalid_articulation")
        groups[row["articulation"]][_bucket(row["key"],row["velocity"])].append(row)
    require(groups, "empty_observation")
    result = {}
    for articulation, by_key in groups.items():
        isolated = {b: [_estimate(r) for r in rows if not r.get("others")] for b,rows in by_key.items()}
        require(all(isolated.values()), "unresolved_overlap")
        templates = {b: np.median([r["partials"] for r in rows],axis=0) for b,rows in isolated.items()}
        for _ in range(3):
            updates = {}
            for b,rows in by_key.items():
                values = [r["partials"] for r in isolated[b]]
                values.extend(_attribute(r, templates) for r in rows if r.get("others"))
                updates[b] = np.mean(values,axis=0)
            templates = updates
        observed_keys = defaultdict(list)
        for rows in by_key.values():
            for row in rows:
                for item in [(row["key"], row["velocity"]), *row.get("others", ())]:
                    register, _ = _bucket(*item)
                    observed_keys[register].append(item[0])
        roots = {register: int(np.median(keys)) for register, keys in observed_keys.items()}
        registers = sorted(roots)
        zones, start = [], 0
        for i, register in enumerate(registers):
            root, end = roots[register], 127
            if i+1 < len(registers):
                other = registers[i+1]
                midpoint = (root + roots[other]) // 2
                end = min(min(observed_keys[other]) - 1, max(max(observed_keys[register]), midpoint))
            banks = sorted(b for b in by_key if b[0] == register)
            for b in banks:
                velocities = ((96,127) if b[1] else (0,95)) if len(banks) > 1 else (0,127)
                estimates = isolated[b]
                params = {k:np.median([e[k] for e in estimates],axis=0).tolist()
                          for k in ("pan","width","level","stiffness","envelope","sweep")}
                params.update(modes=estimates[0]["modes"], noise=estimates[0]["noise"])
                zones.append(zone(root=root, keys=(start,end), velocities=velocities,
                                  articulation=articulation, partials=templates[b].tolist(), **params))
            start = end+1
        model = dict(seed=seed,channels=2,zones=zones)
        validate(model)
        result[articulation] = model
    return result
