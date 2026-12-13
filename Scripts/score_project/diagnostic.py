"""Measure the two-zone diagnostic performed by a bound Sampler."""
from numbers import Real

import numpy as np

from .package import Incomplete, require


def check_zones(samples, rate, *, stereo):
    try:
        x = np.asarray(samples)
    except (TypeError, ValueError) as error:
        raise Incomplete("invalid_diagnostic") from error
    require(type(stereo) is bool and isinstance(rate, Real) and rate == 44100
            and x.ndim == 2 and x.shape[1] == 2
            and x.dtype.kind == "f" and len(x) >= 4.25 * rate
            and np.isfinite(x).all() and np.max(np.abs(x)) < 1, "invalid_diagnostic")
    # Measure channel identity across each whole key, including the
    # attack and release portions outside the harmonic test windows.
    for start, stop, active in ((.25, .75, 0), (1, 1.5, 1), (1.75, 4.25, 0)):
        pulse = x[round(start * rate):round(stop * rate)]
        residual = pulse[:, 1 - active] if stereo else pulse[:, 0] - pulse[:, 1]
        require(np.max(np.abs(residual)) <= 1e-7, "channel_leakage")
    # On the isolated two-zone fixture the tail reaches silence 580 frames
    # after note-off. Leave a 20 ms release margin, then require a quiet gap.
    for start, stop in ((0, .25), (.77, 1), (1.52, 1.75), (4.27, None)):
        end = None if stop is None else round(stop * rate)
        gap = x[round(start * rate):end]
        require(not gap.size or np.max(np.abs(gap)) <= 1e-7, "unexpected_sound")
    frames = 44100 // 5
    hann = np.hanning(frames)

    def measure(at, hz, harmonic, ratio, side):
        start = round(at * 44100)
        clip = x[start:start + frames]
        for index in ([side] if stereo else [0, 1]):
            signal = clip[:, index]
            energy = np.abs(np.fft.rfft(signal * hann))
            fundamental = int(np.argmax(energy))
            require(fundamental * 5 == hz and energy[fundamental] > .001 * frames,
                    "wrong_instrument")
            observed = float(energy[fundamental * harmonic] / energy[fundamental])
            require(abs(observed - ratio) <= .02, "wrong_instrument")
            # Each 200 ms interval contains an integer number of both cycles.
            # A correct ratio alone can hide a second voice or a detuned key.
            power = np.abs(np.fft.rfft(signal)) ** 2
            explained = power[fundamental] + power[fundamental * harmonic]
            require(explained >= .999 * float(power.sum()), "wrong_instrument")
        return dict(hz=hz, ratio=observed, frame=start)

    evidence = [measure(.39, 440, 3, .32, 0), measure(1.1, 440, 2, .70, 1)]
    for tenth in (3, 5):
        measure(tenth / 10, 440, 3, .32, 0)
        measure(tenth / 10 + .75, 440, 2, .70, 1)
    # The third key is held from 1.75 to 4.25 seconds. A single reading
    # near its end cannot distinguish a sustain from a fresh attack there.
    for tenth in range(18, 41):
        window = measure(tenth / 10, 880, 3, .32, 0)
        if tenth == 38:
            evidence.append(window)
    return evidence
