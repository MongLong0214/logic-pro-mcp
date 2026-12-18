"""Print sha256 of every file the pipeline executes, plus the frozen constants. argv: out.json"""
import hashlib,json,sys
from pathlib import Path
P=Path(__file__).resolve().parent;V=P.parent/'score_rebuild';S=P.parent
files=sorted([*P.glob('*.py'),P/'run.sh',*V.glob('*.py'),*(S/f for f in ('stock_trials.py','stock_distance.py','stock_meter.py'))])
h={str(f):hashlib.sha256(f.read_bytes()).hexdigest() for f in files}
import common
const=dict(SHELVES=common.SHELVES,AMBIENCE=common.AMBIENCE,SEARCH=common.SEARCH,panel_threshold_lufs=-50,quiet_lufs=-70,ceiling='stem peak -2 dB, limiter only if >= -10 dBFS',
  loop='<=8 live iterations; stage_level: target level -0.15 dB, converge |err|<=0.45 and mix peak <0.99 with no mix failures; if clip-simulated target-level sum >0.95, one common output ceiling T by bisection, parts above T get Limiter Output Level max(T,-10 dB) + stock Gain for the rest; pre-open live refusals retried every 120 s <=2 h',
  D11='2 dB mix-window upper bound vs Accompaniment.wav (stock_eval.mix_report)',
  Dv1='median<=6, p95<=18, >=60% active <=10 dB, held D0 reduction >=15% and 95% lower >=10%, family veto')
out=dict(files=h,constants=const,digest=hashlib.sha256(json.dumps(h,sort_keys=True).encode()).hexdigest())
Path(sys.argv[1]).write_text(json.dumps(out,indent=1));print(out['digest'],len(h))
