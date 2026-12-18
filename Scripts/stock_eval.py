"""Compare stock candidates after freezing calibration. Keep hold-out audio out of search."""
import hashlib
import io
import itertools
import multiprocessing as mp
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
import subprocess
import tempfile

import numpy as np
from scipy.stats import spearmanr
import soundfile as sf

from rank_stock import publish, write, sha
from stock_trials import (Panel, read, fit, scores, recurrence, note_spans, audio, cuts, level,
                          render, effects, portion, index_samples)
from stock_distance import decision, residual, inspect_bar, shift, lufs, align, calibration
from stock_meter import uncertainty
from stock_models import Embedding, transforms, distances, mos, at48


def freeze(out, roles):
    result = {}
    for role in roles:
        root = out/'identity'/role
        runs = [read(root/(mode+'.json')) for mode in ('base','clap','mos')]
        if any(r.get('bank') != runs[0].get('bank') or r.get('selected') != runs[0].get('selected')
               for r in runs):
            raise ValueError('calibration populations differ')
        rates = {k:v for r in runs for k,v in r.get('rates', {}).items()}
        count = len(runs[0].get('selected', []))
        primary = decision({k:(v['dry']['top1'], v['wet']['top1']) for k,v in rates.items()}, count)
        result[role] = dict(primary=primary, rates=rates, count=count)
    write(out/'frozen.json', result)
    return result


def measure(ref, raw, notes, primary, model, embeddings=None):
    aligned, lag, gain = fit(ref, raw)
    d0 = scores(ref, aligned, notes)
    values = d0
    if primary == 'clap':
        values = [float(1-np.dot(x, model(y))) for x,y in zip(embeddings, aligned)]
    elif primary == 'visqol':
        values = [5-(mos(x, y) or 0) for x,y in zip(ref, aligned)]
    elif primary in ('stft','mfcc'):
        values = [distances(transforms(x), transforms(y))[int(primary=='mfcc')] for x,y in zip(ref, aligned)]
    return dict(lag=lag, gain=gain, d0=d0, primary=values, recurrence=recurrence(ref, aligned, notes))


def order(rows, key):
    return sorted(rows, key=lambda i:(round(float(np.mean(rows[i][key])), 7), i))


def repeat_test(a,b):
    x,y = map(np.concatenate,(a,b))
    same = x.tobytes()==y.tobytes()
    lag = 0 if same else calibration(a,b)[0]
    db = residual(x,np.concatenate([shift(v,lag) for v in b]))
    return dict(equal=same,lag=lag,db=db,passed=same or db<=-90)


def initialize_worker(panel,role,ref,primary,encoder,family):
    global worker
    notes = list(map(note_spans,panel.bars(role)))
    model = Embedding(encoder) if primary=='clap' else None
    embeddings = [model(x) for x in ref] if model else None
    worker = panel,role,ref,primary,family,notes,model,embeddings


def candidate(i):
    panel,role,ref,primary,family,notes,model,embeddings = worker
    a = panel.samples(role,i)
    row = measure(ref,a,notes,primary,model,embeddings)
    if i not in family:
        return i,row,None,None
    b = panel.samples(role,i,'second')
    check = repeat_test(a,b)
    second = row if check['equal'] else measure(ref,b,notes,primary,model,embeddings)
    return i,row,check,second


