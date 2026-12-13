"""Independent audio-only checks. No detector takes a candidate score as input."""

import struct
from pathlib import Path

import numpy as np
from scipy.fft import rfft
from scipy.ndimage import binary_closing, binary_opening, gaussian_filter1d, median_filter
from scipy.signal import find_peaks

from . import model
from .inventory import decode
from .notes import UNPITCHED, compare
from .storage import data, digest, key, put_json, read_json, require, regular


def peaks(x, window, hop, fft):
    """Stream frame energy, preserving side-dominant parts."""
    w = np.hanning(window).astype("float32")
    y = np.pad(x, ((window // 2, window // 2 - 1), (0, 0)))
    blocks = np.lib.stride_tricks.sliding_window_view(y, window, axis=0)[::hop]
    for offset in range(0, len(blocks), 96):
        a = rfft(blocks[offset : offset + 96] * w, n=fft, axis=2)
        yield np.sqrt(np.mean(np.abs(a) ** 2, axis=1)) * (2 / np.sum(w))


def harmonics(x, role):
    """Spectral cross-check at 16 kHz by iterative removal of harmonic peaks."""
    bass = role == "bass"
    size, rate = 8192, 16000
    window = 4864 if bass else 2880
    idx = np.arange(21 if bass else 27, 67 if bass else 104)
    f = 440.0 * 2 ** ((idx - 69.0) / 12.0)
    centers = f[:, None] * np.arange(1, 7) * size / rate
    bins = np.clip(np.rint(centers).astype(int), 1, size // 2 - 1)
    power = []
    for batch in peaks(x, window, 160, size):
        tops = np.maximum.reduce([batch[:, bins - 1], batch[:, bins], batch[:, bins + 1]])
        tops[:, centers >= size // 2] = 0
        candidates = tops[:, :, 0] + 0.55 * tops[:, :, 1] + 0.38 * tops[:, :, 2]
        candidates += 0.15 * tops[:, :, 3:].sum(axis=-1)
        # Resolve subharmonics, and discount harmonics captured by a lower root.
        candidates = np.minimum(candidates, 2.5 * tops[:, :, 0] + 0.12 * tops[:, :, 1])
        sub = np.zeros_like(candidates)
        for interval, ratio in ((12, 0.34), (19, 0.25), (24, 0.15), (28, 0.08)):
            sub[:, interval:] = np.maximum(sub[:, interval:], ratio * tops[:, :-interval, 0])
        candidates = np.maximum(0.0, candidates - sub)
        candidates[:, 1:] *= np.where(tops[:, 1:, 0] < tops[:, :-1, 0], 0.05, 1.0)
        candidates[:, :-1] *= np.where(tops[:, :-1, 0] < tops[:, 1:, 0], 0.05, 1.0)
        power.append(candidates)
    mag = np.concatenate(power)
    local = np.max(mag, axis=1, keepdims=True)
    floor = max(0.00019, float(np.quantile(local, 0.98)) * 0.018)
    good = mag > np.maximum(floor, local * (0.75 if bass else 0.22))
    if bass:
        good &= mag == local
    good = binary_opening(binary_closing(good, np.ones((4, 1))), np.ones((7, 1)))
    hits = []
    for k, note in enumerate(idx):
        edges = np.diff(np.r_[0, good[:, k], 0])
        rise = np.maximum(0.0, mag[:, k] - np.pad(mag[:, k], (4, 0))[:-4])
        for lo, hi in zip(np.flatnonzero(edges > 0), np.flatnonzero(edges < 0)):
            start = max(0, lo - 3)
            peak = start + int(np.argmax(rise[start : min(lo + 10, hi)]))
            ticks = [peak]
            local_max = mag[lo:hi, k]
            changes = find_peaks(rise[lo:hi], height=max(floor, 0.38 * local_max.max()), distance=9)[0]
            for t in changes + lo:
                if t > ticks[-1] + 9 and t < hi - 5:
                    ticks.append(int(t))
            hits.extend((max(0.0, (t - 1) / 100.0), int(note)) for t in ticks)
    return sorted(hits)


def percussion(x, role):
    """Band-envelope detector at 32 kHz, without the drum model or a MIDI prior."""
    bounds = np.array([28, 110, 240, 440, 900, 1800, 3500, 5600, 9200, 15200])
    bins = np.rint(bounds * 2048 / 32000).astype(int)
    frames = [np.sqrt(np.add.reduceat(p * p, bins, axis=1)[:, :-1]) for p in peaks(x, 1024, 160, 2048)]
    env = gaussian_filter1d(np.concatenate(frames), 1.15, axis=0)
    ref = np.maximum(np.percentile(env, 98, axis=0), 0.001)
    jumps = np.maximum(0.0, env - np.pad(env, ((4, 0), (0, 0)))[:-4]) / ref
    result = []
    # Detect independent attack streams so a strong kick never vetoes a simultaneous hat.
    for i, (lo, hi) in enumerate(((0, 1), (1, 5), (5, 9))):
        score = np.mean(jumps[:, lo:hi], axis=1)
        med = median_filter(score, size=61)
        bound = np.maximum(med + 4.8 * median_filter(abs(score - med), size=61), 0.085)
        floor = max(0.00045, 0.016 * np.max(env[:, lo:hi]))
        for t in find_peaks(score, height=bound, prominence=0.055, distance=(15, 11, 9)[i])[0]:
            if env[t, lo:hi].max() < floor:
                continue
            low, mid, high = [float(env[t, a:b].max()) for a, b in ((0, 1), (1, 5), (5, 9))]
            tail = np.mean(env[t + 12 : t + 34, 5:]) if t + 12 < len(env) else 0.0
            if role == "percussion":
                if i == 0:
                    pad = 64
                elif i == 1:
                    if mid < 0.17 * max(low, high):
                        continue
                    pad = (64, 63, 60, 75)[int(np.argmax(env[t, 1:5]))]
                else:
                    pad = 54 if tail > high * 0.21 else 70 if env[t, 8] > env[t, 6] else 69
            elif i == 0:
                if low < 0.24 * mid:
                    continue
                pad = 36
            elif i == 1:
                if mid < 0.12 * max(low, high):
                    continue
                pad = 48 if jumps[t, 1] > 2 * jumps[t, 3:5].max() and mid > low else 38
            else:
                if high < 0.044 * mid:
                    continue
                pad = 49 if tail > high * 0.39 else 46 if tail > high * 0.23 else 42
            result.append((max(0.0, (int(t) - 1) / 200), pad))
    return sorted(set(result))


def chunks(b):
    off = 0
    while off + 8 <= len(b):
        name, n = struct.unpack_from("<4sI", b, off)
        item = b[off + 8 : off + 8 + n]
        require(len(item) == n, "short_dls")
        if name == b"LIST":
            yield item[:4], item[4:]
        else:
            yield name, item
        off += 8 + n + (n % 2)


SYSTEM_KIT = Path("/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls")


def kit():
    """Read the system GM kit in memory. Only event times and key numbers leave the detector."""
    blob = data(SYSTEM_KIT, 8 << 20)
    require(blob[:4] == b"RIFF" and blob[8:12] == b"DLS ", "unsupported_dls")
    bank = dict(chunks(blob[12:]))
    pool = [dict(chunks(v)) for k, v in chunks(bank[b"wvpl"]) if k == b"wave"]
    for k, v in chunks(bank[b"lins"]):
        if k != b"ins ":
            continue
        inst = dict(chunks(v))
        count, bankid, pg = struct.unpack("<III", inst[b"insh"])
        if bankid != 0x80000000 or pg != 0:
            continue
        for kind, reg in chunks(inst[b"lrgn"]):
            if kind != b"rgn ":
                continue
            r = dict(chunks(reg))
            lo, hi = struct.unpack_from("<HH", r[b"rgnh"])
            idx = struct.unpack_from("<I", r[b"wlnk"], 8)[0]
            wave = pool[idx]
            fmt, ch, sr, _, _, bits = struct.unpack_from("<HHIIHH", wave[b"fmt "])
            require(fmt == 1 and ch == 1 and bits in (8, 16) and 8000 <= sr <= 96000, "unsupported_pcm")
            a = np.frombuffer(wave[b"data"], dtype="u1" if bits == 8 else "<i2").astype("f")
            if bits == 8:
                a -= 128
            root, cents = struct.unpack_from("<Hh", r[b"wsmp"], 4)
            for pad in range(max(35, lo), min(81, hi) + 1):
                speed = sr / 22050 * 2 ** ((pad - root + cents / 100) / 12)
                require(0.125 <= speed <= 8 and len(a) <= 500000, "invalid_system_kit_region")
                y = np.interp(np.arange(0, len(a) - 1, speed), np.arange(len(a)), a)
                yield pad, (y / (abs(y).max() + 1e-9)).astype("f")[:, None]
        return
    raise ValueError("missing_standard_kit")


def bands(x):
    a = np.concatenate(list(peaks(x, 768, 110, 1024)))
    edges = np.unique(np.geomspace(2, 511, 56).astype(int))
    return np.sqrt(np.add.reduceat(a * a, edges, axis=1))


def unit(x):
    return x / np.maximum(np.linalg.norm(x, axis=-1, keepdims=True), 1e-8)


def kit_reference(x, keys):
    refs = dict(kit())
    pads = np.array(sorted(set(keys) & refs.keys()))
    lib = unit(np.array([np.sqrt(bands(refs[k])[:12].max(axis=0)) for k in pads]))
    spec = bands(x)
    diff = np.maximum(spec - np.pad(spec, ((3, 0), (0, 0)))[:-3], 0)
    flux = np.sqrt(diff).sum(axis=1)
    med = median_filter(flux, size=67)
    limit = med + 3.2 * median_filter(abs(flux - med), size=67)
    result = []
    for i in find_peaks(
        flux, height=np.maximum(limit, 0.055 * flux.max()), distance=10, prominence=0.045 * flux.max()
    )[0]:
        before = spec[max(i - 8, 0) : max(i - 2, 1)].mean(axis=0)
        vec = np.sqrt(np.maximum(0, spec[i : i + 11].max(axis=0) - before))
        fit = lib @ unit(vec)
        if fit.max() >= 0.58:
            result.append((max(0.0, (int(i) - 1) * 110 / 22050), int(pads[fit.argmax()])))
    return result


def measure(clip, role, folder):
    """Cache only observations bound to audio, evaluator code and model releases."""
    here = Path(__file__).resolve()
    identity = dict(
        audio=clip.sha,
        role=role,
        nets=model.MODELS,
        code=[digest(p) for p in (here, here.with_name("inventory.py"), Path(model.__file__))],
    )
    if role == "percussion" and SYSTEM_KIT.is_file():
        identity["kit"] = digest(SYSTEM_KIT)
    file = folder / (key(identity) + ".json")
    if file.exists():
        regular(file)
        record = read_json(file)
        require(record["inputs"] == identity and record["sha"] == key(record["events"]), "reference_changed")
        return record
    if role in UNPITCHED:
        neural = model.drums(decode(clip, 44100))
        acoustic = percussion(decode(clip, 32000), role)
    else:
        neural = model.pitched(decode(clip, 22050))
        acoustic = harmonics(decode(clip, 16000), role)
    events = dict(neural=neural, acoustic=acoustic)
    if "kit" in identity:
        events["standard"] = kit_reference(decode(clip, 22050), [54, *range(60, 82)])
        require(identity["kit"] == digest(SYSTEM_KIT), "system_kit_changed")
    report = dict(inputs=identity, events=events, sha=key(events), agreement=compare(neural, acoustic))
    if "standard" in events:
        report["kitAgreement"] = compare(acoustic, events["standard"])
    put_json(file, report)
    return report
