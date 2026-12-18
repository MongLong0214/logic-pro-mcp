"""Human-readable tables from the comparison ledger. No access to source audio."""
from pathlib import Path
import statistics

from stock_trials import read


def fmt(x):
    return '—' if x is None else f'{x:.4f}'


def checked(s):
    return [*map(fmt,s['medianP95']),fmt(s['bands']),s['quiet'],s['acoustic'],f"{s['passing']}/{s['bars']}",fmt(s['fraction'])]


def table(title, columns, rows):
    yield '### '+title+'\n'
    yield '| '+' | '.join(columns)+' |'
    yield '|'+(' --- |'*len(columns))
    for row in rows:
        yield '| '+' | '.join(str(x).replace('|','\\|') for x in row)+' |'
    yield ''


def blind(out):
    for folder in sorted((out/'identity').iterdir()):
        for mode in ('base','clap','mos'):
            path = folder/(mode+'.json')
            if not path.exists():
                continue
            run = read(path)
            for name,r in run.get('rates',{}).items():
                yield [folder.name,name,len(run['bank']),len(run['selected']),
                       *[fmt(r[m][k]) for m in ('dry','wet','changed') for k in ('top1','top3')]]


def report(out):
    result = read(out/'result.json')
    yield '## Stock comparison\n'
    yield '**Nearest match '+('PASS' if result['proven'] else 'UNPROVEN')+'**\n'
    for role,item in result['parts'].items():
        yield '- '+role+' · '+(', '.join(item['reasons']) or 'passed')
    yield ''
    catalog = read(out/'catalog.json')['patches']
    def label(i):
        return str(i)+' '+Path(catalog[i]['id']).stem
    comparisons,validation,controls,repeat,search = [],[],[],[],[]
    for role,item in result['parts'].items():
        checks = read(out/f'{role}-controls.json')
        if checks:
            for condition,rows in checks.items():
                controls.append([role,condition,len(rows),sum(r['tolerance'] for r in rows),sum(r['passed'] for r in rows)])
        if 'candidate' not in item:
            continue
        rank = read(out/f'{role}-rank.json')
        i = rank['first']
        pair = rank['family'][:2]
        values = [statistics.mean(rank['allRows'][str(j)]['primary']) for j in pair]
        gap = rank['gaps'].get(str(pair[-1]))
        comparisons.append([role,item['primary'] or 'D0 diagnostic',len(rank['family']),label(i),fmt(values[0]),
            label(pair[1]) if len(pair)>1 else '—',fmt(values[1]) if len(pair)>1 else '—',
            fmt(values[1]-values[0]) if len(pair)>1 else '—',
            ', '.join(map(fmt,gap['gap'])) if gap else '—',','.join(map(str,rank['joint'])),
            rank['independent'][0],fmt(rank['rho']),rank['unrestricted'][0]])
        l1 = rank['l1'][str(i)]
        repeat.append([role,l1['equal'],l1['lag'],fmt(l1['db']),l1['passed'],rank['repeat'][0],rank['sameDistances']])
        if 'error' in item['validation']:
            continue
        for name,s in item['validation'].items():
            validation.append([role,name,fmt(s['heldMean']),fmt(s['improvement']),fmt(s['relative']),
                 ', '.join(map(fmt,s['interval'])),*checked(s)])
            if s.get('search'):
                search.append([role,name,*checked(s['search'])])
    yield from table('Blind identification',['Part','Metric','Bank','Trials','Dry 1','Dry 3','Wet 1','Wet 3','Transfer 1','Transfer 3'],blind(out))
    yield from table('Preset controls',['Part','Pair','Count','Acoustic passes','All checks'],controls)
    yield from table('Search',['Part','Metric','Count','First','Score','Second','Score','Gap','Gap CI','Joint IDs','Independent ID','Spearman','Unrestricted ID'],comparisons)
    yield from table('Repetition',['Part','Equal','Lag','Residual dB','L1','Repeat ID','Equal distances'],repeat)
    checks = ['Median dB','P95 dB','Mean bands of 24','Quiet','Acoustic passes','L2 passes','L2 fraction']
    yield from table('Hold-out D0 and checks (held bars only)',['Part','Mode','Held D0','Reduction','Fraction saved','Reduction CI',*checks],validation)
    yield from table('Search-bar checks (bars used to pick and fit the winner, not held out)',['Part','Mode',*checks],search)
    coverage = []
    for path in sorted(out.glob('*-coverage.json')):
        c = read(path)
        coverage.append([c['role'],label(c['id']),len(c['used']),len(c['dead']),
                         c['notesAtMissingKeys'],c['total'],len(c['missing'])])
    if coverage:
        yield from table('Isolated keys at velocity 96',
            ['Part','Preset','Used keys','Missing used','Affected events','All events','Missing with extensions'],coverage)
        yield 'A failed isolated probe does not measure the velocity or duration of an actual event. A sounding note cannot certify the intended articulation.\n'
    played = [read(path) for path in sorted(out.glob('*-played.json'))]
    if played:
        yield from table('Isolated notes at played velocities and durations',
            ['Part', 'Preset', 'Pitch/velocity pairs', 'Events', 'Silent', 'Unmeasured'],
            ([c['role'], label(c['id']), c['pairs'], c['total'], len(c['silent']), len(c['unmeasured'])]
             for c in played))
        yield ('Each pair shares one attack. Only samples before note-off count toward the −60 dBFS threshold. '
               'Unmeasured events include failed renders and durations outside the renderer limits. '
               'These raw probes do not verify playback in the arrangement.\n')
    if result['d11']:
        yield from table('Mix spectral upper bounds',['Mode','Possible bars','Short median dB','Long median dB'],
            ([name,f"{r['upperBound']}/{r['bars']}",*map(fmt,r['medians'])] if 'upperBound' in r
             else [name,r['error'],'—','—'] for name,r in result['d11'].items()))
    yield 'Search scores use the indicated metric. Compare scores within one row only. IDs refer to catalog.json. Joint winners reflect uncertainty across the search bars. Baseline is the catalog proxy. Reductions use the previous native default when present. Quiet pairs are recorded separately and cannot count as acoustic passes. The mix check cannot certify simultaneous quality.'


if __name__ == '__main__':
    import sys
    print('\n'.join(report(Path(sys.argv[1]))))
