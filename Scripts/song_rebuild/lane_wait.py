"""Back off (without taking logic.lock) while an UNQUEUED a LogicProMCP server or test bundle competes for the live lane.
Imported by front.py and run.py before each live op. wait() returns when the process table shows no competitor, or after max_s."""
import os,time
from Scripts.verify.live import exclusive
def wait(max_s=7200,step=90):
    t0=time.monotonic()
    while time.monotonic()-t0<max_s:
        r=exclusive.competing_now()
        if r.get('readable') and not r.get('value'):return True
        # A competitor that holds logic.lock is a queued op: join the FIFO queue instead of backing off.
        if os.path.exists(os.environ.get('LOGIC_LOCK','')+'.owner'):return True
        print('lane competitor present, backing off',[x.get('kind') for x in r.get('value') or []],flush=True);time.sleep(step)
    return False
