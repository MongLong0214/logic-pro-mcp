"""Join factory programs to immutable library source tags. Never use genre or effect names."""

import argparse
import os
import sqlite3
import subprocess
import unicodedata
from collections import defaultdict
from pathlib import Path

import numpy as np
from rank_stock import sha, write
from scipy.signal import resample_poly
from scipy.stats import spearmanr
from stock_distance import RATE
from stock_trials import Panel, audio, cuts, fit, level, note_spans, read, scores

SOURCES = {
    'bass': {'Bass', 'Double Bass'},
    'guitar': {'Guitar', 'Banjo', 'Mandolin', 'Ukulele'},
    'keyboard': {'Keyboard', 'Piano', 'Mellotron', 'Organ', 'Clavinet', 'Harpsichord', 'Celesta'},
    'woodwinds': {
        'Woodwinds',
        'Flute',
        'Bassoon',
        'Clarinet',
        'Oboe',
        'Piccolo',
        'Saxophone',
        'English Horn',
        'Recorder',
    },
    'brass': {'Brass', 'Trumpet', 'Trombone', 'Tuba', 'French Horn', 'Flugelhorn'},
    'strings': {'Strings', 'Cello', 'Violin', 'Viola', 'Other Strings'},
    'synth': {'Synth'},
    'drums': {'Drums', 'Kick', 'Snare', 'Hi-Hat', 'Tom', 'Cymbal', 'Crash', 'Ride'},
    'percussion': {
        'Percussion',
        'Mallets',
        'Tambourine',
        'Shaker',
        'Conga',
        'Bongo',
        'Cowbell',
        'Taiko',
        'Maracas',
    },
}


def source_tags(database):
    rows = defaultdict(set)
    query = """SELECT i.ZFILEPATH,t.ZLABEL FROM ZITEM i
        JOIN Z_3TAGGINGS j ON j.Z_3ITEMS=i.Z_PK
        JOIN ZTAGGING g ON g.Z_PK=j.Z_6TAGGINGS
        JOIN ZTAG t ON t.Z_PK=g.ZTAG JOIN ZCATEGORY c ON c.Z_PK=t.ZCATEGORY
        WHERE c.ZIDENTIFIER='Source' AND i.ZFILEPATH LIKE 'ADDI_CNT/%'"""
    connection = sqlite3.connect(database.resolve().as_uri() + '?mode=ro&immutable=1', uri=True)
    try:
        for path, label in connection.execute(query):
            if label and path.lower().endswith(('.patch', '.exs', '.cst')):
                rows[unicodedata.normalize('NFC', path.removeprefix('ADDI_CNT/'))].add(label)
    finally:
        connection.close()
    return rows


def assign(manifest, ledger, items):
    db = Path(manifest['content_index']['path'])
    tags = source_tags(db)
    direct = {}
    for a in manifest['assets']:
        if a['cls'] == 'patch' and a['root'] in ('lib', 'app', 'gb', 'sys'):
            rel = Path(a['path']).relative_to(manifest['roots'][a['root']])
            direct[a['root'] + '/' + rel.as_posix()] = set(filter(None, a.get('tags', {}).get('Source', [])))
    evidence = defaultdict(set)
    families = defaultdict(set)
    audit = []
    for row in ledger:
        root, rel = row['id'].split('/', 1)
        if rel.startswith(
            ('Patches/Audio/', 'UniversalPatches/Audio/', 'Channel Strip Settings/Processing/')
        ):
            continue
        key = unicodedata.normalize('NFC', rel)
        indexed = tags.get(key, set()) if root == 'lib' else set()
        embedded = direct.get(row['id'], set())
        labels = indexed | embedded
        roles = {r for r, v in SOURCES.items() if v & labels}
        audit.append(
            {'id': row['id'], 'index': sorted(indexed), 'embedded': sorted(embedded), 'roles': sorted(roles)}
        )
        if row.get('program') and not row['piece']:
            evidence[row['program']].update(roles)
    fallback = []
    for i, item in enumerate(items):
        if item['piece']:
            continue
        roles = evidence[item['hash']]
        if not roles:
            fallback.append(i)
            roles = {item['family']}
        for role in roles:
            families[role].add(i)
    return {
        'database': sha(db.read_bytes()),
        'families': {k: sorted(v) for k, v in families.items()},
        'fallback': fallback,
        'routes': audit,
    }


def encoder_inputs(encoder, inventory):
    """Bind the embedding command to the installed weights, even after an in-place update."""
    models = {x['name']: Path(x['path']) for x in read(inventory)['ml_models']}
    command = [encoder]
    contents = {}
    for name in ('melspec.mlmodelc', 'CLAPAudioModel.mlmodelc'):
        model = models[name]
        command.append(model)
        files = {p.relative_to(model).as_posix(): sha(p.read_bytes())
                 for p in model.rglob('*') if p.is_file()}
        if not files:
            raise ValueError('missing encoder model files')
        contents[name] = files
    return command, contents


def capture_hashes(out, panel):
    return [[i, *[read(out / take / f'{i}.json')['sha'] for take in ('first', 'second')]]
            for i in panel.valid]


def windows(clips):
    """Use every training bar exactly once. Pad the final partial window with zeros."""
    full = resample_poly(np.concatenate(clips), 16000, RATE)
    if not np.isfinite(full).all():
        raise ValueError('nonfinite training audio')
    return np.pad(full, (0, (-len(full)) % 160000)).astype('<f4').reshape(-1, 160000)