def compare_panel(panel, role, ref, primary, args):
    family = panel.eligible(role)
    rows, repeat, identity = {}, {}, {}
    workers = min(args.workers,2 if primary=='clap' else 4)
    with ProcessPoolExecutor(workers,mp_context=mp.get_context('spawn'),initializer=initialize_worker,
                             initargs=(panel,role,ref,primary,args.clap,family)) as pool:
        for i,row,check,second in pool.map(candidate,panel.eligible(role,False)):
            rows[i] = row
            if check:
                identity[i],repeat[i] = check,second
    local = {i:rows[i] for i in family}
    result = dict(allRows=rows, repeatRows=repeat, l1=identity, d0=order(rows,'d0'),
                  unrestricted=order(rows,'primary'), family=order(local,'primary'),
                  excludedSilent=sorted(set(panel.valid)-rows.keys()))
    if not family:
        return result
    first, *rest = result['family']
    independent = order(local, 'recurrence')
    gaps = {i:uncertainty(local[first]['primary'],local[i]['primary']) for i in rest} if len(ref)>1 else {}
    rho = float(spearmanr([np.mean(x['primary']) for x in local.values()],
                          [x['recurrence'] for x in local.values()]).statistic) if rest else None
    result.update(baseline=family[0], first=first, independent=independent, agree=first==independent[0],
                  rho=rho if rho is not None and np.isfinite(rho) else None, gaps=gaps,
                  joint=[first]+[i for i in rest if i not in gaps or gaps[i]['tie']],
                  sameDistances=repeat==local, repeat=order(repeat,'primary'),
                  constrainedD0=order(local,'d0'), familyChanged=first!=result['unrestricted'][0])
    return result


def optimize(program, ref, raw, notes):
    grid = list(itertools.product((-6,0,6), (0,12,24), (-20,0)))
    results = []
    for params in sorted(grid, key=lambda p:(any(p),p)):
        candidate, lag, gain = fit(ref, effects(program, raw, params))
        results.append(dict(params=params, lag=lag, gain=gain,
                            loss=float(np.mean(scores(ref, candidate, notes)))))
    return min(results, key=lambda r:r['loss']), results


def odgs(pairs):
    with tempfile.TemporaryDirectory() as scratch:
        for i,(x,y) in enumerate(pairs):
            a,b = at48(x),at48(y)
            scale = .98/max(1.,np.max(abs(a)),np.max(abs(b)))
            for name,z in [('a',a),('b',b)]:
                sf.write(Path(scratch)/f'{i}{name}.wav', z*scale, 48000, subtype='PCM_24')
        output = subprocess.check_output(['docker','run','--rm','--network','none','--mount',
            f'type=bind,src={scratch},dst=/data,readonly','--entrypoint','/bin/sh','stock-peaq:7397e49',
            '-ec','for a in /data/*a.wav; do peaq "$a" "${a%a.wav}b.wav"; done'], text=True, timeout=600)
        values = [float(line.split(':')[-1]) for line in output.splitlines() if 'Objective Difference Grade' in line]
        if len(values)!=len(pairs):
            raise ValueError('incomplete ODG output')
        return {i:v if np.isfinite(v) else None for i,v in zip(sorted(range(len(pairs)),key=lambda j:f'{j}a.wav'),values)}


def checks(pairs, notes, peaq):
    grades = odgs(pairs) if peaq else {}
    rows = []
    for i,((x,y),spans) in enumerate(zip(pairs,notes,strict=True)):
        r = inspect_bar(x,y,spans)
        v = mos(x,y)
        g = grades.get(i)
        quiet = max(lufs(x),lufs(y)) < -70
        r.update(mos=v, odg=g, quiet=quiet, passed=bool(not quiet and r['tolerance'] and
                 v is not None and v>=4.5 and (not peaq or g is not None and g>=-1)))
        rows.append(r)
    return rows


def controls(out, role, peaq):
    from stock_calibrate import excerpt
    folder = out/'identity'/role
    run = read(folder/'base.json')
    if not run.get('selected'):
        return []
    notes = excerpt([t for t in read(out/'panel.json') if t['role']==role])[2]
    bank = run['bank']
    pairs = []
    for i in run['selected']:
        x = np.load(folder/f'dry-{i}.npy')
        for j in (i,bank[(bank.index(i)+1)%len(bank)]):
            pairs.append((x,align(x,np.load(folder/f'bank-{j}.npy'))[0]))
    rows = checks(pairs,[notes]*len(pairs),peaq)
    return dict(same=rows[::2], different=rows[1::2])


