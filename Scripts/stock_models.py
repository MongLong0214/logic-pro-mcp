"""Alternative measurements for instrument identification and acoustic checks."""
from functools import lru_cache
import hashlib
from pathlib import Path

import numpy as np
from scipy.fft import dct, rfft
from scipy.signal import resample_poly

from stock_distance import RATE


def at48(x):
    return resample_poly(x, 320, 147)


@lru_cache(None)
def visqol_api():
    from visqol import VisqolApi
    obj = VisqolApi()
    obj.create(mode="audio", disable_global_alignment=True, disable_realignment=True)
    return obj


def mos(x, y):
    if not np.any(x) or not np.any(y):
        return None
    value = visqol_api().measure_from_arrays(at48(x), at48(y), 48000).moslqo
    return float(value) if np.isfinite(value) else None


@lru_cache(None)
def mel():
    hz = np.fft.rfftfreq(1024, 1/RATE)
    f = np.geomspace(700., 700+RATE/2, 42)-700
    slopes = (hz[None, :]-f[:, None])
    return np.maximum(0., np.minimum(slopes[:-2]/np.diff(f)[:-1, None],
                                      -slopes[2:]/np.diff(f)[1:, None]))


def transforms(x):
    stfts = []
    for n in (512, 1024, 2048):
        frames = np.lib.stride_tricks.sliding_window_view(np.pad(x,n//2), n)[::n//4]
        v = np.maximum(abs(rfft(frames*np.hanning(n))), 1.e-5)
        stfts.append((v, np.log(v)))
    mel_power = np.einsum('ij,kj->ik', stfts[1][0]**2, mel())
    cep = dct(np.log(np.maximum(mel_power, 1.e-10)), norm='ortho')[:, 1:21]
    return stfts, cep


def distances(a, b):
    mr = []
    for (p, u), (q, v) in zip(a[0], b[0]):
        mr.append(np.sqrt(np.sum((p-q)**2)/np.sum(p**2)) + np.mean(abs(u-v)))
    return float(np.mean(mr)), float(np.mean(np.linalg.norm(a[1]-b[1], axis=1)))


class Embedding:
    def __init__(self, folder):
        import torch
        from transformers import ClapAudioModelWithProjection, ClapFeatureExtractor
        torch.set_num_threads(1)
        torch.use_deterministic_algorithms(True)
        torch.manual_seed(1749)
        with (Path(folder)/'pytorch_model.bin').open('rb') as f:
            if hashlib.file_digest(f, 'sha256').hexdigest() != '1cd3c601bc4afe0fa87be3de4c13dd2cfadd249fac1e29acf74a9b296c3219bb':
                raise ValueError("unexpected audio encoder")
        self.encoder = ClapAudioModelWithProjection.from_pretrained(folder, local_files_only=True).eval()
        self.front = ClapFeatureExtractor.from_pretrained(folder, local_files_only=True)
        self.torch = torch

    def __call__(self, x):
        data = at48(x)[:480000]
        with self.torch.inference_mode():
            inputs = self.front(data, sampling_rate=48000, return_tensors="pt", padding="repeatpad",
                                truncation="rand_trunc")
            v = self.encoder(**inputs).audio_embeds[0].numpy().astype(float)
            return v/max(1.e-10, np.linalg.norm(v))