def vectors(command, clips):
    inputs = [windows(row) for row in clips]
    shape = len(inputs), len(inputs[0]), 512
    data = np.stack(inputs).tobytes()
    raw = subprocess.run(command, input=data, stdout=subprocess.PIPE, check=True, timeout=600).stdout
    result = np.frombuffer(raw, '<f4').reshape(shape).astype(float)
    norms = np.linalg.norm(result, axis=2, keepdims=True)
    if not np.isfinite(norms).all() or np.any(norms <= 0):
        raise ValueError('invalid embedding')
    return result / norms


def similarity(a, b):
    return np.einsum('itd,jtd->ij', a, b) / a.shape[1]


def identify(first, second):
    # Identity is tested against another independent take. An equal nearest score is a miss.
    sims = similarity(second, first).round(7)
    return np.sum(sims >= np.diag(sims)[:, None], axis=1).tolist()


def compare(panel, role, ids, command, stem):
    trials = panel.bars(role)
    notes = list(map(note_spans, trials))
    used = []
    excluded = {}
    for i in ids:
        if i in panel.excluded:
            excluded[i] = panel.excluded[i]
            continue
        pair = [panel.samples(role, i, take) for take in ('first', 'second')]
        if any(level(np.concatenate(y)) <= 1.0e-4 for y in pair):
            excluded[i] = ['silent take']
            continue
        used.append(i)
    if not used:
        return {'excluded': excluded, 'rows': [], 'stem': sha(stem.read_bytes())}
    # Keep at most a small batch of complete waveforms resident, even for large drum banks.
    blocks = []
    for take in ('first', 'second'):
        for start in range(0, len(used), 24):
            blocks.append(vectors(command, [panel.samples(role, i, take) for i in used[start : start + 24]]))
    embeddings = np.concatenate(blocks)
    bank, queries = np.split(embeddings, 2)
    ranks = identify(bank, queries)
    ref = cuts(audio(stem), trials)
    target = vectors(command, [ref])
    distances = 1 - similarity(target, embeddings)[0].reshape(2, len(used))
    rows = []
    for j, i in enumerate(used):
        d0 = []
        for take in ('first', 'second'):
            aligned, _, _ = fit(ref, panel.samples(role, i, take))
            d0.append(float(np.mean(scores(ref, aligned, notes))))
        rows.append(
            {
                'index': i,
                'name': Path(panel.items[i]['id']).stem,
                'd0': d0,
                'cosineDistance': distances[:, j].tolist(),
                'identityRank': ranks[j],
            }
        )
    result = {'excluded': excluded, 'rows': rows, 'top1': ranks.count(1), 'stem': sha(stem.read_bytes())}
    for metric in ('d0', 'cosineDistance'):
        result[metric] = [
            [r['index'] for r in sorted(rows, key=lambda r: (round(r[metric][k], 7), r['index']))]
            for k in (0, 1)
        ]
    if len(rows) > 1:
        rho = float(spearmanr([r['d0'][0] for r in rows], distances[0]).statistic)
        result['rho'] = rho if np.isfinite(rho) else None
    return result


def main():
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('inventory', type=Path)
    p.add_argument('out', type=Path)
    p.add_argument('--encoder', type=Path)
    p.add_argument('--stems', type=Path)
    args = p.parse_args()
    if bool(args.encoder) != bool(args.stems):
        p.error('provide both encoder and stems')
    result = assign(
        read(args.inventory), read(args.out / 'routes.json'), read(args.out / 'catalog.json')['patches']
    )
    write(args.out / 'families.json', result)
    print(
        'index',
        sum(bool(a['index']) for a in result['routes']),
        'embedded',
        sum(bool(a['embedded']) for a in result['routes']),
    )
    for k, v in sorted(result['families'].items()):
        print(k, len(v), 'fallback', len(set(v) & set(result['fallback'])))

    if args.encoder:
        command, contents = encoder_inputs(args.encoder, args.inventory)
        panel = Panel(args.out)
        if not (args.out / 'encoder.json').exists() and any(args.out.glob('*-tagged.json')):
            raise ValueError('missing encoder inputs for existing rankings')
        write(
            args.out / 'encoder.json',
            {
                'encoder': sha(args.encoder.read_bytes()),
                'models': contents,
                'families': sha((args.out / 'families.json').read_bytes()),
                'catalog': sha((args.out / 'catalog.json').read_bytes()),
                'takes': capture_hashes(args.out, panel),
                'excluded': panel.excluded,
                'inventory': sha(args.inventory.read_bytes()),
                'panel': sha((args.out / 'panel.json').read_bytes()),
            },
        )
        for role in sorted(panel.roles, key=lambda r: (r != 'bass', len(result['families'].get(r, [])))):
            target = args.out / (role + '-tagged.json')
            if target.exists():
                if read(target).get('stem') != sha((args.stems / (role.capitalize() + '.wav')).read_bytes()):
                    raise ValueError('reference changed')
                continue
            report = compare(
                panel, role, result['families'].get(role, []), command, args.stems / (role.capitalize() + '.wav')
            )
            write(target, report)
            print(role, len(report['rows']), report.get('top1'), report.get('rho'), flush=True)


if __name__ == '__main__':
    main()
