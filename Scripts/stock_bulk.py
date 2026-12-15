"""Render dry programs from a supplied asset manifest. No directory discovery or UI."""

import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
from collections import Counter, defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
from rank_stock import family, launch, panel, publish, sha, write
from stock_expand import classify, prepare, short_program
from stock_library import key
from stock_trials import level, read


def sources(manifest):
    roots = {
        name: Path(p).resolve()
        for name, p in manifest['roots'].items()
        if name in ('app', 'lib', 'sys', 'gb')
    }
    for a in manifest['assets']:
        if a.get('root') not in roots:
            continue
        path = Path(a['path'])
        if not path.is_absolute() or roots[a['root']] not in path.resolve().parents:
            continue
        yield a, path


class SampleIndex(defaultdict):
    def __init__(self, manifest):
        super().__init__(set)
        self.allowed = [
            Path(v).resolve() for k, v in manifest['roots'].items() if k in ('app', 'lib', 'sys', 'gb')
        ]
        self.mapping = [(Path(k), Path(v)) for k, v in manifest.get('virtual_path_map', {}).items()]

    def references(self, path):
        # Long instrument listings can be truncated. Check only exact referenced files.
        matches = [path] + [dst / path.relative_to(src) for src, dst in self.mapping if src in path.parents]
        for candidate in matches:
            if any(root in candidate.parents for root in self.allowed):
                resolved = candidate.resolve()
                if any(root in resolved.parents for root in self.allowed) and resolved.is_file():
                    yield resolved


def sample_index(manifest):
    index = SampleIndex(manifest)
    allowed = [Path(v).resolve() for k, v in manifest['roots'].items() if k in ('app', 'lib', 'sys', 'gb')]
    for a, path in sources(manifest):
        if path.suffix.lower() in ('.aif', '.aiff', '.caf', '.wav', '.sd2', '.exs24'):
            index[key(path.name)].add(path.resolve())
        if a['cls'] == 'exs':
            for s in a.get('samples', []):
                if s.get('resolved'):
                    p = Path(s['resolved']).resolve()
                    if any(r in p.parents for r in allowed):
                        index[key(p.name)].add(p)
    return index


def native_presets(manifest):
    """Separate plugin settings from patch routes. A patch may already use a preset."""
    from stock_expand import ENGINES

    kinds = {'alchemy_preset', 'studio_instrument_preset', 'quick_sampler_preset', 'drum_kit_designer_preset'}
    engines = set(ENGINES) | {
        'Vintage B3 Organ',
        'Vintage Clav',
        'Vintage Mellotron',
        'Drum Kit Designer',
        'Quick Sampler',
        'Studio Piano',
        'Studio Horns',
        'Studio Strings',
        'ES E',
        'ES P',
        'ES M',
        'ES Poly',
        'EXS24 mkII',
    }
    for a, path in sources(manifest):
        engine = a.get('plugin')
        if a['cls'] not in kinds and not (a['cls'] == 'pst' and engine in engines):
            continue
        relative = path.relative_to(manifest['roots'][a['root']]).as_posix()
        row = {
            'id': a['root'] + '/' + relative,
            'kind': a['cls'],
            'engine': engine or a['cls'],
            'family': family(relative),
            'assetFamily': a.get('family'),
        }
        if path.is_file():
            row['hash'] = sha(path.read_bytes())
        yield row


