"""Stream exact 24-bit frames and retain separate file and decoded hashes."""
from hashlib import sha256
import os
import stat
import struct

import numpy as np

from ..score_inputs import InvalidInput, _format, _stamp
from .plan import check, RenderError


def directory_id(directory):
    try:
        info = directory.lstat()
    except OSError:
        raise RenderError("invalid_folder") from None
    check(stat.S_ISDIR(info.st_mode), "invalid_folder")
    return [info.st_dev, info.st_ino]


def require_file(path):
    try:
        info = path.lstat()
    except OSError:
        raise RenderError("missing_render") from None
    check(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "invalid_file")
    return _stamp(info)


def inventory(directory, baseline=None):
    identity = directory_id(directory)
    found = {p.name: require_file(p) for p in directory.iterdir()}
    if baseline is not None:
        check(identity == baseline["directory"]
              and found.pop("restore.json", None) == baseline["marker"], "changed_journal")
    check(directory_id(directory) == identity, "changed_inventory")
    return found


def _layout(file, stamp, total):
    check(_stamp(os.fstat(file.fileno())) == stamp, "changed_inventory")
    length = stamp[2]

    def take(n):
        raw = file.read(n)
        check(len(raw) == n, "incomplete_output")
        return raw

    tag, size, kind = struct.unpack("<4sI4s", take(12))
    check((tag, kind) == (b"RIFF", b"WAVE") and size + 8 == length, "invalid_file")
    fmt = start = None
    while file.tell() < length:
        name, count = struct.unpack("<4sI", take(8))
        finish = file.tell() + count + (count & 1)
        check(finish <= length, "incomplete_output")
        if name == b"fmt ":
            check(fmt is None and count <= 40, "wrong_format")
            try:
                fmt = _format(take(count))
            except InvalidInput:
                raise RenderError("wrong_format") from None
            check(fmt == (44100, 6, "PCM24"), "wrong_format")
        elif name == b"data":
            check(start is None and fmt is not None and count == total * 6, "wrong_format")
            start = file.tell()
        file.seek(finish)
    check(start is not None, "missing_render")
    file.seek(0)
    return start


def _open(path):
    return os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb")


def validated_stamp(path, frames):
    stamp = require_file(path)
    with _open(path) as stream:
        _layout(stream, stamp, frames)
    check(require_file(path) == stamp, "changed_inventory")
    return stamp


class Reader:
    def __init__(self, stack, path, stamp, frames):
        self.stream = stack.enter_context(_open(path))
        self.stamp = stamp
        self.full = sha256()
        self.samples = sha256()
        self.peak = 0.0
        self.energy = 0.0
        start = _layout(self.stream, stamp, frames)
        self._metadata(start)

    def _metadata(self, count):
        while count:
            block = self.stream.read(min(131072, count))
            check(block, "incomplete_output")
            self.full.update(block)
            count -= len(block)

    def read(self, frames):
        raw = self.stream.read(frames * 6)
        check(len(raw) == frames * 6, "incomplete_output")
        self.full.update(raw)
        self.samples.update(raw)
        p = np.frombuffer(raw, np.uint8).reshape(-1, 3).astype(np.int32)
        samples = p[:, 0] | (p[:, 1] << 8) | (p[:, 2] << 16)
        signed = ((samples ^ (1 << 23)) - (1 << 23)).reshape(-1, 2)
        check(np.abs(signed).max() < 8388607, "clipped_output")
        decoded = signed / 8388608.0
        self.peak = max(self.peak, float(np.abs(decoded).max()))
        self.energy += float(np.sum(decoded * decoded))
        return decoded

    def finish(self, frames):
        check(self.stream.tell() <= self.stamp[2], "changed_inventory")
        self._metadata(self.stamp[2] - self.stream.tell())
        check(_stamp(os.fstat(self.stream.fileno())) == self.stamp, "changed_inventory")
        return dict(rate=44100, channels=2, frames=frames, encoding="PCM24",
                    file=self.full.hexdigest(), pcm=self.samples.hexdigest(), peak=self.peak,
                    rms=(self.energy / (2 * frames)) ** 0.5)
