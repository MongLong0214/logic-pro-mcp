"""Portable Sampler banks with relative sample names and complete, nonoverlapping key zones."""
import io
from pathlib import Path
import re
import struct

import numpy as np
import soundfile as sf

from .dynamics import Zone, layout
from .storage import data, digest, key, publish, put_json, read_json, require
from .voices import RATE


def _text(value, width):
    require(value and value.isascii() and len(value) < width and "\0" not in value, "unsafe_patch_name")
    return value.encode("ascii").ljust(width, b"\0")


def _path(value, width):
    # Sample folders are absolute and may contain any valid macOS name.
    raw = value.encode("utf-8")
    require(raw and len(raw) < width and b"\0" not in raw, "unsafe_sample_path")
    return raw.ljust(width, b"\0")


def _block(kind, n, title, body):
    return (struct.pack("<4I4s", 0x101 | (kind << 24), len(body), n, 64 if kind == 0 else 0, b"TBOS")
            + _text(title, 64) + body)


def _sample(zone):
    # Plain stereo 24-bit PCM has a fixed format header and an even-size payload.
    integer = np.rint(zone.wave.astype("float64") * (1 << 23)).astype("<i4")
    require(np.min(integer) >= -(1 << 23) and np.max(integer) < 1 << 23, "sample_clips")
    packed = integer.view(np.uint8).reshape(-1, 4)[:, :3].tobytes()
    fmt = struct.pack("<HHIIHH", 1, 2, RATE, 6 * RATE, 6, 24)
    body = b"WAVEfmt " + struct.pack("<I", len(fmt)) + fmt + b"data" + struct.pack("<I", len(packed))
    return b"RIFF" + struct.pack("<I", len(packed) + len(body)) + body + packed


def _group(i, choke=None, root=0):
    # Each group follows the previous take in Sampler's native round robin.
    # No modulation source, key switch, MIDI channel or CC selects a zone.
    # With choke, a group is one key with its exclusive number instead (0: every other key): the number ends the
    # hits of other groups, never those of its own.
    body = bytearray(120)
    body[3] = 33
    body[6] = 127
    body[38:40] = bytes((80, 140))
    struct.pack_into("<i", body, 80, i - 1)
    body[84:92] = bytes((2 if i else 0, 0, 0, 127, 0, 127, 0, 0))
    if choke is not None:
        body[4], body[84] = choke, 0
        struct.pack_into("<i", body, 80, -1)
        return _block(2, i, "Exclusive %d Key %d" % (choke, root) if choke else "Free", body)
    return _block(2, i, "Take %d" % (i + 1), body)


def _zone(i, z, group):
    b = bytearray(148)
    b[0], b[1] = 8 | int(z.oneshot), z.root      # 8 velocity range, 1 one shot, as in Apple's own drum instruments
    b[6:8] = bytes((z.low, z.high))
    b[9:11] = bytes((z.soft, z.hard))
    struct.pack_into("<4I", b, 12, 0, len(z.wave), *(z.loop or (0, 0)))
    b[33] = int(bool(z.loop))
    b[82] = 255
    struct.pack_into("<iI", b, 88, group, i)
    return _block(1, i, z.label, b)


def _reference(i, name, frames, directory):
    b = bytearray(600)
    struct.pack_into("<6I", b, 0, 44, frames, RATE, 24, 2, 2)
    struct.pack_into("<4sII", b, 28, b"EVAW", 44 + 6 * frames, 0)
    struct.pack_into("<I", b, 44, 16)
    b[80:336], b[336:592] = _path(directory, 256), _text(name, 256)
    return _block(3, i, name, b)


def _file(title, z):
    result = title + " " + z.label + ".wav"
    require(len(result) < 64, "patch_title_too_long")
    return result


def encode(title, zones, *, directory="."):
    require(re.fullmatch(r"[A-Za-z][A-Za-z0-9 ()-]{1,25}", title), "unsafe_patch_name")
    count = len(layout(zones))
    header = bytearray(88)
    chokes = sorted({(z.choke, z.root) if z.choke else (0, 0) for z in zones})
    require(count == 1 or chokes == [(0, 0)], "round_robin_with_exclusive")
    if chokes == [(0, 0)]:
        groups = [_group(i) for i in range(count)] if count > 1 else []
        member = [z.cycle if groups else -1 for z in zones]
    else:
        groups = [_group(i, n, root) for i, (n, root) in enumerate(chokes)]
        member = [chokes.index((z.choke, z.root) if z.choke else (0, 0)) for z in zones]
    struct.pack_into("<4I", header, 4, len(zones), len(groups), len(zones), 0)
    blocks = [_block(0, 0, title, header)]
    blocks.extend(_zone(i, z, g) for i, (z, g) in enumerate(zip(zones, member)))
    blocks.extend(groups)
    blocks.extend(_reference(i, _file(title, z), len(z.wave), directory) for i, z in enumerate(zones))
    return b"".join(blocks)


def save(title, zones, folder, evidence):
    patch = encode(title, zones)
    samples = []
    for z in zones:
        name = _file(title, z)
        h = publish(folder / name, _sample(z))
        samples.append(dict(name=name, sha=h, frames=len(z.wave), loop=list(z.loop) if z.loop else None, source=z.origin,
                            root=z.root, low=z.low, high=z.high, soft=z.soft, hard=z.hard, cycle=z.cycle,
                            **({"oneshot": True} if z.oneshot else {}), **({"choke": z.choke} if z.choke else {})))
    require(len({s["name"] for s in samples}) == len(samples), "duplicate_sample_name")
    name = title + ".exs"
    exs = publish(folder / name, patch)
    record = dict(title=title, patch=name, sha=exs, samples=samples)
    put_json(evidence, dict(sha=key(record), mapping=record))
    return record


def _verify_name(s):
    require(type(s) is str and s == Path(s).name and "/" not in s and "\\" not in s
            and s not in ("", ".", ".."), "unsafe_sample_reference")
    return s


def load(folder, evidence):
    """Recreate the binary map from the verified PCM and reject any unexplained bytes."""
    value = read_json(evidence)
    record = value["mapping"]
    require(key(record) == value["sha"], "mapping_modified")
    patch = folder / _verify_name(record["patch"])
    require(patch.name == record["title"] + ".exs" and digest(patch) == record["sha"], "patch_modified")
    zones = []
    files = {patch.name}
    for s in record["samples"]:
        name = _verify_name(s["name"])
        require(name not in files, "duplicate_sample_name")
        files.add(name)
        p = folder / name
        require(digest(p) == s["sha"], "sample_modified")
        raw = data(p, 1 << 20)
        with sf.SoundFile(io.BytesIO(raw)) as src:
            require(src.samplerate == RATE and src.channels == 2 and src.subtype == "PCM_24"
                    and len(src) == s["frames"], "invalid_sampler_wave")
            wave = src.read(dtype="float32", always_2d=True)
        z = Zone(s["root"], s["low"], s["high"], s["soft"], s["hard"], s["cycle"],
                 tuple(s["loop"]) if s["loop"] else None, wave, s["source"], s.get("oneshot", False), s.get("choke", 0))
        require(_file(record["title"], z) == name and raw == _sample(z), "wave_contents_changed")
        zones.append(z)
    require({p.name for p in folder.iterdir()} == files, "extra_instrument_asset")
    require(encode(record["title"], zones) == data(patch), "unverified_sampler_map")
    return zones, record
