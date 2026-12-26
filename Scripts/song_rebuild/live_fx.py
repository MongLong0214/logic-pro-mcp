"""Pipeline live stage: apply a per-part stock FX plan to a private copy of the certified arrangement project, save, reopen, AX readback, bounce. argv: folder plan.json"""
import importlib.util, json, os, shutil, sys, time
from pathlib import Path
from Scripts import ui_flows
from Scripts.score_rebuild import unattended as u,logic,proof,locales,exchange as ex
from Scripts.score_rebuild.storage import private_dir,read_json,digest
from Scripts.score_rebuild.logic import ensure,one

ROOM = {"scope": "ChromaVerb", "role": "AXPopUpButton", "label": "Room Type:", "option": "Concert Hall"}


def native_format(root,name):
    """<name>.wav becomes the 24-bit bounce; the float one is kept as '<name> float.wav'. Refuses unless both are the same sound."""
    import numpy as np,soundfile as sf
    a,b=root/(name+'.wav'),root/(name+' 24-bit.wav');x,sx=sf.read(str(a),always_2d=True);y,sy=sf.read(str(b),always_2d=True)
    ensure(sx==sy and x.shape==y.shape and sf.info(str(b)).subtype=='PCM_24' and float(np.abs(x-y).max())<=2**-22,'24-bit bounce differs '+name)
    a.rename(root/(name+' float.wav'));b.rename(a)

T=Path(__file__).resolve().parent
folder=Path(sys.argv[1]).resolve(strict=True)
audit=read_json(folder/'audit.json')
origin=folder/audit['host']['arrangement']
source=origin/audit['project']
ensure(source.parent==origin and source.resolve()==source and folder in source.parents,'source path')
import owner_away;owner_away.apply()
lock=Path(os.environ['LOGIC_LOCK'])
def host_ready():
    since=logic.idle()
    deadline=time.monotonic()+130
    print('lease idle seconds',since,flush=True)
    while True:
        fields=Path(str(lock)+'.owner').read_text().split()
        ensure(fields[:3]==[str(os.getppid()),'lane-1749','normal'],'coordinator changed')
        ensure(logic.available(),'system foreground unavailable')
        if since>=122:
            return
        ensure(time.monotonic()<deadline,'idle deadline')
        time.sleep(4)
        current=logic.idle()
        ensure(current>=since+2,'input resumed')
        since=current
host_ready()
attempt=str(time.time_ns())
# FX attempts always live in Host/arrangement, where one_session, run.py and the scorer look; the front's own take is in
# Host/balanced when a fader pass ran (origin).
root=private_dir(private_dir(folder/'Host'/'arrangement')/attempt)
print('attempt',root,flush=True)