def candidates(manifest, out):
    programs = out / 'programs'
    programs.mkdir(exist_ok=True)
    bank = {}
    names = defaultdict(set)
    links = {}
    ledger = []
    strips = {}
    paths = sorted(
        ((a, p) for a, p in sources(manifest) if a['cls'] in ('exs', 'patch', 'cst')),
        key=lambda pair: (pair[0]['cls'] != 'exs', str(pair[1])),
    )
    for a, path in paths:
        kind = a['cls']
        relative = path.relative_to(manifest['roots'][a['root']]).as_posix()
        label = a['root'] + '/' + relative
        role = family(relative)
        piece = 'kit pieces/' in relative.lower()
        row = {'id': label, 'family': role, 'kind': kind, 'assetFamily': a.get('family'), 'piece': piece}
        ledger.append(row)
        f = path / '#Root.cst' if kind == 'patch' else path
        if not f.is_file() or f.is_symlink():
            row.update(reason='missing strip or file')
            continue
        data = f.read_bytes()
        digest = sha(data)
        row.update(hash=digest)
        if kind == 'exs':
            row.update(engine='Sampler', program=digest, reason='standalone')
            names[key(path.name)].add(digest)
            links[str(path)] = digest
            bank.setdefault(
                digest,
                {'id': label, 'path': str(path), 'hash': digest, 'family': role, 'piece': piece, 'pcm': True},
            )
            continue
        engine, program, name = classify(data)
        if engine == 'unknown':
            engine = a.get('instrument') or 'unknown'
        row.update(
            engine=engine, mirror=strips.setdefault(digest, label), reason='native engine', reference=name
        )
        if program is not None:
            h = sha(program)
            row.update(program=h, reason='embedded dry core')
            if h not in bank:
                candidate = programs / (h + '.exs')
                publish(candidate, program)
                bank[h] = {
                    'id': label,
                    'path': str(candidate),
                    'hash': h,
                    'family': role,
                    'piece': piece,
                    'pcm': True,
                }
        else:
            refs = {links[p] for p in a.get('exs_refs', []) if p in links}
            matches = names.get(key(name), set()) if name else set()
            if name and refs:
                refs = matches & refs
            elif name:
                refs = matches
            if len(refs) == 1:
                row.update(program=next(iter(refs)), reason='referenced dry core')
            elif refs or name or a.get('exs_refs'):
                row.update(reason='ambiguous or missing program')
            elif a.get('deps_missing'):
                row.update(reason='missing dependencies')
    return sorted(bank.values(), key=lambda x: (x['piece'], x['family'] != 'bass', x['id'])), ledger


def counts(items, ledger):
    """Count source routes once per strip digest within each family, then unique dry programs."""
    families = {}
    for role in sorted({r['family'] for r in ledger}):
        rows = [r for r in ledger if r['family'] == role]
        unique = {r.get('hash', r['id']): r for r in rows}.values()
        families[role] = {
            'files': len(rows),
            'unique': len(unique),
            'routes': Counter(r['reason'] for r in unique),
            'otherEngines': Counter(r.get('engine', 'unknown') for r in unique if 'program' not in r),
            'dryPrograms': sum(i['family'] == role and not i['piece'] for i in items),
            'individualPieces': sum(i['family'] == role and i['piece'] for i in items),
        }
    return families


def capture(args, items, index, trials):
    offsets = np.cumsum([0] + [t['frames'] for t in trials])
    groups = defaultdict(list)
    for j, t in enumerate(trials):
        groups[t['role']].append(slice(offsets[j], offsets[j + 1]))
    for take in ('first', 'second'):
        (args.out / take).mkdir(exist_ok=True)

    def one(i):
        item = items[i]
        start = time.monotonic()
        records = [args.out / take / f'{i}.json' for take in ('first', 'second')]
        if all(p.exists() for p in records):
            return
        if shutil.disk_usage(args.out).free < 8 * 1024**3:
            raise RuntimeError('insufficient free space to continue')
        data = Path(item['path']).read_bytes()
        if sha(data) != item['hash']:
            raise ValueError('changed program')
        with tempfile.TemporaryDirectory(dir=args.out) as tmp:
            folder = Path(tmp)
            try:
                modified, count = prepare(data, index, folder)
            except (ValueError, subprocess.SubprocessError) as error:
                for file in records:
                    if not file.exists():
                        write(
                            file,
                            {
                                'status': 'decode failed',
                                'detail': type(error).__name__,
                                'seconds': 0,
                                'sha': None,
                            },
                        )
                return
            path = Path(item['path'])
            if modified != data:
                path = folder / 'Instrument.exs'
                path.write_bytes(modified)
            aliased = records[0].exists() and read(records[0]).get('shortNames', False)
            if aliased:
                path = short_program(modified, index, folder)
                if path is None:
                    raise ValueError('short sample references changed')
            setup = time.monotonic() - start
            for j, file in enumerate(records):
                if file.exists():
                    continue
                raw, status, seconds = launch(args.renderer, path, args.out / 'panel.json', int(offsets[-1]))
                if j == 0 and status == 'load_or_render_1' and not count:
                    retry = short_program(modified, index, folder)
                    if retry:
                        aliased = True
                        path = retry
                        raw, status, elapsed = launch(
                            args.renderer, path, args.out / 'panel.json', int(offsets[-1])
                        )
                        seconds += elapsed
                record = {
                    'shortNames': aliased,
                    'status': status,
                    'sha': sha(raw) if raw else None,
                    'seconds': seconds,
                    'decoded': count,
                    'setupSeconds': setup if j == 0 else 0,
                }
                if raw:
                    samples = np.frombuffer(raw, '<f4')
                    record['levels'] = {
                        k: level(np.concatenate([samples[s] for s in slices])) for k, slices in groups.items()
                    }
                    if item['piece']:
                        write(file, record)
                        continue
                    target = file.with_suffix('.pcm')
                    if j and read(records[0])['sha'] == record['sha'] and not target.exists():
                        os.link(records[0].with_suffix('.pcm'), target)
                    else:
                        publish(target, raw)
                write(file, record)

    start = time.monotonic()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        for i in range(0, len(items), args.workers):
            list(pool.map(one, range(i, min(i + args.workers, len(items)))))
            i = min(i + args.workers, len(items)) - 1
            if (i + 1) % 25 == 0 or i + 1 == len(items):
                print(i + 1, len(items), round(time.monotonic() - start, 2), flush=True)


