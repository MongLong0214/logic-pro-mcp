"""Local, audio-only checks. Neither graph sees the score, selected MIDI or bounce."""
from functools import lru_cache
import os
from pathlib import Path

import numpy as np
from scipy.signal import find_peaks

from .storage import data, require

# Model releases, not recording identifiers. The command never uploads audio.
BASIC = "basic_pitch.onnx"
DRUMS = "oaf_drums.onnx"
MODELS = {
    BASIC: "2c3c1d144bfa61ad236e92e169c13535c880469a12a047d4e73451f2c059a0ec",
    DRUMS: "23d4b05ce7e9715bdb4396823d68bc886e8a958fa9f6266c0f7132b78098b521",
}
PADS = (36, 38, 48, 42, 51, 53, 49, 75)


@lru_cache(maxsize=2)
def session(filename):
    import hashlib
    import onnxruntime as ort
    require(filename in MODELS and os.environ.get("LPM_MODEL_DIR"), "models_unavailable")
    raw = data(Path(os.environ["LPM_MODEL_DIR"]) / filename, 16 << 20)
    require(hashlib.sha256(raw).hexdigest() == MODELS[filename], "model_digest")
    config = ort.SessionOptions()
    config.intra_op_num_threads = 1
    config.inter_op_num_threads = 1
    config.enable_mem_pattern = False
    return ort.InferenceSession(raw, sess_options=config, providers=["CPUExecutionProvider"])


def level(x):
    # Quantile scaling is constant over a recording. Keep rests at zero.
    peak = float(np.max(np.abs(x)))
    if peak < .00001:
        return np.zeros_like(x)
    return (x * min(100., .93 / peak)).astype(np.float32)


def drums(x):
    """Frame_RNN-independent E-GMD onset model, 44.1 kHz, 10 ms predictions."""
    # Select the more energetic channel if the mono sum would cancel.
    mid = x.mean(axis=1)
    if np.mean(mid * mid) < .2 * np.mean(x * x):
        mid = x[:, int(np.argmax(np.mean(x * x, axis=0)))]
    y = level(mid)
    net = session(DRUMS)
    block, context = 1200, 100
    result = []
    for start in range(0, len(y), 441 * block):
        lo = max(0, start - context * 441)
        end = min(len(y), start + (block + context) * 441)
        s = y[lo:end]
        first = (start - lo) // 441
        if len(s) < 2049:
            s = np.pad(s, (0, 2049 - len(s)))
        z, = net.run(["onset_probs"], {"waveform": s[None]})
        result.append(z[0, first:first + block])
    matrix = np.concatenate(result)[:(len(x) + 440) // 441]
    require(matrix.shape == ((len(x) + 440) // 441, 8) and np.isfinite(matrix).all(), "model_shape")
    hits = []
    for j, pad in enumerate(PADS):
        indices = find_peaks(np.pad(matrix[:, j], 1), height=.5, distance=4)[0] - 1
        hits.extend((int(frame) / 100, pad) for frame in indices)
    return sorted(hits)


def _activations(channel):
    """Exactly 142 retained frames at 256 samples per frame. Avoid drift between windows."""
    net = session(BASIC)
    samples, hop, stride, cut = 43844, 256, 142, 15
    result = []
    y = np.pad(level(channel), (cut * hop, samples))
    for start in range(0, len(channel), hop * stride):
        buf = y[start:start + samples]
        if not np.any(buf):
            result.append(np.zeros((2, stride, 88), dtype=np.float32))
            continue
        out = net.run(["StatefulPartitionedCall:1", "StatefulPartitionedCall:2"],
                      {net.get_inputs()[0].name: buf[None, :, None]})
        result.append(np.stack([t[0, cut:cut + stride] for t in out]))
    matrix = np.concatenate(result, axis=1)[:, :(len(channel) + hop - 1) // hop]
    require(matrix.shape[::2] == (2, 88) and np.isfinite(matrix).all(), "model_shape")
    return matrix


def pitched(x):
    """Basic Pitch on individual channels at 22.05 kHz with independent onset decoding."""
    from scipy.ndimage import binary_closing, binary_opening
    a = _activations(x[:, 0])
    if not np.array_equal(x[:, 0], x[:, 1]):
        b = _activations(x[:, 1])
        a = .8 * np.maximum(a, b) + .1 * (a + b)
    strength, onset = a
    span = binary_opening(binary_closing(strength >= .3, np.ones((5, 1))), np.ones((6, 1)))
    points = []
    for j in np.flatnonzero(span.any(axis=0)):
        edge = np.diff(np.r_[False, span[:, j], False].astype(np.int8))
        for lo, hi in zip(np.flatnonzero(edge == 1), np.flatnonzero(edge == -1)):
            rises = find_peaks(onset[max(0, lo - 4):hi, j], height=.5, prominence=.1, distance=6)[0]
            rises = rises + max(0, lo - 4)
            t = int(lo)
            if rises.size and rises[0] < lo + 6:
                t = int(rises[0])
            elif np.max(strength[lo:hi, j]) < .4:
                continue
            starts = [t]
            for i in rises:
                if i >= starts[-1] + 7 and i <= hi - 4:
                    starts.append(int(i))
            points.extend((p * 256 / 22050., int(j) + 21) for p in starts)
    return sorted(points)
