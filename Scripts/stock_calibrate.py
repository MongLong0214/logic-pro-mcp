"""Blind identification on stock render pairs only. No stem input is accepted."""
import argparse
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
import json
import os
import multiprocessing as mp

os.environ.setdefault("NUMBA_NUM_THREADS", "1")

import numpy as np

from stock_distance import RATE, align, component, level_features, decision, inspect_bar
from stock_models import transforms, distances, mos, Embedding
from stock_trials import Panel, effects, note_spans, level, render, index_samples
from rank_stock import sha, write

LENGTH = int(1.5*RATE)


def excerpt(trials):
    candidates = []
    for i, t in enumerate(trials):
        notes = note_spans(t)
        for a, _ in notes:
            start = min(max(a-220, 0), t['frames']-LENGTH)
            if start < 0:
                continue
            selected = [(max(0, on-start), min(off-start, LENGTH)) for on, off in notes
                        if off > start and on < start+LENGTH]
            candidates.append((-len(selected), i, start, selected))
    _, i, start, notes = min(candidates)
    return i, start, notes


def alternate(trial, percussion):
    # The same held-out performance change for all tested patches, independent of their audio.
    rows = []
    for frame, pitch, velocity in trial['events']:
        frame = round(frame*.9)
        k = pitch if percussion else pitch+2 if pitch <= 125 else pitch-2
        v = max(1, min(127, round(velocity*.77))) if velocity else 0
        rows.append([frame, k, v])
    return dict(trial, events=rows)


def task(job):
    folder, trial, notes, ids, mode = job
    x = np.load(folder/f'{trial}.npy')
    ref = level_features(x, notes)
    trans = transforms(x)
    scores = {}
    for i in ids:
        y = np.load(folder/f'bank-{i}.npy')
        aligned, _, _ = align(x, y)
        if mode == 'mos':
            value = mos(x, aligned)
            scores[i] = {'visqol': round(5-value, 7) if value is not None else 5.}
        else:
            d = component(ref, level_features(aligned, notes))
            stft, mfcc = distances(trans, transforms(aligned))
            scores[i] = dict(d0=d, stft=stft, mfcc=mfcc)
    return trial, scores


def rank(scores, origin, metric):
    values = {i: round(v[metric], 7) for i, v in scores.items()}
    # Include equals for conservative treatment of joint winners.
    return sum(v <= values[origin] for v in values.values())


def tagged_bank(families, role, valid, clip):
    ids = families.get(role, [])
    if len(set(ids)) != len(ids):
        raise ValueError('duplicate family member')
    return [i for i in ids if i in valid and level(clip(i, 'first')) > 1.e-4]


def bundled_scores(folder, bank, trials, command):
    from stock_tags import similarity, vectors

    names = [f'bank-{i}' for i in bank] + trials
    batches = []
    for offset in range(0, len(names), 32):
        clips = [[np.load(folder/f'{name}.npy')] for name in names[offset:offset+32]]
        batches.append(vectors(command, clips))
    features = np.concatenate(batches)
    distances = 1 - similarity(features[len(bank):], features[:len(bank)])
    return {trial: {i: dict(clap=float(d)) for i, d in zip(bank, row)}
            for trial, row in zip(trials, distances)}


def tagged_inputs(args, panel, root):
    catalog = json.loads((args.out/'catalog.json').read_bytes())
    files = dict(library=args.library, inventory=args.tag_inventory, renderer=args.renderer,
                 encoder=args.encoder, fx=args.fx, families=args.out/'families.json',
                 panel=args.out/'panel.json', catalog=args.out/'catalog.json')
    hashes = {name: sha(path.read_bytes()) for name, path in files.items()}
    if hashes['library'] != catalog['inventory'] or hashes['renderer'] != catalog['renderer']:
        raise ValueError('capture inputs changed')
    from stock_tags import capture_hashes, encoder_inputs
    command, hashes['models'] = encoder_inputs(args.encoder, args.tag_inventory)
    hashes['takes'] = capture_hashes(args.out, panel)
    root.mkdir(exist_ok=True)
    if not (root/'inputs.json').exists() and (any(root.glob('*/tagged.json')) or any(root.glob('*/*.npy'))):
        raise ValueError('missing calibration inputs for existing trials')
    write(root/'inputs.json', hashes)
    return json.loads(files['families'].read_bytes())['families'], command


