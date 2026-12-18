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

# --- focus() diagnostic (CTO 12-18, ONE op under the lock): data on the '포커스 있음' radio, then stop. ---
FOCUS_JSON=LOG.parent/'focus-diag-1749.json'
def install_focus_diag():
    import ctypes
    from AppKit import NSScreen
    from Scripts.verify.live import cfbridge as axb
    def focus(self,lane):
        A=self.ax.ax;cf=self.ax.cf;cv=ctypes.c_void_p;out=dict(lane=lane,t=time.strftime('%H:%M:%S'))
        A.AXUIElementCopyActionNames.argtypes=[cv,ctypes.POINTER(cv)];A.AXUIElementCopyActionNames.restype=ctypes.c_int
        A.AXUIElementIsAttributeSettable.argtypes=[cv,cv,ctypes.POINTER(ctypes.c_ubyte)];A.AXUIElementIsAttributeSettable.restype=ctypes.c_int
        A.AXUIElementGetPid.argtypes=[cv,ctypes.POINTER(ctypes.c_int)];A.AXUIElementGetPid.restype=ctypes.c_int
        def radio():
            row,reg=self.mapping()[lane];return self.get(row,'RadioButton','포커스 있음')
        def val():
            try:return self.v(radio(),'Value')
            except Exception as e:return repr(e)
        e=radio();w=self.project()
        try:
            arr=cv();rc=A.AXUIElementCopyActionNames(e,ctypes.byref(arr));names=axb.to_python(arr.value) if rc==0 and arr.value else None
            out['actions']=dict(rc=rc,names=names)
        except Exception as x:out['actions']=repr(x);names=None
        try:
            b=ctypes.c_ubyte();at=axb.cfstring('AXValue');rc=A.AXUIElementIsAttributeSettable(e,at,ctypes.byref(b));cf.CFRelease(at);out['valueSettable']=dict(rc=rc,settable=bool(b.value))
        except Exception as x:out['valueSettable']=repr(x)
        p=self.v(e,'Position');s=self.v(e,'Size');c=(p['x']+s['w']/2,p['y']+s['h']/2)
        mw=self.v(self.ax.app,'MainWindow') if False else self.el(self.ax.app,'MainWindow')
        win=dict(pos=self.v(w,'Position'),size=self.v(w,'Size'),title=self.v(w,'Title'))
        H=NSScreen.screens()[0].frame().size.height
        scr=[dict(frame=[f.origin.x,H-f.origin.y-f.size.height,f.size.width,f.size.height],visible=[v.origin.x,H-v.origin.y-v.size.height,v.size.width,v.size.height]) for f,v in ((x.frame(),x.visibleFrame()) for x in NSScreen.screens())]
        inside=lambda r:r[0]<=c[0]<=r[0]+r[2] and r[1]<=c[1]<=r[1]+r[3]
        wr=[win['pos']['x'],win['pos']['y'],win['size']['w'],win['size']['h']]
        out['geometry']=dict(radio=dict(pos=p,size=s,center=c),projectWindow=win,inWindow=inside(wr),
            screens=[dict(sc,inFrame=inside(sc['frame']),inVisible=inside(sc['visible'])) for sc in scr],mainWindowTitle=self.v(mw,'Title') if mw else None)
        try:
            d=A.AXUIElementCreateSystemWide();hit=cv();rc=A.AXUIElementCopyElementAtPosition(d,ctypes.c_float(c[0]),ctypes.c_float(c[1]),ctypes.byref(hit))
            pid=ctypes.c_int();hp=A.AXUIElementGetPid(hit,ctypes.byref(pid)) if hit.value else -1
            from AppKit import NSRunningApplication
            app=NSRunningApplication.runningApplicationWithProcessIdentifier_(pid.value) if hit.value else None
            out['hitTest']=dict(rc=rc,pid=pid.value,app=app.localizedName() if app else None,same=self.same(hit.value,e),
                role=self.v(hit.value,'Role') if hit.value else None,desc=self.desc(hit.value) if hit.value else None)
        except Exception as x:out['hitTest']=repr(x)
        tries=[dict(step='initial',value=val())]
        try:
            num=ctypes.CFUNCTYPE(cv,cv,ctypes.c_long,cv)(('CFNumberCreate',cf))(None,9,ctypes.byref(ctypes.c_int(1)))
            at=axb.cfstring('AXValue');self.active();rc=A.AXUIElementSetAttributeValue(radio(),at,num);cf.CFRelease(at);cf.CFRelease(num);time.sleep(.6)
            tries.append(dict(step='set AXValue=1',rc=rc,value=val()))
        except Exception as x:tries.append(dict(step='set AXValue=1',error=repr(x)))
        for n in (names or []):
            if val()==1:break
            try:self.active();rc=self.ax.perform(radio(),n);time.sleep(.6);tries.append(dict(step='action '+str(n),rc=rc,value=val()))
            except Exception as x:tries.append(dict(step='action '+str(n),error=repr(x)))
        out['tries']=tries;out['works']=[t['step'] for t in tries[1:] if t.get('value')==1][:1]
        FOCUS_JSON.write_text(json.dumps(out,ensure_ascii=False,indent=1,default=str))
        raise RuntimeError('focus diag done (STOP)')
    logic.Session.focus=focus
