"""Lane-1749 precheck, run by logic-run.sh (LOGIC_RUN_PRECHECK) BEFORE the lock is taken; exit 0 only if every known refusal
cause is absent. argv: [build_folder] [script.py ...]. Prints the first failing cause."""
import sys,os,json,hashlib,subprocess,py_compile
from pathlib import Path
P=Path(__file__).resolve().parent;V=P.parents[1]
sys.path[:0]=[str(V),str(P)]
def code_hash():
    files=sorted([*P.glob('*.py'),*(V/'Scripts/score_rebuild').glob('*.py'),P/'run.sh'])
    return hashlib.sha256(b''.join(f.name.encode()+f.read_bytes() for f in files)).hexdigest()
def fail(why):print('not-ready: '+' '.join(str(why).split())[:160],flush=True);sys.exit(1)
def main():
    args=sys.argv[1:];folder=next((Path(a) for a in args if Path(a).is_dir()),None)
    stamp=P/'.selfcheck-ok'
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
    r=exclusive.competing_now()
    if not r.get('readable') or r.get('value'):fail('competing '+', '.join(f"{x.get('kind','?').replace(' ','_')} pid {x.get('pid')}" for x in r.get('value') or []) if r.get('readable') else 'ps unreadable')
    from AppKit import NSRunningApplication
    apps=NSRunningApplication.runningApplicationsWithBundleIdentifier_('com.apple.logic10')
    if len(apps)!=1:fail('logic_not_running')
    if apps[0].isTerminated() or not apps[0].isFinishedLaunching():fail('logic_launching')
    if not logic.available():fail('system foreground unavailable (UNC/consent dialog or disallowed front app)')
    try:
        n=subprocess.run(['osascript','-e','tell application "System Events" to count (windows of process "Logic Pro" whose subrole is "AXStandardWindow")'],capture_output=True,text=True,timeout=8)
    except subprocess.TimeoutExpired:fail('logic_unresponsive (AX count timed out)')
    if n.returncode!=0:fail('ax_unavailable '+n.stderr.strip()[:80])
    if n.stdout.strip() not in ('0',''):fail('foreign documents open: '+n.stdout.strip())
    # Leftover non-empty attempt folders from a failed live try are moved aside offline (provably ours: under our build's Host/).
    if folder is not None:
        for kind in ('arrangement','edits'):
            for d in (folder/'Host'/kind).glob('[0-9]*') if (folder/'Host'/kind).is_dir() else []:
                if d.is_dir() and any(d.iterdir()) and not (d/'package.json').exists() and not (d/'fx.json').exists() and not (d/'manifest.json').exists() and not (d/'host.json').exists():
                    d.rename(d.with_name('failed-'+d.name))
    print('ready',flush=True)
if __name__=='__main__':main()
