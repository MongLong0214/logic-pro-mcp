"""Read-only, hash-verified copy of a build's banks: <build>/Instruments.snapshot/{Instruments,Mappings}/ + manifest.json.
A live session makes Instruments mode 000 while it runs, so offline readers (note-fit via NOTEFIT_BANKS, scoring) read only this
snapshot and never serialize on the live directory. live_op makes it before every live op; precheck checks it equals the live banks.
manifest.json: {"files": {relpath: sha256}, "banks": {part: precheck.bank_hashes value}}.
argv: build_folder -> prints the snapshot path."""
import sys,os,json,shutil,hashlib
from pathlib import Path
NAME='Instruments.snapshot'
def bank_hashes(root):
    out={}
    for d in sorted(Path(root).iterdir()):
        if d.is_dir():out[d.name]=hashlib.sha256(b''.join(f.name.encode()+f.read_bytes() for f in sorted(d.iterdir()) if f.is_file())).hexdigest()
    return out
def verify(snap):
    """Returns the manifest if every file matches its sha256, else raises."""
    snap=Path(snap);man=json.loads((snap/'manifest.json').read_text())
    bad=[f for f,h in man['files'].items() if hashlib.sha256((snap/f).read_bytes()).hexdigest()!=h]
    if bad or not man['files']:raise RuntimeError('bank snapshot hash mismatch: '+' '.join(bad[:5]))
    if bank_hashes(snap/'Instruments')!=man['banks']:raise RuntimeError('bank snapshot bank hashes changed')
    return man
def make(folder):
    folder=Path(folder);snap=folder/NAME;live=folder/'Instruments'
    if snap.exists():
        man=verify(snap)
        if os.access(live,os.R_OK) and bank_hashes(live)!=man['banks']:raise RuntimeError('bank snapshot differs from live banks')
        return snap
    tmp=folder/(NAME+'.tmp')
    if tmp.exists():
        for p in [tmp,*tmp.rglob('*')]:p.chmod(0o700 if p.is_dir() else 0o600)
        shutil.rmtree(tmp)
    for sub in ('Instruments','Mappings'):shutil.copytree(folder/sub,tmp/sub)
    files={str(p.relative_to(tmp)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(tmp.rglob('*')) if p.is_file()}
    banks=bank_hashes(tmp/'Instruments')
    if banks!=bank_hashes(live):raise RuntimeError('live banks changed during snapshot')
    (tmp/'manifest.json').write_text(json.dumps({'files':files,'banks':banks},indent=1,sort_keys=True))
    for p in sorted(tmp.rglob('*'),reverse=True):p.chmod(0o555 if p.is_dir() else 0o444)
    tmp.rename(snap);snap.chmod(0o555);verify(snap)
    return snap
if __name__=='__main__':print(make(sys.argv[1]))
