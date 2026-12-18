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

# --- menu diagnostic (CTO 12-18, ONE op): dump the menu subtree that should hold the marker command, then stop. ---
MENU_JSON=LOG.parent/'menu-diag-1749.json'
def install_menu_diag():
    orig=logic.Session.menu
    def dump(s,e,depth,maxd=4):
        out=[]
        for k in s.kids(e):
            r=s.v(k,'Role');n=dict(depth=depth,role=r,title=s.v(k,'Title'),enabled=s.v(k,'Enabled'),identifier=s.v(k,'Identifier'))
            if depth<maxd and r in ('AXMenu','AXMenuItem','AXMenuBarItem'):
                kids=dump(s,k,depth+1,maxd)
                if kids:n['children']=kids
            out.append(n)
        return out
    def menu(self,*path,global_action=False):
        if path and path[-1]=='리전/마키의 선택 범위에 대한 마커 생성':
            out=dict(path=path,t=time.strftime('%H:%M:%S'))
            try:
                bar=self.el(self.ax.app,'MenuBar')
                top=[k for k in self.kids(bar) if self.v(k,'Title')==path[0]]
                out['topTitles']=[self.v(k,'Title') for k in self.kids(bar)]
                out['tree']=dump(self,top[0],1) if top else None
            except Exception as x:out['treeError']=repr(x)
            try:out['selection']={lane:dict(regionSelected=self.v(reg,'Selected'),regionDesc=self.v(reg,'Description')) for lane,(row,reg) in self.mapping().items()}
            except Exception as x:out['selectionError']=repr(x)
            MENU_JSON.write_text(json.dumps(out,ensure_ascii=False,indent=1,default=str))
            raise RuntimeError('menu diag done (STOP)')
        return orig(self,*path,global_action=global_action)
    logic.Session.menu=menu

# --- export diagnostic (CTO 12-18, ONE op): focus/area/region state and the 파일>내보내기 subtree at the export press,
# then an AX experiment (focus the tracks area, then select a region) with the item's enabled state re-read. Then stop.
EXPORT_JSON=LOG.parent/'export-diag-1749.json'
EXPORT_ITEM='모든 MIDI 트랙을 MIDI 파일로…'
def install_export_diag():
    orig=logic.Session.menu
    def d(s,e):
        if not e:return None
        return {k:s.v(e,k) for k in ('Role','Subrole','Title','Description','Identifier','RoleDescription')}
    def chain(s,e,n=14):
        out=[]
        while e and n:out.append(d(s,e));e=s.el(e,'Parent');n-=1
        return out
    def tree(s,e,depth,maxd=4):
        out=[]
        for k in s.kids(e):
            r=s.v(k,'Role');x=dict(depth=depth,role=r,title=s.v(k,'Title'),enabled=s.v(k,'Enabled'))
            if depth<maxd and r in ('AXMenu','AXMenuItem','AXMenuBarItem'):
                c=tree(s,k,depth+1,maxd)
                if c:x['children']=c
            out.append(x)
        return out
    def item_enabled(s):
        bar=s.el(s.ax.app,'MenuBar');f=[k for k in s.kids(bar) if s.v(k,'Title')=='파일'][0]
        def find(e,dep=0):
            for k in s.kids(e):
                if s.v(k,'Title')==EXPORT_ITEM:return s.v(k,'Enabled')
                if dep<5:
                    r=find(k,dep+1)
                    if r is not None:return r
        return find(f)
    def menu(self,*path,global_action=False):
        if path and path[-1]==EXPORT_ITEM:
            out=dict(path=path,t=time.strftime('%H:%M:%S'))
            def step(name,fn):
                try:out[name]=fn()
                except Exception as x:out[name]=dict(error=repr(x))
            app=self.ax.app
            step('focusedChain',lambda:chain(self,self.el(app,'FocusedUIElement')))
            step('focusedWindow',lambda:d(self,self.el(app,'FocusedWindow')))
            step('mainWindow',lambda:d(self,self.el(app,'MainWindow')))
            def regions():
                m=self.mapping();cnt={}
                for lane,(row,reg) in m.items():
                    k=str(self.v(reg,'RoleDescription') or self.v(reg,'Role'));cnt[k]=cnt.get(k,0)+1
                return dict(lanes=len(m),byType=cnt,selected=[l for l,(r,g) in m.items() if self.v(g,'Selected')])
            step('regions',regions)
            step('fileTree',lambda:tree(self,[k for k in self.kids(self.el(app,'MenuBar')) if self.v(k,'Title')=='파일'][0],1))
            step('enabled0',lambda:item_enabled(self))
            w=self.project();exp=[]
            def area():
                lane,(row,reg)=next(iter(self.mapping().items()));a=self.el(reg,'Parent')
                exp.append(dict(area=d(self,a)));self.set(a,True,w,'Focused');time.sleep(.5)
                exp.append(dict(step='AXFocused=true on tracks area',enabled=item_enabled(self),focused=d(self,self.el(app,'FocusedUIElement'))))
                self.set(reg,True,w,'Selected');time.sleep(.5)
                exp.append(dict(step='select region '+lane,enabled=item_enabled(self),focused=d(self,self.el(app,'FocusedUIElement'))))
                return exp
            step('experiment',area)
            EXPORT_JSON.write_text(json.dumps(out,ensure_ascii=False,indent=1,default=str))
            raise RuntimeError('export diag done (STOP)')
        return orig(self,*path,global_action=global_action)
    logic.Session.menu=menu
