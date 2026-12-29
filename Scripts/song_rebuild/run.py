"""ONE command: song folder (Mix.wav, stems/, assisted/) -> reopened Logic project, bounce, A–C, D-v1. argv: song_dir out_dir [as_is_midi_dir]"""
import sys,os,json,subprocess,glob,time
from pathlib import Path
P=Path(__file__).resolve().parent;V=P.parents[1]
PY=os.environ.get('LPM_PYTHON',sys.executable);SPY=os.environ.get('LPM_SCORER_PYTHON',PY)
C=Path(os.environ['LPM_COORD_DIR'])
HEAVY=os.environ.get('LPM_HEAVY','').split()
env=dict(os.environ,PYTHONPATH=f"{V}:{P}:{V}/Scripts",LPM_LOGIC_LANE='lane-1749',
         LOGIC_LOCK=str(C/'logic.lock'),LPM_LIVE_LOCK=str(C/'lpm-live.lock'),LPM_LOGIC_RUN=str(C/'logic-run.sh'),HEAVY_MAX_GB='8',LPM_OWNER_AWAY=os.environ.get('LPM_OWNER_AWAY','1'),OPENBLAS_NUM_THREADS='1')
sys.path[:0]=env['PYTHONPATH'].split(':')  # this process imports the same modules as its children, whatever the caller's environment
song,out=Path(sys.argv[1]).resolve(),Path(sys.argv[2]).resolve();out.mkdir(parents=True,exist_ok=True);env['PIPE_MIDI']=str(out/'MIDI')
for k in ('LPM_MIDI_ASIS','LPM_MIDI_BANKS','LPM_MIDI_UNFITTED','LPM_MIDI_PROGRAMS'):env.pop(k,None)  # this run's MIDI folder decides these, never the caller
if len(sys.argv)>3:  # as-is MIDI input (e.g. note-fit output): imported unchanged, no refine/regularize/expression rewrite
    import shutil
    if not (out/'MIDI').exists():
        from stage_midi import marker_path
        source=Path(sys.argv[3]).resolve()
        shutil.copytree(source,out/'MIDI')
        marker=marker_path(out/'MIDI')
        if marker_path(source).exists():shutil.copyfile(marker_path(source),marker)
        else:marker.unlink(missing_ok=True)
    env['LPM_MIDI_ASIS']='1'
    # The build whose banks the as-is notes were fitted on (<midi_dir>/banks-from, written by stage_notefit): render on those banks.
    # Bars are cut on that build's notes, so without a known original the run could not be judged: stop before Logic opens.
    if not (out/'MIDI'/'banks-from').exists():raise SystemExit(f"as-is notes without a known original: {out/'MIDI'/'banks-from'} is missing")
    env['LPM_MIDI_BANKS']=(out/'MIDI'/'banks-from').read_text().strip()
    from common import made_as_is
    if made_as_is(env['LPM_MIDI_BANKS']):raise SystemExit(f"original notes unknown: {env['LPM_MIDI_BANKS']} was itself made from as-is notes")
    if (out/'MIDI'/'programs').exists():env['LPM_MIDI_PROGRAMS']=str(out/'MIDI'/'programs')  # programs that came with the notes (stage_notes)
    if (out/'MIDI'/'unfitted.json').exists():env['LPM_MIDI_UNFITTED']=','.join(json.loads((out/'MIDI'/'unfitted.json').read_text()))
def sh(*a,check=True):
    print('$',' '.join(map(str,a)),flush=True);r=subprocess.run(list(map(str,a)),cwd=V,env=env)
    if check and r.returncode:raise SystemExit(f'stage failed {a[:3]} rc={r.returncode}')
    return r.returncode
# 1 front end (score, banks, arrangement + edit study, A–C audit)
found=glob.glob(str(out/'Build/*/*/audit.json'))
if not found:
    if not (out/'MIDI').exists():sh(*HEAVY,PY,'-B',P/'stage_midi.py',song,out/'MIDI')
    sh(*HEAVY,PY,'-B',P/'front.py','run',song/'Mix.wav',song/'stems','--refine-midi',out/'MIDI','--output',out/'Build',check=False)
    found=glob.glob(str(out/'Build/*/*/audit.json'))
assert len(found)==1,'front end produced no audit'
folder=Path(found[0]).parent;audit=json.loads(Path(found[0]).read_text())
render=folder/audit['host']['arrangement']
# 2 fit on search bars
# Held-reduction baseline: Logic dry bounce of the original front-end MIDI on these banks, if supplied (<out>/baseline-run = attempt dir)
BR=[Path((out/'baseline-run').read_text().strip())] if (out/'baseline-run').exists() else []
if not (out/'plan-0.json').exists():sh(*HEAVY,SPY,'-B',P/'stage_fit.py',folder,song,render,out,*BR)
# Sampler amp Release per part supplied with the as-is MIDI (<midi_dir>/release.json, seconds, Logic-settable read-back values)
rel=out/'MIDI'/'release.json'
if rel.exists():
    p0=json.loads((out/'plan-0.json').read_text())
    if not any('release' in q for q in p0.values()):
        for r,v in json.loads(rel.read_text()).items():
            if r in p0:p0[r]['release']=float(v)
        (out/'plan-0.json').write_text(json.dumps(p0,indent=1))
