"""Fake coordinator dry run (x-brain ORDER 12-18): write the owner file exactly as logic-run.sh does
('$$ <label> <prio> <epoch>'), then run the REAL score_rebuild.unattended.check_owner in a child started by that
coordinator, with live_op's env and label. Must fail only past the owner-file comparison (the live lock itself is not taken here).
An env/label mismatch fails as coordinator_changed in seconds. Exit 0 = owner check passes."""
import os,sys,subprocess,tempfile
from pathlib import Path
import live_op
with tempfile.TemporaryDirectory() as t:
    lock=str(Path(t).resolve()/'logic.lock');env=live_op.live_env(dict(os.environ,LOGIC_LOCK=lock))
    child=("import sys\nfrom Scripts.score_rebuild import unattended as u\n"
           "try:u.check_owner()\nexcept Exception as e:print(type(e).__name__,e);sys.exit(1 if any(m in str(e) for m in ('coordinator_changed','shared_lock_required','unsafe_path','owner')) else 0)\n")
    sh=f'echo "$$ {live_op.LANE} normal $(date +%s)" > "{lock}.owner"; exec_child() {{ "{sys.executable}" -B -c "$1"; }}; exec_child "$CHILD"; exit $?'
    r=subprocess.run(['/bin/bash','-c',sh],env=dict(env,CHILD=child),capture_output=True,text=True)
    print('ownercheck',r.stdout.strip(),r.stderr.strip()[-200:]);sys.exit(r.returncode)
