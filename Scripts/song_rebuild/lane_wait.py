"""Back off (without taking logic.lock) while an UNQUEUED LogicProMCP server or LIVE test bundle competes for the live lane.
Imported by front.py and run.py before each live op. wait() returns when the process table shows no live competitor, or after max_s.
A test bundle is a live competitor only if it holds the live verifier lock (LPM_LIVE_LOCK, exclusive.py) or its command line
carries a live/qualification marker; plain unit-test runs (e.g. swift test --filter OSC...) never touch Logic (CTO 12-18)."""
import os,re,json,time
from Scripts.verify.live import exclusive
LIVE_MARK=re.compile(r'LPM_LIVE|Qualification|qualify|[Nn]ative|LiveE2E|live-e2e|Live[A-Z]')
def _lock_pid():
    try:return json.loads(open(exclusive.lock_path()).read()).get('pid')
    except Exception:return None
def live(r):
    """competing_now() result -> the competitors that matter for a live op."""
    holder=_lock_pid()
    return [x for x in (r.get('value') or []) if x.get('kind')!='test bundle' or x.get('pid')==holder or LIVE_MARK.search(x.get('args') or '')]
def wait(max_s=7200,step=90):
    t0=time.monotonic()
    while time.monotonic()-t0<max_s:
        r=exclusive.competing_now()
        if r.get('readable') and not live(r):return True
        # A competitor that holds logic.lock is a queued op: join the FIFO queue instead of backing off.
        if os.path.exists(os.environ.get('LOGIC_LOCK','')+'.owner'):return True
        print('lane competitor present, backing off',[x.get('kind') for x in live(r)],flush=True);time.sleep(step)
    return False
