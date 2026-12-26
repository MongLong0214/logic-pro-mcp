"""One set of comparable renders from one revision of a build: the mix, each part, the mix without each part, silence, and the score
without its notes. Offline with the exact Sampler (notefit/sampler.py), so a set costs seconds; Logic's bounces of the same revision are
judged against the same record. argv: build out [release.json]"""
import hashlib, json, math, sys
from dataclasses import replace
from pathlib import Path
import numpy as np, soundfile as sf
from Scripts.score_rebuild import instruments, unattended
from Scripts.score_rebuild.dynamics import layout
from Scripts.score_rebuild.storage import digest, key, private_dir, put_json, read_json, require
from notefit import sampler
from notefit.core import program_files

RATE = sampler.HR
SILENCE, AUDIBLE = 10 ** (-90 / 20), 10 ** (-60 / 20)
STEP = 2. ** -23                       # one step of a 24-bit file


def program(build, line):
    """Digest of everything that makes this part's sound: samples, zone map and settings."""
    bank, mapping = program_files(build, line)
    return key([[f.name, digest(f)] for f in (*sorted(bank.iterdir()), mapping)])


def own_keys(zones, table, rows):
    """A played key without its own recording gets one, moved from the zone Logic would transpose. How Logic interpolates there is not
    measured: such keys are named in the record, and only these notes are a forecast."""
    zones, table, moved = list(zones), table.copy(), {}
    for _, _, k, v in rows:
        z = int(table[0, k, v]); require(z >= 0, 'unmapped_note')
        if zones[z].root == k:continue
        if (z, k) not in moved:
            old = zones[z]; ratio = 2 ** ((k - old.root) / 12); wave = np.asarray(old.wave)
            at = np.arange(int((len(wave) - 1) / ratio) + 1) * ratio; i = np.minimum(at.astype(int), len(wave) - 2); f = (at - i)[:, None]
            loop = tuple(round(x / ratio) for x in old.loop) if old.loop else None
            moved[z, k] = len(zones); zones.append(replace(old, root=k, loop=loop, wave=(wave[i] * (1 - f) + wave[i + 1] * f).astype('f')))
        table[0, k][table[0, k] == z] = moved[z, k]
    return zones, table, sorted({k for _, k in moved})


def part(build, score, line, release=0.):
    clock = sampler.Clock(score.clock.tempi, [list(m) for m in score.clock.meters]); size = round(score.clock.starts[-1] * RATE)
    zones, _ = instruments.load(*program_files(build, line)); table = layout(zones); require(len(table) == 1, 'round_robin_not_measured')
    zones, table, moved = own_keys(zones, table, line.rows)
    return sampler.render(clock, line.rows, zones, table, size, release), moved


def write(path, x, encoding):
    sf.write(str(path), x, RATE, subtype=encoding); return facts(path)


def facts(path):
    """What the file really is, read back from it."""
    x, rate = sf.read(str(path), always_2d=True, dtype='float64'); i = sf.info(str(path)); peak = float(np.abs(x).max()) if x.size else 0.
    return dict(frames=len(x), rate=rate, channels=x.shape[1], encoding=i.subtype, peak=peak, rms=float(np.sqrt(np.mean(x ** 2))) if x.size else 0.,
                samples=hashlib.sha256(x.tobytes()).hexdigest(), file=digest(Path(path)))


def names(score):
    active = [l.name for l in score.lines if not l.muted]
    return dict(mix='Mix', parts={n: n for n in active}, without={n: 'Without ' + n for n in active}, silence='Silence', empty='No Notes')


def every(names):return [n for n in (names['mix'], *names['parts'].values(), *names['without'].values(), names['silence'], names['empty']) if n]


def capture_pair(reopen, plan, out, *, deterministic):
    """Two serial openings of the same revision. Each host supplies both exported scores."""
    from copy import deepcopy
    from Scripts.score_bounces.plan import render, check, digest as plan_digest
    from Scripts.score_bounces.verify import compare_runs

    check(type(deterministic) is bool, "missing_repeat_mode")
    frozen = deepcopy(plan)
    folders = [Path(out) / name for name in ("first", "second")]
    runs = []
    for folder in folders:
        with reopen() as host:
            runs.append(render(host, frozen, folder))
        check(plan_digest(plan) == plan_digest(frozen), "changed_plan")
    repeat = compare_runs(*runs, deterministic=deterministic, directories=folders)
    return dict(runs=runs, repeat=repeat)


def bounced(record):
    """Both independently captured silence controls are mandatory in Logic."""
    require(record['names']['empty'] == 'No Notes', 'missing_empty_target')
    return dict(record, live=True)


