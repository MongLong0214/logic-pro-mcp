"""Front end with the shared-coordinator lease wait (same as Stock/dv4_wait.py). argv: lease <folder> <kind> <attempt> | run <score_rebuild args...>"""
import os,sys,time,runpy,subprocess
from pathlib import Path
from Scripts.score_rebuild import unattended,logic
from Scripts.score_rebuild.storage import require
def launch(folder,kind,attempt):
    import lane_wait
    for i in range(60):
        lane_wait.wait()
        # A failed live try leaves its attempt folder non-empty; keep it as evidence beside, so the retry starts clean.
        d=Path(folder)/'Host'/kind/attempt
        if d.is_dir() and any(d.iterdir()):d.rename(d.with_name('failed-'+attempt+'-'+str(i)));d.mkdir(mode=0o700)
        import live_op
        rc,_=live_op.run(f'front {kind} {Path(folder).name[:12]}',[sys.executable,'-B',str(Path(__file__).resolve()),'lease',str(folder),kind,attempt],folder)
        if rc==0:return
        time.sleep(60)
    require(False,'native_session_incomplete')
unattended.launch=launch
if __name__=='__main__':
    if sys.argv[1]=='lease':
        lock=Path(os.environ['LOGIC_LOCK']+'.owner');start=time.monotonic()
        while True:
            require(lock.read_text().split()[:3]==[str(os.getppid()),'lane-1749','normal'],'lease_changed')
            import owner_away;owner_away.apply();seconds=logic.idle();print('guard',sys.argv[3],seconds,flush=True)
            if seconds>=122:break
            require(time.monotonic()-start<150,'owner_active');time.sleep(min(10,123-seconds))
        import owner_away,runpy
        if owner_away.apply():  # in-process so the idle override reaches the session's own host_busy check
            sys.argv=['unattended',*sys.argv[2:]];runpy.run_module('Scripts.score_rebuild.unattended',run_name='__main__')
        else:os.execv(sys.executable,[sys.executable,'-B','-m','Scripts.score_rebuild.unattended',*sys.argv[2:]])
    sys.argv=['score_rebuild',*sys.argv[2:]]
    runpy.run_module('Scripts.score_rebuild',run_name='__main__')
