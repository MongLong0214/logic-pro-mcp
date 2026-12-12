"""Read-only validation of local, aligned reference WAVs for instrumental scoring."""
import argparse
from array import array
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import struct
import sys
import unicodedata


class InvalidInput(ValueError):
    """A stable failure code safe to return without disclosing input paths."""


def require(condition, reason):
    if not condition:
        raise InvalidInput(reason)


def _stamp(st):
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _format(raw):
    require(len(raw) >= 16, "invalid_wav")
    tag, channels, rate, speed, width, bits = struct.unpack_from("<HHIIHH", raw)
    if tag == 0xfffe:
        require(len(raw) == 40 and struct.unpack_from("<HH", raw, 16) == (22, bits)
                and struct.unpack_from("<I", raw, 20)[0] in (0, 3)
                and raw[28:] == bytes.fromhex("00001000800000aa00389b71"), "unsupported_format")
        tag = struct.unpack_from("<I", raw, 24)[0]
    else:
        require(len(raw) == 16 or (len(raw) == 18 and raw[16:] == bytes(2)), "invalid_wav")
    require(channels == 2 and 8000 <= rate <= 192000 and
            ((tag == 1 and bits in (16, 24, 32)) or (tag == 3 and bits in (32, 64))),
            "unsupported_format")
    require(width == 2 * bits // 8 and speed == rate * width, "invalid_wav")
    return rate, width, ("FLOAT" if tag == 3 else "PCM") + str(bits)


def _open(directory, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    return os.fdopen(fd, "rb")


def _decoded(block, width, encoding):
    # Every supported integer sample is an exact binary fraction in float64.
    # Left-align signed 16- and 24-bit PCM to preserve the sign at bit 31.
    if encoding.startswith("FLOAT"):
        values = array("f" if width == 8 else "d", block)
        scale = 1.
    else:
        size = width // 2
        if size < 4:
            aligned = bytearray(len(block)//size * 4)
            for i in range(size):
                aligned[4-size+i::4] = block[i::size]
            block = aligned
        values = array("i", block)
        scale = 2.**-31
    if sys.byteorder != "little":
        values.byteswap()
    if encoding.startswith("FLOAT"):
        require(all(math.isfinite(x) and abs(x) <= 1 for x in values), "invalid_sample")
    # Signed zeros represent the same audio sample.
    decoded = array("d", (x * scale if x else 0. for x in values))
    if sys.byteorder != "little":
        decoded.byteswap()
    return decoded.tobytes()


def _check_directory(directory, folder):
    # Finder can update directory timestamps without touching the WAV inventory.
    require(os.path.samestat(os.fstat(directory), folder.lstat()), "input_changed")


def inspect_wav(path, *, directory, initial):
    """Hash and validate the same bytes. Never follow a link to an input."""
    whole, pcm, decoded = hashlib.sha256(), hashlib.sha256(), hashlib.sha256()
    _check_directory(directory, path.parent)
    with _open(directory, path.name) as src:
        before = os.fstat(src.fileno())
        require(_stamp(before) == initial, "input_changed")
        require(stat.S_ISREG(before.st_mode), "invalid_file")

        def read(n):
            block = src.read(n)
            require(len(block) == n, "invalid_wav")
            whole.update(block)
            return block

        tag, size, kind = struct.unpack("<4sI4s", read(12))
        require(tag == b"RIFF" and kind == b"WAVE" and size + 8 == before.st_size, "invalid_wav")
        fmt = frames = None
        audible = False
        while src.tell() < before.st_size:
            kind, count = struct.unpack("<4sI", read(8))
            require(count + (count & 1) <= before.st_size - src.tell(), "invalid_wav")
            if kind == b"fmt ":
                require(fmt is None and count <= 40, "invalid_wav")
                fmt = _format(read(count))
            elif kind == b"data":
                require(fmt and frames is None, "invalid_wav")
                rate, width, encoding = fmt
                frames, remainder = divmod(count, width)
                require(not remainder and 0 < frames <= rate * 7200, "invalid_wav")
                for start in range(0, frames, 32768):
                    block = read(min(32768, frames - start) * width)
                    pcm.update(block)
                    samples = _decoded(block, width, encoding)
                    decoded.update(samples)
                    audible |= bool(samples.strip(b"\0"))
            else:
                # Metadata may be arbitrarily large and participates in identity.
                for start in range(0, count, 262144):
                    read(min(262144, count - start))
            if count & 1:
                read(1)
        require(frames, "invalid_wav")
        require(_stamp(os.fstat(src.fileno())) == initial, "input_changed")
    _check_directory(directory, path.parent)
    return dict(file=path.name, sha256=whole.hexdigest(), pcm_sha256=pcm.hexdigest(), rate=rate,
                decoded_sha256=decoded.hexdigest(),
                frames=frames, channels=2, encoding=encoding, silent=not audible)


def _inventory(directory):
    files = {}
    for name in os.listdir(directory):
        if name == ".DS_Store":
            continue
        st = os.stat(name, dir_fd=directory, follow_symlinks=False)
        require(stat.S_ISREG(st.st_mode) and Path(name).suffix.casefold() == ".wav", "invalid_file")
        files[name] = _stamp(st)
    return files


def _recheck(directory, folder, initial, rows):
    for row in rows:
        name = row["file"]
        _check_directory(directory, folder)
        with _open(directory, name) as src:
            before = os.fstat(src.fileno())
            require(_stamp(before) == initial[name], "input_changed")
            digest = hashlib.sha256()
            remaining = before.st_size
            while remaining:
                size = min(remaining, 262144)
                block = src.read(size)
                require(len(block) == size and _stamp(os.fstat(src.fileno())) == initial[name],
                        "input_changed")
                digest.update(block)
                remaining -= size
            require(digest.hexdigest() == row["sha256"], "input_changed")
    require(_inventory(directory) == initial, "input_changed")


def _vocal(name):
    words = re.split(r"[\W_]+", unicodedata.normalize("NFC", Path(name).stem).casefold())
    return bool({"vocal", "vocals", "vox", "acapella", "보컬", "코러스"}.intersection(words))


def validate(folder, *, mix="mix.wav", exclude_vocals=(), instrumental_mix=False, expected=None):
    """Return private relative names and hashes. Recheck a retained digest before reuse."""
    folder = Path(folder)
    directory = None
    try:
        require(folder.is_dir() and not folder.is_symlink(), "invalid_folder")
        directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        _check_directory(directory, folder)
        files = _inventory(directory)
        names = sorted(files)
        require(len({stamp[:2] for stamp in files.values()}) == len(files), "duplicate_input")
        require(len({unicodedata.normalize("NFC", n).casefold() for n in names}) == len(names),
                "duplicate_input")
        require(mix in files, "missing_mix")
        require(type(instrumental_mix) is bool and isinstance(exclude_vocals, (tuple, list))
                and all(type(n) is str and n in files for n in exclude_vocals)
                and len(set(exclude_vocals)) == len(exclude_vocals)
                and mix not in exclude_vocals and not _vocal(mix), "invalid_role")
        full = inspect_wav(folder / mix, directory=directory, initial=files[mix])
        require(not full["silent"], "silent_input")
        parts, excluded, seen = [], [], set()
        if not instrumental_mix:
            seen.add(full["decoded_sha256"])
        for name in names:
            if name == mix:
                continue
            label = re.sub(r"[\W_]+", "", Path(name).stem.casefold())
            require(label not in {"mix", "fullmix", "master", "fullsong"}, "invalid_role")
            row = inspect_wav(folder / name, directory=directory, initial=files[name])
            require((row["rate"], row["frames"]) == (full["rate"], full["frames"]), "clock_mismatch")
            if not row["silent"]:
                key = row["decoded_sha256"]
                require(key not in seen, "duplicate_input")
                seen.add(key)
            if name in exclude_vocals or _vocal(name):
                excluded.append(dict(row, role="vocal", included=False))
            else:
                require(not row["silent"], "silent_input")
                parts.append(dict(row, part=f"part-{len(parts)+1:03d}", role="instrument", included=True))
        require(parts, "missing_instrument")
        _recheck(directory, folder, files, [full, *parts, *excluded])
        _check_directory(directory, folder)
    except OSError:
        raise InvalidInput("unreadable_input") from None
    finally:
        if directory is not None:
            os.close(directory)
    report = dict(version=2, rate=full["rate"], frames=full["frames"], channels=2,
                  mix=dict(full, role="instrumental" if instrumental_mix else "timing"),
                  parts=parts, excluded=excluded,
                  reference_class="matched_original" if instrumental_mix else "matched_stem_sum")
    data = json.dumps(report, sort_keys=True, separators=(",", ":")).encode()
    digest = hashlib.sha256(data).hexdigest()
    require(expected is None or digest == expected, "input_changed")
    return dict(report, digest=digest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder")
    parser.add_argument("--mix", default="mix.wav")
    parser.add_argument("--exclude-vocal", action="append", default=[], dest="exclude_vocals")
    parser.add_argument("--instrumental-mix", action="store_true")
    parser.add_argument("--expected")
    try:
        report = validate(**vars(parser.parse_args()))
    except InvalidInput as exc:
        print(json.dumps(dict(status="unavailable", reason=str(exc))))
        return 1
    summary = {key: report[key] for key in ("rate", "channels", "frames", "reference_class", "digest")}
    print(json.dumps(dict(summary, status="ok", instruments=len(report["parts"]),
                          excluded=len(report["excluded"]), mix_encoding=report["mix"]["encoding"],
                          part_encodings=[p["encoding"] for p in report["parts"]]), sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