def make(build, out, release=None, encoding=None):
    """The set of this build; made once per revision. Returns its folder. encoding: 'FLOAT' to compare with a set that needs it."""
    build, release = Path(build), dict(release or {}); score = unattended.read_score(build); active = [l for l in score.lines if not l.muted]
    require(active, 'silent_mix')
    source = dict(score=read_json(build / 'Score/performance.json')['measurements']['performance'], release=release, encoding=encoding,
                  instruments={l.name: program(build, l) for l in active}, sampler=digest(Path(sampler.__file__)), renders=digest(Path(__file__)))
    root = Path(out) / key(source)[:16]; record = root / 'record.json'
    if record.exists():
        r = read_json(record); require(r['source'] == source and all(facts(root / (n + '.wav')) == f for n, f in r['files'].items()), 'render_set_changed')
        return root
    private_dir(root); label = names(score); sound, moved = {}, {}
    for l in active:sound[l.name], moved[l.name] = part(build, score, l, float(release.get(l.role, 0.)))
    mix = sum(sound.values()); peak = max(float(np.abs(x).max()) for x in (mix, *sound.values()))
    encoding = encoding or ('PCM_24' if peak < 1 - STEP else 'FLOAT')          # a sum above full scale is kept whole, never clipped
    empty = replace(score, lines=tuple(replace(l, rows=()) for l in score.lines)); files = {}
    def put(name, x):files[name] = write(root / (name + '.wav'), x, encoding)
    put(label['mix'], mix)
    for n in sound:
        put(n, sound[n]); put(label['without'][n], sum((x for m, x in sound.items() if m != n), np.zeros_like(mix)))
    put(label['silence'], np.zeros_like(mix)); put(label['empty'], sum(part(build, empty, l)[0] for l in empty.lines if not l.muted))
    clock = sampler.Clock(score.clock.tempi, [list(m) for m in score.clock.meters])
    r = dict(source=source, by='notefit/sampler.py', names=label, bars=[clock.sample(t) for t in score.clock.bars[:-1]] + [len(mix)],
             metre=[list(m) for m in score.clock.meters], moved={n: k for n, k in moved.items() if k},
             notes={l.name: [[clock.sample(a), clock.sample(b)] for a, b, _, _ in l.rows] for l in active}, files=files)
    r['failures'] = judge(root, r); require(not r['failures'], 'render_set:' + ','.join(r['failures'])); put_json(record, r)
    return root


def judge(root, record, *, slack=0):
    """Failures of a set of files against its record: also for Logic's bounces of the same revision (slack: frames the range may differ,
    Logic ends the file where its rounded tempi end). No file is levelled or moved in time."""
    label, bars, out, x = record['names'], record['bars'], [], {}
    want = bars[-1]; first = None
    if record.get('live'):
        slack = 0
    for n in every(label):
        path = Path(root) / (n + '.wav')
        if not path.exists():out.append('missing:' + n); continue
        i = sf.info(str(path)); shape = (i.samplerate, i.channels, i.subtype, i.frames)
        if record.get('live') and (i.format != 'WAV' or i.subtype != 'PCM_24'):
            out.append('format:' + n)
            continue
        if i.samplerate != RATE or i.channels != 2 or i.subtype not in ('PCM_24', 'FLOAT'):out.append('format:' + n); continue
        if i.frames < want - slack:out.append('truncated:' + n); continue
        if i.frames > want + slack:out.append('extra_tail:' + n); continue
        first = first or shape
        if shape != first:out.append('differs_from_mix:' + n); continue
        x[n] = sf.read(str(path), always_2d=True)[0]
        if i.subtype != 'FLOAT' and np.abs(x[n]).max() >= 1 - STEP:out.append('clipped:' + n)
    for n in (label['silence'], label['empty']):
        if n in x and np.abs(x[n]).max() >= SILENCE:out.append('not_silent:' + n)
    step = STEP if first and first[2] == 'PCM_24' else 2e-7; parts = {n: x[n] for n in label['parts'] if n in x}
    if len(parts) == len(label['parts']) and label['mix'] in x:
        room = (len(parts) + 1) * step
        if np.abs(x[label['mix']] - sum(parts.values())).max() > room:out.append('mix_is_not_the_sum')
        for n, w in label['without'].items():
            if w in x and np.abs(x[label['mix']] - x[w] - parts[n]).max() > 3 * step:out.append('removal:' + n)
    for n, y in parts.items():
        if not any(np.abs(y[a:b]).max(initial=0) >= AUDIBLE for a, b in record['notes'][n]):out.append('inaudible:' + n)
    return out


def same(a, b, record):
    """Files whose decoded samples differ between two folders, with the largest difference in dBFS: a reopened project must give none."""
    out = {}
    for n in every(record['names']):
        if not all((Path(p)/(n+'.wav')).is_file() for p in (a,b)):
            out[n] = 'missing'
            continue
        x, y = (sf.read(str(Path(p) / (n + '.wav')), always_2d=True)[0] for p in (a, b))
        if x.shape != y.shape:out[n] = 'length'
        elif not np.array_equal(x, y):out[n] = round(20 * math.log10(float(np.abs(x - y).max())), 1)
    return out


if __name__ == '__main__':
    r = make(Path(sys.argv[1]), Path(sys.argv[2]), json.loads(Path(sys.argv[3]).read_text()) if len(sys.argv) > 3 else None)
    print(json.dumps(dict(folder=str(r), files=len(read_json(r / 'record.json')['files']))))
