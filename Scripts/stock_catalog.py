"""Inventory top-level factory patches separately from pads nested in kit packages."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path

from rank_stock import family, write


def packages(root):
    if not root.is_dir():
        return
    for p in sorted(root.iterdir()):
        if p.is_symlink():
            continue
        if p.suffix.lower() == '.patch':
            yield p
        elif p.is_dir():
            yield from packages(p)


def digest(p):
    h = hashlib.sha256()
    for f in sorted(p.rglob('*')) if p.is_dir() else [p]:
        if f.is_file() and not f.is_symlink():
            if f.name == 'prelisten.caf':
                continue
            h.update(f.relative_to(p).as_posix().encode()+b'\0')
            h.update(hashlib.sha256(f.read_bytes()).digest())
    return h.hexdigest()


def collect(library, app):
    seen = {}
    rows = []
    for source, root in [('library', library/'Patches/Instrument'),
                         ('universal', app/'Contents/Resources/UniversalPatches/Instrument'),
                         ('bundled', app/'Contents/Resources/Library.bundle/Patches/Instrument'),
                         ('legacy', Path('/Library/Application Support/Logic/Patches/Instrument'))]:
        for p in packages(root):
            rel = p.relative_to(root).as_posix()
            h = digest(p)
            name = source+'/'+rel
            rows.append(dict(id=name, family=family(rel), hash=h, duplicate=seen.get(h),
                             exclusion='host channel strip required'))
            seen.setdefault(h, name)
    return rows


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path)
    parser.add_argument('--library', type=Path, default=Path.home()/'Music/Logic Pro Library.bundle')
    args = parser.parse_args()
    rows = collect(args.library, Path('/Applications/Logic Pro.app'))
    write(args.out, rows)
    print(len(rows), Counter(v['family'] for v in rows if not v['duplicate']))
