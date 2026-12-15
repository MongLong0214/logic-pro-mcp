"""Decode the dry instrument in a supplied factory channel strip."""

import re
import struct

ENGINES = (
    'Q-Sampler',
    'Sampler',
    'S-Alchemy',
    'Alchemy',
    'ES2',
    'ES1',
    'Retro Synth',
    'Sculpture',
    'Drum Synth',
    'Studio Bass',
    'Piano',
    'Vintage B3',
    'Drum Kit',
    'Mellotron',
    'Clav',
    'Horns',
    'E-Piano',
    'Strings',
    'EFM1',
    'ES P',
    'ES M',
    'Ultrabeat',
    'EXS24',
    'EVOC 20',
    'Vintage Electric Piano',
)
LABEL = re.compile(rb'(?<![A-Za-z0-9 -])(' + b'|'.join(re.escape(n.encode()) for n in ENGINES) + rb')\x00')


def embedded(data):
    """Only contiguous complete instrument blocks with zones and sample records."""
    for m in re.finditer(b'TBOS', data):
        start = pos = m.start() - 16
        if start < 0 or data[start : start + 3] != b'\x01\x01\x00' or data[start + 3] & 15:
            continue
        types = set()
        while pos + 84 <= len(data) and data[pos + 16 : pos + 20] == b'TBOS':
            kind, size = struct.unpack_from('<II', data, pos)
            tag = (kind >> 24) & 15
            if kind & 0xFFFFFF != 257 or pos + 84 + size > len(data) or (pos > start and tag == 0):
                break
            types.add(tag)
            pos += 84 + size
        if {0, 1, 3} <= types:
            return data[start:pos]
    return None


def classify(data):
    match = LABEL.search(data[:1800])
    engine = match.group(1).decode() if match else 'unknown'
    program = embedded(data)
    ref = re.search(rb'MELCPMAS(?:1MAS|LMNA)([^\x00/]{1,255}\.exs)\x00', data, re.IGNORECASE)
    name = ref.group(1).decode('utf-8', errors='replace') if ref else None
    return engine, program, name


def sample_records(data):
    """Yield sample blocks only when the whole instrument has a known layout."""
    offsets = []
    pos = 0
    while pos < len(data):
        if pos + 84 > len(data) or data[pos + 16 : pos + 20] != b'TBOS':
            return []
        kind, size = struct.unpack_from('<II', data, pos)
        if kind & 0xFFFFFF != 257 or pos + 84 + size > len(data):
            return []
        if (kind >> 24) & 15 == 3:
            if size < 592:
                return []
            offsets.append(pos)
        pos += 84 + size
    return offsets


def field(text, width):
    raw = text.encode('utf-8')
    if len(raw) >= width or b'\0' in raw:
        raise ValueError('invalid sampler field')
    return raw.ljust(width, b'\0')


def pcm_reference(data, pos, wav):
    """Change the sample container fields only. Keep zone offsets and tuning."""
    import soundfile as sf

    try:
        info = sf.info(wav)
    except RuntimeError as error:
        raise ValueError('invalid WAV') from error
    bits = {'PCM_16': 16, 'PCM_24': 24}.get(info.subtype)
    actual = info.frames, info.samplerate, bits, info.channels
    if bits is None or actual != struct.unpack_from('<4I', data, pos + 88):
        raise ValueError('sample format changed')
    with wav.open('rb') as f:
        if f.read(4) != b'RIFF' or len(f.read(4)) != 4 or f.read(4) != b'WAVE':
            raise ValueError('expected WAV')
        while True:
            header = f.read(8)
            if len(header) != 8:
                raise ValueError('missing PCM')
            tag, n = struct.unpack('<4sI', header)
            if tag == b'data':
                offset = f.tell()
                if n != actual[0] * actual[2] * actual[3] // 8 or offset + n > wav.stat().st_size:
                    raise ValueError('invalid sample length')
                break
            f.seek(n + (n & 1), 1)
    data[pos + 20 : pos + 84] = field(wav.name, 64)
    data[pos + 164 : pos + 420] = field(str(wav.parent), 256)
    data[pos + 420 : pos + 676] = field(wav.name, 256)
    struct.pack_into('<I', data, pos + 84, offset)
    struct.pack_into('<4sIII', data, pos + 112, b'EVAW', wav.stat().st_size, 0, 0)


def prepare(data, index, folder):
    """Decode only explicitly indexed factory references, never a path from a strip."""
    import subprocess
    from pathlib import Path

    from stock_library import key, resolve

    if hasattr(index, 'references'):
        from collections import ChainMap

        extra = {}
        for pos in sample_records(data):
            directory, name = [
                data[pos + k : pos + k + 256].split(b'\0')[0].decode(errors='replace') for k in (164, 420)
            ]
            if name and Path(name).name == name:
                resolved = set(index.references(Path(directory) / name))
                if resolved:
                    extra.setdefault(key(name), set(index.get(key(name), ()))).update(resolved)
        index = ChainMap(extra, index)
    result = bytearray(resolve(data, index) or data)
    decoded = {}
    for pos in sample_records(result):
        if result[pos + 112 : pos + 116] != b'ffac' or result[pos + 124 : pos + 128] != b'PMOC':
            continue
        bits = struct.unpack_from('<I', result, pos + 96)[0]
        if bits not in (16, 24):
            continue
        directory, name = [
            result[pos + k : pos + k + 256].split(b'\0')[0].decode(errors='replace') for k in (164, 420)
        ]
        path = Path(directory) / name
        if path not in index.get(key(name), set()):
            continue
        if path not in decoded:
            wav = folder / f'sample-{len(decoded)}.wav'
            subprocess.run(
                ['afconvert', '-f', 'WAVE', '-d', f'LEI{bits}', path, wav],
                capture_output=True,
                check=True,
                timeout=90,
            )
            decoded[path] = wav
        pcm_reference(result, pos, decoded[path])
    return bytes(result), len(decoded)


def short_program(data, index, folder):
    """Retry legacy sampler lookups with two matching short names per sample."""
    from pathlib import Path

    positions = sample_records(data)
    if not positions or not hasattr(index, 'references'):
        return None
    folder = folder.resolve()
    if len(str(folder).encode()) >= 256:
        return None
    sources = {}
    for pos in positions:
        directory, name = [
            data[pos + k : pos + k + 256].split(b'\0')[0].decode(errors='replace') for k in (164, 420)
        ]
        path = Path(directory) / name
        if not name or Path(name).name != name or '..' in path.parts:
            return None
        matches = set(index.references(path))
        if len(matches) != 1 or path not in matches:
            return None
        if path.suffix.lower() not in ('.aif', '.aiff', '.caf', '.wav', '.sd2', '.exs24'):
            return None
        sources[pos] = path

    result = bytearray(data)
    aliases = {}
    for pos, source in sources.items():
        if source not in aliases:
            alias = folder / f's{len(aliases)}{source.suffix}'
            alias.symlink_to(source)
            aliases[source] = alias.name
        name = aliases[source]
        result[pos + 20 : pos + 84] = field(name, 64)
        result[pos + 164 : pos + 420] = field(str(folder), 256)
        result[pos + 420 : pos + 676] = field(name, 256)
    program = folder / 'Short.exs'
    with program.open('xb') as stream:
        stream.write(result)
    return program