def bar_checks(rows):
    return dict(medianP95=np.percentile([r['mean'] for r in rows],[50,95]).tolist(),
                bands=float(np.mean([r['bands'] for r in rows])),
                quiet=sum(r['quiet'] for r in rows), passing=sum(r['passed'] for r in rows),
                acoustic=sum(r['tolerance'] and not r['quiet'] for r in rows),
                fraction=sum(r['passed'] for r in rows)/len(rows), bars=len(rows))


def summary(rows, held, base):
    """Held-out metrics use held bars only; search bars fit the winner and are reported apart."""
    test = [rows[i]['d0'] for i in held]
    default = [base[i]['d0'] for i in held]
    delta = float(np.mean(default)-np.mean(test))
    search = [r for i,r in enumerate(rows) if i not in set(held)]
    return dict(heldMean=float(np.mean(test)), improvement=delta,
                relative=delta/float(np.mean(default)) if np.mean(default)>0 else None,
                interval=uncertainty(test,default)['gap'],
                **bar_checks([rows[i] for i in held]),
                search=bar_checks(search) if search else None)


def validation_take(args, item, trials, index, role, preset):
    """Retain the same sampler performance for dry and processed comparisons."""
    path = args.out/f'{role}-{preset}-take.pcm'
    if path.exists():
        data = path.read_bytes()
    else:
        bars = render(args,item,trials,index)
        data = np.concatenate(bars).astype('<f4',copy=False).tobytes()
        publish(path,data)
    sizes = [t['frames'] for t in trials]
    if len(data) != 4*sum(sizes):
        raise ValueError('invalid validation take size')
    write(path.with_suffix('.json'),dict(preset=item['hash'],frames=sizes,sha=sha(data)))
    return np.split(np.frombuffer(data,dtype='<f4'),np.cumsum(sizes)[:-1])


def validate(args, panel, score, line, stem, ranking, index):
    role = line['role']
    search = panel.bars(role)
    training = {t['bar'] for t in search}
    allbars = [portion(line,score,i) for i in range(len(score['clock']['tempi']))]
    held = [i for i,t in enumerate(allbars) if t['bar'] not in training]
    if len(held)<2:
        return dict(error='insufficient hold-out')
    winner = ranking['first']
    best, grid = optimize(args.fx, cuts(stem,search),panel.samples(role,winner),list(map(note_spans,search)))
    settings = dict(baseline=ranking['baseline'], dry=winner, optimized=winner)
    fitted = {name:best if name=='optimized' else ranking['allRows'][i] for name,i in settings.items()}
    write(args.out/f'{role}-settings.json',dict(patches=settings,fit=fitted,grid=grid,held=[i+1 for i in held]))
    targets = cuts(stem,allbars)
    notes = list(map(note_spans,allbars))
    if args.native:
        path = (args.native/(line['name']+'.wav')).resolve()
        if path.parent != args.native.resolve():
            raise ValueError('invalid bounce name')
        source = audio(path)
        _,lag,gain = fit(cuts(stem,search),cuts(source,search))
        write(args.out/f'{role}-native-fit.json',dict(hash=sha(path.read_bytes()),lag=lag,gain=gain))
        native = [shift(y,lag)*10**(gain/20) for y in cuts(source,allbars)]
    renders = {}
    rows = {}
    if args.native:
        rows['native'] = checks(list(zip(targets,native)),notes,args.peaq)
        write(args.out/f'{role}-native.json',rows['native'])
    for name,i in settings.items():
        if i not in renders:
            renders[i] = validation_take(args,panel.items[i],allbars,index,role,i)
        params = fitted[name]
        raw = effects(args.fx,renders[i],params.get('params',(0,0,0)))
        candidate = [shift(y.astype(float),params['lag'])*10**(params['gain']/20) for y in raw]
        track = np.zeros(round(score['clock']['starts'][-1]*22050))
        for t,y in zip(allbars,candidate):
            start = round(t['start']*22050)
            dst = track[start:start+len(y)]
            dst[:] = y[:len(dst)]
        encoded = io.BytesIO()
        np.save(encoded,track,allow_pickle=False)
        publish(args.out/f'{role}-{name}.npy',encoded.getvalue())
        rows[name] = checks(list(zip(targets,candidate)),notes,args.peaq)
        write(args.out/f'{role}-{name}.json',rows[name])
    default = rows.get('native',rows['baseline'])
    return {k:summary(v,held,default) for k,v in rows.items()}