def diagnostic(out, role, stem):
    """D0 on all audible family programs. Never used to select a calibration metric."""
    from stock_trials import audio, cuts, fit, note_spans, scores

    trials = read(out / 'panel.json')
    offsets = np.cumsum([0] + [t['frames'] for t in trials])
    selected = [j for j, t in enumerate(trials) if t['role'] == role]
    bars = [trials[j] for j in selected]
    notes = list(map(note_spans, bars))
    ref = cuts(audio(stem), bars)
    result = []
    skipped = {}
    for i, item in enumerate(read(out / 'catalog.json')['patches']):
        if item['piece'] or item['family'] != role:
            continue
        records = [read(out / take / f'{i}.json') for take in ('first', 'second')]
        if any(r['status'] != 'ok' for r in records):
            skipped[i] = [r['status'] for r in records]
            continue
        raw = (out / 'first' / f'{i}.pcm').read_bytes()
        if sha(raw) != records[0]['sha'] or len(raw) != 4 * offsets[-1]:
            raise ValueError('changed render')
        x = np.frombuffer(raw, '<f4')
        clips = [x[offsets[j] : offsets[j + 1]].astype(float) for j in selected]
        if level(np.concatenate(clips)) <= 1.0e-4:
            skipped[i] = ['silent']
            continue
        aligned, lag, gain = fit(ref, clips)
        values = scores(ref, aligned, notes)
        result.append(
            {
                'index': i,
                'id': item['id'],
                'd0': float(np.mean(values)),
                'bars': values,
                'identical': records[0]['sha'] == records[1]['sha'],
                'lag': lag,
                'gain': gain,
            }
        )
    result.sort(key=lambda r: (round(r['d0'], 7), r['index']))
    write(
        out / f'{role}-diagnostic.json', {'rows': result, 'skipped': skipped, 'stem': sha(stem.read_bytes())}
    )
    return result


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('inventory', type=Path)
    parser.add_argument('score', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('--renderer', required=True, type=Path)
    parser.add_argument('--workers', default=3, type=int)
    parser.add_argument('--bass-reference', type=Path, help='optional bass stem for training D0 only')
    parser.add_argument('--plan-only', action='store_true')
    args = parser.parse_args()
    if args.workers < 1:
        parser.error('positive worker count required')
    args.out.mkdir(exist_ok=True, parents=True)
    source = args.inventory.read_bytes()
    manifest = json.loads(source)
    score = args.score.read_bytes()
    items, ledger = candidates(manifest, args.out)
    write(args.out / 'native-presets.json', list(native_presets(manifest)))
    trials = panel(json.loads(score)['score'])
    write(args.out / 'panel.json', trials)
    write(args.out / 'routes.json', ledger)
    write(args.out / 'counts.json', counts(items, ledger))
    write(
        args.out / 'catalog.json',
        {
            'patches': items,
            'midi': sha(score),
            'inventory': sha(source),
            'renderer': sha(args.renderer.read_bytes()),
        },
    )
    print(len(items), 'unique programs', Counter(i['family'] for i in items), flush=True)
    print(Counter(r['reason'] for r in ledger), flush=True)
    if not args.plan_only:
        index = sample_index(manifest)
        if args.bass_reference:
            # The complete bass programs are the leading group in the catalog.
            size = sum(item['family'] == 'bass' and not item['piece'] for item in items)
            capture(args, items[:size], index, trials)
            diagnostic(args.out, 'bass', args.bass_reference)
        capture(args, items, index, trials)


if __name__ == '__main__':
    main()
