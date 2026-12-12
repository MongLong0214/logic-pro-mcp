"""Write the measured EXS subset. Keep all sample names relative to the instrument."""
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import tempfile
import wave

import numpy as np

from .generate import sample
from .model import FRAMES, LOOP, RATE, InvalidInstrument, parameters, require


def _text(value, width):
    raw = value.encode("ascii")
    require(0 < len(raw) < width and b"\0" not in raw, "invalid_name")
    return raw.ljust(width, b"\0")


def _block(kind, index, name, body):
    return struct.pack("<4I4s", 0x101 | (kind << 24), len(body), index,
                       64 if kind == 0 else 0, b"TBOS") + _text(name, 64) + body


def _wave(model, index):
    pcm = np.rint(sample(model, index) * (1 << 23)).astype("<i4")
    require(np.any(pcm) and np.abs(pcm).max() < (1 << 23), "invalid_pcm")
    packed = pcm.view(np.uint8).reshape(-1, 4)[:, :3].tobytes()
    buf = BytesIO()
    with wave.open(buf, "wb") as output:
        output.setparams((model["channels"], 3, RATE, FRAMES, "NONE", "not compressed"))
        output.writeframes(packed)
    return buf.getvalue()


def _data(raw, channels):
    require(raw[:4] == b"RIFF" and raw[8:12] == b"WAVE" and
            struct.unpack_from("<I", raw, 4)[0] == len(raw) - 8, "invalid_riff")
    start, data, fmt = 12, None, None
    while start + 8 <= len(raw):
        kind, size = struct.unpack_from("<4sI", raw, start)
        start += 8
        require(start + size <= len(raw), "invalid_chunk")
        if kind == b"fmt ":
            require(fmt is None and size == 16, "invalid_format")
            fmt = struct.unpack_from("<HHIIHH", raw, start)
        if kind == b"data":
            require(data is None and size == FRAMES * channels * 3, "invalid_size")
            data = start
        start += size + (size & 1)
    require(start == len(raw) and data and fmt == (1, channels, RATE, RATE * 3 * channels,
                                                  3 * channels, 24), "invalid_format")
    return data


def _zone(index, z):
    body = bytearray(148)
    body[:2] = bytes((8, z["root"]))
    body[6:8], body[9:11] = bytes(z["keys"]), bytes(z["velocities"])
    sustain = z["articulation"] == "sustain"
    struct.pack_into("<4I", body, 12, 0, FRAMES, *(LOOP if sustain else (0, 0)))
    body[33], body[82] = int(sustain), 255
    struct.pack_into("<iI", body, 88, -1, index)
    return _block(1, index, f"Zone{index:03d}", body)


def _reference(index, name, raw, channels):
    body = bytearray(600)
    offset = _data(raw, channels)
    struct.pack_into("<6I", body, 0, offset, FRAMES, RATE, 24, channels, channels)
    struct.pack_into("<4sII", body, 28, b"EVAW", len(raw), 0)
    struct.pack_into("<I", body, 44, 16)
    body[80:336], body[336:592] = _text(".", 256), _text(name, 256)
    return _block(3, index, name, body)


def _stem(model, named):
    require(type(named) is bool, "invalid_naming_mode")
    return "V" + sha256(parameters(model)).hexdigest()[:24] if named else "Voice"


def sample_name(stem, index):
    prefix = "Zone" if stem == "Voice" else stem + "_"
    return f"{prefix}{index:03d}.wav"


def _files(model, stem):
    count = len(model["zones"])
    header = bytearray(88)
    struct.pack_into("<4I", header, 4, count, 0, count, 0)
    instrument = bytearray(_block(0, 0, stem, header))
    for i, z in enumerate(model["zones"]):
        instrument.extend(_zone(i, z))
    for i in range(count):
        name = sample_name(stem, i)
        raw = _wave(model, i)
        instrument.extend(_reference(i, name, raw, model["channels"]))
        yield name, raw
    yield stem + ".exs", bytes(instrument)


def generate(model, dest, *, named=False):
    """Publish a new package only after every zone has been generated."""
    model = json.loads(parameters(model))
    stem = _stem(model, named)
    dest = Path(dest)
    require(not dest.exists() and not dest.is_symlink(), "destination_exists")
    with tempfile.TemporaryDirectory(dir=dest.parent) as dirname:
        staging = Path(dirname) / "voice"
        staging.mkdir(mode=0o700)
        for name, raw in _files(model, stem):
            (staging / name).write_bytes(raw)
        require(not dest.exists() and not dest.is_symlink(), "destination_exists")
        staging.rename(dest)
    return dest / (stem + ".exs")


def verify(dest, model, *, named=False):
    """Regenerate from trusted parameters. A sidecar cannot authorize other samples."""
    model = json.loads(parameters(model))
    stem = _stem(model, named)
    dest = Path(dest)
    require(dest.is_dir() and not dest.is_symlink(), "missing_instrument")
    hashes = {}
    try:
        for name, expected in _files(model, stem):
            path = dest / name
            require(path.is_file() and not path.is_symlink() and path.stat().st_size == len(expected),
                    "missing_media")
            raw = path.read_bytes()
            require(raw == expected, "unexpected_media")
            hashes[name] = sha256(raw).hexdigest()
        require({p.name for p in dest.iterdir()} == set(hashes), "unexpected_file")
    except OSError:
        raise InvalidInstrument("missing_media") from None
    return hashes