def work(s,folder,kind,score,path,hashes):
    ensure(root==path.parent and not any(root.iterdir()),'private root')
    receipt=read_json(origin/'package.json')
    ensure(proof.package(source,score,hashes)==receipt,'source changed')
    ensure(not any(p.is_symlink() for p in source.rglob('*')),'linked source')
    study=source
    before=proof.package(study,score,hashes)
    ensure(before['mediaDigest']==receipt['mediaDigest'],'different media')
    PLAN=json.loads(Path(sys.argv[2]).read_text())
    s.root=root
    s.package=root/'Channel Study.logicx'
    shutil.copytree(study,s.package,symlinks=True)
    ensure(proof.package(s.package,score,hashes)==before,'copy changed')
    s.created=False
    s.titles={line.region:line.name for line in score.lines}
    s.score=score
    s.meta=dict(lanes=s.titles,clock=dict(tempi=score.clock.tempi,bars=len(score.clock.tempi),endtick=score.clock.end,end=score.clock.starts[-1]))
    def front():
        """Re-activate Logic if another app took the foreground (bounded 5 s); refuse cleanly otherwise."""
        from AppKit import NSRunningApplication,NSWorkspace
        pid=one(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"),'running Logic').processIdentifier()
        for _ in range(10):
            f=NSWorkspace.sharedWorkspace().frontmostApplication()
            if f and f.processIdentifier()==pid:return
            NSRunningApplication.runningApplicationWithProcessIdentifier_(pid).activateWithOptions_(0);time.sleep(.5)
        raise RuntimeError('Logic lost focus')
    try:
        front()
        s.settings()
        front()
        s.reopen(s.package)
        ensure(s.doc(s.project())==s.package and s.mute_state()==u.project_mutes(score,kind),'clone identity')
        locales.verify_headers(s)
        import ctypes
        def setraw(w,e,raw,exact=True):
            s.at(w)
            ensure(s.v(e,'Enabled') and s.v(e,'MinValue')<=raw<=s.v(e,'MaxValue'),'slider bounds')
            cf=s.ax.cf
            factory=ctypes.CFUNCTYPE(ctypes.c_void_p,ctypes.c_void_p,ctypes.c_long,ctypes.c_void_p)(('CFNumberCreate',cf))
            number=factory(None,6,ctypes.byref(ctypes.c_double(raw)))
            ensure(number,'number')
            attr=ex.axb.cfstring('AXValue')
            try:
                rc=s.ax.ax.AXUIElementSetAttributeValue(e,attr,number)
                ensure(rc in (0,ex.axb.AX_CANNOT_COMPLETE),'slider write')
            finally:
                cf.CFRelease(attr);cf.CFRelease(number)
            time.sleep(.018)
            s.at(w)
            if raw%20==0:print('step',raw,s.v(e,'Value'),s.v(e,'ValueDescription'),flush=True)
            if exact:ensure(s.v(e,'Value')==raw,'write mismatch')  # quantised sliders (Sampler Release) snap: exact=False
        def band(line,write):
            k=line.region
            p=PLAN[line.role];shelf=p['shelf'];master=p['eq']
            need=bool(shelf or master)
            s.focus(k)
            def plug():return strip_plugs(k)[1]['Channel EQ']
            def bypass():return s.get(plug(),'CheckBox',ui_flows.find('eq_bypass', s.locale)['title'])
            if write and need and s.v(bypass(),'Value'):
                s.drive_toggle('eq_bypass',s.project(),bypass,0);time.sleep(.5)
            ensure(bool(s.v(bypass(),'Value'))==(not need),'EQ bypass state')
            if not need:
                print('eq',line.role,'bypassed',flush=True);return
            s.click(s.project(),s.get(plug(),'Button',ui_flows.label('열기', 'open', s.locale)))
            w=plugwin('Channel EQ')
            try:
                descs={}
                for e,r in ex.deep(s,w):
                    if r=='AXSlider':
                        try:descs[s.v(e,'Description')]=e
                        except RuntimeError:pass
                g=descs[ui_flows.slider('Channel EQ','Gain',0.05, s.locale)]
                hg=descs[ui_flows.slider('Channel EQ','High Shelf Gain',0.05, s.locale)]
                hf=descs[ui_flows.slider('Channel EQ','High Shelf Frequency',0.5, s.locale)]
                if write:
                    if shelf:drive(w,hf,3200,0.5,line.role+' shelf freq');drive(w,hg,shelf,0.05,line.role+' shelf gain')
                    drive(w,g,master,0.05,line.role+' EQ master')
                gv,hv,fv=num(g),num(hg),num(hf)
                ensure(abs(gv[0]-master)<=0.05 and abs(hv[0]-shelf)<=0.05 and (not shelf or abs(fv[0]-3200)<=0.5),'EQ readback %s %s %s'%(gv[1],hv[1],fv[1]))
                print('eq',line.role,write,'master',gv[1],'shelf',hv[1],fv[1],flush=True)
                s.log('eq',dict(role=line.role,write=write,master=gv[1],shelf=hv[1],hz=fv[1]))
            finally:
                s.press(s.el(w,'CloseButton'),w,closes=True)
                logic.wait(lambda:s.done(w),'EQ closed')

        import re
        print('plan',PLAN,flush=True)
        SEC_TO_MS=[False]  # Sampler shows ms below 1 s and s above; drive it in ms
        def num(e):
            d=s.v(e,'ValueDescription') or ''
            m=re.search(r'[-−]?\d+(?:\.\d+)?',d.replace('−','-'))
            ensure(m,'unparsable '+repr(d))
            v=float(m.group(0).replace('−','-'))
            if re.search(r'\d\s*s\b',d) and not re.search(r'\d\s*ms\b',d) and SEC_TO_MS[0]:v*=1000.
            return v,d
        def strip_plugs(k):
            s.focus(k); ex.focus_ok(s,k)
            details=list(ex.deep(s,ex.inspector(s)))
            items=[e for e,r in details if r=='AXLayoutItem']
            strip=one([e for e in items if s.titles[k] in s.desc(e)],'strip')
            return strip,{s.v(e,'Description') or s.v(e,'Title'):e for e,r in ex.deep(s,strip) if r=='AXGroup' and s.find(e,'Button',ui_flows.label('열기', 'open', s.locale),depth=1)}
        def plugwin(name):
            time.sleep(1.2)
            v=s.front(); s.at(v)
            ensure(s.fresh(v) and not s.same(v,s.own) and s.v(v,'Subrole')=='AXDialog','not plugin')
            ensure(any(s.v(t,'Value')==name for t in s.find(v,'StaticText',depth=5)),'unexpected plugin')
            return v
        def walk(n,d=10):
            if d<=0:return
            for c in s.kids(n):
                yield c
                yield from walk(c,d-1)
        def roomtype(v):
            for row in walk(v):
                if s.v(row,'Role')!='AXRow':continue
                cells=list(walk(row,4))
                if any(s.v(c,'Role')=='AXStaticText' and s.v(c,'Value')==ui_flows.find('chromaverb_room_type', s.locale)['label'] for c in cells):
                    return [s.v(c,'Value') for c in cells if s.v(c,'Role')=='AXPopUpButton']
        def controls(v):
            def walk(n,d=10):
                if d<=0:return
                for c in s.kids(n):
                    yield c
                    yield from walk(c,d-1)
            def sliders():
                out={}
                for row in walk(v):
                    if s.v(row,'Role')!='AXRow':continue
                    cells=list(walk(row,4))
                    lab=[s.v(c,'Value') for c in cells if s.v(c,'Role')=='AXStaticText' and s.v(c,'Value')]
                    sls=[c for c in cells if s.v(c,'Role')=='AXSlider' and s.v(c,'ValueDescription')]
                    if lab and len(sls)==1:out[lab[0].rstrip(':').strip()]=sls[0]
                if not out:
                    for c in walk(v):
                        try:
                            if s.v(c,'Role')=='AXSlider' and s.v(c,'Description') and not str(s.v(c,'Description')).startswith('_NS'):out[s.v(c,'Description')]=c
                        except RuntimeError:pass
                return out
            sl=sliders()
            if len(sl)<3:
                btn=one([e for e,r in ex.deep(s,v) if r=='AXMenuButton' and s.v(e,'Description')==ui_flows.label('보기', 'View', s.locale)],'view button')
                s.press(btn,v); time.sleep(.6)
                items=[e for e,r in ex.deep(s,v,depth=14) if r=='AXMenuItem' and s.v(e,'Title')==ui_flows.label('컨트롤', 'Controls', s.locale)]
                if not items:
                    menu=s.find(btn,'Menu',depth=2)
                    items=[i for i in s.kids(s.get(btn,'Menu',depth=2)) if s.v(i,'Title')==ui_flows.label('컨트롤', 'Controls', s.locale)] if menu else []
                ensure(items,'no Controls item')
                s.press(items[0],v); time.sleep(1.0)
                sl=sliders()
            if len(sl)<3:
                for c in walk(v,9):
                    try:print('dump',[s.v(c,x) for x in ('Role','Title','Description','Value','ValueDescription')],flush=True)
                    except Exception as z:print('dump err',z,flush=True)
            ensure(len(sl)>=1,'controls view missing')
            return sl
        def drive(v,e,target,tol,label):
            best=None
            for i in range(900):
                cur,d=num(e)
                err=cur-target
                if best is None or abs(err)<abs(best[0]):best=(err,s.v(e,'Value'))
                if abs(err)<=tol:break
                raw=s.v(e,'Value');lo,hi=s.v(e,'MinValue'),s.v(e,'MaxValue')
                delta=max((hi-lo)/2000.0,1e-6) if isinstance(raw,float) and hi-lo<=2 else 1
                nxt=raw-delta if err>0 else raw+delta
                nxt=min(max(nxt,lo),hi)
                cf=s.ax.cf
                factory=ctypes.CFUNCTYPE(ctypes.c_void_p,ctypes.c_void_p,ctypes.c_long,ctypes.c_void_p)(('CFNumberCreate',cf))
                number=factory(None,6,ctypes.byref(ctypes.c_double(nxt)))
                attr=ex.axb.cfstring('AXValue')
                try:
                    rc=s.ax.ax.AXUIElementSetAttributeValue(e,attr,number)
                    ensure(rc in (0,ex.axb.AX_CANNOT_COMPLETE),'slider write')
                finally:
                    cf.CFRelease(attr);cf.CFRelease(number)
                time.sleep(.02); s.at(v)
                if s.v(e,'Value')==raw and i>3:
                    # monotone direction may be inverted or stuck
                    pass
            cur,d=num(e)
            print('set',label,target,'->',d,flush=True)
            ensure(abs(cur-target)<=tol,f'{label} unreachable {d}')
        def master_strip():
            # The inspector shows the selected track's strip and its output strip; the master Limiter goes on the latter.
            k=next(l.region for l in score.lines if not l.muted)
            s.focus(k); ex.focus_ok(s,k)
            items=[e for e,r in ex.deep(s,ex.inspector(s)) if r=='AXLayoutItem']
            return one([e for e in items if s.titles[k] not in s.desc(e)],'output strip'),{}
        def insert(line,name,params,where=None):
            k=line.region
            strip,_=strip_plugs(k) if where is None else where()
            slots=[e for e,r in ex.deep(s,strip) if r=='AXButton' and s.v(e,'Description')==ui_flows.label('오디오 플러그인', 'audio plug-in', s.locale)]
            # 2026-12-19 01:24: the master output strip showed 4 empty audio-plugin slots ('audio slot observed 4');
            # an insert goes into the first empty slot, so take the topmost and log what was seen.
            ensure(slots,'audio slot observed 0')
            ys=[(s.v(e,'Position') or {}).get('y',0) for e in slots]
            if len(slots)>1:print('audio slots',line.role,len(slots),'y',ys,flush=True)
            slot=slots[ys.index(min(ys))]
            w=s.project()
            s.click(w,slot); time.sleep(.5)
            focus=s.el(s.ax.app,'FocusedUIElement')
            ensure(focus and s.v(focus,'Role')=='AXTextField','no search focus')
            top=focus
            for _ in range(12):
                top=s.el(top,'Parent')
                if s.v(top,'Role')=='AXMenu':break
            ensure(s.v(top,'Role')=='AXMenu','search menu')
            s.set(focus,name,w); time.sleep(1.2)
            hits=[e for e,r in ex.deep(s,top) if r=='AXMenuItem' and s.v(e,'Title')==name]
            ensure(hits,'no hit '+name)
            m=s.get(hits[0],'Menu',depth=1)
            s.press(one([i for i in s.kids(m) if s.v(i,'Title')==ui_flows.label('스테레오', 'Stereo', s.locale)],'stereo'),w)
            v=plugwin(name)
            try:
                sl=controls(v)
                print(line.role,name,'controls',{d:s.v(e,'ValueDescription') for d,e in sl.items()},flush=True)
                if name=='ChromaVerb':
                    pop=None
                    for row in walk(v):
                        if s.v(row,'Role')!='AXRow':continue
                        cells=list(walk(row,4))
                        if any(s.v(c,'Role')=='AXStaticText' and s.v(c,'Value')==ui_flows.find('chromaverb_room_type', s.locale)['label'] for c in cells):
                            pop=one([c for c in cells if s.v(c,'Role')=='AXPopUpButton'],'room popup')
                    ensure(pop,'room type row')
                    if s.v(pop,'Value')!=ui_flows.find('chromaverb_room_type', s.locale)['option']:
                        s.press(pop,v);time.sleep(.6)
                        items=[c for c in walk(pop,4) if s.v(c,'Role')=='AXMenuItem']
                        print('room types',[s.v(c,'Title') for c in items],flush=True)
                        s.press(one([c for c in items if s.v(c,'Title')==ui_flows.find('chromaverb_room_type', s.locale)['option']],ui_flows.find('chromaverb_room_type', s.locale)['option']),v);time.sleep(.8)
                    rt=roomtype(v)
                    ensure(rt==[ui_flows.find('chromaverb_room_type', s.locale)['option']],'room type '+str(rt))
                    print('room',line.role,rt,flush=True)
                    sl=controls(v)
                for label,target,tol in params(sl):
                    drive(v,sl[ui_flows.slider(name,label,tol, s.locale)],target,tol,line.role+' '+name+' '+label)
            finally:
                s.press(s.el(v,'CloseButton'),v,closes=True)
                logic.wait(lambda:s.done(v),'closed')
        def sampler_release(line,sec):
            """Set the instrument Sampler's amp-envelope Release (seconds) in its Controls view, with readback."""
            strip,groups=strip_plugs(line.region)
            names=[n for n in groups if n and 'Sampler' in str(n)]
            ensure(len(names)==1,'sampler slot '+str(list(groups)))
            s.click(s.project(),s.get(groups[names[0]],'Button',ui_flows.label('열기', 'open', s.locale)))
            v=plugwin(names[0])
            try:
                sl=controls(v)
                print(line.role,'Sampler controls',{d:s.v(e,'ValueDescription') for d,e in sl.items()},flush=True)
                keys=ui_flows.release_keys(sl, s.locale)
                ensure(len(keys)==1,'release control ambiguous '+str([k for k in sl if 'elease' in k]))
                SEC_TO_MS[0]=True
                try:
                    try:drive(v,sl[keys[0]],1000.*float(sec),max(5.,100.*float(sec)),line.role+' Sampler '+keys[0])
                    except RuntimeError as z:
                        # Quantised slider: accept the nearest representable step (logged; calibration uses the read-back value).
                        got,_=num(sl[keys[0]])
                        ensure('unreachable' in str(z) and abs(got-1000.*float(sec))<=.25*1000.*float(sec)+5,str(z))
                        print('release nearest step',line.role,got,'ms for',1000.*float(sec),flush=True)
                    # The slider is quantised: walk raw values around the current one and keep the step nearest the target.
                    e=sl[keys[0]];tgt=1000.*float(sec);lo,hi=s.v(e,'MinValue'),s.v(e,'MaxValue');raw0=s.v(e,'Value')
                    step=(hi-lo)/2000.0 if isinstance(raw0,float) and hi-lo<=2 else 1
                    best=(abs(num(e)[0]-tgt),raw0)
                    for sign in (1,-1):
                        raw=raw0;prev=None
                        for _ in range(120):
                            raw=min(max(raw+sign*step,lo),hi);setraw(v,e,raw,False);cur=num(e)[0]
                            if abs(cur-tgt)<best[0]:best=(abs(cur-tgt),raw)
                            if prev is not None and abs(cur-tgt)>abs(prev-tgt)+1e-9 and abs(cur-tgt)>best[0]:break
                            prev=cur
                    setraw(v,e,best[1],False)
                    print('release nearest',line.role,num(e)[0],'ms for',tgt,flush=True)
                finally:SEC_TO_MS[0]=False
                print('release',line.role,keys[0],s.v(sl[keys[0]],'ValueDescription'),flush=True)
                s.log('release',dict(role=line.role,control=keys[0],value=s.v(sl[keys[0]],'ValueDescription')))
            finally:
                s.press(s.el(v,'CloseButton'),v,closes=True)
                logic.wait(lambda:s.done(v),'closed')
        def reverb_params(wet):
            def f(sl):
                if 'Mix' in sl:return [('Mix',wet,0.5)]
                ensure('Wet' in sl and 'Dry' in sl,'no mix controls '+str(list(sl)))
                return [('Dry',100-wet,0.5),('Wet',wet,0.5)]
            return f
        def comp_params(th):
            return lambda sl:[('Threshold',th,0.25)]
        def readback(line):
            k=line.region
            strip,_=strip_plugs(k)
            groups=[(s.v(e,'Description') or s.v(e,'Title'),e) for e,r in ex.deep(s,strip) if r=='AXGroup' and s.find(e,'Button',ui_flows.label('열기', 'open', s.locale),depth=1)]
            names=[n for n,_ in groups]
            out={}
            for idx,(name,_) in enumerate(groups):
                if name not in ('Compressor','ChromaVerb','Limiter','Gain') and not (PLAN[line.role].get('release') is not None and 'Sampler' in str(name)):continue
                strip,_=strip_plugs(k)
                g=[e for e,r in ex.deep(s,strip) if r=='AXGroup' and s.find(e,'Button',ui_flows.label('열기', 'open', s.locale),depth=1)][idx]
                ensure((s.v(g,'Description') or s.v(g,'Title'))==name,'slot moved')
                ensure(s.v(s.get(g,'CheckBox',ui_flows.find('eq_bypass', s.locale)['title']),'Value')==False,'bypassed '+name)
                s.click(s.project(),s.get(g,'Button',ui_flows.label('열기', 'open', s.locale)))
                v=plugwin(name)
                key=f'{idx}:{name}'
                try:
                    sl=controls(v)
                    out[key]={d:s.v(e,'ValueDescription') for d,e in sl.items()}
                    if name=='ChromaVerb':out[key]['Room Type']=roomtype(v)
                    if name=='Gain':out[key].update({kk:s.v(e,'Value') for kk,e in checks(v).items()})
                finally:
                    s.press(s.el(v,'CloseButton'),v,closes=True)
                    logic.wait(lambda:s.done(v),'closed')
            print('readback',line.role,names,{n:{x:y for x,y in d.items() if x in ('Wet','Dry','Decay Time','Threshold','Room Type','Output Level','Gain','Release') or 'Phase' in x or 'elease' in x} for n,d in out.items()},flush=True)
            s.log('fx readback',dict(role=line.role,plugs=names,values=out))
            return names,out
        def lim_params(c,g):
            def f(sl):
                return [('Output Level',c,0.05),('Gain',g,0.05),('Release',float(os.environ.get('REL','10')),0.5)]
            return f
        def checks(v):
            out={}
            for row in walk(v):
                if s.v(row,'Role')!='AXRow':continue
                cells=list(walk(row,4))
                lab=[s.v(c,'Value') for c in cells if s.v(c,'Role')=='AXStaticText' and s.v(c,'Value')]
                cb=[c for c in cells if s.v(c,'Role')=='AXRadioButton' and s.v(c,'Title')=='Inv']
                if lab and len(cb)==1:out[lab[0].rstrip(':').strip()]=cb[0]
            return out
        def invert_params(sl):
            return []
        for line in score.lines:
            if line.muted or line.role not in PLAN:continue
            p=PLAN[line.role]
            band(line,True)
            if p.get('release') is not None:
                sampler_release(line,p['release'])
            if p['wet']:
                insert(line,'ChromaVerb',lambda sl,a=p:[('Dry',100-a['wet'],0.5),('Wet',a['wet'],0.5),('Decay Time',float(a['rt']),0.1)])
            if p['ceil'] is not None:
                insert(line,'Limiter',lim_params(p['ceil'],p['gain']))
            if p.get('post'):
                    insert(line,'Gain',lambda sl,g=p['post']:[('Gain',float(g),0.05)])
        ensure(s.doc(s.project())==s.package,'wrong copy')
        s.menu('파일','저장')
        time.sleep(3)
        s.close()
        s.settings()
        s.reopen(s.package)
        ensure(s.doc(s.project())==s.package and s.mute_state()==u.project_mutes(score,kind),'reopen identity')
        before=proof.package(s.package,score,hashes)
        rb={}
        for line in score.lines:
            if line.muted or line.role not in PLAN:continue
            rb[line.role]=readback(line)
            band(line,False)
        baseline=u.project_mutes(score,kind)
        ensure(s.mute_state()==baseline,'mutes')
        export=u.complete_export(s,'reopened',baseline)
        ensure(digest(root/'reopened.mid')==audit['reopened'],'MIDI changed')
        # DONE_CRITERIA 'A-C master bus': part solos and the PRE-master Mix as 32-bit float with no master plug-in
        # (levels + additivity, may exceed full scale); then ONE peak-only Limiter on the output, save, 'Mix Master' 24-bit.
        F='32비트 부동소수';M=PLAN.get('_master')
        s.bounce('Mix',depth=F)
        for lane,title in s.titles.items():
            s.set_mutes({name:name!=lane for name in s.titles})
            s.bounce(title,depth=F)
        s.set_mutes({name:True for name in s.titles})
        s.bounce('Silence',depth=F)
        # An untouched part is compared with its 24-bit native take. Logic's 24-bit file is its float output truncated, so a float
        # bounce of the same sound differs in every sample: bounce it once more in the take's own format.
        same=[l for l in score.lines if not l.muted and PLAN.get(l.role,{}).get('untouched')]
        for l in same:
            s.set_mutes({name:name!=l.region for name in s.titles})
            s.bounce(l.name+' 24-bit')
        s.set_mutes(baseline)
        after=proof.package(s.package,score,hashes)
        ensure(after['projectData']==before['projectData'] and after['mediaDigest']==before['mediaDigest'],'changed project')
        from Scripts.score_rebuild import schedule
        r=dict(readback=rb,failures=[],package=after)
        schedule.audit_mix(root,score.lines,r,headroom=not M)   # additivity on the float set, before any swap
        for l in same:native_format(root,l.name)
        r['tracks']={l.role:digest(root/(l.name+'.wav')) for l in score.lines}
        if M:
            # The Limiter goes on a separate copy so s.package keeps the state the parts were bounced in (LB-18 leak:
            # a saved master Limiter made a re-open differ from the part bounces).
            master_pkg=root/'Mix Master.logicx'
            orig=s.package   # save_as re-points s.path/s.package at the copy
            import package_files
            orig_files=package_files.files(orig)   # Save As moves the save preview out of orig (LB-29)
            s.save_as(master_pkg)
            insert(type('Master',(),dict(region=None,role='master'))(),'Limiter',lim_params(M['ceil'],M['gain']),where=master_strip)
            s.menu('파일','저장');time.sleep(3)
            s.bounce('Mix Master')
            r.update(master=dict(ceil=M['ceil'],gain=M['gain'],package=proof.package(master_pkg,score,hashes)))
            left=proof.package(orig,score,hashes)
            ensure(package_files.files(orig)==orig_files and all(left[k]==after[k] for k in ('projectData','mediaDigest','samples')),'changed project')
        s.restore_output()
        s.close()
        print(r,flush=True)
        (root/'fx.json').write_text(json.dumps(r))
    finally:
        try:
            mine=(s.package,root/'Mix Master.logicx')
            if s.own and s.in_project() and s.doc(s.own) in mine:
                try:
                    s.restore_output()
                finally:
                    if s.in_project() and s.doc(s.own) in mine:
                        s.close()
            if not s.own and not s.windows():
                s.revert_policy()
        finally:
            ensure(proof.package(source,score,hashes)==receipt,'original changed')
            print('original verified, copy closed',not bool(s.own),flush=True)
u._work=work
u.one_session(folder,'arrangement',attempt)
