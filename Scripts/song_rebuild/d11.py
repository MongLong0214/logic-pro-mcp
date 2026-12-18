"""D11 necessary mix test (2 dB window on both mandatory spectral windows) on the reopened bounce vs the vocal-free accompaniment. Upper bound on D11 passes. argv: folder attempt_dir"""
import sys,json
from pathlib import Path
from types import SimpleNamespace
from stock_eval import mix_report
folder,run=map(Path,sys.argv[1:3])
score=json.loads((folder/'Score/performance.json').read_text())['score']
r=mix_report(SimpleNamespace(accompaniment=folder/'Accompaniment.wav',native=run,out=run/'none'),score)['native']
r={k:v for k,v in r.items() if not isinstance(v,list)}
(run/'d11.json').write_text(json.dumps(r,indent=1));print(json.dumps(r),flush=True)
