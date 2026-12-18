"""Diagnostics only (CTO 12-18): wrap logic.Session.at so that on 'no longer the owned foreground window' Logic's
AXFocusedWindow, AXMainWindow (title, role, subrole) and the full read() window list are logged, both as seen at the
previous at() call (before) and at the failing one (after). Log: <LOGIC_LOCK dir>/at-diag-1749.log. Re-raises."""
import os,time,json
from pathlib import Path
from Scripts.score_rebuild import logic
LOG=Path(os.environ.get('LOGIC_LOCK','/tmp/x')).parent/'at-diag-1749.log'
def snap(s):
    def d(w):
        if not w:return None
        return {k:s.v(w,k) for k in ('Title','Role','Subrole')}
    try:views=[d(w) for w in s.windows()]
    except Exception as e:views=repr(e)
    return dict(t=time.strftime('%H:%M:%S'),focused=d(s.v(s.ax.app,'FocusedWindow')),main=d(s.v(s.ax.app,'MainWindow')),read=views)
def install():
    orig=logic.Session.at;last={}
    def at(self,w):
        before=last.get('s')
        try:last['s']=dict(snap(self),target=(self.v(w,'Title') if w else None))
        except Exception as e:last['s']=repr(e)
        try:return orig(self,w)
        except RuntimeError as e:
            if 'no longer the owned foreground window' in str(e):
                with open(LOG,'a') as f:f.write(json.dumps(dict(error=str(e),before=before,at_entry=last.get('s'),after=snap(self)),ensure_ascii=False,default=str)+'\n')
            raise
    logic.Session.at=at