# A part the note fit skipped leaves the pipeline as the original: no action on it, whatever the steps above planned for it.
if env.get('LPM_MIDI_UNFITTED') and env.get('LPM_MIDI_BANKS'):
    from common import UNTOUCHED,untouched_parts
    p0=json.loads((out/'plan-0.json').read_text());keep=untouched_parts(folder,Path(env['LPM_MIDI_BANKS']),env['LPM_MIDI_UNFITTED'].split(','))
    if set(keep)!=set(env['LPM_MIDI_UNFITTED'].split(',')):raise SystemExit('a retained part differs from the first version')
    print('unfitted parts left untouched:',keep,flush=True)
    if any(p0[r]!=UNTOUCHED for r in keep if r in p0):(out/'plan-0.json').write_text(json.dumps({r:dict(UNTOUCHED) if r in keep else q for r,q in p0.items()},indent=1))
# 3 live FX + automatic level/headroom convergence
for i in range(8):
    plan=out/f'plan-{i}.json'
    if (out/f'score-{i}.json').exists():
        res=json.loads((out/f'score-{i}.json').read_text());run=folder/'Host/arrangement'/res['run'];print('resume',i,run.name,flush=True)
    else:
      done=sorted(glob.glob(str(folder/'Host/arrangement/*/fx.json')))
      focus_retried=False
      sys.path[:0]=[str(V),str(P)];import lane_wait
      for k in range(60):
          lane_wait.wait()
          import live_op
          os.chdir(V);rc,outp=live_op.run(f'live_fx {song.name} {plan.name}',[PY,'-B',P/'live_fx.py',folder,plan],folder,env)
          r=type('R',(),dict(returncode=rc,stdout=outp))
          if rc==99:time.sleep(60);continue
          if r.returncode==0:break
          # One live try (CTO 12-18 STOP): only a refusal before any attempt started (no 'attempt ' line) waits and re-queues.
          if 'attempt ' in r.stdout:raise SystemExit(f'live_fx failed rc={r.returncode}')
          busy=True;focus=False
          focus_retried=focus_retried or focus
          print('host busy, retry in 120 s',flush=True);time.sleep(120)
      else:raise SystemExit('host busy for 2 h')
      run=Path(sorted(glob.glob(str(folder/'Host/arrangement/*/fx.json')))[-1]).parent
      assert str(run/'fx.json') not in done,'no new attempt'
      g=subprocess.run([*HEAVY,SPY,'-B',str(P/'golden.py')],cwd=P,env=env,stdout=subprocess.PIPE,text=True);print(g.stdout,end='',flush=True)
      if g.returncode:raise SystemExit('golden check failed: scorer does not reproduce maskcheck.json')
      sh(*HEAVY,SPY,'-B',P/'stage_score.py',folder,song,run,out,plan)
      res=json.loads((run/'score.json').read_text());(out/f'score-{i}.json').write_text(json.dumps(res,indent=1))
    ac=res['AC'];lv=ac['levels'];pk=ac['mixPeak']
    from common import structural
    if structural(ac):print('stopped: structural failure',structural(ac),flush=True);break
    if not ac['mixFailures'] and all(abs(v)<=.5 for v in lv.values()):break
    if not (out/f'plan-{i+1}.json').exists():sh(*HEAVY,SPY,'-B',P/'stage_level.py',plan,run,out/f'plan-{i+1}.json')
    from common import same_plan
    if same_plan(json.loads(plan.read_text()),json.loads((out/f'plan-{i+1}.json').read_text())):
        print('stopped: the next plan is identical, failing',ac['mixFailures'],[r for r,v in lv.items() if abs(v)>.5],flush=True);break
sh(*HEAVY,SPY,'-B',P/'d11.py',folder,run,check=False)
d11=json.loads((run/'d11.json').read_text()) if (run/'d11.json').exists() else None
final=dict(d11=d11,song=str(song),folder=str(folder),iterations=i+1,plan=json.loads(plan.read_text()),result=res,
           improved=bool(res['AC']['passes'] and res['D']['passes']), publish=False)
metre=json.loads((folder/'summary.json').read_text()).get('metre') if (folder/'summary.json').exists() else None
if metre:final['metre']=metre   # the user named the metres (metre.json): the report says so, and whether the recording confirms it
(out/'report.json').write_text(json.dumps(final,indent=1));print(json.dumps(final)[:2000],flush=True)
