"""Bank files of a build, and whether a revised part is still the original."""
import hashlib,json,os
from pathlib import Path
from Scripts.score_rebuild import runner

def unchanged(rows0,rows,release):
    """True when the revised part is the native performance itself (same notes, native release): its live render is the native render,
    so the prediction must use the native render on both sides (it cannot regress or gain)."""
    return sorted(map(tuple,rows))==sorted(map(tuple,rows0)) and not release

_VERIFIED={}
def program_files(folder,line):
    """Bank files. With NOTEFIT_BANKS=<Instruments.snapshot dir> read ONLY from that read-only snapshot, after verifying every file
    against its sha256 manifest (manifest*.json in the snapshot: {relpath: sha} or [{path|file, sha256}])."""
    snap=os.environ.get('NOTEFIT_BANKS')
    if not snap:return runner.program_files(folder,line)
    snap=Path(snap)
    if snap not in _VERIFIED:
        man,=[m for m in snap.glob('*.json') if 'manifest' in m.name.lower() or 'sha256' in m.name.lower()] or [snap/'manifest.json']
        d=json.loads(man.read_text());items=d.get('files',d) if isinstance(d,dict) else d
        pairs=list(items.items()) if isinstance(items,dict) else [(x.get('path') or x.get('file'),x.get('sha256') or x.get('sha')) for x in items]
        bad=[f for f,h in pairs if hashlib.sha256((snap/f).read_bytes()).hexdigest()!=h]
        assert pairs and not bad,f'bank snapshot hash mismatch: {bad[:5]}'
        _VERIFIED[snap]=len(pairs);print('bank snapshot verified',snap,len(pairs),'files',flush=True)
    i,m=runner.program_files(folder,line)
    cand=[snap/i.name,snap/'Instruments'/i.name];inst=next((c for c in cand if c.exists()),cand[0])
    mp=next((c for c in (snap/'Mappings'/m.name,snap/m.name,m) if c.exists()),m)
    return inst,mp

