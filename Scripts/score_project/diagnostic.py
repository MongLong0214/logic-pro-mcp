"""Measure the two-zone diagnostic performed by a bound Sampler."""
import numpy as np

from .package import require


def check_zones(samples, rate, *, stereo):
    x = np.asarray(samples)
    require(rate == 44100 and x.ndim == 2 and x.shape[1] == 2 and len(x) >= 4.25*rate
            and np.isfinite(x).all() and np.max(np.abs(x)) < 1, "invalid_diagnostic")
    evidence = []
    for at, hz, harmonic, ratio, side in [(.39,440,3,.32,0),(1.1,440,2,.70,1),(3.8,880,3,.32,0)]:
        start = round(at*rate)
        clip = x[start:start+rate//5]
        if stereo:
            require(np.max(np.abs(clip[:,1-side])) <= 1e-7, "channel_leakage")
        for index in ([side] if stereo else [0,1]):
            signal = clip[:,index]
            energy = np.abs(np.fft.rfft(signal*np.hanning(len(signal))))
            fundamental = int(np.argmax(energy))
            require(fundamental*5 == hz and energy[fundamental] > .001*len(signal), "wrong_instrument")
            observed = float(energy[fundamental*harmonic]/energy[fundamental])
            require(abs(observed-ratio) <= .02, "wrong_instrument")
        evidence.append(dict(hz=hz,ratio=observed,frame=start))
    return evidence