def run(args):
    panel = Panel(args.out)
    index = index_samples(args.library)
    modes = ['dry', 'wet', 'changed']
    model = Embedding(args.clap) if args.mode == 'clap' else None
    tagged = args.mode == 'tagged'
    root = args.out/('identity-tagged' if tagged else 'identity')
    if tagged:
        families, command = tagged_inputs(args, panel, root)
    def size(role):
        return len(families.get(role, [])) if tagged else len(panel.eligible(role))
    for role in sorted(panel.roles, key=size):
        folder = root/role
        folder.mkdir(parents=True, exist_ok=True)
        output = folder/(args.mode+'.json')
        if output.exists():
            continue
        trials = panel.bars(role)
        j, start, notes = excerpt(trials)
        def clip(i, take):
            return panel.samples(role, i, take)[j][start:start+LENGTH]
        if tagged:
            bank = tagged_bank(families, role, panel.valid, clip)
        else:
            bank = [i for i in panel.eligible(role) if level(clip(i,'first')) > 1.e-4]
        rng = np.random.default_rng(1749)
        selected = sorted(map(int, rng.choice(bank, min(20,len(bank)), replace=False)))
        print(role, 'candidates', len(bank), 'trials', len(selected), flush=True)
        if not bank:
            write(output, dict(role=role, error='no audible candidates'))
            continue
        modified = alternate(trials[(j+1)%len(trials)], role in ('drums','percussion'))
        _, altstart, _ = excerpt([modified])
        for i in bank:
            np.save(folder/f'bank-{i}.npy', clip(i,'first'))
        parameters = {}
        jobs = []
        for i in selected:
            params = [float(rng.uniform(a,b)) for a,b in [(-6,6),(8,30),(-28,-12)]]
            parameters[i] = params
            dry = clip(i, 'second')
            for mode in modes:
                trial = f'{mode}-{i}'
                target = folder/(trial+'.npy')
                if not target.exists():
                    if mode == 'dry':
                        x = dry
                    elif mode == 'wet':
                        x = effects(args.fx, [dry], params)[0]
                    else:
                        try:
                            x = render(args, panel.items[i], [modified], index)[0][altstart:altstart+LENGTH]
                        except ValueError:
                            x = dry*0
                    np.save(target, x.astype(float))
                jobs.append((folder, trial, notes, bank, args.mode))
        results = {}
        if model:
            vectors = {i:model(np.load(folder/f'bank-{i}.npy')) for i in bank}
            for _, trial, *_ in jobs:
                x = model(np.load(folder/(trial+'.npy')))
                results[trial] = {i:dict(clap=float(1-np.sum(v*x))) for i,v in vectors.items()}
        else:
            with ProcessPoolExecutor(args.workers, mp_context=mp.get_context('spawn')) as pool:
                for trial, scores in pool.map(task, jobs):
                    results[trial] = scores
        if tagged:
            scores = bundled_scores(folder, bank, list(results), command)
            for trial, candidates in scores.items():
                for i, distance in candidates.items():
                    results[trial][i].update(distance)
        rates = {}
        for metric in next(iter(next(iter(results.values())).values())):
            row = {}
            for mode in modes:
                ranks = [rank(results[f'{mode}-{i}'],i,metric) if level(np.load(folder/f'{mode}-{i}.npy'))>1.e-4
                         else len(bank)+4 for i in selected]
                row[mode] = dict(top1=ranks.count(1)/len(ranks), top3=sum(v<=3 for v in ranks)/len(ranks), ranks=ranks)
            rates[metric] = row
        write(output, dict(role=role, bank=bank, selected=selected, parameters=parameters, rates=rates,
                           trialBar=trials[j]['bar'], changedBar=modified['bar'], start=start, scores=results))
        print(role, {k:[v[m]['top1'] for m in modes] for k,v in rates.items()}, flush=True)


if __name__ == '__main__':
    os.umask(0o077)
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('out', type=Path)
    p.add_argument('--library', type=Path, default=Path.home()/'Music/Logic Pro Library.bundle')
    p.add_argument('--renderer', type=Path, required=True)
    p.add_argument('--fx', type=Path, required=True)
    p.add_argument('--clap', type=Path)
    p.add_argument('--mode', choices=['base','clap','mos','tagged'], default='base')
    p.add_argument('--tag-inventory', type=Path)
    p.add_argument('--encoder', type=Path)
    p.add_argument('--workers', type=int, default=3)
    args = p.parse_args()
    if args.mode == 'tagged' and not (args.tag_inventory and args.encoder and args.library.is_file()):
        p.error('tagged mode requires --tag-inventory, --encoder and a capture manifest as --library')
    run(args)
