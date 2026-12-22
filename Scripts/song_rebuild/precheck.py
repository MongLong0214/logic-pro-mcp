"""Lane-1749 precheck, run by logic-run.sh (LOGIC_RUN_PRECHECK) BEFORE the lock is taken; exit 0 only if every known refusal
cause is absent. argv: [build_folder] [script.py ...]. Prints the first failing cause."""
import sys,os,json,hashlib,subprocess,py_compile
from pathlib import Path
P=Path(__file__).resolve().parent;V=P.parents[1]
sys.path[:0]=[str(V),str(P)]
def code_hash():
    files=sorted([*P.glob('*.py'),*(V/'Scripts/score_rebuild').glob('*.py'),P/'run.sh'])
    return hashlib.sha256(b''.join(f.name.encode()+f.read_bytes() for f in files)).hexdigest()
def bank_hashes(folder):
    out={}
    for d in sorted((Path(folder)/'Instruments').iterdir()):
        if d.is_dir():out[d.name]=hashlib.sha256(b''.join(f.name.encode()+f.read_bytes() for f in sorted(d.iterdir()) if f.is_file())).hexdigest()
    return out
FLOOR=0.001   # A3: every note peaks above -60 dBFS (runner.A3_FLOOR)
def forecast_failures(folder):
    """A/C failures the offline forecast (<build>/preview.json, runner.programs) already predicts; [] when no forecast."""
    f=Path(folder)/'preview.json' if folder is not None else None
    if f is None or not f.is_file():return []
    fc=json.loads(f.read_text()).get('forecast',{});out=[]
    for e in fc.get('edits',[]):out+=[f"edit {e.get('name')} {x}" for x in e.get('failures',[])]
    for q in fc.get('programs',[]):
        if q.get('muted'):continue
        if q.get('silentVoices'):out.append(f"{q.get('name')} silentVoices {q['silentVoices']}")
        if q.get('quietestNotePeak') is not None and q['quietestNotePeak']<=FLOOR:out.append(f"{q.get('name')} note below -60 dBFS ({q['quietestNotePeak']:.5f})")
    if not fc.get('premaster') and fc.get('forecastPeak') is not None and fc['forecastPeak']>=.97:out.append(f"forecastPeak {fc['forecastPeak']:.3f}")
    return out
def fail(why):print('not-ready: '+' '.join(str(why).split())[:160],flush=True);sys.exit(1)
def main():
    args=sys.argv[1:];folder=next((Path(a) for a in args if Path(a).is_dir()),None)
    stamp=P/'.selfcheck-ok'
    import live_op
    if os.environ.get('LPM_LOGIC_LANE')!=live_op.LANE:fail(f"LPM_LOGIC_LANE={os.environ.get('LPM_LOGIC_LANE')!r} != logic-run label {live_op.LANE}")
    if not stamp.exists() or stamp.read_text().strip()!=code_hash():fail('unit tests not passed for current code (run selfcheck.sh)')
    for a in args:
        if a.endswith('.py'):py_compile.compile(a,doraise=True)
        elif a.endswith('.json') and not Path(a).is_file():fail('missing input '+a)
    # Plug-in values must be inside the ranges measured on Logic 13 (Limiter Output -10..0 dB, Limiter Gain +-20 dB,
    # Channel EQ gain +-24 dB, Gain plug-in +-20 dB, Sampler amp Release 0..20 s; Release is quantised, live accepts the nearest step within 10%).
    for a in args:
        if a.endswith('.json') and Path(a).is_file():
            plan=json.loads(Path(a).read_text())
            if isinstance(plan,dict) and all(isinstance(v,dict) for v in plan.values()) and 'templates' not in plan:
                for r,q in plan.items():
                    bad=[k for k,(lo,hi) in dict(ceil=(-10,0),gain=(-20,20),eq=(-24,24),post=(-20,20),release=(0,20),shelf=(-24,24)).items() if q.get(k) is not None and not lo<=q[k]<=hi]
                    if bad:fail(f'plan value out of range {r} {bad}')
    # Template sessions: the bounce range must equal the clock end (last region end), checked offline.
    if any(a.endswith('templates_live.py') for a in args):
        req=next(a for a in args if a.endswith('.json'))
        d=subprocess.run([sys.executable,'-B',str(P/'templates_live.py'),str(folder),req],env=dict(os.environ,DRY='1',PYTHONPATH=f'{V}:{P}'),cwd=V,capture_output=True,text=True)
        if d.returncode:fail('template dry run: '+d.stderr.strip()[-120:])
    import lane_wait  # noqa: import check
    from Scripts.score_rebuild import unattended,logic,runner
    from Scripts.score_rebuild.storage import read_json
    from Scripts.verify.live import exclusive
    if folder is not None and (folder/'settings.json').exists() and read_json(folder/'settings.json')!=runner.revision():fail('settings_changed')
    if folder is not None and (folder/'Score/performance.json').exists() and (folder.parent.parent.parent/'MIDI').exists():
        sc=json.loads((folder/'Score/performance.json').read_text())['score']
        if any(l['stack'] for l in sc['lines']):fail('stacks on a supplied-MIDI score')
    # Banks must be byte-identical to the ones the prediction/templates used (<out>/MIDI/banks.json {track: sha256}).
    if folder is not None:
        exp=folder.parent.parent.parent/'MIDI'/'banks.json'
        if exp.exists():
            got=bank_hashes(folder)
            bad=[k for k,v in json.loads(exp.read_text()).items() if got.get(k)!=v]
            if bad:fail('bank hash mismatch vs prediction: '+', '.join(bad))
    # Rule 5: the offline bank snapshot must equal the live banks.
    if folder is not None and (folder/'Instruments.snapshot').exists():
        import snapshot
        try:man=snapshot.verify(folder/'Instruments.snapshot')
        except Exception as e:fail(str(e))
        if man['banks']!=bank_hashes(folder):fail('bank snapshot differs from live banks')
    # Forecast gate (x-brain 12-19): a live op whose offline forecast already predicts an A/C failure is not run.
    bad=forecast_failures(folder)
    if bad:fail('forecast predicts A/C failure: '+'; '.join(bad))
    r=exclusive.competing_now()
    # Any test bundle or server waits OUTSIDE the lock: exclusive.claim() inside the lock refuses them all (CTO 12-18).
    if not r.get('readable') or r.get('value'):fail('competing '+', '.join(f"{x.get('kind','?').replace(' ','_')} pid {x.get('pid')}" for x in r.get('value') or []) if r.get('readable') else 'ps unreadable')
    # Windows/documents/foreground are not checked here: logic-run.sh cleans leftovers when it acquires the lock (owner grant 12-18).
    # READ-ONLY: report leftovers, never move them (cleanup runs inside the lock, own attempts only: front.py lease).
    if folder is not None:
        for kind in ('arrangement','balanced','edits'):
            h=folder/'Host'/kind
            bad=[n.name for n in h.iterdir() if not n.name.isdecimal()] if h.is_dir() else []
            if bad:fail('non-decimal entries in Host/'+kind+': '+' '.join(bad[:3]))
    print('ready',flush=True)
if __name__=='__main__':main()
