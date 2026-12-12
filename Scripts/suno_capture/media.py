"""Read private artifacts by content, never by a provider display name."""
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import stat
import struct
import tempfile
import unicodedata
import zipfile
import zlib

import mido
import numpy as np
import soundfile as sf


ACTIVE_PEAK = 1e-3
ACTIVE_POWER = 10**-7.5


class Unavailable(Exception):
    """Only stable error codes may cross the host boundary."""


def require(condition, reason="reference_unresolved"):
    if not condition:
        raise Unavailable(reason)


def canonical(data):
    return json.dumps(data, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()


def identity(data):
    return hashlib.sha256(canonical(data)).hexdigest()


def stable_file(path):
    st = Path(path).lstat()
    require(stat.S_ISREG(st.st_mode), "invalid_file")
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def write_json(path, data):
    """Private atomic state including a directory sync before paid requests."""
    payload = canonical(data)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(payload)
        tmp.flush()
        os.fsync(tmp.fileno())
    os.replace(tmp.name, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def copy_to_cache(stream, root, limit, ext):
    """No archive filename or URL becomes a path."""
    digest = hashlib.sha256()
    size = 0
    with tempfile.NamedTemporaryFile(dir=root, delete=False) as temp:
        try:
            for data in iter(lambda: stream.read(262144), b""):
                size += len(data)
                require(size <= limit, "input_too_large")
                digest.update(data)
                temp.write(data)
            require(size, "empty_file")
            temp.flush()
            os.fsync(temp.fileno())
            target = root / (digest.hexdigest() + ext)
            try:
                os.link(temp.name, target)
            except FileExistsError:
                require(stable_file(target)[2] == size and file_hash(target) == digest.hexdigest(),
                        "artifact_changed")
            return target
        finally:
            os.unlink(temp.name)


def file_hash(path):
    sig = stable_file(path)
    digest = hashlib.sha256()
    with open(path, "rb") as stream:
        for data in iter(lambda: stream.read(262144), b""):
            digest.update(data)
    require(sig == stable_file(path), "artifact_changed")
    return digest.hexdigest()


def _wave_length(path, size):
    # Some decoders will silently shorten a truncated data chunk.
    data = None
    with open(path, "rb") as stream:
        riff, declared, wave = struct.unpack("<4sI4s", stream.read(12))
        require(riff == b"RIFF" and declared + 8 == size and wave == b"WAVE", "invalid_wav")
        while stream.tell() < size:
            tag, length = struct.unpack("<4sI", stream.read(8))
            if tag == b"data":
                require(data is None, "invalid_wav")
                data = length
            stream.seek(length + length % 2, 1)
        require(data and stream.tell() == size, "incomplete_audio")
    return data


def active_windows(source, start, end, rate):
    """100 ms windows every 25 ms, including every partial final window."""
    width, hop = round(.1*rate), round(.025*rate)
    source.seek(start)
    pending = np.empty((0, 2))
    position = start
    while position < end:
        if source.tell() < end:
            block = source.read(min(65536, end-source.tell()))
            require(len(block), "incomplete_audio")
            pending = np.vstack((pending, block))
        stop = len(pending) if source.tell() == end else max(0, len(pending)-width+1)
        consumed = 0
        for i in range(0, stop, hop):
            window = pending[i:i+width]
            peaks = np.max(np.abs(window), axis=1)
            if np.max(peaks) >= ACTIVE_PEAK or np.any(np.mean(window**2, axis=0) >= ACTIVE_POWER):
                # Keep the supported sample range. A single edge transient
                # must not turn into a full window of fabricated activity.
                active = np.flatnonzero(peaks >= np.sqrt(ACTIVE_POWER))
                if len(active):
                    yield position + i + int(active[0]), position + i + int(active[-1]) + 1
            consumed = i+hop
        pending = pending[consumed:]
        position += consumed


def inspect_wav(path):
    """Verify the entire stream. A quiet part remains active if any hop is active."""
    sig = stable_file(path)
    require(0 < sig[2] <= 2**31, "invalid_wav")
    pcm = hashlib.sha256()
    count = 0
    silent = True
    peak = 0.0
    try:
        length = _wave_length(path, sig[2])
        with sf.SoundFile(path) as src:
            rate = src.samplerate
            frames = src.frames
            require(src.format in ("WAV", "WAVEX") and src.channels == 2 and
                    src.subtype in ("FLOAT", "PCM_16", "PCM_24", "PCM_32") and
                    8000 <= rate <= 192000 and 0 < frames <= 7200 * rate, "invalid_wav")
            for block in src.blocks(blocksize=65536, dtype="float64"):
                require(np.isfinite(block).all(), "nonfinite_audio")
                pcm.update(block.astype("<f8", copy=False).tobytes())
                count += len(block)
                peak = max(peak, float(np.max(np.abs(block))))
            silent = next(active_windows(src, 0, frames, rate), None) is None
            byte_width = {"PCM_16": 2, "PCM_24": 3, "FLOAT": 4, "PCM_32": 4}
            require(count == frames and length == frames * 2 * byte_width[src.subtype], "incomplete_audio")
            subtype = src.subtype
    except (RuntimeError, ValueError, OSError, struct.error):
        raise Unavailable("invalid_wav") from None
    container = file_hash(path)
    require(sig == stable_file(path), "artifact_changed")
    return dict(file=path.name, sha256=container, pcm_sha256=pcm.hexdigest(), rate=rate,
                frames=count, channels=2, subtype=subtype, peak=peak, silent=silent)


def same_format(a, b):
    require(all(a[key] == b[key] for key in ("frames", "rate", "channels")), "version_mismatch")


def validate_smf(data):
    """Bound every chunk and event before Mido decodes the same bytes."""
    magic, size, kind, count, ppq = struct.unpack_from(">4sIHHH", data)
    require(magic == b"MThd" and size == 6 and kind in (0, 1)
            and (count == 1 or kind == 1 and count > 0) and 0 < ppq < 32768, "invalid_midi")
    offset = 14

    def vlq():
        nonlocal offset
        value = 0
        for _ in range(4):
            require(offset < end, "invalid_midi")
            byte = data[offset]
            offset += 1
            value = value * 128 + (byte & 127)
            if byte < 128:
                return value
        raise Unavailable("invalid_midi")

    for _ in range(count):
        tag, length = struct.unpack_from(">4sI", data, offset)
        offset += 8
        end = offset + length
        require(tag == b"MTrk" and end <= len(data), "invalid_midi")
        running = None
        while offset < end:
            vlq()
            require(offset < end, "invalid_midi")
            status = data[offset]
            if status >= 128:
                offset += 1
                running = status if status < 240 else None
            else:
                require(running, "invalid_midi")
                status = running
            if status == 255:
                require(offset < end, "invalid_midi")
                event = data[offset]
                offset += 1
                size = vlq()
                require(offset + size <= end and event < 128, "invalid_midi")
                fixed = {0x00:2, 0x20:1, 0x21:1, 0x2f:0, 0x51:3, 0x54:5, 0x58:4, 0x59:2}
                require(size == fixed.get(event, size), "invalid_midi")
                if event == 0x51:
                    require(any(data[offset:offset+3]), "invalid_midi")
                if event == 0x58:
                    require(data[offset] > 0 and data[offset+1] < 8, "invalid_midi")
                if event == 0x20:
                    require(data[offset] < 16, "invalid_midi")
                if event == 0x59:
                    require(-7 <= int.from_bytes(data[offset:offset+1], "big", signed=True) <= 7
                            and data[offset+1] < 2, "invalid_midi")
                if event == 47:
                    require(size == 0 and offset == end, "invalid_midi")
                    break
            elif status in (240, 247):
                size = vlq()
            else:
                require(status < 240, "invalid_midi")
                size = 1 if 192 <= status < 224 else 2
                require(all(value < 128 for value in data[offset:offset+size]), "invalid_midi")
            offset += size
            require(offset <= end, "invalid_midi")
        else:
            raise Unavailable("invalid_midi")
    require(offset == len(data), "invalid_midi")


def midi_observation(path, counts):
    sig = stable_file(path)
    require(0 < sig[2] <= 32 * 1024**2, "invalid_midi")
    try:
        data = path.read_bytes()
        validate_smf(data)
        song = mido.MidiFile(file=BytesIO(data))
        require(song.type in (0, 1) and song.ticks_per_beat > 0, "invalid_midi")
        positive = []
        for lane in song.tracks:
            tick = 0
            pending = {}
            notes = 0
            for event in lane:
                tick += event.time
                if event.type == "set_tempo":
                    require(event.tempo > 0, "invalid_midi")
                if event.type not in ("note_on", "note_off"):
                    continue
                key = (event.channel, event.note)
                if event.type == "note_on" and event.velocity:
                    pending.setdefault(key, []).append(tick)
                    notes += 1
                else:
                    require(pending.get(key) and pending[key].pop(0) < tick, "invalid_midi")
            require(not any(pending.values()), "invalid_midi")
            if notes:
                positive.append(notes)
    except (ValueError, EOFError, OSError, IndexError, KeyError, struct.error):
        raise Unavailable("invalid_midi") from None
    require(positive and positive == [n for n in counts if n], "midi_mismatch")
    digest = hashlib.sha256(data).hexdigest()
    require(sig == stable_file(path), "artifact_changed")
    return dict(file=path.name, sha256=digest, ppq=song.ticks_per_beat, counts=positive)


def unpack_lanes(archive, root, names, *, limit=8 * 1024**3):
    """ZIP64-aware read. Preflight all entries before streaming any one."""
    signature = stable_file(archive)
    require(0 < signature[2] <= limit and 0 < len(names) <= 256, "invalid_archive")
    expected = {unicodedata.normalize("NFC", f"{i} {name}.wav"): i for i, name in enumerate(names)}
    result = [None] * len(names)
    try:
        with zipfile.ZipFile(archive, allowZip64=True) as bundle:
            entries = bundle.infolist()
            require(len(entries) == len(names), "version_mismatch")
            seen = set()
            total = 0
            for entry in entries:
                name = unicodedata.normalize("NFC", entry.filename)
                mode = stat.S_IFMT(entry.external_attr >> 16)
                require(not entry.flag_bits & 1 and not entry.is_dir() and
                        mode in (0, stat.S_IFREG) and entry.filename == entry.orig_filename and
                        not any(c in name for c in "/\\:\0") and name not in seen and
                        name in expected and entry.compress_type in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED),
                        "invalid_archive")
                seen.add(name)
                total += entry.file_size
                require(0 < entry.file_size <= 2**31 and total <= limit, "input_too_large")
            for entry in entries:
                i = expected[unicodedata.normalize("NFC", entry.filename)]
                with bundle.open(entry) as handle:
                    # ZipExtFile checks CRC at EOF. Also check the actual length.
                    dest = copy_to_cache(handle, root, entry.file_size, ".wav")
                require(dest.stat().st_size == entry.file_size, "invalid_archive")
                result[i] = inspect_wav(dest)
    except (OSError, zipfile.BadZipFile, zlib.error, EOFError, UnicodeError, ValueError):
        raise Unavailable("invalid_archive") from None
    require(signature == stable_file(archive), "artifact_changed")
    for record in result:
        same_format(result[0], record)
    return result