def pin_controls(out, peaq):
    path = out/'control-options.json'
    if not path.exists() and any(out.glob('*-controls.json')):
        raise ValueError('unversioned controls require a fresh output directory')
    write(path,dict(peaq=peaq))


def pin_references(args,score):
    """Validate the entire reference set before accepting any cached part."""
    def digest(path):
        with path.open('rb') as f:
            return hashlib.file_digest(f,'sha256').hexdigest()

    manifest = args.out/'references.json'
    if not manifest.exists() and any(args.out.glob('*-result.json')):
        raise ValueError('unversioned comparison requires a fresh output directory')
    stems, native = {}, {}
    for line in score['lines']:
        if line['muted']:
            continue
        role = line['role']
        if not role or Path(role).name != role or role in stems:
            raise ValueError('invalid or duplicate active role')
        stems[role] = digest(args.stems/(role.capitalize()+'.wav'))
        if args.native:
            path = (args.native/(line['name']+'.wav')).resolve()
            if path.parent != args.native.resolve():
                raise ValueError('invalid bounce name')
            native[role] = digest(path)
    write(manifest,dict(stems=stems,native=native,
                        mix=digest(args.native/'Mix.wav') if args.native else None,
                        accompaniment=digest(args.accompaniment) if args.accompaniment else None))


def evaluate(args):
    panel = Panel(args.out)
    write(args.out/'exclusions.json',panel.excluded)
    frozen = freeze(args.out,panel.roles)
    pin_controls(args.out,args.peaq)
    for role in panel.roles:
        target = args.out/f'{role}-controls.json'
        if not target.exists():
            write(target,controls(args.out,role,args.peaq))
    if args.freeze_only:
        return
    if sha(args.score.read_bytes()) != read(args.out/'catalog.json')['midi']:
        raise ValueError('score changed')
    score = read(args.score)['score']
    pin_references(args,score)
    index = index_samples(args.library)
    result = {}
    for line in score['lines']:
        if line['muted']:
            continue
        role = line['role']
        target = args.out/f'{role}-result.json'
        path = args.stems/(role.capitalize()+'.wav')
        write(args.out/f'{role}-reference.json',dict(hash=sha(path.read_bytes()),peaq=args.peaq))
        if target.exists():
            result[role] = read(target)
            continue
        print('Ranking',role,flush=True)
        stem = audio(path)
        primary = frozen[role]['primary']
        rank = compare_panel(panel,role,cuts(stem,panel.bars(role)),primary,args)
        write(args.out/f'{role}-rank.json',rank)
        report = dict(primary=primary, separation='uncertain without complete stem reconstruction',
                      proven=False, baseline='previous native bounce' if args.native else 'first playable catalog proxy')
        if 'first' in rank:
            report.update(candidate=rank['first'],joint=rank['joint'],agreement=rank['agree'],
                          repeated=rank['sameDistances'],rho=rank['rho'],
                          validation=validate(args,panel,score,line,stem,rank,index))
        else:
            report.update(error='no playable family candidate')
        reasons = []
        if primary is None:
            reasons.append('insufficient blind identification')
        if not report.get('agreement'):
            reasons.append('no independent agreement')
        if not report.get('repeated') or not rank['l1'].get(rank.get('first'),{}).get('passed'):
            reasons.append('repeatability unverified')
        if report.get('validation',{}).get('dry',{}).get('interval',[0])[0] <= 0:
            reasons.append('no positive lower improvement bound')
        if not args.native:
            reasons.append('default unavailable')
        if read(args.out/'host.json') or panel.excluded:
            reasons.append('incomplete catalog coverage')
        report.update(reasons=reasons,proven=not reasons)
        write(target,report)
        result[role] = report
        print(role,report,flush=True)
    mix = mix_report(args,score) if args.accompaniment else None
    write(args.out/'result.json',dict(parts=result,d11=mix,proven=bool(result) and all(r['proven'] for r in result.values())))


