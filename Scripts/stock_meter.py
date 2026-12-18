"""Fixed note-relative stock instrument comparison. No offset search or model fitting."""
import numpy as np
from scipy.fft import rfft

RATE = 22050
SEED = 1749
WEIGHTS = (.65, .25, .10)
LAGS = (1, 2, 3, 5, 7, 11, 16, 23, 32, 47, 64, 89, 128, 177, 251, 353)
FREQ = np.fft.rfftfreq(1024, 1 / RATE)
EDGES = (10**(np.linspace(np.log10(1+.00437*30), np.log10(1+.00437*10500), 41))-1)/.00437
BANK = np.searchsorted(EDGES, FREQ)
WINDOW = np.hanning(1024)


def describe(signal, onsets):
    """Measure the first 384 ms at every distinct MIDI onset, including simultaneous voices."""
    x = np.asarray(signal, dtype=np.float64)
    starts = np.unique(np.asarray(onsets, dtype=int))
    if x.ndim != 1 or not np.isfinite(x).all() or not len(starts) or starts[0] < 0 or starts[-1] >= len(x):
        raise ValueError("invalid mono segment or note positions")
    n = 24 * 353
    notes = np.lib.stride_tricks.sliding_window_view(np.pad(x, (0, n)), n)[starts]
    levels = np.sqrt(np.mean(notes**2, axis=1))
    notes /= np.maximum(levels[:, None], 1.e-12)
    # A fixed floor preserves missed notes, including an entirely silent patch.
    active = levels > 1.e-6
    frames = np.lib.stride_tricks.sliding_window_view(notes, 1024, axis=1)[:, ::256]
    power = np.mean(abs(rfft(frames*WINDOW))**2, axis=1)
    bank = np.stack([np.bincount(BANK, row, minlength=42)[1:41] for row in power])
    spectrum = np.sqrt(bank / np.maximum(bank.sum(axis=1, keepdims=True), 1.e-12))
    envelope = np.sqrt(np.mean(notes.reshape(len(notes), 24, 353)**2, axis=2) / 24)
    brightness = np.sum(power * FREQ, axis=1) / np.maximum(power.sum(axis=1), 1.e-12)
    # Independent waveform recurrence statistic, without a Fourier transform.
    recurrence = np.stack([np.mean(abs(notes[:, lag::4] - notes[:, :-lag:4]), axis=1)
                           for lag in LAGS], axis=1)
    return active, spectrum, envelope, brightness, recurrence


def compare(a, b):
    if len(a[0]) != len(b[0]):
        raise ValueError("unpaired attacks")
    def hellinger(x, y):
        return np.linalg.norm(x-y, axis=1) / np.sqrt(2.)
    spectral = hellinger(a[1], b[1])
    envelope = hellinger(a[2], b[2])
    brightness = np.minimum(1., abs(np.log2((a[3]+30)/(b[3]+30)))/4)
    primary = WEIGHTS[0]*spectral + WEIGHTS[1]*envelope + WEIGHTS[2]*brightness
    secondary = np.mean(abs(a[4]-b[4]), axis=1)/2
    return tuple(float(np.mean(np.where(a[0] & b[0], v, 1.))) for v in (primary, secondary))


def uncertainty(first, second):
    """Paired resampling of the same bars for both candidates."""
    pair = np.array([first, second], dtype=float)
    if pair.ndim != 2 or pair.shape[1] < 2 or not np.isfinite(pair).all():
        raise ValueError("need at least two paired bars")
    ids = np.random.default_rng(SEED).integers(pair.shape[1], size=(4096, pair.shape[1]))
    a, b = pair[:, ids].mean(axis=2)
    def ci(x):
        return np.quantile(x, [.025, .975]).tolist()
    lo, hi, gap = ci(a), ci(b), ci(b-a)
    return dict(first=lo, second=hi, gap=gap, tie=bool(lo[1] >= hi[0] or gap[0] <= 0))
