"""Resolve factory EXS sample directories in disposable copies, leaving all zones and samples intact."""
from collections import defaultdict
from pathlib import Path
import os
import struct
import unicodedata


def key(name):
    return unicodedata.normalize('NFC', name).casefold()


def index_samples(library):
    index = defaultdict(set)
    for root in [library/'Samples', Path('/Library/Application Support/Logic/EXS Factory Samples')]:
        for path in root.rglob('*'):
            if path.suffix.lower() in ('.wav', '.aif', '.aiff', '.caf', '.exs24', '.sd2') and path.is_file():
                index[key(path.name)].add(path.resolve())
    return index


def resolve(data, index):
    result = bytearray(data)
    i = count = 0
    while i < len(data):
        if i+84 > len(data) or data[i+16:i+20] != b'TBOS':
            return None
        kind, size = struct.unpack_from('<II', data, i)
        if i+84+size > len(data):
            return None
        if (kind >> 24) & 15 == 3:
            if size < 592:
                return None
            directory, name = [data[i+j:i+j+256].split(b'\0')[0].decode(errors='replace') for j in (164, 420)]
            options = index.get(key(name), set())
            if not options:
                return None
            def common(path):
                parts = zip(reversed(path.parent.parts), reversed(Path(directory).parts))
                n = 0
                for a, b in parts:
                    if key(a) != key(b):
                        break
                    n += 1
                return n
            best = max(map(common, options))
            selected = [p for p in options if common(p) == best]
            if len(selected) != 1:
                return None
            folder = os.fsencode(selected[0].parent)
            if len(folder) >= 256:
                return None
            result[i+164:i+420] = folder.ljust(256, b'\0')
            count += 1
        i += 84+size
    return bytes(result) if count and result != data else None
