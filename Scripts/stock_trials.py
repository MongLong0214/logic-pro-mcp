"""Shared render access and panel construction for calibration and held-out checks."""
import json
import hashlib
from pathlib import Path
import subprocess
import tempfile

import numpy as np
from scipy.signal import resample_poly
import soundfile as sf

from stock_distance import RATE, calibration, shift, level_features, component, residual
from stock_meter import describe, compare
from stock_library import resolve, index_samples as library_index
from rank_stock import launch, sha


def read(path):
    return json.loads(path.read_bytes())


def index_samples(library):
    if library.is_file():
        from stock_bulk import sample_index
        return sample_index(read(library))
    return library_index(library)


def note_spans(t):
    open_notes, spans = {}, []
    for frame, key, vel in t['events']:
        if vel:
            open_notes.setdefault(key, []).append(frame)
        elif open_notes.get(key):
            a = open_notes[key].pop(0)
            if a < frame:
                spans.append((a, frame))
    return sorted(set(spans))


def bar_ticks(meter, bars):
    """First tick of every bar, and the end. meter: quarters in every bar, or [numerator, denominator] of each bar."""
    if isinstance(meter, int):
        return [i*meter*960 for i in range(bars+1)]
    ticks = [0]
    for over, under in meter:
        ticks.append(ticks[-1]+3840*over//under)
    return ticks


def portion(line, score, i):
    c = score['clock']
    ticks = bar_ticks(c['meter'], len(c['tempi']))
    first, bar = ticks[i], ticks[i+1]-ticks[i]
    unit = c['tempi'][i]*1.e-6/960
    events = []
    for a, b, k, v in line['rows']:
        start, end = max(a-first, 0), min(b-first, bar)
        if start < end:
            events.extend([[round(start*unit*RATE), k, v], [round(end*unit*RATE), k, 0]])
    return dict(role=line['role'], bar=i+1, start=c['starts'][i], frames=round(bar*unit*RATE),
                events=sorted(events, key=lambda e:(e[0], e[2], e[1])))


def render(args, item, trials, index):
    with tempfile.TemporaryDirectory(dir=args.out) as scratch:
        plan = Path(scratch)/'plan.json'
        plan.write_text(json.dumps(trials))
        p = Path(item['path'])
        data = p.read_bytes()
        if sha(data) != item['hash']:
            raise ValueError('changed preset')
        if item.get('pcm'):
            from stock_expand import prepare, short_program
            modified, decoded = prepare(data, index, Path(scratch))
            fixed = modified if modified != data else None
        else:
            fixed = resolve(data, index)
        paths = [] if item.get('pcm') and fixed else [p]
        if fixed:
            copy = Path(scratch)/p.name
            copy.write_bytes(fixed)
            paths.insert(0, copy)
        size = sum(t['frames'] for t in trials)
        for path in paths:
            raw, status, _ = launch(args.renderer, path, plan, size)
            if raw:
                break
        if not raw and item.get('pcm') and not decoded and status == 'load_or_render_1':
            retry = short_program(modified, index, Path(scratch))
            if retry:
                raw, status, _ = launch(args.renderer, retry, plan, size)
        if not raw:
            raise ValueError(status)
        return np.split(np.frombuffer(raw, '<f4'), np.cumsum([t['frames'] for t in trials])[:-1])


def effects(program, bars, parameters):
    if not any(parameters):
        return bars
    result = []
    with tempfile.TemporaryDirectory() as scratch:
        pcm = Path(scratch)/'input.pcm'
        for x in bars:
            np.asarray(x, dtype='<f4').tofile(pcm)
            raw = subprocess.check_output([program, pcm, *map(str, parameters)], timeout=30)
            y = np.frombuffer(raw, '<f4')
            if len(y) != len(x) or not np.isfinite(y).all():
                raise ValueError('invalid effect output')
            result.append(y)
    return result


def level(x):
    return float(np.sqrt(np.mean(np.square(x, dtype=np.float64))))


def audio(path):
    y, fs = sf.read(path, always_2d=True)
    return resample_poly(y.mean(axis=1), RATE, fs)


def cuts(x, trials):
    result = []
    for t in trials:
        start = round(t['start']*RATE)
        clip = x[start:start+t['frames']]
        result.append(np.pad(clip, (0, t['frames']-len(clip))))
    return result


class Panel:
    def __init__(self, out):
        self.out = out
        self.trials = read(out/'panel.json')
        self.items = read(out/'catalog.json')['patches']
        self.offsets = np.cumsum([0]+[t['frames'] for t in self.trials])
        self.roles = sorted({t['role'] for t in self.trials})
        self.valid = []
        self.excluded = {}
        seen = {}
        for i, item in enumerate(self.items):
            if item.get('piece'):
                self.excluded[i] = ['single kit component']
                continue
            records = [read(out/take/f'{i}.json') for take in ('first', 'second')]
            if any(r['status'] != 'ok' for r in records):
                self.excluded[i] = [r['status'] for r in records]
                continue
            for take, r in zip(('first', 'second'), records):
                file = out/take/f'{i}.pcm'
                if file.stat().st_size != 4*self.offsets[-1] or sha(file.read_bytes()) != r['sha']:
                    raise ValueError('render changed')
            if item['hash'] in seen:
                self.excluded[i] = ['duplicate', seen[item['hash']]]
                continue
            seen[item['hash']] = i
            self.valid.append(i)

    def samples(self, role, i, take='first'):
        a = np.memmap(self.out/take/f'{i}.pcm', mode='r', dtype='<f4')
        return [a[self.offsets[j]:self.offsets[j+1]].astype(float)
                for j, t in enumerate(self.trials) if t['role'] == role]

    def bars(self, role):
        return [t for t in self.trials if t['role'] == role]

    def eligible(self, role, same=True):
        return [i for i in self.valid if (not same or self.items[i]['family'] == role)
                and level(np.concatenate(self.samples(role, i))) > 1.e-4]


def fit(ref, bars):
    lag, gain = calibration(ref, bars)
    return [shift(y, lag)*10**(gain/20) for y in bars], lag, gain


def scores(ref, clips, notes):
    a = [level_features(x, n) for x, n in zip(ref, notes)]
    b = [level_features(y, n) for y, n in zip(clips, notes)]
    return [component(x, y) for x, y in zip(a, b)]


def recurrence(ref, clips, notes):
    return float(np.mean([compare(describe(x, [a for a,b in n]), describe(y, [a for a,b in n]))[1]
                          for x, y, n in zip(ref, clips, notes)]))
