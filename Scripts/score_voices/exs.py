"""Write the measured EXS subset. Keep all sample names relative to the instrument."""
from hashlib import sha256
from io import BytesIO
import json
import os
from pathlib import Path
import stat
import struct
import tempfile
import wave

import numpy as np

from .generate import sample
from .model import RATE, InvalidInstrument, frames_for, loop_for, parameters, require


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
        output.setparams((model["channels"], 3, RATE, len(pcm), "NONE", "not compressed"))
        output.writeframes(packed)
    return buf.getvalue()


def _data(raw, channels, frames):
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
            require(data is None and size == frames * channels * 3, "invalid_size")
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
    struct.pack_into("<4I", body, 12, 0, frames_for(z), *loop_for(z))
    body[33], body[82] = int(sustain), 255
    struct.pack_into("<iI", body, 88, -1, index)
    return _block(1, index, f"Zone{index:03d}", body)


def _reference(index, name, raw, channels, frames):
    body = bytearray(600)
    offset = _data(raw, channels, frames)
    struct.pack_into("<6I", body, 0, offset, frames, RATE, 24, channels, channels)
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
    for i, z in enumerate(model["zones"]):
        name = sample_name(stem, i)
        raw = _wave(model, i)
        instrument.extend(_reference(i, name, raw, model["channels"], frames_for(z)))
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


def _identity(info):
    return (info.st_dev, info.st_ino, info.st_mode, info.st_nlink, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


def _directory(dest):
    info = os.stat(dest, follow_symlinks=False)
    require(stat.S_ISDIR(info.st_mode), "missing_instrument")
    return _identity(info)


def _inventory(folder, names):
    require(set(os.listdir(folder)) == names, "unexpected_file")
    files = {}
    for name in names:
        info = os.stat(name, dir_fd=folder, follow_symlinks=False)
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "unexpected_media")
        files[name] = _identity(info)
    return files


def _read(folder, name, identity, expected):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    fd = os.open(name, flags, dir_fd=folder)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        require(_identity(info) == identity and info.st_size == len(expected), "unexpected_media")
        raw = source.read(len(expected) + 1)
        require(raw == expected and _identity(os.fstat(fd)) == identity, "unexpected_media")
        return raw


def verified_media(dest, model, *, named=False):
    """Bind the parameter snapshot and exact payloads to one pinned directory."""
    model = json.loads(parameters(model))
    stem = _stem(model, named)
    names = {sample_name(stem, i) for i in range(len(model["zones"]))}
    names.add(stem + ".exs")
    media = {}
    dest = Path(dest)
    try:
        directory = _directory(dest)
        folder = os.open(dest, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            require(_identity(os.fstat(folder)) == directory, "changed_instrument")
            initial = _inventory(folder, names)
            for name, expected in _files(model, stem):
                media[name] = _read(folder, name, initial[name], expected)
            require(set(media) == names and _inventory(folder, names) == initial
                    and _identity(os.fstat(folder)) == directory == _directory(dest),
                    "changed_instrument")
        finally:
            os.close(folder)
    except OSError:
        raise InvalidInstrument("missing_media") from None
    return model, stem, media


def verify(dest, model, *, named=False):
    """Regenerate from trusted parameters. A sidecar cannot authorize other samples."""
    _, _, media = verified_media(dest, model, named=named)
    return {name: sha256(raw).hexdigest() for name, raw in media.items()}
