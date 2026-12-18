"""One live op through logic-run with offline prechecks first and a per-op attribution line in logic-run.log.
Prechecks (all before taking the lock): script compiles; build settings.json == runner.revision() (if a build folder is given);
no unqueued LogicProMCP server/test bundle (lane_wait); Logic is running.
Line: 'MM-DD HH:MM:SS [lane-1749 cause] <ok|refused:<cause>|failed:<cause>> <op>'.
run(op, argv, folder=None) -> (returncode, stdout)."""
import os,sys,re,subprocess,time,py_compile
from pathlib import Path
LOG=Path(os.environ.get('LPM_COORD_DIR','.'))/'logic-run.log'
LANE='lane-1749'  # logic-run label; score_rebuild.unattended.check_owner compares it with LPM_LOGIC_LANE
def live_env(env=None):
    env=dict(env or os.environ);env['LPM_LOGIC_LANE']=LANE;return env
REFUSALS=('live_lane_busy','host_busy','idle deadline','input resumed','pre-existing window','system foreground unavailable','Logic lost focus','settings_changed','owner_active')
def note(result,op):
    with open(LOG,'a') as f:f.write(time.strftime('%m-%d %H:%M:%S')+f' [lane-1749 cause] {result} {op}\n')
def precheck(argv,folder):
    for a in argv:
        if str(a).endswith('.py'):py_compile.compile(str(a),doraise=True)
    if folder is not None:
        from Scripts.score_rebuild.runner import revision
        from Scripts.score_rebuild.storage import read_json
        if read_json(Path(folder)/'settings.json')!=revision():return 'settings_changed'
    import lane_wait
    if not lane_wait.wait():return 'competitor'
    from AppKit import NSRunningApplication
    if not NSRunningApplication.runningApplicationsWithBundleIdentifier_('com.apple.logic10'):return 'logic_not_running'
    return None
def run(op,argv,folder=None,env=None):
    why=None if os.environ.get('LPM_FAKE_HOST')=='1' else precheck(argv,folder)
    if not why and folder is not None and (Path(folder)/'Instruments').is_dir():
        import snapshot  # offline readers use the read-only bank copy, never the live dir (mode 000 during a session)
        try:snapshot.make(folder)
        except Exception as e:why='bank_snapshot: '+str(e)[:80]
    if why:note('refused:'+why+' (precheck, no lock)',op);return 99,why
    if os.environ.get('LPM_FAKE_HOST')=='1':
        r=subprocess.run(list(map(str,argv)),env=live_env(env),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        return r.returncode,r.stdout
    a=[*os.environ.get('LPM_HEAVY','').split(),os.environ['LPM_LOGIC_RUN'],LANE,'normal','--',*map(str,argv)]
    print('$',*a,flush=True)
    env=live_env(env);env['LOGIC_RUN_PRECHECK']=' '.join([sys.executable,'-B',str(Path(__file__).resolve().parent/'precheck.py'),*([str(folder)] if folder else []),*[str(x) for x in argv if str(x).endswith(('.py','.json'))]])
    fw=subprocess.Popen([sys.executable,'-B',str(Path(__file__).resolve().parent/'frontwatch.py'),str(LOG.parent/'frontwatch-1749.log'),op[:60]],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    try:r=subprocess.run(a,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
    finally:fw.terminate()
    print(r.stdout,end='',flush=True)
    if r.returncode==0:note('ok',op)
    else:
        m=[x for x in REFUSALS if x in r.stdout]
        err=re.findall(r'(?:RuntimeError|Refuse|Error): ([^\n]{0,80})',r.stdout)
        note(('refused:'+m[0]) if m else ('failed:'+(err[-1] if err else f'rc={r.returncode}')),op)
    return r.returncode,r.stdout
