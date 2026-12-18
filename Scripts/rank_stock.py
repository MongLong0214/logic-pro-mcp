"""Inventory installed factory instruments and render a fixed MIDI panel without opening a DAW."""
import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import time
import tempfile
from stock_library import index_samples, resolve

import numpy as np
from stock_meter import RATE


def sha(data):
    return hashlib.sha256(data).hexdigest()


def publish(p, data):
    """Expose only complete files, without replacing an earlier observation."""
    if not p.exists():
        with tempfile.NamedTemporaryFile(dir=p.parent) as tmp:
            tmp.write(data)
            tmp.flush()
            try:
                os.link(tmp.name, p)
                return
            except FileExistsError:
                pass
    if p.read_bytes() != data:
        raise ValueError(f"changed input or result: {p.name}")


def write(p, obj):
    publish(p, json.dumps(obj, sort_keys=True, ensure_ascii=False, allow_nan=False).encode())


def family(path):
    text = str(path).lower()
    for name, pattern in [
        ('woodwinds', r'flute|clarinet|sax|oboe|bassoon|piccolo|(?<!brass & )woodwinds?/[^/]*$'),
        ('brass', r'trumpet|trombone|horn|tuba|brass'),
        ('percussion', r'/percussion/|tambourine|cowbell|shaker|conga|bongo|taiko|mallet'),
        ('drums', r'drum|kitpiece|ultrabeat'),
        ('guitar', r'guitar|strat|banjo'),
        ('bass', r'\bbass\b|sub bass'),
        ('strings', r'violin|cello|viola|strings'),
        ('synth', r'synth|alchemy|pad|soundscape'),
        ('keyboard', r'keyboard|keys|piano|organ|clavinet|mellotron'),
    ]:
        if re.search(pattern, text):
            return name
    return 'other'


def inventory(library, app):
    roots = [library/'Plug-In Settings/Sampler',
             Path('/Library/Application Support/Logic/Sampler Instruments'),
             app/'Contents/Resources/Library.bundle/Plug-In Settings/Sampler']
    catalog = []
    for i, root in enumerate(roots):
        for p in sorted(root.rglob('*.exs')):
            rel = p.relative_to(root).as_posix()
            catalog.append(dict(id=f'{i}/{rel}', family=family(rel), hash=sha(p.read_bytes()), path=str(p)))
    return catalog


def panel(score):
    clock = score['clock']
    bar = clock['meter']*960
    trials = []
    for line in score['lines']:
        if line['muted']:
            continue
        occupied = sorted({r[0]//bar for r in line['rows']})
        for i in sorted({occupied[int(q*len(occupied))] for q in (.125, .375, .625, .875)}):
            unit = clock['tempi'][i]*1.e-6/960
            frames = round(bar*unit*RATE)
            events = []
            for a, b, key, velocity in line['rows']:
                start, stop = max(a-i*bar, 0), min(b-i*bar, bar)
                if start < stop:
                    events.extend([[round(start*unit*RATE), key, velocity], [round(stop*unit*RATE), key, 0]])
            trials.append(dict(role=line['role'], bar=i+1, start=clock['starts'][i], frames=frames,
                               events=sorted(events, key=lambda v: (v[0], v[2], v[1]))))
    return trials


def launch(program, patch, plan, size):
    started = time.monotonic()
    try:
        # A sampler may rewrite references on load. Keep each take and retry independent.
        with tempfile.TemporaryDirectory(dir=Path(plan).parent) as scratch:
            source = Path(patch)
            staged = Path(scratch) / source.name
            staged.write_bytes(source.read_bytes())
            proc = subprocess.run([program, staged, plan], capture_output=True, timeout=35)
    except subprocess.TimeoutExpired:
        return None, 'timeout', time.monotonic()-started
    status = 'ok'
    if proc.returncode or len(proc.stdout) != size*4:
        status = f'load_or_render_{proc.returncode}'
    elif not np.isfinite(np.frombuffer(proc.stdout, '<f4')).all():
        status = 'nonfinite'
    return proc.stdout if status == 'ok' else None, status, time.monotonic()-started


def capture(args):
    out = args.out
    out.mkdir(parents=True, exist_ok=True)
    score = json.loads(args.score.read_bytes())['score']
    trials = panel(score)
    write(out/'panel.json', trials)
    app = Path('/Applications/Logic Pro.app')
    meta = plistlib.loads((app/'Contents/Info.plist').read_bytes())
    catalog = inventory(args.library, app)
    write(out/'catalog.json', dict(version=meta['CFBundleShortVersionString'], build=meta['CFBundleVersion'],
          midi=sha(args.score.read_bytes()), renderer=sha(Path(__file__).with_name('StockRender.swift').read_bytes()),
          patches=catalog))
    print(len(trials), Counter(p['family'] for p in catalog), flush=True)
    size = sum(t['frames'] for t in trials)
    samples = index_samples(args.library)
    for take in ('first', 'second'):
        dest = out/take
        dest.mkdir(exist_ok=True)
        for i, item in enumerate(catalog):
            file = dest/f'{i}.json'
            if file.exists():
                continue
            if sha(Path(item['path']).read_bytes()) != item['hash']:
                raise ValueError("instrument changed")
            fixed = resolve(Path(item['path']).read_bytes(), samples)
            with tempfile.TemporaryDirectory(dir=out) as scratch:
                path = Path(item['path'])
                if fixed:
                    path = Path(scratch)/path.name
                    path.write_bytes(fixed)
                raw, status, seconds = launch(args.renderer, path, out/'panel.json', size)
                if fixed and raw is None:
                    raw, status, retry = launch(args.renderer, item['path'], out/'panel.json', size)
                    seconds += retry
                    fixed = None
            if raw is not None:
                file.with_suffix('.pcm').write_bytes(raw)
            write(file, dict(status=status, resolved=sha(fixed) if fixed else None, seconds=seconds, sha=sha(raw) if raw else None))
            if i % 25 == 0:
                print(take, i, status, round(seconds, 3), flush=True)


if __name__ == '__main__':
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('score', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--renderer', type=Path, required=True)
    parser.add_argument('--library', type=Path, default=Path.home()/'Music/Logic Pro Library.bundle')
    capture(parser.parse_args())