def spectral_windows(ref, test, starts):
    """Upper bound on simultaneous passes using the two mandatory mix windows."""
    from scipy.fft import rfft
    edges = np.rint(np.asarray(starts)*48000).astype(int)
    errors = []
    for n,hop in [(2048,240),(8192,960)]:
        window = np.hanning(n)
        scale = 2/(n*np.sum(window**2))
        bins = np.ceil((np.geomspace(1+.00437*30,1+.00437*16000,41)-1)/.00437*n/48000).astype(int)
        def frames(x):
            signal = np.pad(x,((n//2,n//2+max(0,edges[-1]-len(x))),(0,0)))
            return np.lib.stride_tricks.sliding_window_view(signal,n,axis=0)[:edges[-1]:hop]
        def energy(x):
            power = abs(rfft(x*window))**2*scale
            return np.add.reduceat(power[:,:,:bins[-1]],bins[:-1],axis=2).reshape(len(x),-1)
        a,b = frames(ref),frames(test)
        sums = np.zeros((len(a),2))
        for pos in range(0,len(a),128):
            batch = slice(pos,pos+128)
            p,q = energy(a[batch]),energy(b[batch])
            z = np.maximum(p,q)
            w = np.where(z>=np.maximum(1.e-9,z.max(axis=1,keepdims=True)*1.e-5),np.sqrt(z),0.)
            d = 10*np.log10(np.maximum(p,1.e-10)/np.maximum(q,1.e-10))
            sums[batch,0] = (w*d*d).sum(axis=1)
            sums[batch,1] = w.sum(axis=1)
        idx = np.searchsorted(edges,np.arange(0,edges[-1],hop),side='right')-1
        num,den = [np.bincount(idx,weights=v,minlength=len(edges)-1) for v in sums.T]
        errors.append(np.sqrt(num/np.maximum(1.e-20,den)))
    return dict(upperBound=int(np.sum(np.maximum(*errors)<=2)),bars=len(edges)-1,
                windows=np.array(errors).tolist(),medians=np.median(errors,axis=1).tolist())


def mix_report(args,score):
    from scipy.signal import resample_poly
    def stereo(path):
        x,rate = sf.read(path,always_2d=True)
        if x.shape[1]!=2 or rate not in (44100,48000):
            raise ValueError('expected stereo master')
        return resample_poly(x,160,147,axis=0,window=('kaiser',12.)) if rate==44100 else x
    ref = stereo(args.accompaniment)
    starts = score['clock']['starts']
    result = {}
    if args.native:
        result['native'] = spectral_windows(ref,stereo(args.native/'Mix.wav'),starts)
    for mode in ('baseline','dry','optimized'):
        mix = np.zeros(round(starts[-1]*22050))
        for line in score['lines']:
            if line['muted']:
                continue
            path = args.out/(line['role']+'-'+mode+'.npy')
            if not path.exists():
                result[mode] = dict(error='incomplete parts')
                break
            mix += np.load(path)
        else:
            mono = resample_poly(mix,320,147,window=('kaiser',12.))
            result[mode] = spectral_windows(ref,np.column_stack((mono,mono)),starts)
    return result
