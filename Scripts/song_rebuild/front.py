"""Front end with the shared-coordinator lease wait (same as Stock/dv4_wait.py). argv: lease <folder> <kind> <attempt> | run <score_rebuild args...>"""
import signal;signal.signal(signal.SIGINT,signal.default_int_handler)  # logic-run starts ops in the background, where SIGINT arrives ignored; restore it so SIGINT stops an op through its finally blocks (2026-12-18 23:10)
import os,sys,time,runpy,subprocess
from pathlib import Path
from Scripts.score_rebuild import unattended,logic
from Scripts.score_rebuild.storage import require
def launch(folder,kind,attempt):
    import lane_wait
    # ONE try (CTO 12-18 STOP: no automatic live retries); a failure ends the run and is diagnosed before any rerun.
    if os.environ.get('LPM_FAKE_HOST')!='1':lane_wait.wait()
    import live_op
    rc,_=live_op.run(f'front {kind} {Path(folder).name[:12]}',[sys.executable,'-B',str(Path(__file__).resolve()),'lease',str(folder),kind,attempt],folder)
    require(rc==0,'native_session_incomplete')
unattended.launch=launch
if __name__=='__main__':
    if sys.argv[1]=='lease':
        import diag_at;diag_at.install()  # diagnostics only: log windows on 'no longer the owned foreground window'
        if os.environ.get('LPM_FOCUS_DIAG')=='1':diag_at.install_focus_diag()  # ONE diagnostic op (CTO 12-18), then stop
        if os.environ.get('LPM_MENU_DIAG')=='1':diag_at.install_menu_diag()  # ONE diagnostic op (CTO 12-18), then stop
        if os.environ.get('LPM_EXPORT_DIAG')=='1':diag_at.install_export_diag()  # ONE diagnostic op (CTO 12-18), then stop
        if os.environ.get('LPM_EXPORT_DIAG2')=='1':diag_at.install_export_diag2()  # ONE diagnostic op (x-brain 12-18 21:08), then stop
        # LPM_FAKE_HOST=1 (wrapper dry run): same path, but the session module is fake_session and no lock is held.
        FAKE=os.environ.get('LPM_FAKE_HOST')=='1'
        lock=Path(os.environ.get('LOGIC_LOCK','/nonexistent')+'.owner');start=time.monotonic()
        while True:
            require(FAKE or lock.read_text().split()[:3]==[str(os.getppid()),'lane-1749','normal'],'lease_changed')
            import owner_away;owner_away.apply();seconds=10**6 if FAKE else logic.idle();print('guard',sys.argv[3],seconds,flush=True)
            if seconds>=122:break
            require(time.monotonic()-start<150,'owner_active');time.sleep(min(10,123-seconds))
        # Cleanup inside the held lock, own attempt only: a failed earlier try of THIS attempt id is moved outside Host/
        # (schedule requires decimal names there); a folder with a host.json receipt is never touched.
        d=Path(sys.argv[2])/'Host'/sys.argv[3]/sys.argv[4]
        if d.is_dir() and any(d.iterdir()) and not (d/'host.json').exists():
            aside=Path(sys.argv[2]).parent/'Failed-attempts';aside.mkdir(exist_ok=True);d.rename(aside/f'{sys.argv[3]}-{sys.argv[4]}-{time.time_ns()}');d.mkdir(mode=0o700)
        import owner_away,runpy
        if FAKE or owner_away.apply():  # in-process so the idle override reaches the session's own host_busy check
            sys.argv=['unattended',*sys.argv[2:]];runpy.run_module('fake_session' if FAKE else 'Scripts.score_rebuild.unattended',run_name='__main__')
            sys.exit(0)  # the lease branch ends here; never fall through to the score_rebuild CLI
        else:os.execv(sys.executable,[sys.executable,'-B','-m','Scripts.score_rebuild.unattended',*sys.argv[2:]])
    sys.argv=['score_rebuild',*sys.argv[2:]]
    runpy.run_module('Scripts.score_rebuild',run_name='__main__')
