"""Where a looped recording, held on, stops being the nearest thing to the stem. CANDIDATE rule until the freeze of #1749."""
import numpy as np
from scipy.signal import resample_poly
from . import render, sounding as Q, voices
from .polyphony import _partials


def end(a, s, good, first):
    """last frame of the end that leaves the least residual energy, or None for the written end"""
    w = np.where(good, 1., 0.); c = np.cumsum(w * a * s) ** 2 / np.maximum(np.cumsum(w * s * s), 1e-30)
    if good.sum() < 10 or first >= len(a) - 5:return None
    v = c[first:]; e = first + len(v) - int(np.argmax(v[::-1]))      # of equal ones the latest
    return None if e >= len(a) - 5 else e


def ends(stem, others, notes, zone):
    """notes (start, stop, key, velocity) in seconds, zone(key, velocity) -> its recording; returns the stops"""
    x = _partials(stem, False)[0].astype('f') ** 2; y = _partials(others, False)[0].astype('f') ** 2; n = min(len(x), len(y)); x, y = x[:n], y[:n]; spans = []
    for a, b, k, v in notes:
        i = min(int(round(a * 100)), n - 5); spans.append((i, min(max(int(round(b * 100)), i + 5), n), k))
    free = np.ones(x.shape, bool); free[:, :28] = False; free[:, 100:] = False
    for a, b, k in spans:p = k + Q.COVER; free[max(a - 10, 0):b + 60, p[p < Q.KEYS]] = False
    bleed = 2 * Q.leak(x, y, free) * y; x = np.maximum(x - bleed, 0); claim = np.zeros((n, Q.KEYS), 'i2'); out = []
    for a, b, k in spans:p = k + Q.COVER; claim[a:b, p[p < Q.KEYS]] += 1
    for (t, u, k, v), (a, b, _) in zip(notes, spans):
        z = zone(k, v); out.append(u)
        if not z.loop:continue
        first = int(np.ceil(100 * z.loop[0] / voices.RATE / 2 ** ((k - z.root) / 12)))
        if first >= b - a - 5:continue
        w = np.asarray(render.note(z, k, v, round((b - a) * voices.RATE / 100) + 4000)); m = _partials(resample_poly(w, 80, 147, axis=0).astype('f'), False)[0].astype('f') ** 2
        p = k + Q.PARTIALS; p = p[p < Q.KEYS]; m = np.pad(m, ((0, max(0, b - a - len(m))), (0, 0)))[:b - a]; own = claim[a:b][:, p] == 1
        e = end(np.sqrt(np.where(own, x[a:b][:, p], 0).sum(1)), np.sqrt(np.where(own, m[:, p], 0).sum(1)), own.any(1), first)
        if e is not None:out[-1] = min(u, t + e * .01)
    return out
