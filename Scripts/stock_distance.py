"""Magnitude residual and perceptual limits. NumPy-only, mono, sample-aligned."""
from functools import lru_cache
import numpy as np

RATE = 22050
N = 1024
HOP = 256
WINDOW = np.hanning(N)
FREQ = np.fft.rfftfreq(N, 1/RATE)


@lru_cache(None)
def k_filter(size):
    z = np.exp(-2j*np.pi*np.arange(size//2+1)/size)
    response = 1.
    for freq, q, gain in [(1681.974450955533, .7071752369554196, 3.999843853973347),
                          (38.13547087602444, .5003270373238773, 0.)]:
        k = np.tan(np.pi*freq/RATE)
        h = 10**(gain/20)
        b = h**.499666774155
        a = 1+k/q+k*k
        denom = a + 2*(k*k-1)*z + (1-k/q+k*k)*z*z
        num = (h+b*k/q+k*k)+2*(k*k-h)*z+(h-b*k/q+k*k)*z*z if gain else a*(1-z)**2
        response *= num/denom
    return response


def lufs(x):
    size = 1 << (len(x)+8191).bit_length()
    filtered = np.fft.irfft(np.fft.rfft(x, size)*k_filter(size))[:len(x)]
    length = round(.4*RATE)
    if len(x) < length:
        filtered = np.pad(filtered, (0, length-len(x)))
    integral = np.r_[0., np.cumsum(filtered**2)]
    power = (integral[length::length//4]-integral[:-length:length//4])/length
    power = power[power >= 10**((-70+.691)/10)]
    if not len(power):
        return -120.
    return float(-.691+10*np.log10(np.mean(power[power >= .1*power.mean()])))


def align(x, y):
    n = len(x)
    if n != len(y) or n < N or not np.isfinite(x).all() or not np.isfinite(y).all():
        raise ValueError("invalid paired audio")
    size = 1 << (2*n-1).bit_length()
    corr = np.fft.irfft(np.fft.rfft(y, size)*np.fft.rfft(x, size).conj())
    span = round(.05*RATE)
    offsets = np.arange(-span, span+1)
    lag = int(offsets[np.argmax(corr[offsets])])
    out = np.roll(y, -lag)
    if lag < 0:
        out[:-lag] = 0
    elif lag > 0:
        out[-lag:] = 0
    gain = lufs(x)-lufs(out)
    return out*10**(gain/20), lag, gain


@lru_cache(None)
def bins(count):
    edges = np.geomspace(1+.00437*30, 1+.00437*10500, count+1)
    return np.searchsorted(FREQ, (edges-1)/.00437)


def power(x):
    frames = np.lib.stride_tricks.sliding_window_view(np.pad(x, N//2), N)[::HOP]
    return abs(np.fft.rfft(frames*WINDOW))**2 * (2/(N*np.sum(WINDOW**2)))


def bands(p, count):
    idx = bins(count)
    return np.add.reduceat(p[:, :idx[-1]], idx[:-1], axis=1)


def db(p):
    return 10*np.log10(np.maximum(p, 1.e-10))


def residual(x, y):
    return float(10*np.log10(max(1.e-20, np.mean((x-y)**2))/max(1.e-20, np.mean(x**2))))


def attack(x, onset):
    clip = x[onset:onset+round(.15*RATE)]
    energy = np.convolve(clip**2, np.ones(44)/44, mode='same')
    if energy.max() < 1.e-10:
        return None
    return int(np.argmax(energy >= .1*energy.max()))


def paired(x, y, onsets=(0,)):
    aligned, lag, gain = align(x, y)
    p, q = power(x), power(aligned)
    d = abs(db(bands(p, 40))-db(bands(q, 40)))
    p24, q24 = bands(p, 24), bands(q, 24)
    mask = abs(db(p24.mean(axis=0))-db(q24.mean(axis=0))) <= 1.5
    notes = []
    for onset in sorted(set(onsets)):
        a, b = attack(x, onset), attack(aligned, onset)
        ms = abs(a-b)*1000/RATE if a is not None and b is not None else 150.
        start = onset//HOP
        end = start+max(1, round(.15*RATE/HOP))
        errors = d[start:end]
        mask &= abs(db(p24[start:end].mean(axis=0))-db(q24[start:end].mean(axis=0))) <= 1.5
        notes.append([onset, float(errors.mean()), float(np.percentile(errors, 95)), float(errors.max()), ms])
    delta = abs(lufs(x)-lufs(aligned))
    matched = int(mask.sum())
    worst = max(v[-1] for v in notes)
    return {'d0': float(d.mean()), 'p95': float(np.percentile(d, 95)), 'max': float(d.max()),
            'bands': matched, 'attackMs': worst, 'notes': notes, 'lag': lag, 'gain': gain,
            'loudness': delta, 'residual': residual(x, aligned),
            'pass': bool(matched == 24 and worst <= 10 and delta <= 1 and lufs(x) > -120 and lufs(y) > -120)}


def decision(scores, count):
    """Only dry-qualified metrics compete. Fixed lexicographic tie-break."""
    if count < 20:
        return None
    viable = [(-wet, name) for name, (dry, wet) in scores.items() if dry >= .95]
    return min(viable)[1] if viable else None


def shift(y, lag):
    out = np.roll(y, -lag)
    if lag < 0:
        out[:-lag] = 0
    elif lag:
        out[-lag:] = 0
    return out


def calibration(xs, ys):
    """Estimate one lag and one gain on the search partition only."""
    radius = round(.05*RATE)
    offsets = np.arange(-radius, radius+1)
    correlation = np.zeros(len(offsets))
    for x, y in zip(xs, ys, strict=True):
        if len(x) != len(y) or not np.isfinite(y).all() or not np.isfinite(x).all():
            raise ValueError("incompatible render")
        n = 1 << (2*len(x)-1).bit_length()
        correlation += np.fft.irfft(np.fft.rfft(y, n)*np.fft.rfft(x, n).conj())[offsets]
    lag = int(offsets[np.argmax(correlation)]) if correlation.max() > 0 else 0
    levels = lufs(np.concatenate(xs)), lufs(np.concatenate([shift(v, lag) for v in ys]))
    return lag, levels[0]-levels[1] if min(levels) > -120 else 0.


def adsr(x, start, end):
    """Four log energy measurements at attack, decay, sustain and release."""
    end = max(start+1, end)
    bounds = [(start, start+441), (start+441, start+2205),
              (max(start, end-2205), end), (end, end+2205)]
    return np.array([db(np.mean(x[a:b]**2)) if a < len(x) else -100. for a, b in bounds])


def level_features(x, notes):
    p = power(x)
    return db(bands(p, 40)), np.array([adsr(x, a, b) for a, b in notes]).reshape(-1, 4)


def component(a, b):
    x, u = a
    y, v = b
    # Ignore a cell only if both sides are below the absolute floor.
    valid = np.maximum(x, y) >= -80
    delta = np.where(valid, abs(x-y), 0.)
    motion = abs(np.diff(x, axis=0)-np.diff(y, axis=0))
    diff = valid[1:] | valid[:-1]
    mag = delta.sum()/max(1, valid.sum())
    change = motion[diff].mean() if diff.any() else 0.
    envelope = np.mean(abs(u-v)) if len(u) else 0.
    return float(.7*mag+.15*change+.15*envelope)


def inspect_bar(x, y, notes):
    a, b = level_features(x, notes), level_features(y, notes)
    d = abs(a[0]-b[0])
    d[np.maximum(a[0], b[0]) < -80] = 0
    p, q = bands(power(x), 24), bands(power(y), 24)
    def within(c, e):
        r, t = db(c.mean(axis=0)), db(e.mean(axis=0))
        return (np.maximum(r, t) < -80) | (abs(r-t) <= 1.5)
    passed = within(p, q)
    per_note = []
    for on, off in notes:
        lo, hi = on//HOP, max(on//HOP+1, (off+HOP-1)//HOP)
        m = within(p[lo:hi], q[lo:hi])
        passed &= m
        r, t = attack(x, on), attack(y, on)
        ms = abs(r-t)*1000/RATE if None not in (r, t) else 150.
        e = d[lo:hi]
        per_note.append([on, off, float(e.mean()), float(np.percentile(e, 95)), float(e.max()), int(m.sum()), ms])
    worst = max((row[-1] for row in per_note), default=0.)
    delta = abs(lufs(x)-lufs(y))
    return dict(d0=component(a, b), mean=float(d.mean()), p95=float(np.percentile(d, 95)),
                maximum=float(d.max()), notes=per_note, bands=int(passed.sum()), attackMs=worst,
                residual=residual(x, y), loudness=delta, tolerance=bool(passed.all() and worst <= 10 and delta <= 1))
